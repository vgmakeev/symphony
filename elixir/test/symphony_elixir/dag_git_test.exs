defmodule SymphonyElixir.DAGGitTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.DAG.Git

  @tag :tmp_dir
  test "integrates a checked change, rolls back a failed check and bases descendants on checked changes", %{tmp_dir: directory} do
    source = Path.join(directory, "source")
    checkout = Path.join(directory, "checkout")
    first = Path.join(directory, "first")
    second = Path.join(directory, "second")
    log = Path.join(directory, "run.log")
    init_repo(source)

    assert {:ok, base} = Git.clone(source, checkout, log)
    assert :ok = Git.worktree(checkout, first, base, log)
    File.write!(Path.join(first, "accepted"), "ok")
    assert {:ok, commit} = Git.save(first, "first", base, log)
    assert {:ok, integrated} = Git.integrate(checkout, base, commit, "test -f accepted", log)

    assert :ok = Git.worktree(checkout, second, integrated, log)
    assert File.read!(Path.join(second, "accepted")) == "ok"
    File.write!(Path.join(second, "rejected"), "bad")
    assert {:ok, invalid} = Git.save(second, "second", integrated, log)
    assert {:error, "verification exited with status 1"} = Git.integrate(checkout, integrated, invalid, "test ! -f rejected", log)
    assert File.exists?(Path.join(checkout, "accepted"))
    refute File.exists?(Path.join(checkout, "rejected"))
    refute File.exists?(Path.join(source, "accepted"))
    assert File.exists?(Path.join(second, "rejected"))
  end

  @tag :tmp_dir
  test "preserves gitignored caches across integration and supports setup + multi-check + worktree removal", %{tmp_dir: directory} do
    source = Path.join(directory, "source")
    checkout = Path.join(directory, "checkout")
    wt = Path.join(directory, "wt")
    log = Path.join(directory, "run.log")
    init_repo(source)
    File.write!(Path.join(source, ".gitignore"), ".venv/\n")
    assert {_, 0} = System.cmd("git", ["-C", source, "add", ".gitignore"])
    assert {_, 0} = System.cmd("git", ["-C", source, "-c", "user.name=S", "-c", "user.email=s@l", "-c", "commit.gpgsign=false", "commit", "-m", "ignore"])

    assert {:ok, base} = Git.clone(source, checkout, log)
    assert :ok = Git.setup(checkout, "mkdir -p .venv && echo ok > .venv/marker", log)
    assert :ok = Git.worktree(checkout, wt, base, log)
    File.write!(Path.join(wt, "feature.txt"), "hello")
    assert {:ok, commit} = Git.save(wt, "feat", base, log)

    assert {:ok, integrated} =
             Git.integrate(checkout, base, commit, [{"task verification", "test -f feature.txt"}, {"verification", "test -f .venv/marker"}], log)

    assert File.exists?(Path.join(checkout, ".venv/marker"))
    assert :ok = Git.remove_worktree(checkout, wt, log)
    refute File.exists?(wt)

    assert {:ok, "symphony/landed"} = Git.land(source, checkout, integrated, "symphony/landed", log)
    assert {sha, 0} = System.cmd("git", ["-C", source, "rev-parse", "refs/heads/symphony/landed"])
    assert String.trim(sha) == integrated
  end

  @tag :tmp_dir
  test "surfaces unusable worktrees, failed Git commands and failures rolling back the checkout", %{tmp_dir: directory} do
    source = Path.join(directory, "source")
    checkout = Path.join(directory, "checkout")
    worktree = Path.join(directory, "task")
    log = Path.join(directory, "run.log")
    init_repo(source)
    assert {:ok, base} = Git.clone(source, checkout, log)

    assert {:error, "git worktree add" <> _} = Git.worktree(checkout, worktree, "no-such-ref", log)
    assert :ok = Git.worktree(checkout, worktree, base, log)
    assert {:ok, ^base} = Git.save(worktree, "empty", base, log)

    hook = Path.join([checkout, ".git", "hooks", "pre-commit"])
    File.write!(hook, "#!/bin/sh\nexit 1\n")
    File.chmod!(hook, 0o755)
    assert {_, 0} = System.cmd("git", ["-C", checkout, "config", "core.hooksPath", Path.dirname(hook)])

    File.write!(Path.join(worktree, "change"), "ok")
    assert {:error, "git -c commit.gpgsign=false commit" <> _} = Git.save(worktree, "task", base, log)
    assert {:error, "git -c commit.gpgsign=false merge" <> _} = Git.integrate(checkout, base, "no-such-ref", "true", log)

    assert {:fatal, "Cannot restore the isolated integration checkout:" <> _} =
             Git.integrate(checkout, base, base, "mv .git ../checkout-git", log)
  end

  defp init_repo(source) do
    assert {_, 0} = System.cmd("git", ["init", "-q", source])

    assert {_, 0} =
             System.cmd("git", [
               "-C",
               source,
               "-c",
               "user.name=Symphony",
               "-c",
               "user.email=symphony@localhost",
               "-c",
               "commit.gpgsign=false",
               "commit",
               "--allow-empty",
               "-m",
               "initial"
             ])
  end
end
