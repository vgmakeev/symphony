defmodule SymphonyElixir.DAG.Git do
  @moduledoc false

  alias SymphonyElixir.DAG.Herdr

  @identity [
    {"GIT_AUTHOR_NAME", "Symphony"},
    {"GIT_AUTHOR_EMAIL", "symphony@localhost"},
    {"GIT_COMMITTER_NAME", "Symphony"},
    {"GIT_COMMITTER_EMAIL", "symphony@localhost"}
  ]

  @type log_target :: Path.t() | [Path.t() | nil]
  @type check_spec :: String.t() | {String.t(), String.t()} | [String.t() | {String.t(), String.t()} | nil]

  @spec clone(Path.t(), Path.t(), log_target()) :: {:ok, String.t()} | {:error, String.t()}
  def clone(project, checkout, log) do
    with {:ok, source} <- git(project, ["rev-parse", "--show-toplevel"], log),
         {:ok, _} <- git(project, ["clone", "--no-hardlinks", "--local", "--", String.trim(source), checkout], log),
         {:ok, head} <- git(checkout, ["rev-parse", "HEAD"], log) do
      {:ok, String.trim(head)}
    end
  end

  @spec setup(Path.t(), String.t() | nil, log_target(), [{String.t(), String.t()}]) :: :ok | {:error, String.t()}
  def setup(cwd, command, log, env \\ [])
  def setup(_cwd, nil, _log, _env), do: :ok
  def setup(_cwd, "", _log, _env), do: :ok

  def setup(cwd, command, log, env) when is_binary(command) do
    case run(cwd, "/bin/sh", ["-c", command], "setup", log, env) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  @spec worktree(Path.t(), Path.t(), String.t(), log_target()) :: :ok | {:error, String.t()}
  def worktree(checkout, path, head, log) do
    case git(checkout, ["worktree", "add", "--detach", path, head], log) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  @spec remove_worktree(Path.t(), Path.t(), log_target()) :: :ok
  def remove_worktree(checkout, path, log) do
    if File.exists?(path) do
      _ = git(checkout, ["worktree", "remove", "--force", path], log)
      _ = File.rm_rf(path)
    end

    _ = git(checkout, ["worktree", "prune"], log)
    :ok
  end

  @spec save(Path.t(), String.t(), String.t(), log_target()) :: {:ok, String.t()} | {:error, String.t()}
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

  @spec diff_text(Path.t(), String.t(), log_target(), pos_integer()) :: {:ok, String.t()} | {:error, String.t()}
  def diff_text(worktree, base, _log, max_bytes \\ 24_000) do
    {output, status} = System.cmd("git", ["diff", "#{base}..HEAD"], cd: worktree, stderr_to_stdout: true, env: @identity)

    case status do
      0 ->
        if byte_size(output) > max_bytes do
          {:ok, binary_part(output, 0, max_bytes) <> "\n... [diff truncated] ...\n"}
        else
          {:ok, output}
        end

      _ ->
        {:error, "git diff exited with status #{status}"}
    end
  end

  @spec changed_files(Path.t(), String.t()) :: {:ok, [String.t()]} | {:error, String.t()}
  def changed_files(worktree, base) do
    {output, status} = System.cmd("git", ["diff", "--name-only", "#{base}..HEAD"], cd: worktree, stderr_to_stdout: true, env: @identity)

    case status do
      0 ->
        files =
          output
          |> String.split("\n", trim: true)
          |> Enum.map(&String.trim/1)
          |> Enum.reject(&(&1 == ""))

        {:ok, files}

      _ ->
        {:error, "git diff --name-only exited with status #{status}"}
    end
  end

  @spec land(Path.t(), Path.t(), String.t(), String.t(), log_target()) :: {:ok, String.t()} | {:error, String.t()}
  def land(project, checkout, commit, branch, log) do
    refspec = "#{commit}:refs/heads/#{branch}"

    case git(project, ["fetch", checkout, refspec], log) do
      {:ok, _} -> {:ok, branch}
      error -> error
    end
  end

  @spec integrate(Path.t(), String.t(), String.t(), check_spec(), log_target(), keyword()) ::
          {:ok, String.t()} | {:error, String.t()} | {:fatal, String.t()}
  def integrate(checkout, base, commit, checks, log, opts \\ []) do
    strategy = Keyword.get(opts, :merge_strategy, :no_ff)
    task_id = Keyword.get(opts, :task_id, commit)

    with :ok <- apply_merge(checkout, commit, strategy, task_id, log),
         {:ok, head} <- git(checkout, ["rev-parse", "HEAD"], log) do
      head = String.trim(head)

      case run_checks(checkout, normalize_checks(checks), log) do
        :ok -> restore(checkout, head, {:ok, head}, log)
        error -> restore(checkout, base, error, log)
      end
    else
      error ->
        _ = abort_merge(checkout, log)
        restore(checkout, base, error, log)
    end
  end

  defp apply_merge(checkout, commit, :squash, task_id, log) do
    with {:ok, _} <- git(checkout, ["merge", "--squash", "--", commit], log),
         {:ok, staged} <- git(checkout, ["diff", "--cached", "--name-only"], log) do
      commit_changes(checkout, staged, task_id, log)
    end
  end

  defp apply_merge(checkout, commit, _no_ff, _task_id, log) do
    case git(checkout, ["-c", "commit.gpgsign=false", "merge", "--no-ff", "--no-edit", "--", commit], log) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp normalize_checks(command) when is_binary(command), do: [{"verification", command}]

  defp normalize_checks(checks) when is_list(checks) do
    checks
    |> Enum.reject(&(is_nil(&1) or &1 == ""))
    |> Enum.map(fn
      {label, cmd} -> {label, cmd}
      cmd when is_binary(cmd) -> {"verification", cmd}
    end)
  end

  defp run_checks(_checkout, [], _log), do: :ok

  defp run_checks(checkout, [{label, cmd} | rest], log) do
    case run(checkout, "/bin/sh", ["-c", cmd], label, log) do
      {:ok, _} -> run_checks(checkout, rest, log)
      error -> error
    end
  end

  defp abort_merge(checkout, log) do
    if File.exists?(Path.join([checkout, ".git", "MERGE_HEAD"])) do
      git(checkout, ["merge", "--abort"], log)
    else
      :ok
    end
  end

  defp restore(checkout, head, result, log) do
    with {:ok, _} <- git(checkout, ["reset", "--hard", head], log),
         {:ok, _} <- git(checkout, ["clean", "-fd"], log) do
      result
    else
      {:error, reason} -> {:fatal, "Cannot restore the isolated integration checkout: #{reason}"}
    end
  end

  defp git(cwd, args, log), do: run(cwd, "git", args, "git #{Enum.join(args, " ")}", log)

  defp run(cwd, executable, args, label, log, extra_env \\ []) do
    {output, status} = System.cmd(executable, args, cd: cwd, stderr_to_stdout: true, env: @identity ++ extra_env)
    Herdr.append(log, "\n#{label} (exit #{status})\n#{output}")

    case status do
      0 -> {:ok, output}
      _ -> {:error, "#{label} exited with status #{status}"}
    end
  end
end
