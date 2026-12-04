defmodule SymphonyElixir.DAG.CLI do
  @moduledoc false

  alias SymphonyElixir.DAG
  alias SymphonyElixir.DAG.Graph

  @usage """
  symphony dag validate --tasks DIR
  symphony dag run --project DIR --tasks DIR --check COMMAND [--jobs N] [--output DIR]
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
      [command | flags] when command in ["validate", "run", "status"] ->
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

  defp parse("run", flags) do
    switches = [project: :string, tasks: :string, check: :string, jobs: :integer, output: :string]
    parse_flags(flags, switches, [:project, :tasks, :check])
  end

  defp parse_flags(flags, switches, required) do
    with {opts, [], []} <- OptionParser.parse(flags, strict: switches),
         true <- Enum.all?(required, &(is_binary(opts[&1]) and String.trim(opts[&1]) != "")),
         true <- Keyword.get(opts, :jobs, 4) > 0,
         true <- not Keyword.has_key?(opts, :output) or String.trim(opts[:output]) != "" do
      {:ok, opts}
    else
      _ -> {:error, String.trim(@usage)}
    end
  end

  defp dispatch("validate", opts) do
    with {:ok, tasks} <- Graph.load(Path.expand(opts[:tasks])) do
      {:ok, %{status: :valid, tasks: Enum.map(tasks, &Map.take(&1, [:id, :path, :dependencies]))}}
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
    with {:ok, tasks} <- Graph.load(Path.expand(opts[:tasks])) do
      output = Path.expand(opts[:output] || default_output())

      DAG.run(tasks, %{
        project: Path.expand(opts[:project]),
        output: output,
        jobs: Keyword.get(opts, :jobs, 4),
        check: opts[:check]
      })
    end
  end

  defp default_output do
    Path.join(System.tmp_dir!(), "symphony-dag-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower))
  end
end
