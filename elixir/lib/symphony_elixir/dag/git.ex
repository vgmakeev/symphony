defmodule SymphonyElixir.DAG.Git do
  @moduledoc false

  @identity [
    {"GIT_AUTHOR_NAME", "Symphony"},
    {"GIT_AUTHOR_EMAIL", "symphony@localhost"},
    {"GIT_COMMITTER_NAME", "Symphony"},
    {"GIT_COMMITTER_EMAIL", "symphony@localhost"}
  ]

  @spec clone(Path.t(), Path.t(), Path.t()) :: {:ok, String.t()} | {:error, String.t()}
  def clone(project, checkout, log) do
    with {:ok, source} <- git(project, ["rev-parse", "--show-toplevel"], log),
         {:ok, _} <- git(project, ["clone", "--no-hardlinks", "--local", "--", String.trim(source), checkout], log),
         {:ok, head} <- git(checkout, ["rev-parse", "HEAD"], log) do
      {:ok, String.trim(head)}
    end
  end

  @spec worktree(Path.t(), Path.t(), String.t(), Path.t()) :: :ok | {:error, String.t()}
  def worktree(checkout, path, head, log) do
    case git(checkout, ["worktree", "add", "--detach", path, head], log) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  @spec save(Path.t(), String.t(), String.t(), Path.t()) :: {:ok, String.t()} | {:error, String.t()}
  def save(worktree, id, base, log) do
    with {:ok, _} <- git(worktree, ["add", "-A"], log),
         {:ok, staged} <- git(worktree, ["diff", "--cached", "--name-only"], log),
         :ok <- commit_changes(worktree, staged, id, log),
         {:ok, head} <- git(worktree, ["rev-parse", "HEAD"], log),
         {:ok, _} <- git(worktree, ["merge-base", "--is-ancestor", base, String.trim(head)], log) do
      {:ok, String.trim(head)}
    end
  end

  defp commit_changes(_worktree, "", _id, _log), do: :ok

  defp commit_changes(worktree, _staged, id, log) do
    case git(worktree, ["-c", "commit.gpgsign=false", "commit", "-m", "Symphony task #{id}"], log) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  @spec integrate(Path.t(), String.t(), String.t(), String.t(), Path.t()) ::
          {:ok, String.t()} | {:error, String.t()} | {:fatal, String.t()}
  def integrate(checkout, base, commit, check, log) do
    with {:ok, _} <- git(checkout, ["-c", "commit.gpgsign=false", "merge", "--no-ff", "--no-edit", "--", commit], log),
         {:ok, head} <- git(checkout, ["rev-parse", "HEAD"], log) do
      head = String.trim(head)

      case run(checkout, "/bin/sh", ["-c", check], "verification", log) do
        {:ok, _} -> restore(checkout, head, {:ok, head}, log)
        error -> restore(checkout, base, error, log)
      end
    else
      error -> restore(checkout, base, error, log)
    end
  end

  defp restore(checkout, head, result, log) do
    with {:ok, _} <- git(checkout, ["reset", "--hard", head], log),
         {:ok, _} <- git(checkout, ["clean", "-fdx"], log) do
      result
    else
      {:error, reason} -> {:fatal, "Cannot restore the isolated integration checkout: #{reason}"}
    end
  end

  defp git(cwd, args, log), do: run(cwd, "git", args, "git #{Enum.join(args, " ")}", log)

  defp run(cwd, executable, args, label, log) do
    {output, status} = System.cmd(executable, args, cd: cwd, stderr_to_stdout: true, env: @identity)
    File.write!(log, "\n#{label} (exit #{status})\n#{output}", [:append])

    case status do
      0 -> {:ok, output}
      _ -> {:error, "#{label} exited with status #{status}"}
    end
  end
end
