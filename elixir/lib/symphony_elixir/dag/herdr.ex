defmodule SymphonyElixir.DAG.Herdr do
  @moduledoc "Best-effort slot-to-pane live streaming with ANSI highlighting and status reporting for Herdr."

  @type runner :: (String.t(), [String.t()] -> {String.t(), non_neg_integer()})

  @type t :: %__MODULE__{
          enabled: boolean(),
          done_file: Path.t() | nil,
          slots: %{optional(pos_integer()) => %{pane_id: String.t(), log: Path.t()}},
          herdr_bin: String.t() | nil,
          runner: runner()
        }

  defstruct enabled: false, done_file: nil, slots: %{}, herdr_bin: nil, runner: &__MODULE__.default_runner/2

  @reset "\e[0m"
  @bold "\e[1m"
  @dim "\e[2m"
  @red "\e[31m"
  @green "\e[32m"
  @yellow "\e[33m"
  @blue "\e[34m"
  @magenta "\e[35m"
  @cyan "\e[36m"

  @spec disabled() :: t()
  def disabled, do: %__MODULE__{enabled: false}

  @spec discover_panes(pos_integer(), keyword()) :: [String.t()]
  def discover_panes(limit, opts \\ []) when is_integer(limit) and limit > 0 do
    tab_id = Keyword.get_lazy(opts, :tab_id, fn -> System.get_env("HERDR_TAB_ID") end)
    self_pane = Keyword.get_lazy(opts, :self_pane, fn -> System.get_env("HERDR_PANE_ID") end)
    herdr_bin = Keyword.get_lazy(opts, :herdr_bin, &find_herdr_bin/0)
    runner = Keyword.get(opts, :runner, &default_runner/2)

    if is_binary(herdr_bin) and is_binary(tab_id) and tab_id != "" do
      try do
        case runner.(herdr_bin, ["pane", "list"]) do
          {output, 0} ->
            with {:ok, %{"result" => %{"panes" => panes}}} <- Jason.decode(output) do
              panes
              |> Enum.filter(fn p ->
                Map.get(p, "tab_id") == tab_id and
                  Map.get(p, "pane_id") != self_pane and
                  is_binary(Map.get(p, "pane_id"))
              end)
              |> Enum.map(&Map.get(&1, "pane_id"))
              |> Enum.take(limit)
            else
              _ -> []
            end

          _ ->
            []
        end
      rescue
        _ -> []
      end
    else
      []
    end
  end

  @spec init(Path.t(), [String.t()], keyword()) :: t()
  def init(output, panes, opts \\ [])
  def init(_output, [], _opts), do: disabled()

  def init(output, panes, opts) when is_list(panes) do
    slots_dir = Path.join(output, "slots")
    File.mkdir_p!(slots_dir)

    done_file = Path.join(slots_dir, ".done")
    _ = File.rm(done_file)

    herdr_bin = Keyword.get_lazy(opts, :herdr_bin, &find_herdr_bin/0)
    runner = Keyword.get(opts, :runner, &default_runner/2)

    slots =
      panes
      |> Enum.with_index(1)
      |> Map.new(fn {pane_id, slot} ->
        log = Path.join(slots_dir, "slot-#{slot}.log")
        File.write!(log, "", [:append])
        {slot, %{pane_id: pane_id, log: log}}
      end)

    herdr = %__MODULE__{
      enabled: true,
      done_file: done_file,
      slots: slots,
      herdr_bin: herdr_bin,
      runner: runner
    }

    Enum.each(slots, fn {slot, %{pane_id: pane_id, log: log}} ->
      cmd =
        "clear; tail -n +1 -F #{shell_escape(log)} & _p=$!; " <>
          "while [ ! -f #{shell_escape(done_file)} ]; do sleep 0.3; done; " <>
          "sleep 0.3; kill $_p 2>/dev/null; wait $_p 2>/dev/null"

      run_herdr(herdr, ["pane", "rename", pane_id, "S#{slot}: idle"])
      run_herdr(herdr, ["pane", "report-agent", "--source", "symphony", "--agent", "codex", "--state", "idle", "--message", "ready", pane_id])
      run_herdr(herdr, ["pane", "run", pane_id, cmd])
    end)

    herdr
  end

  @spec shutdown(t()) :: :ok
  def shutdown(%__MODULE__{enabled: true, done_file: done_file}) when is_binary(done_file) do
    File.write!(done_file, "done\n")
    :ok
  end

  def shutdown(_herdr), do: :ok

  @spec slot_log(t(), pos_integer() | nil) :: Path.t() | nil
  def slot_log(%__MODULE__{enabled: true, slots: slots}, slot) when is_integer(slot) do
    case Map.get(slots, slot) do
      %{log: log} -> log
      _ -> nil
    end
  end

  def slot_log(_herdr, _slot), do: nil

  @spec start_task(t(), pos_integer() | nil, String.t(), String.t()) :: :ok
  def start_task(%__MODULE__{enabled: true, slots: slots} = herdr, slot, task_id, base_commit) do
    case Map.get(slots, slot) do
      %{pane_id: pane_id, log: log} ->
        short = String.slice(base_commit, 0, 10)
        banner = "\n#{@bold}#{@cyan}==================== [S#{slot}] START #{task_id} (base #{short}) ====================#{@reset}\n"
        File.write!(log, banner, [:append])
        run_herdr(herdr, ["pane", "rename", pane_id, "S#{slot}: #{task_id}"])
        run_herdr(herdr, ["pane", "report-agent", "--source", "symphony", "--agent", "codex", "--state", "working", "--message", task_id, pane_id])
        :ok

      _ ->
        :ok
    end
  end

  def start_task(_herdr, _slot, _task_id, _base_commit), do: :ok

  @spec review_task(t(), pos_integer() | nil, String.t(), pos_integer()) :: :ok
  def review_task(%__MODULE__{enabled: true, slots: slots} = herdr, slot, task_id, attempt) do
    case Map.get(slots, slot) do
      %{pane_id: pane_id, log: log} ->
        banner = "\n#{@bold}#{@magenta}-------------------- [S#{slot}] REVIEW #{task_id} (attempt #{attempt}) --------------------#{@reset}\n"
        File.write!(log, banner, [:append])
        run_herdr(herdr, ["pane", "rename", pane_id, "S#{slot}: REV #{task_id}"])
        run_herdr(herdr, ["pane", "report-agent", "--source", "symphony", "--agent", "codex", "--state", "working", "--message", "review #{task_id}", pane_id])
        :ok

      _ ->
        :ok
    end
  end

  def review_task(_herdr, _slot, _task_id, _attempt), do: :ok

  @spec finish_task(t(), pos_integer() | nil, String.t(), atom(), String.t() | nil) :: :ok
  def finish_task(herdr, slot, task_id, status, reason \\ nil)

  def finish_task(%__MODULE__{enabled: true, slots: slots} = herdr, slot, task_id, status, reason) do
    case Map.get(slots, slot) do
      %{pane_id: pane_id, log: log} ->
        suffix = if is_binary(reason) and reason != "", do: " (#{reason})", else: ""
        color = if status == :succeeded, do: @green, else: @red
        banner = "\n#{@bold}#{color}==================== [S#{slot}] #{String.upcase(to_string(status))} #{task_id}#{suffix} ====================#{@reset}\n"
        File.write!(log, banner, [:append])

        state = if status == :succeeded, do: "idle", else: "blocked"
        label = if status == :succeeded, do: "S#{slot}: idle", else: "S#{slot}: FAIL #{task_id}"

        run_herdr(herdr, ["pane", "rename", pane_id, label])
        run_herdr(herdr, ["pane", "report-agent", "--source", "symphony", "--agent", "codex", "--state", state, "--message", "#{task_id}: #{status}", pane_id])
        :ok

      _ ->
        :ok
    end
  end

  def finish_task(_herdr, _slot, _task_id, _status, _reason), do: :ok

  @spec append(Path.t() | [Path.t() | nil] | nil, iodata()) :: :ok
  def append(nil, _content), do: :ok

  def append(path, content) when is_binary(path) do
    File.write!(path, content, [:append])
    :ok
  end

  def append([task_log, slot_log], content) do
    if is_binary(task_log), do: File.write!(task_log, content, [:append])
    if is_binary(slot_log), do: File.write!(slot_log, colorize(IO.iodata_to_binary(content)), [:append])
    :ok
  end

  def append(paths, content) when is_list(paths) do
    paths
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.each(&File.write!(&1, content, [:append]))

    :ok
  end

  @doc false
  @spec colorize(String.t()) :: String.t()
  def colorize(text) do
    text
    |> String.split("\n")
    |> Enum.map_join("\n", &colorize_line/1)
  end

  defp colorize_line("[cmd] " <> rest), do: "#{@bold}#{@yellow}[cmd]#{@reset} #{@yellow}#{rest}#{@reset}"
  defp colorize_line("[cmd exit=0]" <> rest), do: "#{@green}[cmd exit=0]#{@reset}#{@dim}#{rest}#{@reset}"
  defp colorize_line("[cmd exit=" <> rest), do: "#{@bold}#{@red}[cmd exit=#{rest}#{@reset}"
  defp colorize_line("[edit] " <> rest), do: "#{@bold}#{@magenta}[edit]#{@reset} #{@magenta}#{rest}#{@reset}"
  defp colorize_line("[mcp] " <> rest), do: "#{@bold}#{@blue}[mcp]#{@reset} #{@blue}#{rest}#{@reset}"
  defp colorize_line("[codex] turn FAILED" <> rest), do: "#{@bold}#{@red}[codex] turn FAILED#{rest}#{@reset}"
  defp colorize_line("[codex] startup FAILED" <> rest), do: "#{@bold}#{@red}[codex] startup FAILED#{rest}#{@reset}"
  defp colorize_line("[codex]" <> rest), do: "#{@bold}#{@cyan}[codex]#{rest}#{@reset}"

  defp colorize_line(line) do
    cond do
      String.contains?(line, "(exit 0)") and (String.starts_with?(line, "verification") or String.starts_with?(line, "task verification")) ->
        "#{@bold}#{@green}#{line}#{@reset}"

      String.contains?(line, "(exit ") and not String.contains?(line, "(exit 0)") ->
        "#{@bold}#{@red}#{line}#{@reset}"

      String.starts_with?(line, "git ") ->
        "#{@dim}#{line}#{@reset}"

      true ->
        line
    end
  end

  @spec default_runner(String.t(), [String.t()]) :: {String.t(), non_neg_integer()}
  def default_runner(bin, args) do
    System.cmd(bin, args, stderr_to_stdout: true)
  end

  defp run_herdr(%__MODULE__{herdr_bin: nil}, _args), do: :ok

  defp run_herdr(%__MODULE__{herdr_bin: bin, runner: runner}, args) do
    try do
      _ = runner.(bin, args)
      :ok
    rescue
      _ -> :ok
    end
  end

  defp find_herdr_bin do
    System.get_env("HERDR_BIN_PATH") || System.find_executable("herdr")
  end

  defp shell_escape(path) do
    "'" <> String.replace(path, "'", "'\\''") <> "'"
  end
end
