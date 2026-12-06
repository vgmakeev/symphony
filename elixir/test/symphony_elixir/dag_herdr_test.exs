defmodule SymphonyElixir.DAGHerdrTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.DAG
  alias SymphonyElixir.DAG.Herdr

  @tag :tmp_dir
  test "initializes slot logs, renames/reports Herdr panes, and dual-writes task events", %{tmp_dir: dir} do
    parent = self()

    runner = fn bin, args ->
      send(parent, {:herdr, bin, args})
      {"ok", 0}
    end

    herdr = Herdr.init(dir, ["w41:p6", "w41:p7"], herdr_bin: "/usr/local/bin/herdr", runner: runner)

    assert herdr.enabled
    slot1_log = Herdr.slot_log(herdr, 1)
    slot2_log = Herdr.slot_log(herdr, 2)
    assert File.exists?(slot1_log)
    assert File.exists?(slot2_log)

    assert_received {:herdr, "/usr/local/bin/herdr", ["pane", "rename", "w41:p6", "S1: idle"]}
    assert_received {:herdr, "/usr/local/bin/herdr", ["pane", "run", "w41:p6", "clear; tail -n +1 -F " <> _]}

    task_log = Path.join(dir, "task-a.log")
    Herdr.start_task(herdr, 1, "p0-sec-s3", "abcdef1234567890")
    Herdr.append([task_log, slot1_log], "[cmd] $ pytest -q\n")
    Herdr.finish_task(herdr, 1, "p0-sec-s3", :succeeded)

    assert_received {:herdr, "/usr/local/bin/herdr", ["pane", "rename", "w41:p6", "S1: p0-sec-s3"]}
    assert_received {:herdr, "/usr/local/bin/herdr", ["pane", "report-agent", "--source", "symphony", "--agent", "codex", "--state", "working", "--message", "p0-sec-s3", "w41:p6"]}
    assert_received {:herdr, "/usr/local/bin/herdr", ["pane", "rename", "w41:p6", "S1: idle"]}

    slot1_content = File.read!(slot1_log)
    assert slot1_content =~ "START p0-sec-s3 (base abcdef1234)"
    assert slot1_content =~ "\e[1m\e[33m[cmd]\e[0m"
    assert slot1_content =~ "SUCCEEDED p0-sec-s3"
    assert File.read!(task_log) == "[cmd] $ pytest -q\n"

    Herdr.shutdown(herdr)
    assert File.exists?(herdr.done_file)
  end

  test "formats live Codex command, file edit, mcp, agent message and turn events" do
    assert DAG.format_event(%{event: :session_started, thread_id: "thr_1"}) =~ "thr_1"
    assert DAG.format_event(%{event: :turn_completed}) =~ "turn completed"
    assert DAG.format_event(%{event: :turn_failed, payload: %{error: "boom"}}) =~ "turn FAILED"

    assert DAG.format_event(%{
             payload: %{"method" => "item/started", "params" => %{"item" => %{"type" => "commandExecution", "command" => "pytest -q"}}}
           }) == "[cmd] $ pytest -q\n"

    assert DAG.format_event(%{
             payload: %{
               "method" => "item/completed",
               "params" => %{"item" => %{"type" => "commandExecution", "command" => "pytest -q", "exitCode" => 0}}
             }
           }) == "[cmd exit=0] pytest -q\n"

    assert DAG.format_event(%{
             payload: %{
               "method" => "item/completed",
               "params" => %{"item" => %{"type" => "fileChange", "changes" => [%{"path" => "a.py"}, %{"path" => "b.py"}]}}
             }
           }) == "[edit] a.py, b.py\n"

    assert DAG.format_event(%{
             payload: %{"method" => "item/completed", "params" => %{"item" => %{"type" => "agentMessage", "text" => "Done"}}}
           }) == "\n[codex]\nDone\n"
  end

  test "parses reviewer verdicts cleanly" do
    assert :approve = DAG.parse_review_verdict("Looks good.\nVERDICT: APPROVE")
    assert {:reject, "Missing test for edge case"} = DAG.parse_review_verdict("Notes...\nVERDICT: REJECT: Missing test for edge case")
  end
end
