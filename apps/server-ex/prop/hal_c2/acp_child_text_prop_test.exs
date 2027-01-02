defmodule HalC2.AcpChildTextPropTest do
  @moduledoc """
  A state machine over what an ACP agent's subagents say (hal-c2#4285), in the runtime
  itself (`HalC2.Acp.ThreadRuntime`) with the agent's messages handed to it: two background
  subagents stream chunks of messages and thoughts, with and without ids, call tools, have a
  message replaced and end, while the runtime flushes, saves itself with what it has read of
  the agent's output (`HalC2.Subprocess.Durable`), is killed and started from that save with
  the rest of the output read again, hands over to the next MC, or stops:

  - a message shows from its first chunk, and always as the start of what was streamed;
  - its later chunks write nothing by themselves, and leave the runtime with a flush due;
  - it is stored whole once the runtime flushes, saves, hands over or stops, or its subagent
    starts a tool call or ends, and after a restart once the output is read again;
  - a subagent's end, whatever its status, is stored after all it said before it;
  - an edit it makes shows the diff of every file its call last said it changes, also when the
    report that ends it names none, and after a restart: never the text the tool said;
  - a tool's output is what its call last said it is, or nothing once the call took it back,
    and a tool that its subagent's stop cut short stays so, whatever is said of it later;
  - text that a message was replaced with stays;
  - what it thinks is stored by the same rules, apart from what it says, and is never its
    answer.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Acp.ThreadRuntime
  alias HalC2.Orchestration.{NativeSubagent, Recovery}
  alias HalC2.StreamState
  alias HalC2.Subprocess.Durable

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @thread "t1"
  @root "ses_root"
  @subagents [1, 2]
  @ends ~w(completed failed interrupted)

  property "what a subagent streams is stored whole, and before its end",
    numtests: HalC2.Prop.numtests(150),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start()
            {history, state, result} = run_commands(__MODULE__, cmds)
            if pid = Process.get(:runtime), do: kill(pid)
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model ----------------------------------------------------------------------

  # said and thought: subagent -> its messages and its thoughts, oldest first, as
  # `{key, text}`; stretch: subagent -> the
  # tool calls it made, which part the messages without an id; replaced: the messages whose
  # text was replaced, which stream no more; edits: {subagent, call} -> the files its diff
  # shows, and its status once reported; tools: {subagent, call} -> what the tool printed and
  # its status; ended: subagent -> its status; up: whether the
  # runtime still runs.
  def initial_state,
    do: %{
      edits: %{},
      tools: %{},
      said: Map.new(@subagents, &{&1, []}),
      thought: Map.new(@subagents, &{&1, []}),
      stretch: Map.new(@subagents, &{&1, 0}),
      replaced: MapSet.new(),
      ended: %{},
      up: true
    }

  def command(%{up: false}), do: {:call, __MODULE__, :stored, []}

  def command(_state) do
    n = oneof(@subagents)

    frequency([
      {12, {:call, __MODULE__, :chunk, [n, oneof([nil, "m1", "m2"]), text()]}},
      {6, {:call, __MODULE__, :think, [n, oneof([nil, "m1", "m2"]), text()]}},
      {2, {:call, __MODULE__, :tool, [n, oneof(["c1", "c2"])]}},
      {2, {:call, __MODULE__, :edit, [n, oneof(["e1", "e2"]), files()]}},
      {2, {:call, __MODULE__, :edited, [n, oneof(["e1", "e2"]), oneof(~w(completed failed)a)]}},
      {4,
       {:call, __MODULE__, :prints,
        [n, oneof(["p1", "p2"]), oneof([nil, "1", "1\n2"]), oneof(~w(in_progress completed)a)]}},
      {2, {:call, __MODULE__, :flush, []}},
      {2, {:call, __MODULE__, :save, [boolean()]}},
      {1, {:call, __MODULE__, :crash, []}},
      {1, {:call, __MODULE__, :hand_over, []}},
      {1, {:call, __MODULE__, :replace, [n, oneof(["m1", "m2"]), text()]}},
      {2, {:call, __MODULE__, :ends, [n, oneof(@ends)]}},
      {1, {:call, __MODULE__, :stop, [boolean()]}}
    ])
  end

  # A call without a file named has only words.
  defp files, do: oneof([[], ["a.txt"], ["a.txt", "b\n+++ b/c.txt"], ["b.txt", "a.txt"]])

  defp text, do: oneof(["word ", "a", "é", "\n\n", "end."])

  def precondition(state, {:call, _, :stored, []}), do: not state.up

  def precondition(state, {:call, _, :chunk, [n, id, _]}),
    do: state.up and {n, key(state, n, id)} not in state.replaced

  def precondition(state, {:call, _, :replace, [n, id, _]}),
    do: state.up and List.keymember?(state.said[n], id, 0)

  def precondition(state, {:call, _, :ends, [n, _]}),
    do: state.up and not is_map_key(state.ended, n)

  # How an edit told of after its subagent's end is shown is not promised here.
  def precondition(state, {:call, _, :edit, [n, _, _]}),
    do: state.up and not is_map_key(state.ended, n)

  def precondition(state, {:call, _, :edited, [n, call, _]}),
    do: state.up and is_map_key(state.edits, {n, call}) and not is_map_key(state.ended, n)

  # Nor is one that had ended by itself before its subagent did.
  def precondition(state, {:call, _, :prints, [n, call, _, _]}),
    do:
      state.up and
        (not is_map_key(state.ended, n) or match?({_, "interrupted"}, state.tools[{n, call}]))

  def precondition(state, _call), do: state.up

  def next_state(state, _result, {:call, _, :chunk, [n, id, text]}),
    do: update_in(state.said[n], &grown(&1, key(state, n, id), text))

  def next_state(state, _result, {:call, _, :think, [n, id, text]}),
    do: update_in(state.thought[n], &grown(&1, key(state, n, id), text))

  def next_state(state, _result, {:call, _, :tool, [n, _]}),
    do: update_in(state.stretch[n], &(&1 + 1))

  # A call told again without its files still shows those it named before.
  def next_state(state, _result, {:call, _, :edit, [n, call, files]}) do
    shown = if files == [], do: elem(state.edits[{n, call}] || {[], nil}, 0), else: files
    state = update_in(state.stretch[n], &(&1 + 1))
    put_in(state.edits[{n, call}], {shown, nil})
  end

  def next_state(state, _result, {:call, _, :edited, [n, call, status]}) do
    {files, _} = state.edits[{n, call}]
    put_in(state.edits[{n, call}], {files, to_string(status)})
  end

  def next_state(state, _result, {:call, _, :prints, [n, call, output, status]}) do
    known = state.tools[{n, call}]
    state = if known, do: state, else: update_in(state.stretch[n], &(&1 + 1))

    status =
      cond do
        is_map_key(state.ended, n) -> "interrupted"
        status == :completed -> "completed"
        true -> "running"
      end

    put_in(state.tools[{n, call}], {output || "", status})
  end

  def next_state(state, _result, {:call, _, :replace, [n, id, text]}) do
    state = update_in(state.said[n], &List.keyreplace(&1, id, 0, {id, text}))
    %{state | replaced: MapSet.put(state.replaced, {n, id})}
  end

  def next_state(state, _result, {:call, _, :ends, [n, status]}),
    do: state |> cut_off(n, status) |> put_in([:ended, n], status)

  # Stopping in a turn, the runtime leaves the end of its subagents to whoever stopped it
  # (`NativeSubagent.settle_children/2`), which has only what is stored by then.
  def next_state(state, _result, {:call, _, :stop, [true]}), do: %{state | up: false}

  # Between turns it ends those still running itself.
  def next_state(state, _result, {:call, _, :stop, [false]}) do
    left = @subagents -- Map.keys(state.ended)
    state = Enum.reduce(left, state, &cut_off(&2, &1, "interrupted"))
    ended = Map.merge(Map.new(@subagents, &{&1, "interrupted"}), state.ended)
    %{state | up: false, ended: ended}
  end

  def next_state(state, _result, _call), do: state

  # The tools a subagent left running end with it.
  defp cut_off(state, n, status) do
    tools =
      Map.new(state.tools, fn
        {{^n, call}, {output, "running"}} -> {{n, call}, {output, status}}
        tool -> tool
      end)

    %{state | tools: tools}
  end

  def postcondition(state, {:call, _, name, args} = call, seen) do
    before = state
    state = next_state(state, nil, call)

    whole =
      case {name, args} do
        {name, _} when name in [:chunk, :think, :edited] -> []
        {name, [n | _]} when name in [:tool, :edit, :prints, :replace, :ends] -> [n]
        _ -> @subagents
      end

    Enum.all?(@subagents, fn n ->
      shown?(seen.texts[n], Enum.map(state.said[n], &elem(&1, 1)), n in whole) and
        shown?(seen.thoughts[n], Enum.map(state.thought[n], &elem(&1, 1)), n in whole) and
        (state.said[n] != [] or seen.results[n] == nil)
    end) and
      Map.take(seen.statuses, Map.keys(state.ended)) == state.ended and
      Enum.all?(Map.drop(seen.statuses, Map.keys(state.ended)), &match?({_, "running"}, &1)) and
      edits?(Map.new(seen.edits), state.edits) and
      Map.new(seen.tools) == state.tools and
      ordered?(name, seen.changes) and gathered?(before, call, seen)
  end

  defp grown(items, key, text) do
    case List.keyfind(items, key, 0) do
      nil -> items ++ [{key, text}]
      {_, so_far} -> List.keyreplace(items, key, 0, {key, so_far <> text})
    end
  end

  defp edits?(seen, edits) do
    map_size(seen) == map_size(edits) and
      Enum.all?(edits, fn {call, {files, status}} ->
        match?({^files, _}, seen[call]) and status in [nil, elem(seen[call], 1)]
      end)
  end

  defp shown?(texts, said, true), do: texts == said

  defp shown?(texts, said, false),
    do:
      length(texts) == length(said) and
        Enum.all?(Enum.zip(texts, said), fn {text, whole} ->
          text != "" and String.starts_with?(whole, text)
        end)

  # Output read again after a crash starts the messages over, so only its end counts there.
  defp ordered?(:crash, _changes), do: true

  defp ordered?(_name, changes) do
    changes
    |> Enum.reduce_while(MapSet.new(), fn
      {:ended, n}, ended -> {:cont, MapSet.put(ended, n)}
      {:said, n}, ended -> if n in ended, do: {:halt, nil}, else: {:cont, ended}
    end) != nil
  end

  # A chunk that goes on with a message or a thought writes nothing, and leaves a flush due.
  defp gathered?(state, {:call, _, name, [n, id, _]}, seen) when name in [:chunk, :think] do
    items = if name == :chunk, do: state.said[n], else: state.thought[n]

    if List.keymember?(items, key(state, n, id), 0),
      do: seen.changes == [] and seen.due,
      else: {:said, n} in seen.changes
  end

  defp gathered?(_state, _call, _seen), do: true

  defp key(state, n, nil), do: "stretch-#{state.stretch[n]}"
  defp key(_state, _n, id), do: id

  # --- commands -------------------------------------------------------------------

  def chunk(n, id, text), do: stream(n, "agent_message_chunk", id, text)
  def think(n, id, text), do: stream(n, "agent_thought_chunk", id, text)

  defp stream(n, kind, id, text) do
    update(n, %{
      "sessionUpdate" => kind,
      "messageId" => id,
      "content" => %{"type" => "text", "text" => text}
    })
  end

  def tool(n, call) do
    update(n, %{
      "sessionUpdate" => "tool_call",
      "toolCallId" => call,
      "kind" => "execute",
      "status" => "completed",
      "rawInput" => %{"command" => "ls"}
    })
  end

  def edit(n, call, files) do
    update(n, %{
      "sessionUpdate" => "tool_call",
      "toolCallId" => call,
      "title" => "Edit",
      "kind" => "edit",
      "status" => "in_progress",
      "locations" => [%{"path" => "a.txt"}],
      "content" =>
        for(
          file <- files,
          do: %{"type" => "diff", "path" => file, "oldText" => "one\n", "newText" => "two\n"}
        )
    })
  end

  # How the edit ended, in the tool's own words, with none of the files it changed.
  def edited(n, call, status) do
    update(n, %{
      "sessionUpdate" => "tool_call_update",
      "toolCallId" => call,
      "status" => to_string(status),
      "content" => [
        %{"type" => "content", "content" => %{"type" => "text", "text" => "Applied."}}
      ]
    })
  end

  # All a tool printed so far; nil takes back what it did (`HalC2.Acp.Generation`).
  def prints(n, call, output, status) do
    content = %{"type" => "content", "content" => %{"type" => "text", "text" => output}}

    said =
      if output,
        do: %{"content" => [content]},
        else: %{:cleared => ["content"], "content" => []}

    update(
      n,
      Map.merge(said, %{
        "sessionUpdate" => "tool_call_update",
        "toolCallId" => call,
        "title" => call,
        "kind" => "other",
        "status" => to_string(status)
      })
    )
  end

  def ends(n, status), do: agent_says(report(n, %{"type" => "status", "status" => status}))

  def replace(n, id, text), do: agent_says({:replace, n, id, text})

  def flush do
    within(&handle(&1, :flush))
    seen()
  end

  # What the runtime was sent last is saved at once (`wrote`), other output a while later.
  def save(wrote?) do
    checkpoint = checkpoint(wrote?)
    within(&(&1 |> handle(checkpoint) |> handle(:durable_save)))
    seen()
  end

  # The MC killed, with no word: the next runtime starts from the last save and reads on from
  # there. What watches the turn goes with the MC, or it would end the turn for its runtime.
  def crash do
    HalC2.Prop.restart_service(HalC2.Orchestration.TurnWatch, fn ->
      kill(Process.get(:runtime))
    end)

    adopt()
    within(&handle(&1, :flush))
    seen()
  end

  # The MC stops and the next one takes the agent over.
  def hand_over do
    checkpoint = checkpoint(false)
    within(&handle(&1, checkpoint))
    Recovery.leaving(true)
    :ok = GenServer.stop(Process.get(:runtime), :shutdown)
    Recovery.leaving(false)
    # Whole already in what the stopped runtime left, before the next one runs.
    left = seen()
    adopt()
    left
  end

  def stop(in_turn?) do
    if not in_turn?, do: within(&%{&1 | turn: nil})
    :ok = GenServer.stop(Process.delete(:runtime), :shutdown)
    seen()
  end

  def stored, do: seen()

  # --- harness --------------------------------------------------------------------

  defp start do
    home = HalC2.Prop.scratch_home("acp-child-text")

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      HalC2.Subprocess.Durable,
      HalC2.Orchestration.TurnWatch,
      {Registry, keys: :unique, name: HalC2.Acp.Registry},
      {Registry, keys: :unique, name: HalC2.Plugins.Hooks}
    ])

    ids = %{
      thread: @thread,
      run: "r1",
      root_node: "node:root",
      provider_thread: nil,
      driver: "opencode"
    }

    subs =
      Map.new(@subagents, &{&1, NativeSubagent.start(ids, "call-#{&1}", %{"prompt" => "Go"})})

    subagents =
      for {n, sub} <- subs, into: %{} do
        {"call-#{n}",
         %{
           sub: sub,
           session: session(n),
           parent: @root,
           done: false,
           named: true,
           background: true,
           seq: n
         }}
      end

    # The agent's output so far, which a real one's program dir keeps.
    Process.put(:output, [])
    Process.put(:subs, Map.new(subs, fn {n, sub} -> {n, {sub.id, sub.child}} end))
    Process.put(:dir, Path.join(home, "program"))
    File.mkdir_p!(Process.get(:dir))
    run()
    checkpoint = checkpoint(true)

    within(fn state ->
      %{state | agent: "opencode", session_id: @root, subagents: subagents, turn: %{ids: ids}}
      |> handle(checkpoint)
    end)

    for {_, {_, child}} <- Process.get(:subs),
        do: :ok = HalC2.Streams.subscribe(child, self(), nil)

    :ok = HalC2.Streams.subscribe(@thread, self(), nil)
    seen()
  end

  defp run do
    {:ok, pid} = GenServer.start(ThreadRuntime, @thread)
    Process.put(:runtime, pid)
  end

  defp kill(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^ref, _, _, _} -> :ok
    after
      5_000 -> raise "the runtime outlived its kill"
    end
  end

  # A runtime that goes on from the last save, and reads the output after it again.
  defp adopt do
    snapshot =
      Process.get(:dir) |> Path.join("snapshot") |> File.read!() |> :erlang.binary_to_term()

    run()

    within(fn _new ->
      {:ok, state} = ThreadRuntime.code_change(nil, snapshot.state, nil)
      Durable.restored(state, :conn, nil, snapshot)
    end)

    for said <- Enum.drop(Process.get(:output), snapshot.offset), do: deliver(said)
  end

  defp update(n, update), do: agent_says(report(n, %{"type" => "update", "update" => update}))

  defp report(n, fields) do
    params = Map.merge(%{"childSessionId" => session(n), "parentSessionId" => @root}, fields)
    {:json_rpc, nil, {:notification, "opencode/session/child_update", params}}
  end

  defp agent_says(said) do
    Process.put(:output, Process.get(:output) ++ [said])
    due = deliver(said)
    Map.put(seen(), :due, due)
  end

  # Whether the runtime then has a flush due. The flush itself is a command's to make, so
  # its timer is taken back, before the runtime can hear it.
  defp deliver(said) do
    test = self()

    within(fn state ->
      state = take(%{state | flush_timer: nil}, said)
      send(test, {:due, state.flush_timer != nil})
      if state.flush_timer, do: Process.cancel_timer(state.flush_timer)
      receive do: (:flush -> :ok), after: (0 -> :ok)
      %{state | flush_timer: nil}
    end)

    receive do
      {:due, due} -> due
    after
      0 -> raise "the runtime never said whether a flush is due"
    end
  end

  defp take(state, {:replace, n, id, text}) do
    update_in(state.subagents["call-#{n}"].sub, fn sub ->
      native = "cursor-task-message:#{id}"
      NativeSubagent.item(sub, native, "assistant_message", "completed", %{"text" => text})
    end)
  end

  defp take(state, message), do: handle(state, message)

  defp handle(state, message) do
    {:noreply, state} = ThreadRuntime.handle_info(message, state)
    state
  end

  defp checkpoint(wrote?) do
    checkpoint = %{dir: Process.get(:dir), offset: length(Process.get(:output)), channel: nil}
    {:json_rpc, nil, {:checkpoint, Map.put(checkpoint, :wrote, wrote?)}}
  end

  # Runs `fun` on the runtime's state, in the runtime. One that raises there is the
  # command's failure, not a state left as it was.
  defp within(fun) do
    test = self()

    :sys.replace_state(Process.get(:runtime), fn state ->
      try do
        state = fun.(state)
        send(test, {:within, :ok})
        state
      catch
        kind, reason ->
          send(test, {:within, Exception.format(kind, reason, __STACKTRACE__)})
          state
      end
    end)

    receive do
      {:within, :ok} -> :ok
      {:within, failure} -> raise failure
    after
      0 -> raise "the runtime did not run the command"
    end
  end

  # What the threads hold, and what changed in them since the last look, in order.
  defp seen do
    subs = Process.get(:subs)
    parent = HalC2.Streams.state(@thread)

    %{
      texts: Map.new(subs, fn {n, {_, child}} -> {n, texts(child, "assistant_message")} end),
      thoughts: Map.new(subs, fn {n, {_, child}} -> {n, texts(child, "reasoning")} end),
      results:
        Map.new(subs, fn {n, {id, _}} ->
          {n, StreamState.fetch(parent, "subagent", id)["result"]}
        end),
      statuses:
        Map.new(subs, fn {n, {id, _}} ->
          {n, StreamState.fetch(parent, "subagent", id)["status"]}
        end),
      edits: for({n, {_, child}} <- subs, edit <- edits(n, child), do: edit),
      tools:
        for(
          {n, {_, child}} <- subs,
          %{"type" => "dynamic_tool"} = tool <-
            StreamState.list(HalC2.Streams.state(child), "turn-item"),
          do: {{n, tool["toolName"]}, {tool["output"], tool["status"]}}
        ),
      changes: changes(subs)
    }
  end

  # Each edit's files, read from its diff as a client does, and its status.
  defp edits(n, child) do
    for %{"type" => "file_change"} = item <-
          StreamState.list(HalC2.Streams.state(child), "turn-item") do
      call = Enum.find(["e1", "e2"], &String.contains?(item["id"], &1))
      {{n, call}, {files(item["diffStr"] || ""), item["status"]}}
    end
  end

  defp files(diff) do
    for "+++ " <> name <- String.split(diff, "\n"),
        do:
          name
          |> String.trim("\"")
          |> String.replace_prefix("b/", "")
          |> String.replace("\\n", "\n")
  end

  defp texts(child, type) do
    HalC2.Streams.state(child)
    |> StreamState.list("turn-item")
    |> Enum.filter(&(&1["type"] == type))
    |> Enum.sort_by(& &1["ordinal"])
    |> Enum.map(& &1["text"])
  end

  defp changes(subs) do
    receive do
      {:hal_c2_stream, stream, {:events, events}} ->
        Enum.flat_map(events, &change(stream, &1, subs)) ++ changes(subs)

      {:hal_c2_stream, _stream, _other} ->
        changes(subs)
    after
      0 -> []
    end
  end

  defp change(@thread, %{kind: "subagent", entity: id, patch: %{"s" => %{"status" => _}}}, subs),
    do: for({n, {^id, _}} <- subs, do: {:ended, n})

  defp change(@thread, _event, _subs), do: []

  defp change(stream, %{kind: "message"}, subs),
    do: for({n, {_, ^stream}} <- subs, do: {:said, n})

  defp change(stream, %{kind: "turn-item", entity: id}, subs) do
    for {n, {_, ^stream}} <- subs, String.contains?(id, "cursor-task-thought:"), do: {:said, n}
  end

  defp change(_stream, _event, _subs), do: []

  defp session(n), do: "ses_child#{n}"
end
