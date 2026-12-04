defmodule SymphonyElixir.DAG do
  @moduledoc "Runs a finite Markdown task graph with isolated Codex worktrees."

  alias SymphonyElixir.Codex.AppServer
  alias SymphonyElixir.DAG.{Git, Graph}
  alias SymphonyElixir.{LogFile, Workflow}

  @type options :: %{project: Path.t(), output: Path.t(), check: String.t(), jobs: pos_integer()}

  @spec run([Graph.task()], options()) :: {:ok, map()} | {:error, String.t()}
  def run(tasks, opts) do
    checkout = Path.join(opts.output, "checkout")
    worktrees = Path.join(opts.output, "worktrees")
    log = Path.join(opts.output, "setup.log")

    try do
      with :ok <- File.mkdir_p(Path.dirname(opts.output)),
           :ok <- reserve_output(opts.output),
           :ok <- File.mkdir(worktrees),
           :ok <- File.mkdir(Path.join(opts.output, "tasks")),
           {:ok, head} <- Git.clone(opts.project, checkout, log),
           :ok <- configure_codex(opts.output, worktrees) do
        execute(tasks, opts, checkout, worktrees, head)
      else
        {:error, reason} when is_atom(reason) -> {:error, "Cannot prepare #{opts.output}: #{reason}"}
        error -> error
      end
    rescue
      error in [ErlangError, File.Error] -> {:error, Exception.message(error)}
    end
  end

  defp reserve_output(output) do
    case File.mkdir(output) do
      :ok -> :ok
      {:error, :eexist} -> {:error, "Output directory already exists: #{output}"}
      error -> error
    end
  end

  defp configure_codex(output, worktrees) do
    workflow = Path.join(output, "WORKFLOW.md")

    config = %{
      tracker: %{kind: "markdown"},
      workspace: %{root: worktrees},
      codex: %{command: "exec codex app-server", approval_policy: "never", thread_sandbox: "workspace-write"}
    }

    File.write!(workflow, "---\n" <> Jason.encode!(config) <> "\n---\n")
    Workflow.set_workflow_file_path(workflow)
    Application.put_env(:symphony_elixir, :log_file, Path.join(output, "symphony.log"))
    LogFile.configure()
  end

  defp execute(tasks, opts, checkout, worktrees, head) do
    {:ok, supervisor} = Task.Supervisor.start_link()

    state = %{
      report: %{
        status: :running,
        project: opts.project,
        checkout: checkout,
        output: opts.output,
        base_commit: head,
        commit: head,
        tasks: Enum.map(tasks, &task_report(&1, opts.output, worktrees))
      },
      check: opts.check,
      jobs: opts.jobs,
      tasks_by_id: Map.new(tasks, &{&1.id, &1}),
      worker_by_ref: %{},
      supervisor: supervisor
    }

    try do
      publish(state.report)
      {:ok, schedule(state)}
    after
      Supervisor.stop(supervisor)
    end
  end

  defp task_report(task, output, worktrees) do
    %{
      id: task.id,
      status: :pending,
      path: task.path,
      dependencies: task.dependencies,
      workspace: Path.join(worktrees, task.id),
      log: Path.join([output, "tasks", task.id <> ".log"])
    }
  end

  defp schedule(state) do
    statuses = Map.new(state.report.tasks, &{&1.id, &1.status})
    slots = state.jobs - map_size(state.worker_by_ref)

    ready =
      state.report.tasks
      |> Enum.filter(fn task ->
        task.status == :pending and Enum.all?(task.dependencies, &(statuses[&1] == :succeeded))
      end)
      |> Enum.take(slots)

    state = Enum.reduce(ready, state, &start_worker/2)

    if map_size(state.worker_by_ref) == 0 do
      finish(state.report)
    else
      await_worker(state)
    end
  end

  defp start_worker(task, state) do
    %{supervisor: supervisor, tasks_by_id: tasks, report: report} = state
    definition = Map.fetch!(tasks, task.id)

    worker = Task.Supervisor.async_nolink(supervisor, fn -> run_task(task, definition, report.checkout, report.commit) end)

    state
    |> Map.update!(:worker_by_ref, &Map.put(&1, worker.ref, task.id))
    |> set_task(task.id, %{status: :running, base_commit: report.commit})
  end

  defp run_task(task, definition, checkout, base) do
    prompt = """
    Work on task #{task.id} in the current Git worktree. Make the requested changes here.
    Leave your changes in the worktree for Symphony to commit and verify. Keep the scope of the task.

    #{definition.prompt}
    """

    issue = %{id: task.id, identifier: task.id, title: task.id}
    on_message = fn event -> log_message(task.log, event) end

    with :ok <- Git.worktree(checkout, task.workspace, base, task.log),
         {:ok, _} <- AppServer.run(task.workspace, prompt, issue, on_message: on_message) do
      Git.save(task.workspace, task.id, base, task.log)
    end
  end

  defp log_message(log, %{payload: %{"method" => "item/completed", "params" => %{"item" => item}}}) do
    case item do
      %{"type" => "agentMessage", "text" => message} -> File.write!(log, "\nCodex\n#{message}\n", [:append])
      _ -> :ok
    end
  end

  defp log_message(_log, _event), do: :ok

  defp await_worker(state) do
    receive do
      {ref, result} when is_map_key(state.worker_by_ref, ref) ->
        Process.demonitor(ref, [:flush])
        handle_result(state, ref, result)

      {:DOWN, ref, :process, _pid, reason} when is_map_key(state.worker_by_ref, ref) ->
        handle_result(state, ref, {:error, reason})
    end
  end

  defp handle_result(state, ref, result) do
    {id, workers} = Map.pop!(state.worker_by_ref, ref)
    state = %{state | worker_by_ref: workers}
    task = Enum.find(state.report.tasks, &(&1.id == id))

    case integrate_result(state, task, result) do
      {:ok, merged, commit} ->
        state
        |> put_in([:report, :commit], merged)
        |> set_task(id, %{status: :succeeded, commit: commit, integrated_commit: merged})
        |> schedule()

      {:error, reason} ->
        state
        |> set_task(id, %{status: :failed, reason: format_reason(reason)})
        |> schedule()

      {:fatal, reason} ->
        state
        |> set_task(id, %{status: :failed, reason: reason})
        |> Map.fetch!(:report)
        |> finish(reason)
    end
  end

  defp integrate_result(state, task, {:ok, commit}) do
    %{checkout: checkout, commit: base} = state.report

    case Git.integrate(checkout, base, commit, state.check, task.log) do
      {:ok, integrated} -> {:ok, integrated, commit}
      error -> error
    end
  end

  defp integrate_result(_state, _task, error), do: error

  defp format_reason(reason) when is_binary(reason), do: reason
  defp format_reason(reason), do: inspect(reason, limit: 8, printable_limit: 300)

  defp set_task(state, id, updates) do
    state = update_in(state.report.tasks, &Enum.map(&1, fn task -> update_task(task, id, updates) end))
    publish(state.report)
    state
  end

  defp update_task(%{id: id} = task, id, updates), do: Map.merge(task, updates)
  defp update_task(task, _id, _updates), do: task

  defp finish(report, fatal_reason \\ nil) do
    statuses = Map.new(report.tasks, &{&1.id, &1.status})
    tasks = Enum.map(report.tasks, &final_task(&1, statuses, fatal_reason))
    status = if Enum.all?(tasks, &(&1.status == :succeeded)), do: :succeeded, else: :failed
    report = %{report | tasks: tasks, status: status}
    report = if fatal_reason, do: Map.put(report, :reason, fatal_reason), else: report
    publish(report)
    report
  end

  defp final_task(%{status: :pending} = task, statuses, _fatal_reason) do
    blocked_by = Enum.reject(task.dependencies, &(statuses[&1] == :succeeded))
    Map.merge(task, %{status: :blocked, blocked_by: blocked_by})
  end

  defp final_task(%{status: :running} = task, _statuses, fatal_reason) do
    Map.merge(task, %{status: :cancelled, reason: fatal_reason})
  end

  defp final_task(task, _statuses, _fatal_reason), do: task

  defp publish(report) do
    path = Path.join(report.output, "run.json")
    tmp = path <> ".tmp"
    File.write!(tmp, Jason.encode_to_iodata!(report, pretty: true))
    File.rename!(tmp, path)
  end
end
