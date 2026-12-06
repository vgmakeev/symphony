defmodule SymphonyElixir.DAG.Graph do
  @moduledoc false

  alias SymphonyElixir.Workflow

  @type task :: %{
          id: String.t(),
          path: Path.t(),
          prompt: String.t(),
          dependencies: [String.t()],
          check: String.t() | nil,
          files: [String.t()]
        }

  @spec load(Path.t()) :: {:ok, [task()]} | {:error, String.t()}
  def load(directory) do
    with {:ok, names} <- File.ls(directory),
         {:ok, tasks} <- read_tasks(directory, names),
         :ok <- validate(tasks) do
      {:ok, tasks}
    else
      {:error, reason} when is_atom(reason) -> {:error, "Cannot read #{directory}: #{reason}"}
      error -> error
    end
  end

  defp read_tasks(directory, names) do
    names
    |> Enum.filter(&String.ends_with?(&1, ".md"))
    |> Enum.sort()
    |> Enum.reduce_while({:ok, []}, fn name, {:ok, tasks} ->
      case read_task(Path.join(directory, name)) do
        {:ok, task} -> {:cont, {:ok, [task | tasks]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, []} -> {:error, "No .md task files in #{directory}"}
      {:ok, tasks} -> {:ok, Enum.reverse(tasks)}
      error -> error
    end
  end

  defp read_task(path) do
    with {:ok, %{config: config, prompt: prompt}} <- Workflow.load(path),
         id = Map.get(config, "id", Path.basename(path, ".md")),
         deps = Map.get(config, "dependencies", []),
         check = Map.get(config, "check"),
         files = Map.get(config, "files", []),
         true <- valid_id?(id) and is_list(deps) and Enum.all?(deps, &valid_id?/1),
         true <- valid_optional_string?(check),
         true <- valid_string_list?(files),
         false <- prompt == "" do
      {:ok,
       %{
         id: id,
         path: path,
         prompt: prompt,
         dependencies: Enum.uniq(deps),
         check: normalize_optional_string(check),
         files: Enum.uniq(files)
       }}
    else
      _ -> {:error, "Invalid task #{path}: expected an ID, a list of dependency IDs and a Markdown body"}
    end
  end

  defp valid_id?(id), do: is_binary(id) and Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z/, id)
  defp valid_optional_string?(nil), do: true
  defp valid_optional_string?(value), do: is_binary(value) and String.trim(value) != ""
  defp valid_string_list?(list), do: is_list(list) and Enum.all?(list, &(is_binary(&1) and String.trim(&1) != ""))
  defp normalize_optional_string(nil), do: nil
  defp normalize_optional_string(value), do: String.trim(value)

  defp validate(tasks) do
    ids = MapSet.new(tasks, & &1.id)
    folded_ids = MapSet.new(tasks, &String.downcase(&1.id))

    cond do
      MapSet.size(folded_ids) != length(tasks) ->
        {:error, "Duplicate task IDs (case-insensitive)"}

      missing = Enum.find_value(tasks, &missing_dependency(&1, ids)) ->
        {:error, missing}

      true ->
        validate_acyclic(tasks)
    end
  end

  defp missing_dependency(task, ids) do
    case Enum.find(task.dependencies, &(not MapSet.member?(ids, &1))) do
      nil -> nil
      id -> "Task #{task.id} depends on unknown task #{id}"
    end
  end

  defp validate_acyclic(tasks) do
    graph = :digraph.new()

    try do
      Enum.each(tasks, &:digraph.add_vertex(graph, &1.id))

      Enum.each(tasks, fn task ->
        Enum.each(task.dependencies, &:digraph.add_edge(graph, &1, task.id))
      end)

      case :digraph_utils.topsort(graph) do
        false ->
          cycle = Enum.find_value(tasks, &:digraph.get_cycle(graph, &1.id))
          {:error, "Dependency cycle: #{Enum.join(cycle, " -> ")}"}

        _ ->
          :ok
      end
    after
      :digraph.delete(graph)
    end
  end
end
