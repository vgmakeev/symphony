defmodule SymphonyElixir.DAG do
  @moduledoc "Runs a finite Markdown task graph with isolated Codex worktrees and optional Herdr slot streaming."

  alias SymphonyElixir.Codex.AppServer
  alias SymphonyElixir.DAG.{Git, Graph, Herdr}
  alias SymphonyElixir.{HttpServer, LogFile, Workflow}
  alias SymphonyElixirWeb.ObservabilityPubSub

  @default_codex_command "exec codex app-server -c features.hooks=false -c features.workspace_dependencies=false"

  @type options :: %{
          required(:project) => Path.t(),
          required(:output) => Path.t(),
          required(:check) => String.t(),
          required(:jobs) => pos_integer(),
          optional(:tasks_dir) => Path.t(),
          optional(:setup) => String.t() | nil,
          optional(:worktree_setup) => String.t() | nil,
          optional(:codex_command) => String.t() | nil,
          optional(:turn_timeout_ms) => pos_integer() | nil,
          optional(:review_attempts) => non_neg_integer(),
          optional(:merge_strategy) => :no_ff | :squash,
          optional(:port) => non_neg_integer() | nil,
          optional(:herdr_panes) => [String.t()]
        }

  @spec run([Graph.task()], options()) :: {:ok, map()} | {:error, String.t()}
  def run(tasks, opts) do
    checkout = Path.join(opts.output, "checkout")
    worktrees = Path.join(opts.output, "worktrees")
    log = Path.join(opts.output, "setup.log")
    env = [{"SYMPHONY_PROJECT", opts.project}, {"SYMPHONY_CHECKOUT", checkout}]

    try do
      with :ok <- File.mkdir_p(Path.dirname(opts.output)),
           :ok <- reserve_output(opts.output),
           :ok <- File.mkdir(worktrees),
           :ok <- File.mkdir(Path.join(opts.output, "tasks")),
           {:ok, head} <- Git.clone(opts.project, checkout, log),
           :ok <- Git.setup(checkout, Map.get(opts, :setup), log, env),
           :ok <- configure_codex(opts.output, worktrees, opts) do
        report = %{
          status: :running,
          project: opts.project,
          tasks_dir: Map.get(opts, :tasks_dir),
          checkout: checkout,
          output: opts.output,
          base_commit: head,
          commit: head,
          config: run_config(opts),
          tasks: Enum.map(tasks, &task_report(&1, opts.output, worktrees))
        }

        execute(tasks, opts, report)
      else
        {:error, reason} when is_atom(reason) -> {:error, "Cannot prepare #{opts.output}: #{reason}"}
        error -> error
      end
    rescue
      error in [ErlangError, File.Error] -> {:error, Exception.message(error)}
    end
  end

  @spec resume(Path.t(), map()) :: {:ok, map()} | {:error, String.t()}
  def resume(output, overrides \\ %{}) do
    report_path = Path.join(output, "run.json")

    with {:ok, raw} <- File.read(report_path),
         {:ok, %{} = prev} <- Jason.decode(raw),
         {:ok, tasks_dir} <- require_string(prev, "tasks_dir", "Previous run.json does not record tasks_dir"),
         {:ok, project} <- require_string(prev, "project", "Previous run.json does not record project"),
         {:ok, checkout} <- require_string(prev, "checkout", "Previous run.json does not record checkout"),
         {:ok, commit} <- require_string(prev, "commit", "Previous run.json does not record commit"),
         {:ok, tasks} <- Graph.load(tasks_dir) do
      prev_cfg = Map.get(prev, "config") || %{}
      worktrees = Path.join(output, "worktrees")
      setup_log = Path.join(output, "setup.log")

      opts = %{
        project: project,
        tasks_dir: tasks_dir,
        output: output,
        check: Map.get(overrides, :check) || Map.get(prev_cfg, "check") || "",
        jobs: Map.get(overrides, :jobs) || Map.get(prev_cfg, "jobs") || 4,
        setup: Map.get(prev_cfg, "setup"),
        worktree_setup: Map.get(overrides, :worktree_setup) || Map.get(prev_cfg, "worktree_setup"),
        codex_command: Map.get(overrides, :codex_command) || Map.get(prev_cfg, "codex_command"),
        turn_timeout_ms: Map.get(overrides, :turn_timeout_ms) || Map.get(prev_cfg, "turn_timeout_ms"),
        review_attempts: Map.get(overrides, :review_attempts, Map.get(prev_cfg, "review_attempts") || 0),
        merge_strategy: parse_merge_strategy(Map.get(overrides, :merge_strategy) || Map.get(prev_cfg, "merge_strategy")),
        port: Map.get(overrides, :port),
        herdr_panes: Map.get(overrides, :herdr_panes, [])
      }

      if String.trim(opts.check) == "" do
        {:error, "No check command recorded in previous run.json; pass --check"}
      else
        prev_by_id =
          prev
          |> Map.get("tasks", [])
          |> Map.new(&{Map.get(&1, "id"), &1})

        resumed_tasks =
          Enum.map(tasks, fn task ->
            base_report = task_report(task, output, worktrees)

            case Map.get(prev_by_id, task.id) do
              %{"status" => "succeeded"} = done ->
                base_report
                |> Map.put(:status, :succeeded)
                |> maybe_put(:commit, Map.get(done, "commit"))
                |> maybe_put(:integrated_commit, Map.get(done, "integrated_commit"))
                |> maybe_put(:base_commit, Map.get(done, "base_commit"))

              _ ->
                Git.remove_worktree(checkout, base_report.workspace, setup_log)
                base_report
            end
          end)

        report = %{
          status: :running,
          project: project,
          tasks_dir: tasks_dir,
          checkout: checkout,
          output: output,
          base_commit: Map.get(prev, "base_commit", commit),
          commit: commit,
          config: run_config(opts),
          tasks: resumed_tasks
        }

        with :ok <- configure_codex(output, worktrees, opts) do
          execute(tasks, opts, report)
        end
      end
    else
      {:error, reason} when is_atom(reason) -> {:error, "Cannot read #{report_path}: #{reason}"}
      {:error, reason} when is_binary(reason) -> {:error, reason}
      {:error, _} -> {:error, "Cannot parse #{report_path}"}
    end
  end

  @spec land(Path.t(), String.t()) :: {:ok, map()} | {:error, String.t()}
  def land(output, branch) do
    report_path = Path.join(output, "run.json")
    land_log = Path.join(output, "land.log")

    with {:ok, raw} <- File.read(report_path),
         {:ok, %{} = report} <- Jason.decode(raw),
         {:ok, project} <- require_string(report, "project", "run.json missing project"),
         {:ok, checkout} <- require_string(report, "checkout", "run.json missing checkout"),
         {:ok, commit} <- require_string(report, "commit", "run.json missing commit"),
         {:ok, _branch} <- Git.land(project, checkout, commit, branch, land_log) do
      summary_path = Path.join(output, "REVIEW_SUMMARY.md")
      File.write!(summary_path, render_review_summary(report, branch))

      {:ok,
       %{
         status: :landed,
         branch: branch,
         commit: commit,
         project: project,
         summary: summary_path
       }}
    else
      {:error, reason} when is_atom(reason) -> {:error, "Cannot read #{report_path}: #{reason}"}
      {:error, reason} when is_binary(reason) -> {:error, reason}
      {:error, _} -> {:error, "Cannot parse #{report_path}"}
    end
  end

  defp render_review_summary(report, branch) do
    tasks = Map.get(report, "tasks", [])

    rows =
      Enum.map_join(tasks, "\n", fn t ->
        id = Map.get(t, "id", "")
        status = Map.get(t, "status", "")
        rev = get_in(t, ["review", "verdict"]) || "-"
        attempts = get_in(t, ["review", "attempts"]) || 0
        sha = String.slice(Map.get(t, "commit") || "-", 0, 10)
        "| `#{id}` | `#{status}` | `#{rev}` (#{attempts}) | `#{sha}` |"
      end)

    """
    # Symphony DAG Review Summary

    - **Project**: `#{Map.get(report, "project")}`
    - **Landed Branch**: `#{branch}`
    - **Base Commit**: `#{Map.get(report, "base_commit")}`
    - **Integrated Commit**: `#{Map.get(report, "commit")}`
    - **Overall Status**: `#{Map.get(report, "status")}`

    | Task | Status | Review | Commit |
    |---|---|---|---|
    #{rows}
    """
  end

  defp parse_merge_strategy(:squash), do: :squash
  defp parse_merge_strategy("squash"), do: :squash
  defp parse_merge_strategy(_), do: :no_ff

  defp require_string(map, key, message) do
    case Map.get(map, key) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _ -> {:error, message}
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp run_config(opts) do
    %{
      check: opts.check,
      jobs: opts.jobs,
      setup: Map.get(opts, :setup),
      worktree_setup: Map.get(opts, :worktree_setup),
      codex_command: Map.get(opts, :codex_command) || @default_codex_command,
      turn_timeout_ms: Map.get(opts, :turn_timeout_ms),
      review_attempts: Map.get(opts, :review_attempts, 0),
      merge_strategy: to_string(parse_merge_strategy(Map.get(opts, :merge_strategy)))
    }
  end

  defp reserve_output(output) do
    case File.mkdir(output) do
      :ok -> :ok
      {:error, :eexist} -> {:error, "Output directory already exists: #{output}"}
      error -> error
    end
  end

  defp configure_codex(output, worktrees, opts) do
    workflow = Path.join(output, "WORKFLOW.md")

    codex_cfg =
      %{
        command: Map.get(opts, :codex_command) || @default_codex_command,
        approval_policy: "never",
        thread_sandbox: "workspace-write"
      }
      |> maybe_put(:turn_timeout_ms, Map.get(opts, :turn_timeout_ms))

    config = %{
      tracker: %{kind: "markdown"},
      workspace: %{root: worktrees},
      codex: codex_cfg
    }

    File.write!(workflow, "---\n" <> Jason.encode!(config) <> "\n---\n")
    Workflow.set_workflow_file_path(workflow)
    Application.put_env(:symphony_elixir, :log_file, Path.join(output, "symphony.log"))
    LogFile.configure()
  end

  @spec live_report() :: map() | nil
  def live_report do
    case :persistent_term.get({__MODULE__, :live_report}, nil) do
      %{} = report ->
        report

      _ ->
        case Application.get_env(:symphony_elixir, :dag_run_file) do
          path when is_binary(path) ->
            with {:ok, raw} <- File.read(path),
                 {:ok, %{} = parsed} <- Jason.decode(raw) do
              parsed
            else
              _ -> nil
            end

          _ ->
            nil
        end
    end
  end

  @spec clear_live_report() :: :ok
  def clear_live_report do
    :persistent_term.erase({__MODULE__, :live_report})
    :ok
  end

  defp maybe_start_dashboard(nil), do: :ok

  defp maybe_start_dashboard(port) when is_integer(port) and port >= 0 do
    for app <- [:telemetry, :phoenix_pubsub, :phoenix, :phoenix_live_view, :bandit] do
      _ = Application.ensure_all_started(app)
    end

    Application.put_env(:symphony_elixir, :server_port_override, port)

    if is_nil(Process.whereis(SymphonyElixir.PubSub)) do
      _ = Phoenix.PubSub.Supervisor.start_link(name: SymphonyElixir.PubSub)
    end

    _ = HttpServer.start_link(port: port)
    :ok
  end

  defp execute(tasks, opts, report) do
    {:ok, supervisor} = Task.Supervisor.start_link()
    maybe_start_dashboard(Map.get(opts, :port))
    herdr = Herdr.init(opts.output, Map.get(opts, :herdr_panes, []))

    state = %{
      report: report,
      check: opts.check,
      worktree_setup: Map.get(opts, :worktree_setup),
      review_attempts: Map.get(opts, :review_attempts, 0),
      merge_strategy: parse_merge_strategy(Map.get(opts, :merge_strategy)),
      jobs: opts.jobs,
      tasks_by_id: Map.new(tasks, &{&1.id, &1}),
      worker_by_ref: %{},
      free_slots: Enum.to_list(1..opts.jobs),
      herdr: herdr,
      supervisor: supervisor
    }

    try do
      publish(state.report)
      {:ok, schedule(state)}
    after
      Herdr.shutdown(herdr)
      Supervisor.stop(supervisor)
    end
  end

  defp task_report(task, output, worktrees) do
    %{
      id: task.id,
      status: :pending,
      path: task.path,
      dependencies: task.dependencies,
      check: Map.get(task, :check),
      files: Map.get(task, :files, []),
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
    %{supervisor: supervisor, tasks_by_id: tasks, report: report, herdr: herdr, worktree_setup: wt_setup} = state
    [slot | remaining_slots] = state.free_slots
    definition = Map.fetch!(tasks, task.id)
    slot_log = Herdr.slot_log(herdr, slot)
    logs = [task.log, slot_log]

    Herdr.start_task(herdr, slot, task.id, report.commit)

    worker =
      Task.Supervisor.async_nolink(supervisor, fn ->
        run_task(task, definition, report.project, report.checkout, report.commit, wt_setup, state.review_attempts, herdr, slot, logs)
      end)

    state
    |> Map.put(:free_slots, remaining_slots)
    |> Map.update!(:worker_by_ref, &Map.put(&1, worker.ref, %{id: task.id, slot: slot}))
    |> set_task(task.id, %{status: :running, slot: slot, base_commit: report.commit})
  end

  defp run_task(task, definition, project, checkout, base, worktree_setup, review_attempts, herdr, slot, logs) do
    scope_note =
      case Map.get(definition, :files, []) do
        [] -> ""
        files -> "\nOwned files/paths for this task (avoid editing unrelated files):\n" <> Enum.map_join(files, "\n", &"- #{&1}") <> "\n"
      end

    prompt = """
    Work on task #{task.id} in the current Git worktree. Make the requested changes here.
    Leave your changes in the worktree for Symphony to commit and verify. Keep the scope of the task.
    #{scope_note}
    #{definition.prompt}
    """

    issue = %{id: task.id, identifier: task.id, title: task.id}
    on_message = fn event -> log_message(logs, event) end
    env = [{"SYMPHONY_PROJECT", project}, {"SYMPHONY_CHECKOUT", checkout}, {"SYMPHONY_TASK_ID", task.id}]

    with :ok <- Git.worktree(checkout, task.workspace, base, logs),
         :ok <- Git.setup(task.workspace, worktree_setup, logs, env),
         {:ok, _} <- AppServer.run(task.workspace, prompt, issue, on_message: on_message),
         {:ok, commit} <- Git.save(task.workspace, task.id, base, logs) do
      maybe_review_loop(task, definition, base, commit, review_attempts, herdr, slot, logs)
    end
  end

  defp maybe_review_loop(_task, _definition, _base, commit, attempts, _herdr, _slot, _logs) when attempts <= 0 do
    {:ok, commit, nil}
  end

  defp maybe_review_loop(task, definition, base, commit, max_attempts, herdr, slot, logs) do
    do_review_loop(task, definition, base, commit, 1, max_attempts, herdr, slot, logs)
  end

  defp do_review_loop(task, definition, base, commit, attempt, max_attempts, herdr, slot, logs) do
    Herdr.review_task(herdr, slot, task.id, attempt)

    with {:ok, diff} <- Git.diff_text(task.workspace, base, logs),
         {:ok, changed} <- Git.changed_files(task.workspace, base) do
      review_prompt = """
      You are a strict READ-ONLY code reviewer for task #{task.id}. Do NOT edit any files or run destructive commands.
      Check whether the diff completely solves the task, stays within scope, and introduces no bugs or regressions.

      Task specification:
      #{definition.prompt}

      Declared owned files: #{inspect(Map.get(definition, :files, []))}
      Actually changed files: #{inspect(changed)}

      Git diff:
      ```diff
      #{diff}
      ```

      End your response with EXACTLY one of these two lines:
      VERDICT: APPROVE
      VERDICT: REJECT: <concise, actionable list of concrete issues to fix>
      """

      {:ok, collector} = Agent.start_link(fn -> [] end)

      on_review_msg = fn event ->
        log_message(logs, event)

        case event do
          %{payload: %{"method" => "item/completed", "params" => %{"item" => %{"type" => "agentMessage", "text" => text}}}} ->
            Agent.update(collector, &[text | &1])

          _ ->
            :ok
        end
      end

      issue = %{id: "#{task.id}-review-#{attempt}", identifier: task.id, title: "Review #{task.id}"}
      review_res = AppServer.run(task.workspace, review_prompt, issue, on_message: on_review_msg)
      messages = Agent.get(collector, &Enum.reverse/1)
      Agent.stop(collector)

      case review_res do
        {:ok, _} ->
          last_msg = List.last(messages) || ""

          case parse_review_verdict(last_msg) do
            :approve ->
              {:ok, commit, %{verdict: "approve", attempts: attempt}}

            {:reject, notes} when attempt < max_attempts ->
              fix_prompt = """
              The automated reviewer rejected your changes for task #{task.id} with the following feedback:
              #{notes}

              Fix every issue above in the current Git worktree, re-run the task tests, and leave clean changes ready to commit.
              """

              fix_issue = %{id: "#{task.id}-fix-#{attempt}", identifier: task.id, title: "Fix #{task.id}"}
              on_fix_msg = fn event -> log_message(logs, event) end

              with {:ok, _} <- AppServer.run(task.workspace, fix_prompt, fix_issue, on_message: on_fix_msg),
                   {:ok, new_commit} <- Git.save(task.workspace, "#{task.id}-fix-#{attempt}", base, logs) do
                do_review_loop(task, definition, base, new_commit, attempt + 1, max_attempts, herdr, slot, logs)
              end

            {:reject, notes} ->
              {:error, "review rejected after #{attempt} attempt(s): #{notes}"}
          end

        error ->
          error
      end
    end
  end

  @doc false
  def parse_review_verdict(text) when is_binary(text) do
    lines =
      text
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reverse()

    case Enum.find(lines, &String.starts_with?(&1, "VERDICT:")) do
      "VERDICT: APPROVE" <> _ -> :approve
      "VERDICT: REJECT:" <> rest -> {:reject, String.trim(rest)}
      "VERDICT: REJECT" <> rest -> {:reject, String.trim(rest)}
      _ -> :approve
    end
  end

  @doc false
  def format_event(%{event: :session_started, thread_id: thread_id}) do
    "[codex] session started (thread #{thread_id})\n"
  end

  def format_event(%{event: :turn_completed}) do
    "[codex] turn completed\n"
  end

  def format_event(%{event: :turn_failed, payload: payload}) do
    msg =
      get_in(payload, ["params", "turn", "error", "message"]) ||
        get_in(payload, ["turn", "error", "message"]) ||
        inspect(payload, limit: 10, printable_limit: 400)

    "[codex] turn FAILED: #{msg}\n"
  end

  def format_event(%{event: :turn_cancelled}) do
    "[codex] turn cancelled\n"
  end

  def format_event(%{event: :startup_failed, payload: payload}) do
    "[codex] startup FAILED: #{inspect(payload, limit: 6, printable_limit: 240)}\n"
  end

  def format_event(%{payload: %{"method" => "item/started", "params" => %{"item" => %{"type" => "commandExecution"} = item}}}) do
    cmd = Map.get(item, "command") || Map.get(item, "parsedCmd") || ""
    if cmd != "", do: "[cmd] $ #{cmd}\n", else: nil
  end

  def format_event(%{payload: %{"method" => "item/completed", "params" => %{"item" => item}}}) do
    case item do
      %{"type" => "agentMessage", "text" => message} ->
        "\n[codex]\n#{message}\n"

      %{"type" => "commandExecution"} ->
        cmd = Map.get(item, "command") || ""
        code = Map.get(item, "exitCode")
        "[cmd exit=#{inspect(code)}] #{cmd}\n"

      %{"type" => "fileChange", "changes" => changes} when is_list(changes) ->
        paths =
          changes
          |> Enum.map(&Map.get(&1, "path"))
          |> Enum.reject(&is_nil/1)
          |> Enum.join(", ")

        if paths != "", do: "[edit] #{paths}\n", else: nil

      %{"type" => "mcpToolCall"} ->
        server = Map.get(item, "server") || "mcp"
        tool = Map.get(item, "tool") || "call"
        "[mcp] #{server}/#{tool}\n"

      _ ->
        nil
    end
  end

  def format_event(_event), do: nil

  defp log_message(logs, event) do
    case format_event(event) do
      nil -> :ok
      text -> Herdr.append(logs, text)
    end
  end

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
    {%{id: id, slot: slot}, workers} = Map.pop!(state.worker_by_ref, ref)
    state = %{state | worker_by_ref: workers, free_slots: Enum.sort([slot | state.free_slots])}
    task = Enum.find(state.report.tasks, &(&1.id == id))
    slot_log = Herdr.slot_log(state.herdr, slot)
    logs = [task.log, slot_log]

    case integrate_result(state, task, result, logs) do
      {:ok, merged, commit, review} ->
        Herdr.finish_task(state.herdr, slot, id, :succeeded)

        updates =
          %{status: :succeeded, commit: commit, integrated_commit: merged}
          |> maybe_put(:review, review)

        state
        |> put_in([:report, :commit], merged)
        |> set_task(id, updates)
        |> schedule()

      {:error, reason} ->
        formatted = format_reason(reason)
        Herdr.finish_task(state.herdr, slot, id, :failed, formatted)

        state
        |> set_task(id, %{status: :failed, reason: formatted})
        |> schedule()

      {:fatal, reason} ->
        Herdr.finish_task(state.herdr, slot, id, :failed, reason)

        state
        |> set_task(id, %{status: :failed, reason: reason})
        |> Map.fetch!(:report)
        |> finish(reason)
    end
  end

  defp integrate_result(state, task, {:ok, commit, review}, logs) do
    %{checkout: checkout, commit: base} = state.report
    task_check = Map.get(task, :check)

    checks =
      [
        if(is_binary(task_check) and task_check != "", do: {"task verification", task_check}),
        {"verification", state.check}
      ]
      |> Enum.reject(&is_nil/1)

    case Git.integrate(checkout, base, commit, checks, logs, merge_strategy: state.merge_strategy, task_id: task.id) do
      {:ok, integrated} -> {:ok, integrated, commit, review}
      error -> error
    end
  end

  defp integrate_result(state, task, {:ok, commit}, logs) do
    integrate_result(state, task, {:ok, commit, nil}, logs)
  end

  defp integrate_result(_state, _task, error, _logs), do: error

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
    :persistent_term.put({__MODULE__, :live_report}, report)
    ObservabilityPubSub.broadcast_update()
  end
end
