defmodule SymphonyElixir.DAG.CLI do
  @moduledoc false

  alias SymphonyElixir.DAG
  alias SymphonyElixir.DAG.{Graph, Herdr}

  @usage """
  symphony dag validate --tasks DIR
  symphony dag run --project DIR --tasks DIR --check COMMAND [--jobs N] [--output DIR] [--setup CMD] [--worktree-setup CMD] [--codex-command CMD] [--turn-timeout-ms MS] [--review-attempts N] [--merge-strategy no-ff|squash] [--port PORT] [--herdr-panes P1,P2,... | --herdr-auto]
  symphony dag resume --output DIR [--jobs N] [--check COMMAND] [--worktree-setup CMD] [--codex-command CMD] [--turn-timeout-ms MS] [--review-attempts N] [--merge-strategy no-ff|squash] [--port PORT] [--herdr-panes P1,P2,... | --herdr-auto]
  symphony dag land --output DIR --branch NAME
  symphony dag status --output DIR
  """

  @spec main([String.t()]) :: no_return()
  def main(args) do
    case evaluate(args) do
      :help ->
        IO.write(@usage)
        System.halt(0)

      {status, payload} ->
        IO.puts(Jason.encode!(payload))
        System.halt(status)
    end
  end

  defp evaluate(args) do
    case args do
      [command | flags] when command in ["validate", "run", "resume", "land", "status"] ->
        with {:ok, opts} <- parse(command, flags),
             {:ok, result} <- dispatch(command, opts) do
          {if(Map.get(result, :status) == :failed, do: 1, else: 0), result}
        else
          {:error, reason} -> {2, %{status: :error, reason: reason}}
        end

      [flag] when flag in ["-h", "--help"] ->
        :help

      _ ->
        {2, %{status: :error, reason: String.trim(@usage)}}
    end
  end

  defp parse("validate", flags), do: parse_flags(flags, [tasks: :string], [:tasks])
  defp parse("status", flags), do: parse_flags(flags, [output: :string], [:output])
  defp parse("land", flags), do: parse_flags(flags, [output: :string, branch: :string], [:output, :branch])

  defp parse("run", flags) do
    switches = [
      project: :string,
      tasks: :string,
      check: :string,
      jobs: :integer,
      output: :string,
      setup: :string,
      worktree_setup: :string,
      codex_command: :string,
      turn_timeout_ms: :integer,
      review_attempts: :integer,
      merge_strategy: :string,
      port: :integer,
      herdr_panes: :string,
      herdr_auto: :boolean
    ]

    parse_flags(flags, switches, [:project, :tasks, :check])
  end

  defp parse("resume", flags) do
    switches = [
      output: :string,
      jobs: :integer,
      check: :string,
      worktree_setup: :string,
      codex_command: :string,
      turn_timeout_ms: :integer,
      review_attempts: :integer,
      merge_strategy: :string,
      port: :integer,
      herdr_panes: :string,
      herdr_auto: :boolean
    ]

    parse_flags(flags, switches, [:output])
  end

  defp parse_flags(flags, switches, required) do
    with {opts, [], []} <- OptionParser.parse(flags, strict: switches),
         true <- Enum.all?(required, &(is_binary(opts[&1]) and String.trim(opts[&1]) != "")),
         true <- Keyword.get(opts, :jobs, 4) > 0,
         true <- not Keyword.has_key?(opts, :turn_timeout_ms) or opts[:turn_timeout_ms] > 0,
         true <- not Keyword.has_key?(opts, :output) or String.trim(opts[:output]) != "" do
      {:ok, opts}
    else
      _ -> {:error, String.trim(@usage)}
    end
  end

  defp dispatch("validate", opts) do
    with {:ok, tasks} <- Graph.load(Path.expand(opts[:tasks])) do
      {:ok, %{status: :valid, tasks: Enum.map(tasks, &Map.take(&1, [:id, :path, :dependencies, :check, :files]))}}
    end
  end

  defp dispatch("status", opts) do
    path = Path.expand("run.json", opts[:output])

    with {:ok, raw} <- File.read(path),
         {:ok, %{} = payload} <- Jason.decode(raw) do
      {:ok, payload}
    else
      _ -> {:error, "Cannot read run report at #{path}"}
    end
  end

  defp dispatch("run", opts) do
    tasks_dir = Path.expand(opts[:tasks])

    with {:ok, tasks} <- Graph.load(tasks_dir) do
      output = Path.expand(opts[:output] || default_output())

      jobs = Keyword.get(opts, :jobs, 4)

      DAG.run(tasks, %{
        project: Path.expand(opts[:project]),
        tasks_dir: tasks_dir,
        output: output,
        jobs: jobs,
        check: opts[:check],
        setup: opts[:setup],
        worktree_setup: opts[:worktree_setup],
        codex_command: opts[:codex_command],
        turn_timeout_ms: opts[:turn_timeout_ms],
        review_attempts: Keyword.get(opts, :review_attempts, 0),
        merge_strategy: opts[:merge_strategy],
        port: opts[:port],
        herdr_panes: resolve_panes(opts, jobs)
      })
    end
  end

  defp dispatch("resume", opts) do
    jobs = Keyword.get(opts, :jobs, 4)

    overrides =
      %{}
      |> maybe_put(:jobs, opts[:jobs])
      |> maybe_put(:check, opts[:check])
      |> maybe_put(:worktree_setup, opts[:worktree_setup])
      |> maybe_put(:codex_command, opts[:codex_command])
      |> maybe_put(:turn_timeout_ms, opts[:turn_timeout_ms])
      |> maybe_put(:review_attempts, opts[:review_attempts])
      |> maybe_put(:merge_strategy, opts[:merge_strategy])
      |> maybe_put(:port, opts[:port])
      |> Map.put(:herdr_panes, resolve_panes(opts, jobs))

    DAG.resume(Path.expand(opts[:output]), overrides)
  end

  defp dispatch("land", opts) do
    DAG.land(Path.expand(opts[:output]), opts[:branch])
  end

  defp resolve_panes(opts, jobs) do
    case parse_panes(opts[:herdr_panes]) do
      [] ->
        if Keyword.get(opts, :herdr_auto, false), do: Herdr.discover_panes(jobs), else: []

      panes ->
        panes
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp parse_panes(nil), do: []

  defp parse_panes(raw) when is_binary(raw) do
    raw
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp default_output do
    Path.join(System.tmp_dir!(), "symphony-dag-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower))
  end
end
