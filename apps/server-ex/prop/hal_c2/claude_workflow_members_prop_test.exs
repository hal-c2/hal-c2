defmodule HalC2.ClaudeWorkflowMembersPropTest do
  @moduledoc """
  The agents of a Claude workflow (`HalC2.Claude.WorkflowMembers`), each followed in the
  transcript Claude keeps of it (`HalC2.Claude.FileTail.lines/1`) with what the runtime
  writes threads with. Their transcripts are written in whole lines and halves of them,
  some longer than one read takes, are rewritten in place and replaced; members end, run
  again and are settled, and the workflow ends, in any order with the looks.

  The promise: after a look a member's thread shows what every whole line so far says,
  each once, in the order they were written, a call with its result. A transcript written
  anew adds only what the thread did not show. A member's end shows once it is settled,
  after what its transcript said last, and a call left open is then interrupted, never
  running. A member that runs again is the same one, its thread going on.

  The workflow's own subagent records the same of each: it reads as ended from the moment
  Claude says so, at the time Claude gave, and as started only once it ran. It names the
  effort and speed of the latest reply read, and none of an earlier try's.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Claude.{FileTail, ThreadRuntime, WorkflowMembers}
  alias HalC2.Orchestration.NativeSubagent
  alias HalC2.{Store, Streams, StreamState}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @thread "t-workflow"
  @members [0, 1]

  property "a workflow member's thread follows its transcript",
    numtests: HalC2.Prop.numtests(150),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start()
            {history, state, result} = run_commands(__MODULE__, cmds)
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

  defp start do
    home = HalC2.Prop.scratch_home("claude-workflow-members")
    projects = Path.join(home, "projects")
    dir = Path.join([projects, "-work", "session-1", "subagents", "workflows", "wf-1"])
    File.mkdir_p!(dir)
    Process.put(:dir, dir)

    HalC2.Prop.start_services([{Store, path: Store.home_path()}, Streams])
    selection = %{"instanceId" => "claudeAgent", "model" => "claude-opus-4-6"}
    thread = %{"s" => %{"modelSelection" => selection}}
    {:ok, _} = Streams.commit(@thread, :thread, [{"thread", @thread, thread}])

    ids = %{
      thread: @thread,
      run: "r1",
      root_node: "node:root:r1",
      provider_thread: nil,
      driver: "claudeAgent"
    }

    sub = NativeSubagent.start(ids, "flow-1", %{"prompt" => "Review", "title" => "review"})
    launch = %{"transcriptDir" => dir}
    flow = ids |> WorkflowMembers.new(sub) |> WorkflowMembers.launched(launch, projects)
    Process.put(:flow, flow)
  end

  # --- model ----------------------------------------------------------------------

  # over: whether the workflow ended. n: the last entry's number. Of each member:
  # file: the entries of the whole lines in its transcript; part: the entry half written
  # after them; read: how many of them were read; anew: how the file was written anew
  # since, if it was; shown: what its thread shows, as {entry, status}, in order; said:
  # what it said last; status: the subagent's; ended: how it ended, until it runs again;
  # done: whether its thread shows that; ran: the number of the latest reply read, whose
  # line says what it ran on; ended_at: when it ended, as Claude said.
  def initial_state, do: %{over: false, n: 0, members: %{}}

  @member %{
    file: [],
    part: nil,
    read: 0,
    anew: false,
    attempt: 1,
    shown: [],
    said: nil,
    status: "running",
    ended: nil,
    done: false,
    ran: nil,
    ended_at: nil
  }

  def command(%{members: members} = state) do
    unborn = @members -- Map.keys(members)
    born = Map.keys(members)

    frequency(
      if(unborn != [] and not state.over,
        do: [{8, {:call, __MODULE__, :begins, [oneof(unborn)]}}],
        else: []
      ) ++
        if(born == [],
          do: [],
          else: [
            {10, writes(state, oneof(born))},
            {8, {:call, __MODULE__, :look, []}},
            {2, let(i <- oneof(born), do: {:call, __MODULE__, :rewrite, rewrite(state, i)})},
            {2, {:call, __MODULE__, :ends, [oneof(born), oneof(["completed", "failed"])]}},
            {1, {:call, __MODULE__, :late, [oneof(born), oneof([0, 1])]}},
            {2, {:call, __MODULE__, :again, [oneof(born)]}},
            {3, {:call, __MODULE__, :settle, [oneof(born), frequency([{5, 0}, {1, 1}])]}},
            {1, {:call, __MODULE__, :workflow_ends, [oneof(["completed", "cancelled"])]}}
          ]
        )
    )
  end

  # A member's half line is finished, then lines are added, the last perhaps half.
  defp writes(state, member) do
    let i <- member do
      m = state.members[i]

      let {entries, half?} <- {entries(state, m), boolean()} do
        {entries, part} =
          if half? and entries != [],
            do: {Enum.drop(entries, -1), List.last(entries)},
            else: {entries, nil}

        {:call, __MODULE__, :write, [i, m.part, entries, part]}
      end
    end
  end

  # What Claude kept of the transcript, or something else.
  defp rewrite(state, i) do
    m = state.members[i]
    kept = let(k <- integer(0, length(m.file)), do: Enum.take(m.file, k))
    [i, oneof([kept, entries(state, m)]), oneof([:truncated, :replaced])]
  end

  defp entries(state, m) do
    calls = for {n, :call} <- m.file, do: n

    let kinds <- resize(4, list(kind(calls))) do
      for {kind, at} <- Enum.with_index(kinds, 1), do: {state.n + at, kind}
    end
  end

  defp kind(calls) do
    frequency(
      [
        {3, :thinks},
        {4, {:says, 10}},
        {1, {:says, 300_000}},
        # Longer than a line may be: passed over.
        {1, {:says, FileTail.longest() + 1}},
        {5, :call},
        {2, oneof([:prompt, :meta, :signed, :noise])}
      ] ++ if(calls == [], do: [], else: [{6, {:result, oneof(calls)}}])
    )
  end

  def precondition(state, {:call, _, :begins, [i]}),
    do: not state.over and not is_map_key(state.members, i)

  # Only a file shorter than what was read tells that it was written again in place, and
  # one made by a second replacement could have the first one's inode.
  def precondition(state, {:call, _, :rewrite, [i, entries, how]}) do
    case state.members[i] do
      %{anew: false} = m ->
        fresh?(state, m, entries) and
          (how == :replaced or size(entries) < size(Enum.take(m.file, m.read)))

      _ ->
        false
    end
  end

  def precondition(state, {:call, _, :write, [i, part, entries, half]}) do
    case state.members[i] do
      %{part: ^part, anew: anew} = m when anew != :truncated ->
        fresh?(state, m, entries ++ List.wrap(half))

      _ ->
        false
    end
  end

  def precondition(state, {:call, _, :workflow_ends, _}),
    do: not state.over and state.members != %{}

  def precondition(state, {:call, _, :look, []}), do: state.members != %{}

  def precondition(state, {:call, _, :settle, [i, _]}), do: is_map_key(state.members, i)

  def precondition(state, {:call, _, _, [i | _]}),
    do: not state.over and is_map_key(state.members, i)

  # Each entry is written once, but for those the file had.
  defp fresh?(state, m, entries), do: Enum.all?(entries, &(&1 in m.file or elem(&1, 0) > state.n))

  def next_state(state, _res, {:call, _, :begins, [i]}), do: put_in(state.members[i], @member)

  def next_state(state, _res, {:call, _, :write, [i, part, entries, half]}) do
    state
    |> numbered(entries ++ List.wrap(half))
    |> update_in([:members, i], &%{&1 | file: &1.file ++ List.wrap(part) ++ entries, part: half})
  end

  def next_state(state, _res, {:call, _, :rewrite, [i, entries, how]}) do
    state
    |> numbered(entries)
    |> update_in([:members, i], fn m ->
      # One not read yet has nothing to be new to.
      %{m | file: entries, part: nil, read: 0, anew: if(m.read > 0, do: how, else: m.anew)}
    end)
  end

  def next_state(state, _res, {:call, _, :look, []}),
    do: update_in(state.members, &Map.new(&1, fn {i, m} -> {i, looked(m)} end))

  def next_state(state, _res, {:call, _, :ends, [i, status]}),
    do:
      update_in(
        state.members[i],
        &if(&1.ended, do: &1, else: %{&1 | ended: status, ended_at: at(&1.attempt)})
      )

  def next_state(state, _res, {:call, _, :late, _}), do: state

  def next_state(state, _res, {:call, _, :again, [i]}) do
    update_in(state.members[i], fn m ->
      m = if m.done, do: %{m | said: nil}, else: m |> looked() |> cut()

      %{
        m
        | attempt: m.attempt + 1,
          status: "running",
          ended: nil,
          done: false,
          ran: nil,
          ended_at: nil
      }
    end)
  end

  def next_state(state, _res, {:call, _, :settle, [i, 0]}) do
    update_in(state.members[i], fn
      %{ended: ended, done: false} = m when ended != nil ->
        m = m |> looked() |> cut()
        %{m | status: ended, done: true}

      m ->
        m
    end)
  end

  # The end of an earlier try.
  def next_state(state, _res, {:call, _, :settle, _}), do: state

  def next_state(state, _res, {:call, _, :workflow_ends, [status]}) do
    ended = &if(&1.ended, do: &1, else: %{&1 | ended: status, ended_at: :then})
    members = Map.new(state.members, fn {i, m} -> {i, ended.(m)} end)
    %{state | over: true, members: members}
  end

  defp numbered(state, entries),
    do: %{state | n: Enum.max([state.n | Enum.map(entries, &elem(&1, 0))])}

  defp looked(%{done: true} = m), do: m

  defp looked(m) do
    m = m.file |> Enum.drop(m.read) |> Enum.reduce(m, &shows/2)
    %{m | read: length(m.file), anew: false}
  end

  defp shows({_, kind}, m) when kind in [:prompt, :meta, :noise], do: m
  defp shows({n, :signed}, m), do: %{m | ran: n}

  defp shows({n, {:says, size}} = entry, m) do
    if size > FileTail.longest(),
      do: m,
      else: %{shown(m, entry, "completed") | said: entry, ran: n}
  end

  defp shows({n, :thinks} = entry, m), do: %{shown(m, entry, "completed") | ran: n}
  defp shows({n, :call} = entry, m), do: %{shown(m, entry, "running") | ran: n}

  defp shows({_, {:result, n}}, m) do
    call = {n, :call}
    ended = &if(&1 == {call, "running"}, do: {call, "completed"}, else: &1)
    %{m | shown: Enum.map(m.shown, ended)}
  end

  defp shown(m, entry, status) do
    if List.keymember?(m.shown, entry, 0),
      do: m,
      else: %{m | shown: m.shown ++ [{entry, status}]}
  end

  defp cut(m) do
    cut = fn {entry, status} ->
      {entry, if(status == "running", do: "interrupted", else: status)}
    end

    %{m | shown: Enum.map(m.shown, cut)}
  end

  def postcondition(state, {:call, _, fun, _} = call, {answer, seen}) do
    after_it = next_state(state, nil, call)

    expected =
      for {i, m} <- after_it.members, into: %{} do
        shown = for {{n, kind}, status} <- m.shown, do: {name(n, kind), status}
        result = if m.done and m.said, do: text(m.said)
        started = if m.attempt == 1, do: 1, else: 2

        record =
          [m.ended || "running", m.attempt, started, m.ended_at, m.ran && "e#{m.ran}", speed(m)]

        {i, %{status: m.status, result: result, shown: shown, record: record}}
      end

    seen == expected and answers?(fun, state, after_it, answer)
  end

  # Every third reply names no speed.
  defp speed(%{ran: n}), do: if(n && rem(n, 3) != 0, do: "s#{n}")

  # Whose settling is asked for: those that ended just now.
  defp answers?(fun, state, after_it, answer)
       when fun in [:ends, :again, :late, :workflow_ends] do
    now = for {i, m} <- after_it.members, m.ended != state.members[i].ended, m.ended, do: {i, m}
    Enum.sort(answer) == for({i, m} <- now, do: {i, m.attempt})
  end

  defp answers?(_fun, _state, _after_it, _answer), do: true

  # --- the transcript's lines -----------------------------------------------------------

  defp size(entries), do: entries |> Enum.map(&byte_size(line(&1))) |> Enum.sum()

  defp line({n, kind} = entry) do
    message = fn role, content ->
      message = %{"role" => role, "content" => content}

      if role == "assistant" do
        message =
          Map.merge(message, %{"id" => "m#{n}", "usage" => %{"speed" => speed(%{ran: n})}})

        %{"type" => role, "uuid" => "u#{n}", "effort" => "e#{n}", "message" => message}
      else
        %{"type" => role, "uuid" => "u#{n}", "message" => message}
      end
    end

    line =
      case kind do
        :thinks ->
          message.("assistant", [%{"type" => "thinking", "thinking" => text(entry)}])

        {:says, size} ->
          text = text(entry) <> String.duplicate(".", size)
          message.("assistant", [%{"type" => "text", "text" => text}])

        :call ->
          use = %{"type" => "tool_use", "id" => "c#{n}", "name" => "Bash"}
          message.("assistant", [Map.put(use, "input", %{"command" => "make"})])

        {:result, call} ->
          result = %{"type" => "tool_result", "tool_use_id" => "c#{call}", "content" => "ok"}
          message.("user", [result])

        :prompt ->
          message.("user", "Do it")

        :meta ->
          "assistant"
          |> message.([%{"type" => "text", "text" => "not for the reader"}])
          |> Map.put("isMeta", true)

        :signed ->
          message.("assistant", [%{"type" => "thinking", "thinking" => "", "signature" => "s"}])

        :noise ->
          nil
      end

    if(line, do: JSON.encode!(line), else: "{not json") <> "\n"
  end

  defp text({n, _}), do: "é#{n}é"

  # The entry's own name, as its thread has it.
  defp name(n, :call), do: {"command_execution", "c#{n}", nil}
  defp name(n, :thinks), do: {"reasoning", "u#{n}:0", "é#{n}é"}
  defp name(n, {:says, _}), do: {"assistant_message", "u#{n}:0", "é#{n}é"}

  # --- the real thing -------------------------------------------------------------------

  def begins(i), do: hear(%{"index" => i, "state" => "start", "startedAt" => 1})
  def ends(i, "completed"), do: hear(ending(i, "done"))
  def ends(i, "failed"), do: hear(ending(i, "error"))

  defp ending(i, state),
    do: %{"index" => i, "state" => state, "lastProgressAt" => at(attempt(i))}

  # When try `attempt` got as far as it did.
  defp at(attempt), do: 1_000_000 + attempt

  # A report from before it ran, of this try or the one before.
  def late(i, back),
    do: hear(%{"index" => i, "state" => "queued", "attempt" => attempt(i) - back})

  def again(i),
    do: hear(%{"index" => i, "state" => "start", "startedAt" => 2, "attempt" => attempt(i) + 1})

  def look, do: put(WorkflowMembers.look(flow(), writer()))

  def settle(i, back),
    do: put(WorkflowMembers.settle(flow(), i, attempt(i) - back, writer()))

  def workflow_ends(status) do
    {flow, ending} = WorkflowMembers.ended(flow(), status)
    put(flow, ending)
  end

  def write(i, part, entries, half) do
    # The other half of what was there, whole lines, and the first half of the last.
    rest = if part, do: part |> line() |> halves() |> elem(1), else: ""
    first = if half, do: half |> line() |> halves() |> elem(0), else: ""
    File.write!(file(i), [rest, Enum.map(entries, &line/1), first], [:append])
    {nil, seen()}
  end

  def rewrite(i, entries, :truncated) do
    File.write!(file(i), Enum.map(entries, &line/1))
    {nil, seen()}
  end

  def rewrite(i, entries, :replaced) do
    File.write!(file(i) <> ".new", Enum.map(entries, &line/1))
    File.rename!(file(i) <> ".new", file(i))
    {nil, seen()}
  end

  defp halves(line), do: String.split_at(line, div(String.length(line), 2))

  defp hear(entry) do
    entry =
      Map.merge(
        %{
          "type" => "workflow_agent",
          "label" => "agent #{entry["index"]}",
          "agentId" => "a#{entry["index"]}"
        },
        entry
      )

    report = %{"workflow_progress" => [entry]}
    {flow, ended} = WorkflowMembers.heard(flow(), report, writer())
    put(flow, ended)
  end

  defp put(flow, answer \\ nil) do
    Process.put(:flow, flow)
    {answer, seen()}
  end

  defp flow, do: Process.get(:flow)
  defp writer, do: ThreadRuntime.member_writer()
  defp attempt(i), do: flow().members[i].attempt
  defp file(i), do: Path.join(Process.get(:dir), "agent-a#{i}.jsonl")

  # Each member as the threads show it.
  defp seen do
    flow = flow()
    subagents = StreamState.get(Streams.state(flow.ids.thread), "subagent")
    own = StreamState.fetch(Streams.state(@thread), "subagent", flow.sub.id)
    record = Map.new(get_in(own, ["workflow", "agents"]) || [], &{&1["index"], &1})

    for {i, %{sub: sub}} <- flow.members, into: %{} do
      items =
        sub.child
        |> Streams.state()
        |> StreamState.list("turn-item")
        |> Enum.sort_by(& &1["ordinal"])

      shown =
        for %{"type" => type} = item when type != "user_message" <- items do
          {{type, item["nativeItemRef"]["nativeId"], first(item["text"])}, item["status"]}
        end

      %{"status" => status, "result" => result} = subagents[sub.id]
      agent = record[i]
      # One the workflow's end took with it ended then, whenever that was.
      ended_at = if at = agent["completedAt"], do: if(at < 2_000_000, do: at, else: :then)

      record =
        [agent["state"], agent["attempt"], agent["startedAt"], ended_at] ++
          [agent["effort"], agent["speed"]]

      {i, %{status: status, result: first(result), shown: shown, record: record}}
    end
  end

  defp first(nil), do: nil
  defp first(text), do: text |> String.split(".", parts: 2) |> hd()
end
