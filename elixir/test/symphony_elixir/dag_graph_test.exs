defmodule SymphonyElixir.DAGGraphTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.DAG.Graph

  @tag :tmp_dir
  test "loads Markdown tasks with explicit and filename-derived IDs, check and files metadata", %{tmp_dir: directory} do
    File.write!(Path.join(directory, "first.md"), "Add the new API.")

    File.write!(
      Path.join(directory, "last.md"),
      "---\nid: migrate\ndependencies: [first]\ncheck: pytest -q\nfiles: [a.py, b.py]\n---\nMigrate the caller."
    )

    assert {:ok,
            [
              %{id: "first", dependencies: [], check: nil, files: []},
              %{id: "migrate", dependencies: ["first"], check: "pytest -q", files: ["a.py", "b.py"]}
            ]} = Graph.load(directory)
  end

  @tag :tmp_dir
  test "rejects missing dependencies, cycles and IDs that collide on a case-insensitive filesystem", %{tmp_dir: directory} do
    File.write!(Path.join(directory, "a.md"), "---\nid: a\ndependencies: [b]\n---\nTask A")
    assert {:error, "Task a depends on unknown task b"} = Graph.load(directory)

    second = Path.join(directory, "second.md")
    File.write!(second, "---\nid: b\ndependencies: [a]\n---\nTask B")
    assert {:error, "Dependency cycle:" <> _} = Graph.load(directory)

    File.write!(second, "---\nid: A\n---\nDuplicate")
    assert {:error, "Duplicate task IDs (case-insensitive)"} = Graph.load(directory)
  end

  @tag :tmp_dir
  test "rejects missing directories, empty inputs and malformed task metadata", %{tmp_dir: directory} do
    assert {:error, "Cannot read " <> _} = Graph.load(Path.join(directory, "missing"))
    assert {:error, "No .md task files in " <> _} = Graph.load(directory)

    File.write!(Path.join(directory, "invalid.md"), "---\nid: invalid\ndependencies: other\n---\nDo work")
    assert {:error, "Invalid task " <> _} = Graph.load(directory)
  end
end
