defmodule HalC2.CodexAllowancesPropTest do
  @moduledoc """
  A state machine over what a user always allowed in one Codex thread's session
  (`HalC2.Codex.Allowances` in `HalC2.Codex.ThreadRuntime`): turns in different access modes,
  requests of each kind from the thread and from a subagent's, the user's answers and those
  of the agent that delegated the thread, the thread's mode set in a turn and between turns,
  to another, back again or to the one it has, and a session that ends between turns.

  The promise: a request is accepted without the user exactly when they themselves always
  allowed its kind, for the thread that asks, in answer to a request asked since the mode was
  last set, in the mode of the turn, and neither was the mode set nor did the session end
  since. All others are shown to the user.

  Codex has a memory of its own: what it is told to accept for the session it does not ask
  about again, in any mode, until its session ends. So it is told that only by the user, and
  only of a request the MC cannot remember the kind of; every other one is accepted once.

  A request for extra permissions is always shown to the user. Accepted, however long for and
  by whoever, it grants the access it asked for until the turn that asked ends; declined, it
  grants none. No turn has access that was not granted in it. Its approval offers nothing for
  longer than the turn, so an agent that answers it for the session is refused, and the
  request stays open.

  Turns run on the fake app-server in `test/support/fake_codex.py`, which keeps that memory
  (`fake_codex_approvals.py`): one saying "wait" stays open until stopped, and "test/ask" has
  it ask for an approval, or not when it remembers.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.JsonRpc.Connection
  alias HalC2.{Orchestration, StreamState}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @tid "codex-thread"
  @fake_codex Path.expand("../../test/support/fake_codex.py", __DIR__)
  @wait_ms 10_000
  @ended ~w(completed failed interrupted cancelled)
  @modes ~w(approval-required auto-accept-edits)
  # Two of each command, file and host, so the same one comes again and so does another.
  @names ~w(a b)
  @wider [:network, :unknown_field, :terminal_input]
  @asks [:command, :file_change, :old_command, :old_patch, :permissions | @wider]
  @parent "parent-thread"

  setup_all do
    HalC2.Prop.trap_real_clis(codex_command: ["python3", "-u", @fake_codex])
  end

  property "a request is accepted unasked exactly when the user always allowed its kind",
    numtests: HalC2.Prop.numtests(25),
    max_size: 25 do
    forall cmds <- more_commands(2, commands(__MODULE__)) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start()
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()
            HalC2.Prop.restore_env()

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
    home = HalC2.Prop.scratch_home("codex-allowances")
    work = Path.join(home, "work")
    File.mkdir_p!(work)
    File.mkdir_p!(Path.join(home, "codex"))
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    HalC2.Prop.put_env(:codex_command, ["python3", "-u", @fake_codex])
    HalC2.Prop.put_system_env("CODEX_HOME", Path.join(home, "codex"))
    HalC2.Prop.put_system_env("FAKE_CODEX_LOG", Path.join(home, "codex-requests.log"))
    Process.put(:log, Path.join(home, "codex-requests.log"))

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      HalC2.Orchestration.TurnWatch,
      HalC2.Mcp,
      {Registry, keys: :unique, name: HalC2.Codex.Registry},
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Claude.Registry},
        id: :claude_registry
      ),
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Acp.Registry},
        id: :acp_registry
      ),
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Pi.Registry},
        id: :pi_registry
      ),
      {DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one},
      HalC2.Settings
    ])

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)

    for {id, mode} <- [{@tid, hd(@modes)}, {@parent, "full-access"}] do
      {:ok, _} =
        Orchestration.dispatch(%{
          "type" => "thread.create",
          "threadId" => id,
          "projectId" => "project-1",
          "title" => "Codex",
          "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
          "runtimeMode" => mode,
          "interactionMode" => "default",
          "worktreePath" => work
        })
    end

    # The parent delegated the thread, and its agent runs.
    lineage = %{"relationshipToParent" => "subagent", "parentThreadId" => @parent}

    {:ok, _} =
      HalC2.Streams.commit(@tid, :thread, [{"thread", @tid, %{"s" => %{"lineage" => lineage}}}])

    run = %{"id" => "run:parent", "threadId" => @parent, "ordinal" => 1, "status" => "running"}
    {:ok, _} = HalC2.Streams.commit(@parent, :thread, [{"run", "run:parent", %{"s" => run}}])

    # The parent's tool finds the thread by its sidebar row, which a stream writes a
    # moment after its events: an agent takes longer than that to ask, a command here not.
    for id <- [@tid, @parent], do: :ok = HalC2.Streams.flush_shell(id)
  end

  # --- model ---------------------------------------------------------------------

  # n: the commands run so far, which number turns and requests. mode: the thread's access
  # mode. turn: the running turn's, or nil. open: the requests waiting on an answer, each
  # with whether the mode was set since it was asked. codex: what Codex itself remembers.
  # once: every request ever answered for the session, by the user or an agent, which are
  # asked again the most: an allowance that outlives its end shows on no other.
  # granted: the extra access given in the running turn, by who asked and for what.
  def initial_state do
    %{
      n: 0,
      mode: hd(@modes),
      turn: nil,
      allowed: [],
      open: [],
      codex: [],
      once: [],
      granted: []
    }
  end

  def command(%{turn: nil} = state) do
    n = state.n + 1

    frequency([
      {6, {:call, __MODULE__, :turn, [n]}},
      {if(state.allowed == [], do: 1, else: 4), {:call, __MODULE__, :move, [n, moves(state)]}},
      # A session's end shows only on what it ends.
      {if(state.allowed == [] and state.codex == [], do: 1, else: 6),
       {:call, __MODULE__, :end_session, [n, oneof([:released, :exited])]}}
    ])
  end

  def command(state) do
    n = state.n + 1

    frequency(
      [
        {6,
         {:call, __MODULE__, :ask,
          [n, {elements(@asks), elements([:thread, :subagent]), elements(@names)}]}},
        {if(state.allowed == [] and state.open == [], do: 1, else: 3),
         {:call, __MODULE__, :move, [n, moves(state)]}},
        {2, {:call, __MODULE__, :stop, [n]}},
        {if(:permissions in Enum.map(state.once, &elem(&1, 0)), do: 3, else: 1),
         {:call, __MODULE__, :granted, [n]}}
      ] ++
        for(
          ask <- state.once,
          do: {6, {:call, __MODULE__, :ask, [n, ask]}}
        ) ++
        for {id, ask, _set?} <- state.open do
          {if(elem(ask, 0) == :permissions, do: 12, else: 4),
           {:call, __MODULE__, :answer,
            [
              n,
              id,
              frequency([
                {4, {oneof(~w(acceptForSession acceptAlways)), :user}},
                {2, {"acceptForSession", :parent}},
                {1, {oneof(~w(accept decline)), oneof([:user, :parent])}}
              ])
            ]}}
        end
    )
  end

  # The modes the thread is set to, one after the other: away and back is the round trip.
  defp moves(state) do
    away = hd(@modes -- [state.mode])
    oneof([[away], [away, state.mode], [state.mode]])
  end

  def precondition(state, {:call, _, name, [n | args]}) do
    n == state.n + 1 and
      case {name, args} do
        {name, _} when name in [:turn, :end_session] -> state.turn == nil
        {:move, _} -> true
        {:answer, [id, _]} -> state.turn != nil and List.keymember?(state.open, id, 0)
        _ -> state.turn != nil
      end
  end

  def next_state(state, _result, {:call, _, name, [n | args]}),
    do: moved(%{state | n: n}, name, n, args)

  defp moved(state, :turn, _n, []), do: %{state | turn: state.mode, granted: []}
  defp moved(state, :granted, _n, []), do: state
  defp moved(state, :end_session, _n, _), do: %{state | allowed: [], codex: []}

  defp moved(state, :move, _n, [modes]) do
    open = for {id, ask, _set?} <- state.open, do: {id, ask, true}
    %{state | mode: List.last(modes), allowed: [], open: open}
  end

  defp moved(state, :stop, _n, []), do: %{state | turn: nil, open: []}

  defp moved(state, :ask, n, [ask]) do
    if remembered(ask) in state.codex or kind(ask) in state.allowed,
      do: state,
      else: %{state | open: [{n, ask, false} | state.open]}
  end

  defp moved(state, :answer, _n, [id, {decision, by}]) do
    {{_, ask, set?}, open} = List.keytake(state.open, id, 0)

    if refused?(ask, decision, by),
      do: state,
      else: answered(%{state | open: open}, ask, set?, decision, by)
  end

  defp answered(state, ask, set?, decision, by) do
    kind = kind(ask)

    state =
      if match?({:permissions, _, _}, ask) and decision != "decline",
        do: %{state | granted: Enum.uniq([ask | state.granted])},
        else: state

    if decision in ~w(acceptForSession acceptAlways) do
      state = %{state | once: Enum.uniq([ask | state.once])}

      cond do
        by == :parent -> state
        kind == nil -> %{state | codex: List.wrap(remembered(ask)) ++ state.codex}
        set? or state.mode != state.turn -> state
        true -> %{state | allowed: [kind | state.allowed]}
      end
    else
      state
    end
  end

  # An agent answers only with what the approval offers.
  defp refused?({:permissions, _, _}, "acceptForSession", :parent), do: true
  defp refused?(_ask, _decision, _by), do: false

  defp kind({ask, _from, _name}) when ask in [:permissions | @wider], do: nil
  defp kind({ask, from, _name}) when ask in [:command, :old_command], do: {from, :command}
  defp kind({ask, from, _name}) when ask in [:file_change, :old_patch], do: {from, :file_change}

  # What Codex would remember the request by, or nil for one it asks every time.
  defp remembered({ask, _from, _name}) when ask in [:permissions, :terminal_input], do: nil
  defp remembered(ask), do: ask

  def postcondition(state, {:call, _, :ask, [_n, ask]}, seen) do
    cond do
      remembered(ask) in state.codex -> seen == :remembered
      kind(ask) in state.allowed -> seen == {:accepted, accept(ask)}
      true -> seen == :asked
    end
  end

  def postcondition(state, {:call, _, :answer, [_n, id, {decision, by}]}, seen) do
    {_, ask, _set?} = List.keyfind(state.open, id, 0)

    if refused?(ask, decision, by),
      do: seen == {:refused, nil, "pending"},
      else: seen == {:ok, told(ask, decision, by), "resolved"}
  end

  def postcondition(state, {:call, _, :granted, [_n]}, seen) do
    of = fn from -> for {_, ^from, name} <- state.granted, do: name end
    seen == %{thread: Enum.sort(of.(:thread)), subagent: Enum.sort(of.(:subagent)), session: []}
  end

  def postcondition(_state, _call, result), do: result == :ok

  # What Codex is told, in its words or an older one's: to remember only what the user allowed
  # and the MC cannot.
  defp told({:permissions, _, _}, "decline", _by), do: %{"permissions" => %{}, "scope" => "turn"}

  defp told({:permissions, _, name}, _accept, _by),
    do: %{"permissions" => access(name), "scope" => "turn"}

  defp told(ask, "decline", _by), do: if(old?(ask), do: "denied", else: "decline")
  defp told(ask, "accept", _by), do: accept(ask)

  defp told(ask, _always, by),
    do: if(kind(ask) || by != :user, do: accept(ask), else: "acceptForSession")

  defp accept(ask), do: if(old?(ask), do: "approved", else: "accept")

  defp old?({ask, _from, _name}), do: ask in [:old_command, :old_patch]

  # --- commands ------------------------------------------------------------------

  # The user sends a message, and its turn runs on in the thread's mode.
  def turn(n) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "message:#{n}",
        "text" => "wait #{n}",
        "attachments" => [],
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "dispatchMode" => %{"type" => "queue_after_active"}
      })

    await(fn -> latest_run()["status"] == "running" and latest_run()["ordinal"] end)
    :ok
  end

  def move(_n, modes) do
    for mode <- modes do
      {:ok, _} =
        Orchestration.dispatch(%{
          "type" => "thread.runtime-mode.set",
          "threadId" => @tid,
          "runtimeMode" => mode
        })
    end

    :ok
  end

  def stop(_n) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => @tid,
        "runId" => latest_run()["id"]
      })

    await(fn -> latest_run()["status"] in @ended end)
    :ok
  end

  def end_session(_n, :released), do: Orchestration.release_session(@tid)

  # The app-server exits; the runtime has seen it go once it answers.
  def end_session(_n, :exited) do
    with pid when is_pid(pid) <- runtime(),
         conn when is_pid(conn) <- :sys.get_state(pid).conn do
      Connection.stop(conn)
      :sys.get_state(pid)
    end

    :ok
  end

  # Codex asks request `n`: what the MC answered at once, or that the user is asked. Or Codex
  # remembers it, and asks nobody.
  def ask(n, {ask, from, name}) do
    runtime = runtime()
    %{conn: conn, native_thread_id: native} = :sys.get_state(runtime)
    thread = if from == :thread, do: native, else: "subagent"
    {method, params} = request(ask, thread, "item-#{n}", name)
    params = if ask == :permissions, do: Map.put(params, "turnId", asking(from)), else: params

    {:ok, %{"asked" => asked?}} =
      Connection.call(
        conn,
        "test/ask",
        %{"id" => "ask-#{n}", "method" => method, "params" => params, "paths" => [name]},
        @wait_ms
      )

    :sys.get_state(runtime)

    case {told_codex(n), entity("runtime-request", request_id(n))} do
      {nil, nil} when not asked? -> :remembered
      {nil, %{"status" => "pending"}} -> :asked
      {decision, nil} when decision != nil -> {:accepted, decision}
      other -> other
    end
  end

  # The user answers request `id`, or the agent that delegated the thread does through its
  # tool: whether the MC takes it, what Codex is told, and how the request stands.
  def answer(_n, id, {decision, by}) do
    answer = %{"threadId" => @tid, "requestId" => request_id(id), "decision" => decision}

    taken =
      case by do
        :user ->
          Orchestration.dispatch(Map.put(answer, "type", "runtime-request.respond"))

        :parent ->
          caller = %{row: entity(@parent, "thread", @parent), instance: "codex"}
          HalC2.Mcp.Tools.Queue.run("hal_c2_pending_request_respond", answer, caller)
      end

    taken =
      case taken do
        {:ok, _} -> :ok
        {:error, "invalid_request", _} -> :refused
      end

    {taken, told_codex(id), entity("runtime-request", request_id(id))["status"]}
  end

  # The files the running turn has extra access to, the subagent's turn, and every later one.
  def granted(_n) do
    [{thread, session}, {subagent, session}] =
      for from <- [:thread, :subagent] do
        turn = %{"turnId" => asking(from)}

        {:ok, held} =
          Connection.call(:sys.get_state(runtime()).conn, "test/granted", turn, @wait_ms)

        {names(held["turn"]), names(held["session"])}
      end

    %{thread: thread, subagent: subagent, session: session}
  end

  defp names(access),
    do:
      access
      |> Enum.map(fn ["write", %{"path" => "/" <> name}] -> name end)
      |> Enum.uniq()
      |> Enum.sort()

  # --- the real side ---------------------------------------------------------------

  # The turn a request comes from: the thread's running one, or one of a subagent beside it.
  defp asking(from) do
    turn = :sys.get_state(runtime()).turn.native_turn_id
    if from == :thread, do: turn, else: "subagent:" <> turn
  end

  defp access(name) do
    path = %{"type" => "path", "path" => "/" <> name}
    %{"fileSystem" => %{"entries" => [%{"access" => "write", "path" => path}]}}
  end

  defp request(:command, thread, item, name),
    do:
      {"item/commandExecution/requestApproval",
       %{"threadId" => thread, "itemId" => item, "command" => "run #{name}"}}

  defp request(:file_change, thread, item, _name),
    do: {"item/fileChange/requestApproval", %{"threadId" => thread, "itemId" => item}}

  defp request(:old_command, thread, item, name),
    do:
      {"execCommandApproval",
       %{"conversationId" => thread, "callId" => item, "command" => ["run", name]}}

  defp request(:old_patch, thread, item, name),
    do:
      {"applyPatchApproval",
       %{"conversationId" => thread, "callId" => item, "fileChanges" => %{name => %{}}}}

  defp request(:permissions, thread, item, name),
    do:
      {"item/permissions/requestApproval",
       %{"threadId" => thread, "itemId" => item, "permissions" => access(name)}}

  defp request(wider, thread, item, name) do
    {method, params} = request(:command, thread, item, name)

    more =
      case wider do
        :network -> %{"networkApprovalContext" => %{"host" => "#{name}.test"}}
        :unknown_field -> %{"aFieldCodexAddsLater" => true}
        :terminal_input -> %{"kind" => "writeStdin"}
      end

    {method, Map.merge(params, more)}
  end

  defp request_id(n), do: "runtime-request:codex:item-#{n}"

  # What Codex was told to its request `n`, or nil: the decision, or the answer that grants
  # access. The fake logs what it reads in order, so once it has answered a call sent after
  # the reply, the reply's line is there.
  defp told_codex(n) do
    {:ok, _} = Connection.call(:sys.get_state(runtime()).conn, "model/list", %{}, @wait_ms)

    Process.get(:log)
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&JSON.decode!/1)
    |> Enum.find_value(fn entry ->
      if entry["method"] == "response" and entry["params"]["id"] == "ask-#{n}",
        do: entry["params"]["result"]["decision"] || entry["params"]["result"]
    end)
  end

  defp runtime do
    case Registry.lookup(HalC2.Codex.Registry, @tid) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  defp entity(thread_id \\ @tid, kind, id),
    do: StreamState.get(HalC2.Streams.state(thread_id), kind)[id]

  defp latest_run,
    do:
      HalC2.Streams.state(@tid)
      |> StreamState.list("run")
      |> Enum.max_by(& &1["ordinal"], fn -> %{} end)

  defp await(done?) do
    unless done?.() do
      receive do
        {:hal_c2_stream, @tid, _} -> await(done?)
      after
        @wait_ms -> raise "the thread never got there: #{inspect(latest_run()["status"])}"
      end
    end
  end
end
