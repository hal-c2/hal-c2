defmodule HalC2.Acp.GrokWork do
  @moduledoc """
  The background commands and monitors of a Grok session: which still run, and what
  keeps a turn open for them once its answer is complete.

  Grok reports one piece of work in several places: the call that started it, a notice,
  the reminder text it feeds itself, and the result of checking on it or killing it.
  `started/1`, `checked/2`, `killed/2` and `told/1` read those; `handle/2` takes them as
  events in any order and answers with the changes to make, so work that has ended is
  never listed again, whatever is still said of it.

  Work that runs holds no turn. A turn is held only for what Grok still owes it: the
  result of a task Grok said has ended, or its report on one. Once nothing is owed the
  turn ends when Grok has been quiet for a moment, so a closing summary stays in it.

  Grok's subagents are not in here: they are `HalC2.Orchestration.NativeSubagent`'s.
  """

  # How long a turn waits for the result of a task Grok said ended, for Grok's report on
  # one that ended after the answer, and for Grok to say something more.
  @ms %{result: 60_000, report: 25_000, quiet: 3_000}

  # The ended tasks remembered, as late news of them comes soon or not at all.
  @kept 128

  @type status :: String.t()
  @typedoc "What a report says of a task besides how it is; `:said` ends a monitor's output."
  @type info :: %{
          optional(:monitor) => boolean,
          optional(:persistent) => boolean,
          optional(:command) => String.t() | nil,
          optional(:output) => String.t() | nil,
          optional(:said) => String.t()
        }

  @typedoc """
  What happened. `:said` is text of Grok's answer and `:heard` any other sign of it;
  `:answered` is the turn's answer completing, `:waited` and `:quiet` the end of a wait
  `handle/2` asked for, `:stopped` the end of everything Grok ran.
  """
  @type event ::
          :turn
          | :said
          | :heard
          | :answered
          | :over
          | :stopped
          | {:started, task :: String.t(), info}
          | {:checked, task :: String.t(), status | nil, info}
          | {:printed, task :: String.t(), String.t()}
          | {:ended, task :: String.t(), status, info}
          | {:told_ended, task :: String.t(), status, info}
          | {:killed, task :: String.t(), status, info}
          | {:waited, task :: String.t(), :result | :report}
          | {:quiet, pos_integer}

  @typedoc """
  What to do: list a task whose call started it, or one only `:found` by checking on it;
  add to its output or replace it, which its result does after its end too; end it; come
  back with `{:waited, task, what}` or `{:quiet, n}` after some ms; end the turn.
  """
  @type change ::
          {:listed, String.t(), info}
          | {:found, String.t(), info}
          | {:printed, String.t(), String.t()}
          | {:output, String.t(), String.t()}
          | {:ended, String.t(), status, info}
          | {:wait, String.t(), :result | :report, pos_integer}
          | {:quiet, pos_integer, pos_integer}
          | :settle

  # `ended` has each task's status and what Grok may still say of it: that it ended (its
  # `:end`), and its `:result`.
  @doc "Nothing running, between turns; `ms` is how long its waits are."
  def new,
    do: %{running: MapSet.new(), ended: [], owed: %{}, turn: nil, quiet: nil, waits: 0, ms: @ms}

  @doc "Whether the turn's answer is complete and the turn still open."
  def held?(work), do: work.turn == :answered

  @doc "The waits to ask for again when the runtime that asked for them is gone."
  def waits(work) do
    quiet = if work.quiet, do: [{:quiet, work.quiet, work.ms.quiet}], else: []
    for({task, what} <- work.owed, do: {:wait, task, what, work.ms[what]}) ++ quiet
  end

  @doc "Takes an event: the work after it, and the changes it makes, in order."
  @spec handle(map, event) :: {map, [change]}
  def handle(work, :turn), do: {%{work | turn: :running, owed: %{}, quiet: nil}, []}
  def handle(work, :over), do: {%{work | turn: nil, owed: %{}, quiet: nil}, []}

  # What Grok says after a task's end is its report on it, and on any other it owes one:
  # nothing tells them apart. It is no task's result.
  def handle(work, :said),
    do: rest(%{work | owed: Map.reject(work.owed, &match?({_task, :report}, &1))})

  def handle(work, :heard), do: rest(work)

  def handle(%{turn: :running} = work, :answered) do
    if work.owed == %{}, do: settle(work), else: {%{work | turn: :answered}, []}
  end

  def handle(work, :answered), do: {work, []}

  # A turn that starts Grok anew stops the one before, and goes on.
  def handle(work, :stopped) do
    ended = for task <- work.running, do: {task, "interrupted", []}
    ended = keep(ended ++ work.ended)
    {%{work | running: MapSet.new(), ended: ended, owed: %{}, quiet: nil}, []}
  end

  def handle(work, {:started, task, info}) do
    case List.keyfind(work.ended, task, 0) do
      # Its end was ahead of its start.
      {_, status, _} -> {work, [{:listed, task, info}, {:ended, task, status, %{}}]}
      nil -> {run(work, task), if(running?(work, task), do: [], else: [{:listed, task, info}])}
    end
  end

  def handle(work, {:printed, task, text}) do
    {work, changes} = rest(work)
    if running?(work, task), do: {work, [{:printed, task, text} | changes]}, else: {work, changes}
  end

  def handle(work, {:checked, task, "running", info}) do
    cond do
      running?(work, task) ->
        {work, output(task, info)}

      known?(work, task) or info[:command] == nil ->
        {work, []}

      # One Grok never said it started.
      true ->
        {run(work, task), [{:found, task, info}]}
    end
  end

  def handle(work, {:checked, task, nil, info}),
    do: {work, if(running?(work, task), do: output(task, info), else: [])}

  # The result of a task Grok said ended is what the turn waited for, and is the task's
  # output whichever came first. Grok owes nothing on one it killed.
  def handle(work, {kind, task, status, info}) when kind in [:checked, :killed] do
    late = if kind == :checked and awaits?(work, task, :result), do: output(task, info), else: []
    heard = if kind == :checked, do: [:end, :result], else: [:end]
    {work, changes} = finish(work, task, status, info, heard)
    {work, quiet} = rest(%{work | owed: Map.delete(work.owed, task)})
    {work, late ++ changes ++ quiet}
  end

  def handle(work, {:ended, task, status, info}) do
    known? = known?(work, task)
    {work, changes} = finish(work, task, status, info)

    if work.turn == :answered and not known?,
      do: owe(work, task, :report, changes),
      else: {work, changes}
  end

  # Another notice may have said so before, but only this one has Grok fetch the result.
  def handle(work, {:told_ended, task, status, info}) do
    owed? = work.turn != nil and (not known?(work, task) or awaits?(work, task, :end))
    {work, changes} = finish(work, task, status, info, [:end])
    if owed?, do: owe(work, task, :result, changes), else: {work, changes}
  end

  # A wait for the report does not end the longer one for the result that replaced it.
  def handle(work, {:waited, task, what}) when :erlang.map_get(task, work.owed) == what do
    work = %{work | owed: Map.delete(work.owed, task)}
    if held?(work) and work.owed == %{}, do: settle(work), else: {work, []}
  end

  def handle(%{turn: :answered, quiet: n} = work, {:quiet, n}), do: settle(work)
  def handle(work, {:quiet, _n}), do: {work, []}
  def handle(work, {:waited, _task, _what}), do: {work, []}

  defp run(work, task), do: %{work | running: MapSet.put(work.running, task)}
  defp running?(work, task), do: MapSet.member?(work.running, task)

  # The first end counts; `heard` is what Grok will not say of the task again.
  defp finish(work, task, status, info, heard \\ []) do
    running? = running?(work, task)

    ended =
      case List.keyfind(work.ended, task, 0) do
        nil -> keep([{task, status, [:end, :result] -- heard} | work.ended])
        {_, first, left} -> List.keyreplace(work.ended, task, 0, {task, first, left -- heard})
      end

    work = %{work | running: MapSet.delete(work.running, task), ended: ended}
    {work, if(running?, do: [{:ended, task, status, info}], else: [])}
  end

  defp known?(work, task), do: List.keymember?(work.ended, task, 0)
  defp keep(ended), do: Enum.take(ended, @kept)

  defp awaits?(work, task, what),
    do: Enum.any?(work.ended, fn {ended, _, left} -> ended == task and what in left end)

  defp output(task, %{output: text}) when text not in [nil, ""], do: [{:output, task, text}]
  defp output(_task, _info), do: []

  defp owe(work, task, what, changes) do
    {%{work | owed: Map.put(work.owed, task, what), quiet: nil},
     changes ++ [{:wait, task, what, work.ms[what]}]}
  end

  defp settle(work), do: {%{work | turn: nil, owed: %{}, quiet: nil}, [:settle]}

  # Grok was heard: a held turn that is owed nothing waits for it to be quiet again.
  defp rest(%{turn: :answered, owed: owed} = work) when owed == %{} do
    n = work.waits + 1
    {%{work | quiet: n, waits: n}, [{:quiet, n, work.ms.quiet}]}
  end

  defp rest(work), do: {work, []}

  # --- what Grok says ----------------------------------------------------------------

  @uuid "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"

  @doc "The task a tool call's result started in the background, and what it is; or nil."
  def started(%{"rawOutput" => %{"type" => type} = output} = call)
      when type in ["BackgroundTaskStarted", "Monitor"] do
    with task when task != nil <- task_id(output), do: {task, info(type == "Monitor", call)}
  end

  def started(call) do
    with true <- monitor?(call),
         [_, task] <- Regex.run(~r/monitor started\s*\(\s*task\s+(#{@uuid})/i, text(call)) do
      {task, info(true, call)}
    else
      _ -> nil
    end
  end

  defp info(monitor?, call) do
    persistent? = Enum.any?(["rawOutput", "rawInput"], &(field(call[&1], "persistent") == true))
    %{monitor: monitor?, persistent: monitor? and persistent?}
  end

  @doc "Whether the call is of Grok's monitor tool."
  def monitor?(call) do
    name(call["title"]) == "monitor" or
      name(field(call["rawInput"], "variant")) == "monitor" or
      field(call["rawOutput"], "type") == "Monitor"
  end

  @doc "The tasks a call names that checks on some (`:checks`) or kills them (`:kills`); or nil."
  def asks(call) do
    title = name(call["title"])
    variant = name(field(call["rawInput"], "variant"))
    type = field(call["rawOutput"], "type")

    kind =
      cond do
        String.contains?(title, "kill_command_or_subagent") or variant == "kill" or
            type == "KillTask" ->
          :kills

        String.contains?(title, ["get_command_or_subagent_output", "wait_commands_or_subagents"]) or
          variant in ["taskoutput", "task_output"] or type == "TaskOutput" ->
          :checks

        true ->
          nil
      end

    input = call["rawInput"]
    ids = List.wrap(field(input, "task_ids")) ++ [task_id(input)]
    if kind, do: {kind, Enum.filter(ids, &is_binary/1)}
  end

  @doc """
  What the result of checking on `asked` says, as `:checked` events. Each task is named by
  its own result, never by another's text; only an answer without any names the one asked.
  """
  def checked(call, asked) do
    case results(call["rawOutput"]) do
      [] -> call |> text() |> sections(asked)
      results -> results
    end
    |> Enum.map(fn result ->
      command = result["command"]
      subagent? = is_binary(command) and String.starts_with?(command, "[subagent:")
      monitor? = is_binary(command) and command =~ ~r/^\[monitor[:\]]/

      {:checked, task_id(result), status(result["status"], exit_code(result)),
       %{
         command: if(is_binary(command) and not subagent?, do: command),
         monitor: monitor?,
         output: if(is_binary(result["output"]), do: result["output"])
       }}
    end)
  end

  @doc "The output so far of the tasks a structured result of checking on some brings; or nil."
  def output(call) do
    case for %{"output" => text} when is_binary(text) and text != "" <- results(call["rawOutput"]),
             do: text do
      [] -> nil
      texts -> Enum.join(texts, "\n")
    end
  end

  @doc "The tasks a finished kill ended: the ones its result says, or all it was for."
  def killed(call, asked) do
    case results(call["rawOutput"]) do
      [] -> asked
      results -> for %{"outcome" => "killed"} = result <- results, do: task_id(result)
    end
  end

  defp results(%{} = output) do
    [get_in(output, ["MultiResult", "results"]), output["Result"], output["result"], output]
    |> Enum.find_value([], fn found ->
      case for %{} = result <- List.wrap(found), task_id(result), do: result do
        [] -> nil
        results -> results
      end
    end)
  end

  defp results(_output), do: []

  # `=== Task <id> ===`, then its status and exit code, then `=== Output ===`. A task may
  # print such a line itself, so none in an unnamed answer's output counts, past the first
  # only another task asked for starts a section, and one named twice is left out: nothing
  # says which is its own.
  defp sections(text, asked) do
    header = ~r/^[ \t]*===[ \t]*Task[ \t]+(\S+)[ \t]*===[ \t\r]*$/im

    [before | rest] = Regex.split(header, text, include_captures: true)

    parts =
      for [line, part] <- Enum.chunk_every(rest, 2),
          do: {header |> Regex.run(line) |> List.last(), line, part}

    case if(before =~ ~r/===\s*Output\s*===/i, do: [], else: parts) do
      [] ->
        with [task] <- asked, do: [section(task, text)], else: (_ -> [])

      [{first, _, part} | later] ->
        named = Enum.frequencies_by(later, &elem(&1, 0))

        later
        |> Enum.reduce([{first, part}], fn {task, line, part}, [{open, text} | done] = parts ->
          if task != first and task in asked and named[task] == 1,
            do: [{task, part} | parts],
            else: [{open, text <> line <> part} | done]
        end)
        |> Enum.reverse()
        |> Enum.map(fn {task, text} -> section(task, text) end)
    end
  end

  defp section(task, text) do
    {head, output} =
      case Regex.split(~r/===\s*Output\s*===\n?/i, text, parts: 2) do
        [head, output] -> {head, output}
        [head] -> {head, nil}
      end

    status = Regex.run(~r/^\s*Status:\s*([a-z]+)/im, head, capture: :all_but_first)
    code = Regex.run(~r/^\s*Exit Code:\s*(-?\d+)/im, head, capture: :all_but_first)

    %{
      "task_id" => task,
      "status" => status && hd(status),
      "exit_code" => code && String.to_integer(hd(code)),
      "output" => output
    }
  end

  @doc """
  What a text Grok feeds itself says of its monitors, in the order it says it: what they
  printed, and which ended. How one ended is read from the notice alone, never from what
  the monitor printed.
  """
  def told(text) do
    ~r/<monitor-event\b[^>]*\btask_id="(?<event>[^"]+)"[^>]*>(?<line>.*?)<\/monitor-event>|<monitor\b[^>]*\btask_id="(?<batch>[^"]+)"[^>]*>(?<lines>.*?)<\/monitor>|\bMonitor\s+["']?(?<ended>#{@uuid})["']?\s+ended(?<how>[^\n]*)/is
    |> Regex.scan(text, capture: ["event", "line", "batch", "lines", "ended", "how"])
    |> Enum.map(fn
      ["", _, "", _, task, how] ->
        how = how |> String.replace(~r/<[^>]*>/, "") |> String.trim_trailing()
        said = if String.trim(how, " .") == "", do: "Monitor ended.", else: "Monitor ended#{how}"
        {:told_ended, task, monitor_status(how), %{said: said}}

      ["", _, task, lines, "", _] ->
        {:printed, task, String.trim(lines, "\n") <> "\n"}

      [task, line | _] ->
        {:printed, task, String.trim(line, "\n") <> "\n"}
    end)
  end

  defp monitor_status(how) do
    cond do
      how =~ ~r/exited \(code 0\)|ended cleanly|cleanly/i -> "completed"
      how =~ ~r/exited|fail|error|signal|crash|timed?[\s-]*out/i -> "failed"
      how =~ ~r/kill|cancel|stopped/i -> "cancelled"
      true -> "completed"
    end
  end

  @doc """
  How a task reported with this status and exit code is: `running`, the status it is
  shown with once ended, or nil when neither says.
  """
  def status(status, exit_code) do
    case name(status) do
      s when s in ["running", "pending"] -> "running"
      s when s in ["completed", "success", "succeeded"] -> "completed"
      s when s in ["failed", "error"] -> "failed"
      s when s in ["stopped", "killed", "cancelled"] -> "cancelled"
      _ when exit_code == 0 -> "completed"
      _ when is_integer(exit_code) -> "failed"
      _ -> nil
    end
  end

  @doc "The exit code a report carries, under any of its names."
  def exit_code(report),
    do:
      Enum.find_value(
        ["exit_code", "exitCode", "exit"],
        &if(is_integer(report[&1]), do: report[&1])
      )

  defp task_id(%{} = fields),
    do: Enum.find([fields["task_id"], fields["taskId"]], &(is_binary(&1) and &1 != ""))

  defp task_id(_fields), do: nil

  defp field(%{} = fields, key), do: fields[key]
  defp field(_fields, _key), do: nil

  defp name(text) when is_binary(text), do: text |> String.trim() |> String.downcase()
  defp name(_text), do: ""

  defp text(call) do
    for %{"content" => %{"text" => text}} when is_binary(text) <- List.wrap(call["content"]),
        into: "",
        do: text <> "\n"
  end
end
