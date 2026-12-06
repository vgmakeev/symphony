# Symphony — Parallel Codex DAG Orchestrator

Symphony executes a finite Markdown task graph (**DAG**) across multiple parallel **Codex CLI** workers in isolated Git worktrees, with optional **automated per-task Codex review + auto-fix**, **squash integration**, **Phoenix LiveView dashboard**, and **Herdr live pane streaming**.

> Your working repository is **never mutated** during a run. Symphony clones committed `HEAD` into an isolated `<output>/checkout`, runs each task in its own worktree, integrates verified commits one by one, and lets you land the final verified commit into a clean branch with `symphony dag land`.

---

## Quick Install & Build

Requires Elixir/Erlang (via `mise`) and an authenticated local `codex` CLI (`codex login`).

```bash
cd elixir
mise trust && mise install
mise exec -- mix setup
mise exec -- mix build

# Optional: expose `symphony` globally in PATH
mkdir -p ~/.local/bin
ln -sfn "$(pwd)/bin/symphony" ~/.local/bin/symphony
```

---

## 60-Second Quickstart (for Humans & Architect Agents)

### 1. Create a folder of `.md` task files
See [`examples/dag-quickstart/`](examples/dag-quickstart/) for a complete 3-task example.

Each `.md` file has YAML frontmatter (`id`, `dependencies`, `files`, optional per-task `check`) and a Markdown prompt body for Codex:

```markdown
---
id: fix-auth
dependencies: []
files:
  - src/auth.py
  - tests/test_auth.py
check: pytest tests/test_auth.py -q
---
Fix token expiration validation in `src/auth.py` and add regression tests in `tests/test_auth.py`.
```

**Rules for conflict-free parallel runs:**
- Give parallel tasks (`dependencies: []`) **disjoint `files:`** (including unique test filenames!).
- Add `dependencies: [prereq-id]` **only** when a task truly depends on another task's committed changes — independent tasks automatically start as soon as any slot frees up.
- Verify your global `--check` command exits `0` on `HEAD` before launching.

### 2. Validate the graph
```bash
symphony dag validate --tasks /path/to/tasks
```

### 3. Run in parallel
```bash
# Headless (10 parallel Codex workers + per-task review + squash + LiveView dashboard)
symphony dag run \
  --project /abs/path/to/repo \
  --tasks /path/to/tasks \
  --jobs 10 \
  --review-attempts 2 \
  --merge-strategy squash \
  --port 4000 \
  --check "ruff check . && pytest -q" \
  --output /tmp/my-dag-run
```

Open **`http://127.0.0.1:4000`** to watch live task statuses, slots, review verdicts, and commits.

**Optional Herdr live streaming** (streams ANSI-highlighted worker logs into neighboring Herdr panes):
```bash
# Auto-discover free panes in the current Herdr tab:
symphony dag run ... --jobs 4 --herdr-auto

# Or target explicit pane IDs:
symphony dag run ... --jobs 4 --herdr-panes w41:p6,w41:p7,w41:p8,w41:p9
```

**Custom Codex model / reasoning effort:**
```bash
symphony dag run ... \
  --codex-command 'exec codex app-server -c model="gpt-6.2-sol" -c model_reasoning_effort="medium" -c features.hooks=false -c features.workspace_dependencies=false'
```

### 4. Inspect, Resume (if anything failed), and Land
```bash
# Live JSON status
symphony dag status --output /tmp/my-dag-run

# Fix a failed task's .md file and resume without re-running succeeded tasks
symphony dag resume \
  --output /tmp/my-dag-run \
  --jobs 4 \
  --review-attempts 2 \
  --merge-strategy squash \
  --port 4000

# Fetch the verified integrated commit into a clean branch + generate REVIEW_SUMMARY.md
symphony dag land --output /tmp/my-dag-run --branch feat/my-refactor
```

Then inspect `/tmp/my-dag-run/REVIEW_SUMMARY.md` and merge `feat/my-refactor` in your repo.

---

## CLI Reference

| Command | Description |
|---|---|
| `symphony dag validate --tasks DIR` | Validates YAML frontmatter, IDs, dependencies, and acyclicity |
| `symphony dag run --project DIR --tasks DIR --check CMD [flags]` | Runs the DAG in isolated worktrees |
| `symphony dag resume --output DIR [flags]` | Re-runs only failed/blocked tasks on top of already-integrated commits |
| `symphony dag land --output DIR --branch NAME` | Writes `REVIEW_SUMMARY.md` and fetches integrated commit into `refs/heads/NAME` |
| `symphony dag status --output DIR` | Prints current `run.json` report |

Key flags for `run` and `resume`:
- `--jobs N` — max parallel Codex workers (default `4`)
- `--review-attempts N` — automated read-only Codex review + auto-fix cycles per task (`0` disables, `2` recommended)
- `--merge-strategy no-ff|squash` — `squash` produces 1 clean commit per task
- `--port PORT` — starts Phoenix LiveView dashboard at `http://127.0.0.1:PORT`
- `--herdr-auto` / `--herdr-panes P1,P2,...` — streams colorized slot logs & agent states to Herdr panes
- `--setup CMD` / `--worktree-setup CMD` — optional bootstrap commands for checkout / worktrees
- `--codex-command CMD` / `--turn-timeout-ms MS` — override Codex App Server command or turn timeout

---

## Other Docs
- Full Elixir implementation & tracker service docs: [`elixir/README.md`](elixir/README.md)
- Specification: [`SPEC.md`](SPEC.md)
- Herdr & Codex architecture notes: [`elixir/docs/refactoring-orchestration.md`](elixir/docs/refactoring-orchestration.md)
