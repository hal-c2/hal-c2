defmodule HalC2.CodexTurnEndPropTest do
  @moduledoc """
  A state machine over one Codex turn (`HalC2.Codex.ThreadRuntime`) that spawns
  subagents of its own: Codex starts subagents and reports where each stands,
  then the turn ends one of seven ways — Codex reports it completed, failed or
  interrupted, its app-server (and with it the event stream) dies without
  reporting anything, it closes its output and runs on, it stops taking input
  so the MC's next write to it fails, or it sends a message too large to read — and a subagent's own report may still
  arrive after a reported end, as Codex's report of its state or as its own thread
  ending its turn, which ends it as that turn ended (hal-c2#2988).

  The promise: the run ends as the turn did (a dead or closed stream or a failed
  write fails it), and a subagent still running ends with the turn exactly when
  nothing can report it again — an interrupted turn, or a dead or closed stream or
  a failed write, which fails it. After a completed or failed turn Codex itself
  reported, its subagents carry on in their own threads and their later reports
  land; a report for one that had already ended changes nothing. A stream that
  dies after such a reported end, with no turn active, fails the subagents that
  turn left running and leaves the run as the turn ended it.

  The store can also refuse the thread's writes mid-turn, as a full disk does (#1285):
  on Codex's next event, which the runtime then stops the turn for, on that stop being
  ignored past its deadline, or on the turn's own end. Until the store takes writes
  again the thread shows the run running as it was. Then the run is failed, at the
  time it failed, and its provider turn reads as it ended: stopped, as Codex ended it,
  or still running when Codex ignored the stop, until Codex ends it late or its
  app-server goes. Subagents still running fail with it, the work in their own threads
  too, but for a turn Codex reported completed or failed: those carry on as after a
  recorded end. An app-server that dies before the store recovers takes them all with
  it, and a provider turn left running reads as interrupted. The store may refuse the
  subagents' threads as well, which changes none of that (#1398). A message sent while
  the provider turn is left over first stops it, and runs only once Codex reports it
  ended: when Codex acknowledges that stop and goes on, the message's run fails and the
  provider turn stays left over (#1398). A runtime that crashes while the store refuses
  the thread's writes, the provider turn left over or its end refused, still has that
  end recorded once the store recovers: as Codex said, or interrupted (#1436). A run
  that ends outside the runtime (cancelled, rolled back) while Codex goes on with its
  turn leaves that turn over the same way: the next message stops it first (#34639).

  After a turn Codex reported ended, the next message's turn runs on the same
  app-server, which keeps the subagents the earlier turn left running: an app-server
  that dies while the store refuses the later run's end takes those too, and the
  earlier run stays as it ended (review of #1398). Unless the codex command was
  upgraded in between: then the next turn runs on a new app-server, started from the
  Codex installed now, and the subagents the old one held end interrupted (#2160).

  Along the way Codex may finish MCP tool calls that name an app: one whose
  server answers the read of its document, which then lands on the tool item,
  and one whose server never answers, which leaves a plain tool row and holds
  nothing else of the turn (every command's `:settle` call is answered).

  The turn also starts web searches, some of which Codex reports finished. One the
  turn ends without that report was never seen to finish: a completed turn cancels it,
  and a failed or interrupted turn (a dead stream fails it) ends it as it ended; a
  finished one stays as Codex reported it (upstream #32177). Searches are not followed
  past a store refusing the thread's writes or a run ended outside the runtime.

  The turn and its subagents change files. A change shows its files as Codex told of them
  last: their diff, with how many lines it adds and removes unless its hunks do not hold
  the lines they say, and how the change ended. One the turn starts keeps what its start
  told when its end names no files, and ends with the turn when Codex never reports its
  end. A subagent's shows in its own thread once it ended, also after the turn did.

  Codex may also write the turn a plan and send it anew as it goes, but no last update as
  the turn ends. A plan whose steps are all completed is complete. A completed turn
  completes the plan and the step it was on; any other end leaves the plan open and that
  step not done, once the store takes that end. Steps never started stay pending (upstream
  #22617). A plan left open is superseded by the next turn's, and otherwise the plans of
  earlier turns stay as they ended. Plans are not followed past a run ended outside the
  runtime.

  Its app-server may send a message past the longest the MC takes, which ends it as its
  death does (upstream #19733).

  Codex's hooks report their runs, under event names old and new, and some of them stop
  the turn. A turn Codex then reports interrupted reads as stopped by the last hook that
  stopped it, with that hook's reason, else by the provider; never by a hook of an
  earlier turn (upstream #27399, #35885).

  The turn and its subagents also start MCP tool calls, and the MC asks which run an
  MCP request is for (`mcp_origin_run_id/3`). Codex names no call in its requests, so
  a request takes the earliest started call with its arguments that no request took
  yet, of the turn running or a subagent still running. When those calls are all of
  one run (the turn's own subagents are the turn's run), the request is that run's.
  When they are of different runs, as a subagent an earlier turn left running and the
  turn now running are, the request is ambiguous and names those runs in start order.
  The calls it leaves of that group stay ambiguous between those runs: a request that
  takes one later is ambiguous too.

  Codex may also compact the conversation inside the turn, on its own. What the
  compaction dropped of HAL-C2's context goes back once the turn ends, as Codex
  reported it, never into the turn while it runs: Codex takes that as more of the
  turn's input and compacts again, which the test plays, up to twice more (upstream
  #25911). Each compaction settles once, and a turn that ended unreported (its
  app-server dead, deaf or mute) restores nothing, then or in the next turn, which
  runs on a new app-server. A compaction between turns goes back at once. A turn
  Codex keeps running past a stop goes on holding it, compactions in it too, until
  Codex reports it ended: the context goes back then, before the turn of a message
  held for it starts. So does a turn Codex starts for a goal after the run that waited
  on the goal ended: stopped, it may still compact before it ends. Codex may refuse to
  take the context back: it stays due, and goes back before the next turn starts.

  Codex also reports the conversation's running total of tokens, naming the running turn or,
  late, the one before. Each turn records what the total rose by in the reports that name
  it (`HalC2.Codex.TurnUsage`): complete once the turn completed with all of it measured,
  partial while it runs, when it did not complete, or when a total fell or was missing in
  it, and unavailable with no count at all. A lower total that names the turn before,
  once the running one is counted, is an old one and changes nothing.

  Codex names the model and effort a subagent runs on as it starts it, or the model only in
  a later report, or never. A subagent and its thread show the first model named, the
  thread its parent's until then, with the effort its start named: also when the MC was
  updated meanwhile from one that did not keep whether a model was still to come.

  The turn runs on the fake app-server in `test/support/fake_codex.py`, which
  leaves a turn saying "wait" open; the test then plays Codex's side itself.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @tid "codex-thread"
  @fake_codex Path.expand("../../test/support/fake_codex.py", __DIR__)
  @wait_ms HalC2.Test.Wait.ms()
  # What a file change does to its files: one line for another, two lines added, one
  # deleted, a line changed in a file that also moves, two files changed, a hunk short of a
  # line, or no files named.
  @changes [:update, :add, :delete, :move, :two, :short, :none]
  @change_ends ~w(completed failed declined)
  @hook_reason "Save a checkpoint first"

  # What the thread shows for how a subagent's own turn ended.
  @own_end %{"completed" => "completed", "failed" => "failed", "interrupted" => "interrupted"}

  # What the thread shows for the state Codex reports of a subagent.
  @shown %{
    "completed" => "completed",
    "errored" => "failed",
    "shutdown" => "cancelled",
    "interrupted" => "interrupted"
  }

  property "a Codex turn's end settles its subagents as the way it ended says",
    numtests: HalC2.Prop.numtests(25),
    max_size: 12 do
    forall cmds <- commands(__MODULE__) do
      run(cmds)
    end
  end

  # The same model, playing only what reaches an ambiguous MCP request: subagents a
  # reported turn leaves running, the next turn, and both starting identical calls.
  property "an MCP request is the run of the calls it may be for, or ambiguous between them",
    numtests: HalC2.Prop.numtests(25),
    max_size: 14 do
    forall cmds <- commands(__MODULE__, Map.put(initial_state(), :focus, :mcp)) do
      run(cmds)
    end
  end

  # The same model, playing only web searches and plans across turns and the ways a turn
  # ends.
  property "a search or plan the turn ends without its outcome settles as the turn ended",
    numtests: HalC2.Prop.numtests(25),
    max_size: 10 do
    forall cmds <- commands(__MODULE__, Map.put(initial_state(), :focus, :search)) do
      run(cmds)
    end
  end

  # The sequence the property above seldom reaches, run every time.
  test "a plan an interrupted turn left open is superseded by the next turn's" do
    run_calls(Map.put(initial_state(), :focus, :search),
      plan: [~w(completed pending)],
      end_turn: [:interrupted],
      next_turn: [1],
      plan: [~w(pending pending)]
    )
  end

  # The same model, playing only file changes, of the turn and of its subagents, across
  # turns and the ways a turn ends.
  property "a file change shows the files and line counts Codex told of last",
    numtests: HalC2.Prop.numtests(25),
    max_size: 14 do
    forall cmds <- commands(__MODULE__, Map.put(initial_state(), :focus, :file)) do
      run(cmds)
    end
  end

  # The same model, playing only compactions Codex makes inside its turns.
  property "a turn that compacts itself settles once and gets its context back after",
    numtests: HalC2.Prop.numtests(25),
    max_size: 12 do
    forall cmds <- commands(__MODULE__, compacting()) do
      run(cmds)
    end
  end

  # The sequence the property above seldom reaches, run every time: Codex refuses the
  # context back after a compaction between turns, and the next turn's start gives it
  # back, once.
  test "context refused after a compaction between turns goes back before the next turn" do
    run_calls(compacting(),
      refuse_inject: [],
      end_turn: [:completed],
      compact_idle: [],
      next_turn: [1],
      end_turn: [:completed],
      next_turn: [2]
    )
  end

  defp run_calls(state, calls) do
    cmds =
      for {{name, args}, n} <- Enum.with_index(calls, 1),
          do: {:set, {:var, n}, {:call, __MODULE__, name, args}}

    cmds = [{:init, state} | cmds]

    try do
      start()
      {history, state, result} = run_commands(__MODULE__, cmds)
      assert result == :ok, HalC2.Prop.report(cmds, history, state, result)
    after
      HalC2.Prop.stop_services()
    end
  end

  # The same model, playing only hooks across turns and the ways a turn ends.
  property "a turn a Codex hook stopped reads as stopped by that hook",
    numtests: HalC2.Prop.numtests(25),
    max_size: 10 do
    forall cmds <- commands(__MODULE__, Map.put(initial_state(), :focus, :hook)) do
      run(cmds)
    end
  end

  # The same model, playing only Codex's token totals across turns and the ways one ends.
  property "a turn records the tokens Codex's total rose by in it, and no other turn's",
    numtests: HalC2.Prop.numtests(25),
    max_size: 16 do
    forall cmds <- commands(__MODULE__, counting()) do
      run(cmds)
    end
  end

  # The same model, playing only what Codex says of the models its subagents run on.
  property "a subagent shows the first model Codex names for it, and its start's effort",
    numtests: HalC2.Prop.numtests(12),
    max_size: 12 do
    forall cmds <- commands(__MODULE__, Map.put(initial_state(), :focus, :model)) do
      run(cmds)
    end
  end

  defp run(cmds) do
    trap_exit do
      HalC2.Prop.explain(
        fn ->
          # A case's own teardown, even when its start raised.
          {history, state, result} =
            try do
              start()
              run_commands(__MODULE__, cmds)
            after
              HalC2.Prop.stop_services()
            end

          (result == :ok)
          |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
          |> aggregate(command_names(cmds))
        end,
        fn -> %{cmds: cmds} end
      )
    end
  end

  defp start do
    Process.delete(:lost)
    Process.delete(:late_turn)
    Process.put(:earlier, [])
    home = HalC2.Prop.scratch_home("codex-turn-end")
    work = Path.join(home, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    # While this file exists the app-server acknowledges a stop and keeps the turn.
    ignore = Path.join(home, "ignore-interrupt")
    Process.put(:ignore_interrupt, ignore)
    # While this file exists the app-server refuses the next context put back, once.
    refuse_inject = Path.join(home, "refuse-inject")
    Process.put(:refuse_inject, refuse_inject)

    # The codex command is a file of its own, so `upgrade/0` can replace it in place.
    # Turn ids are unique across app-servers, as the ones of Codex are.
    codex = Path.join(home, "codex")
    # Every request the MC sends the app-server, one JSON line each (`injects/0`).
    log = Path.join(home, "codex.log")
    Process.put(:codex_log, log)

    File.write!(codex, """
    #!/bin/sh
    FAKE_CODEX_PROCESS_TURN_IDS=1 FAKE_CODEX_LOG=#{log} FAKE_CODEX_IGNORE_INTERRUPT_FILE=#{ignore} FAKE_CODEX_REJECT_INJECT_FILE=#{refuse_inject} exec python3 -u #{@fake_codex} "$@"
    """)

    File.chmod!(codex, 0o755)
    Process.put(:codex, codex)
    HalC2.Prop.put_env(:codex_command, [codex])

    HalC2.Prop.put_env(:unrecorded_retry_ms, 20)
    HalC2.Prop.put_env(:codex_interrupt_deadline_ms, 100)
    # Past every answer of the fake's, for `end_turn(:large)`.
    HalC2.Prop.put_env(:codex_max_message_bytes, 200_000)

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
    selection = %{"instanceId" => "codex", "model" => "gpt-5.4"}

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "Codex",
        "modelSelection" => selection,
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m1",
        "text" => "wait for it",
        "attachments" => [],
        "modelSelection" => selection,
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    await_turn("m1")
  end

  # Waits for the Codex turn of message `message`, and takes it as the turn the commands
  # play. A subagent that finished between turns may have woken the thread first: the
  # wake's turn is not the one.
  defp await_turn(message) do
    await_until(
      fn ->
        case runtime() do
          {_,
           %{
             turn: %{native_turn_id: turn, ids: %{run: run, message: ^message} = ids},
             native_thread_id: thread
           }}
          when is_binary(turn) and is_binary(thread) ->
            Process.put(:native_thread, thread)
            Process.put(:native_turn, turn)
            Process.put(:run, run)
            Process.put(:provider_turn, ids[:provider_turn])
            observed().run == "running"

          _ ->
            false
        end
      end,
      "no Codex turn"
    )
  end

  # --- model ---------------------------------------------------------------------

  # phase: :running, :reported (Codex reported the turn's end; its subagents'
  # reports can still arrive), :ended (the stream died, or the run's unrecorded end
  # was recorded; nothing more can arrive), :unrecorded (the store refuses the
  # thread's writes and the turn has ended, unrecorded) or :leftover (the run is
  # recorded, its provider turn still running). subs: each spawned subagent's shown
  # status, in spawn order. held: how the provider turn of an unrecorded run ended;
  # pt: its provider turn's status, once the run is recorded (nil: not compared).
  # follows: how each later message's run ended, in order. lost: the app-server died
  # while the store refused the run's end. earlier: how each earlier turn's run ended,
  # in order; subs holds their subagents too. apps: whether each MCP app tool item,
  # in completion order, shows its app. upgraded: the codex command was replaced since
  # the app-server started. searches: each web search's shown status, in start order
  # (nil: no longer compared, after a refused write or an abandoned run). plans: each
  # turn's plan that has one, as its status and its steps' (nil: as searches, after an
  # abandoned run); planned: whether the running turn has one. hook: what
  # the last hook that stopped the running turn said stopped it, nil for none.
  # compactions: each compaction's shown status, in order; compacted: Codex compacted
  # inside the running turn; injects: how often the context went back to Codex. log:
  # the turns started (`:start`) and the context put back (`:inject`), in the order the
  # app-server got them (nil: not compared). refusing: the app-server refuses the next
  # context put back. A phase of :late is a turn Codex started for a goal no run waits
  # on, between runs. usage: the last total Codex reported, `{input, output}`, and what each
  # turn used of it, in order (nil: not compared). files: what each file change shows
  # (`shown_change/4`), by number. models: the model and effort each subagent and its thread
  # show (`shown_model/2`), in spawn order.
  def initial_state,
    do: %{
      phase: :running,
      run: "running",
      subs: [],
      held: nil,
      pt: nil,
      follows: [],
      lost: false,
      earlier: [],
      apps: [],
      upgraded: false,
      sub_turns: [],
      calls: [],
      searches: [],
      plans: [],
      planned: false,
      hook: nil,
      compactions: [],
      compacted: false,
      injects: 0,
      log: nil,
      refusing: false,
      usage: nil,
      files: %{},
      models: []
    }

  # The state a compaction case starts from: the order of turns and context is compared.
  defp compacting, do: Map.put(%{initial_state() | log: [:start]}, :focus, :compact)

  # The state a token case starts from: a conversation that has used nothing.
  defp counting,
    do: Map.merge(initial_state(), %{focus: :usage, usage: %{total: {0, 0}, turns: [unused()]}})

  defp unused, do: %{used: nil, whole: true}

  # Every call has the same arguments, so each request after an ambiguity is of its
  # group until the calls run out.
  def command(%{focus: :mcp} = state) do
    spawn = {:call, __MODULE__, :spawn, [length(state.subs) + 1]}
    request = {:call, __MODULE__, :mcp_request, [1]}

    case state.phase do
      # The first turn spawns subagents and reports its end; the next then calls along
      # with them.
      :running when state.earlier == [] and state.subs == [] ->
        spawn

      :running when state.earlier == [] ->
        frequency([{1, spawn}, {2, {:call, __MODULE__, :end_turn, [:completed]}}])

      :reported when state.earlier == [] ->
        {:call, __MODULE__, :next_turn, [1]}

      # Two calls before any request, so a request has a group to be ambiguous in.
      :running when length(state.calls) < 2 ->
        state |> mcp_commands(1, [1]) |> hd() |> elem(1)

      :running ->
        frequency(mcp_commands(state, 1, [1]))

      _ ->
        request
    end
  end

  def command(%{focus: :search} = state) do
    case state.phase do
      :running ->
        frequency([
          {3, hd(searches(state)) |> elem(1)},
          {3, hd(plans(state)) |> elem(1)},
          {2, {:call, __MODULE__, :end_turn, [:completed]}},
          {1, {:call, __MODULE__, :end_turn, [oneof([:failed, :interrupted, :stream, :large])]}}
        ])

      :reported ->
        {:call, __MODULE__, :next_turn, [length(state.earlier) + 1]}

      _ ->
        {:call, __MODULE__, :observe, []}
    end
  end

  def command(%{focus: :file} = state) do
    next = map_size(state.files) + 1
    subs = for {"running", n} <- Enum.with_index(state.subs, 1), do: n
    running = for {n, %{status: "running"}} <- state.files, do: {:parent, n}
    new = oneof(for who <- [:parent | subs], do: {who, next})
    ended = &{:call, __MODULE__, :end_change, [&1, &2, oneof(@change_ends)]}
    # What an end tells matters most where it differs from what the start told: a diff
    # with no counts, or no files.
    told = frequency([{3, :short}, {2, :none}, {3, oneof(@changes)}])

    case state.phase do
      :running ->
        frequency([
          {if(state.subs == [], do: 3, else: 1),
           {:call, __MODULE__, :spawn, [length(state.subs) + 1]}},
          {4, {:call, __MODULE__, :start_change, [next, oneof(@changes)]}},
          {3, ended.(new, oneof(@changes))},
          {1, {:call, __MODULE__, :end_turn, [:completed]}},
          {1, {:call, __MODULE__, :end_turn, [oneof([:failed, :interrupted, :stream])]}}
          | if(running == [], do: [], else: [{5, ended.(oneof(running), told)}])
        ])

      :reported ->
        frequency([
          {1, {:call, __MODULE__, :next_turn, [length(state.earlier) + 1]}}
          | for(n <- subs, do: {2, ended.({n, next}, oneof(@changes))})
        ])

      _ ->
        {:call, __MODULE__, :observe, []}
    end
  end

  def command(%{focus: :compact} = state) do
    next = {:call, __MODULE__, :next_turn, [length(state.earlier) + 1]}

    case state.phase do
      :running ->
        frequency([
          {3, {:call, __MODULE__, :compact, []}},
          {2, {:call, __MODULE__, :end_turn, [:completed]}},
          {1, {:call, __MODULE__, :end_turn, [oneof([:failed, :interrupted])]}},
          {1, {:call, __MODULE__, :end_turn, [:stream]}},
          {1, {:call, __MODULE__, :stop_ignored, []}},
          {1, {:call, __MODULE__, :refuse_inject, []}}
        ])

      :leftover ->
        frequency([
          {2, {:call, __MODULE__, :compact, []}},
          {2, {:call, __MODULE__, :follow_up, [oneof([:honoured, :ignored])]}},
          {1, {:call, __MODULE__, :end_turn, [oneof([:completed, :interrupted, :stream])]}},
          {1, {:call, __MODULE__, :refuse_inject, []}}
        ])

      :reported ->
        frequency([
          {3, next},
          {1, {:call, __MODULE__, :compact_idle, []}},
          {1, {:call, __MODULE__, :late_goal_turn, []}}
        ])

      :late ->
        frequency([
          {2, {:call, __MODULE__, :compact, []}},
          {2, {:call, __MODULE__, :end_late, []}}
        ])

      # The app-server died mid-turn (no provider turn compared): the next message's
      # turn runs on a new one.
      :ended when state.pt == nil ->
        next

      _ ->
        {:call, __MODULE__, :observe, []}
    end
  end

  def command(%{focus: :hook} = state) do
    case state.phase do
      :running ->
        frequency([
          {3,
           {:call, __MODULE__, :hook, [oneof(~w(preCompact futureCompactionGate)), boolean()]}},
          {2, {:call, __MODULE__, :end_turn, [:interrupted]}},
          {1, {:call, __MODULE__, :end_turn, [oneof([:completed, :failed])]}}
        ])

      :reported ->
        {:call, __MODULE__, :next_turn, [length(state.earlier) + 1]}

      _ ->
        {:call, __MODULE__, :observe, []}
    end
  end

  def command(%{focus: :model} = state) do
    model = oneof([nil, "gpt-5.5", "gpt-5.6"])
    spawn = [length(state.subs) + 1, model, oneof([nil, "low"])]
    of_sub = fn args -> [oneof(Enum.to_list(1..length(state.subs))) | args] end

    case {state.phase, state.subs} do
      {:running, []} ->
        {:call, __MODULE__, :spawn, spawn}

      {:running, _} ->
        frequency([
          {2, {:call, __MODULE__, :spawn, spawn}},
          {6, {:call, __MODULE__, :name_model, of_sub.([model])}},
          {3, {:call, __MODULE__, :older_mc, of_sub.([])}},
          {1, {:call, __MODULE__, :end_turn, [:completed]}}
        ])

      _ ->
        frequency([
          {2, {:call, __MODULE__, :name_model, of_sub.([model])}},
          {1, {:call, __MODULE__, :older_mc, of_sub.([])}}
        ])
    end
  end

  def command(%{focus: :usage} = state) do
    next = {:call, __MODULE__, :next_turn, [length(state.earlier) + 1]}
    who = if state.earlier == [], do: :current, else: frequency([{3, :current}, {2, :earlier}])
    tokens = {:call, __MODULE__, :tokens, [who, total(state.usage.total)]}

    case state.phase do
      :running ->
        frequency([
          {6, tokens},
          {2, {:call, __MODULE__, :end_turn, [:completed]}},
          {1, {:call, __MODULE__, :end_turn, [oneof([:failed, :interrupted, :stream])]}}
        ])

      :reported ->
        frequency([{1, tokens}, {2, next}])

      :ended ->
        next
    end
  end

  def command(state) do
    reports =
      if state.subs != [] and state.phase != :ended,
        do:
          [
            {3,
             {:call, __MODULE__, :report,
              [oneof(Enum.to_list(1..length(state.subs))), oneof(Map.keys(@shown))]}},
            {2,
             {:call, __MODULE__, :own_end,
              [oneof(Enum.to_list(1..length(state.subs))), oneof(Map.keys(@own_end))]}}
          ] ++ live_own_end(state),
        else: []

    case state.phase do
      :running ->
        frequency(
          [
            # The first subagent is drawn firmly: without one the fix's paths are
            # never reached, and most cases end the turn within a command or two.
            {if(state.subs == [], do: 12, else: 3),
             {:call, __MODULE__, :spawn, [length(state.subs) + 1]}},
            {2, {:call, __MODULE__, :app, [length(state.apps) + 1, boolean()]}},
            {2, {:call, __MODULE__, :end_turn, [:completed]}},
            {2, {:call, __MODULE__, :end_turn, [:failed]}},
            {2, {:call, __MODULE__, :end_turn, [:interrupted]}},
            {2, {:call, __MODULE__, :end_turn, [:stream]}},
            {2, {:call, __MODULE__, :fail_write, [oneof([:stopped, :ignored]), scope()]}},
            {2,
             {:call, __MODULE__, :fail_end, [oneof([:completed, :failed, :interrupted]), scope()]}},
            {2, {:call, __MODULE__, :end_turn, [:deaf]}},
            {2, {:call, __MODULE__, :end_turn, [:mute]}},
            {2, {:call, __MODULE__, :end_turn, [:large]}},
            {2,
             {:call, __MODULE__, :hook, [oneof(~w(preCompact futureCompactionGate)), boolean()]}}
          ] ++
            reports ++
            abandons(state) ++ mcp_commands(state, 2) ++ searches(state) ++ plans(state)
        )

      :abandoned ->
        frequency([
          {1, {:call, __MODULE__, :observe, []}},
          {4, {:call, __MODULE__, :follow_up, [oneof([:honoured, :ignored])]}}
        ])

      :unrecorded ->
        frequency(
          [
            {1, {:call, __MODULE__, :observe, []}},
            {3, {:call, __MODULE__, :recover, []}}
          ] ++ if(state.lost, do: [], else: [{2, {:call, __MODULE__, :end_held_stream, []}}])
        )

      :leftover ->
        oneof([
          {:call, __MODULE__, :observe, []},
          {:call, __MODULE__, :follow_up, [oneof([:honoured, :ignored])]},
          {:call, __MODULE__, :crash_leftover, [oneof([nil, "completed", "interrupted"])]},
          {:call, __MODULE__, :end_turn,
           [oneof([:completed, :failed, :interrupted, :stream, :deaf, :mute, :large])]}
        ])

      :reported ->
        frequency(
          [
            {1, {:call, __MODULE__, :observe, []}},
            {2, {:call, __MODULE__, :end_stream, []}},
            {3, {:call, __MODULE__, :next_turn, [length(state.earlier) + 1]}},
            {2, {:call, __MODULE__, :upgrade, []}},
            {2, {:call, __MODULE__, :mcp_request, [oneof([1, 2])]}}
          ] ++ reports
        )

      :ended ->
        {:call, __MODULE__, :observe, []}
    end
  end

  # While a subagent is still running, its own thread's end is the fix's path
  # (hal-c2#2988) and must be drawn often: heavily once the turn reported its end,
  # when nothing else settles the subagent, and well in the running phase.
  defp live_own_end(state) do
    case for({"running", n} <- Enum.with_index(state.subs, 1), do: n) do
      [] ->
        []

      live ->
        weight = if state.phase == :reported, do: 12, else: 5
        [{weight, {:call, __MODULE__, :own_end, [oneof(live), oneof(Map.keys(@own_end))]}}]
    end
  end

  # The turn or a subagent still running starts an MCP call, or the MC asks which run a
  # request is for. Arguments come from `pool`, two by default, so calls collide.
  defp mcp_commands(state, weight, pool \\ [1, 2]) do
    callers = [:parent] ++ for({"running", n} <- Enum.with_index(state.subs, 1), do: n)

    [
      {weight, {:call, __MODULE__, :mcp_start, [oneof(callers), oneof(pool)]}},
      {weight, {:call, __MODULE__, :mcp_request, [oneof(pool)]}}
    ]
  end

  # Codex starts a web search, mostly one it never reports finished, while searches are
  # followed. The search property (`focus: :search`) plays these against the turn's ends.
  defp searches(%{searches: nil}), do: []

  defp searches(state),
    do: [
      {2,
       {:call, __MODULE__, :search,
        [length(state.searches) + 1, frequency([{3, false}, {1, true}])]}}
    ]

  # Codex sends the turn's plan, whole each time.
  defp plans(state) do
    steps = vector(3, oneof(~w(pending inProgress completed)))
    if state.plans, do: [{2, {:call, __MODULE__, :plan, [steps]}}], else: []
  end

  # A run that ends outside the runtime, before any subagent started (whose ends a
  # cancelled run leaves to its own threads).
  defp abandons(%{subs: []}),
    do: [{4, {:call, __MODULE__, :abandon, [oneof(~w(cancelled rolled_back))]}}]

  defp abandons(_state), do: []

  # The total Codex reports next: more, the same again, less (a conversation that was
  # rewound), or none.
  defp total({input, output}) do
    frequency([
      {5, {integer(input, input + 5000), integer(output, output + 500)}},
      {1, {input, output}},
      {1, {integer(0, input), integer(0, output)}},
      {1, :none}
    ])
  end

  # What the store refuses: the thread's writes, or every stream's, its subagents'
  # threads too.
  defp scope, do: oneof([:thread, :all])

  def precondition(state, {:call, _, name, [n | _]}) when name in [:name_model, :older_mc],
    do: n in 1..length(state.subs)//1

  def precondition(state, {:call, _, :spawn, [n | _]}),
    do: state.phase == :running and n == length(state.subs) + 1

  def precondition(state, {:call, _, :report, [n, reported]}),
    do: state.phase != :ended and n in 1..length(state.subs)//1 and Map.has_key?(@shown, reported)

  def precondition(state, {:call, _, :own_end, [n, how]}),
    do: state.phase != :ended and n in 1..length(state.subs)//1 and Map.has_key?(@own_end, how)

  def precondition(state, {:call, _, :app, [n, _answered]}),
    do: state.phase == :running and n == length(state.apps) + 1

  def precondition(state, {:call, _, :search, [n, _finished]}),
    do: state.phase == :running and state.searches != nil and n == length(state.searches) + 1

  def precondition(state, {:call, _, :start_change, [n, _change]}),
    do: state.phase == :running and not Map.has_key?(state.files, n)

  def precondition(state, {:call, _, :end_change, [{:parent, n}, _change, _status]}),
    do: state.phase == :running and state.files[n][:status] in [nil, "running"]

  def precondition(state, {:call, _, :end_change, [{sub, n}, _change, _status]}),
    do:
      state.phase in [:running, :reported] and Enum.at(state.subs, sub - 1) == "running" and
        not Map.has_key?(state.files, n)

  def precondition(state, {:call, _, :plan, [_steps]}),
    do: state.phase == :running and state.plans != nil

  def precondition(state, {:call, _, :end_turn, [_kind]}),
    do: state.phase in [:running, :leftover]

  def precondition(state, {:call, _, :fail_write, [_how, _scope]}), do: state.phase == :running
  def precondition(state, {:call, _, :hook, [_event, _stopped]}), do: state.phase == :running

  def precondition(state, {:call, _, :compact, []}),
    do: state.phase in [:running, :leftover, :late]

  def precondition(state, {:call, _, :refuse_inject, []}),
    do: state.phase in [:running, :leftover] and not state.refusing

  def precondition(state, {:call, _, :late_goal_turn, []}), do: state.phase == :reported
  def precondition(state, {:call, _, :end_late, []}), do: state.phase == :late
  def precondition(state, {:call, _, :stop_ignored, []}), do: state.phase == :running
  def precondition(state, {:call, _, :compact_idle, []}), do: state.phase == :reported
  def precondition(state, {:call, _, :fail_end, [_kind, _scope]}), do: state.phase == :running

  def precondition(state, {:call, _, :follow_up, [_how]}),
    do: state.phase in [:leftover, :abandoned]

  def precondition(state, {:call, _, :abandon, [_status]}),
    do: state.phase == :running and state.subs == []

  def precondition(state, {:call, _, :crash_leftover, [_ended]}), do: state.phase == :leftover
  def precondition(state, {:call, _, :recover, []}), do: state.phase == :unrecorded
  def precondition(state, {:call, _, :end_stream, []}), do: state.phase == :reported
  def precondition(state, {:call, _, :upgrade, []}), do: state.phase == :reported

  def precondition(state, {:call, _, :next_turn, [n]}),
    do:
      (state.phase == :reported or
         (Map.get(state, :focus) in [:compact, :usage] and state.phase == :ended and
            state.pt == nil)) and
        n == length(state.earlier) + 1

  def precondition(state, {:call, _, :end_held_stream, []}),
    do: state.phase == :unrecorded and not state.lost

  def precondition(state, {:call, _, :mcp_start, [who, _a]}),
    do: state.phase == :running and (who == :parent or Enum.at(state.subs, who - 1) == "running")

  def precondition(state, {:call, _, :mcp_request, [_a]}),
    do: state.phase in [:running, :reported]

  def precondition(state, {:call, _, :tokens, [who, _total]}),
    do:
      state.phase in [:running, :reported] and state.usage != nil and
        (who == :current or state.earlier != [])

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :spawn, [_n | named]}) do
    [model, effort] = if named == [], do: [nil, nil], else: named

    %{
      state
      | subs: state.subs ++ ["running"],
        sub_turns: state.sub_turns ++ [turn(state)],
        models: state.models ++ [shown_model(model, effort)]
    }
  end

  def next_state(state, _result, {:call, _, :name_model, [n, model]}) do
    named = fn
      %{model: nil, effort: effort} when model != nil -> shown_model(model, effort)
      shown -> shown
    end

    %{state | models: List.update_at(state.models, n - 1, named)}
  end

  def next_state(state, _result, {:call, _, :mcp_start, [who, a]}),
    do: %{state | calls: state.calls ++ [%{who: who, turn: turn(state), args: a}]}

  def next_state(state, _result, {:call, _, :mcp_request, [a]}) do
    case claimable(state, a) do
      [first | rest] = matching ->
        calls = List.delete(state.calls, first)

        case group(state, matching) do
          [_] ->
            %{state | calls: calls}

          runs ->
            marked =
              Enum.map(calls, fn call ->
                if call in rest,
                  do: Map.update(call, :ambiguous, runs, &Enum.uniq(&1 ++ runs)),
                  else: call
              end)

            %{state | calls: marked}
        end

      [] ->
        state
    end
  end

  def next_state(state, _result, {:call, _, :app, [_n, answered]}),
    do: %{state | apps: state.apps ++ [answered]}

  def next_state(state, _result, {:call, _, :search, [_n, finished]}),
    do: %{state | searches: state.searches ++ [if(finished, do: "completed", else: "running")]}

  def next_state(state, _result, {:call, _, :start_change, [n, change]}),
    do: put_in(state.files[n], shown_change(:parent, n, change, "running"))

  # An end that names no files leaves those its start named; of a change never heard of
  # there is then nothing to show.
  def next_state(state, _result, {:call, _, :end_change, [{who, n}, change, status]}) do
    status = if status == "declined", do: "cancelled", else: status

    case {change, state.files} do
      {:none, %{^n => file}} -> put_in(state.files[n], %{file | status: status})
      {:none, _files} -> state
      _ -> put_in(state.files[n], shown_change(who, n, change, status))
    end
  end

  def next_state(state, _result, {:call, _, :plan, [steps]}) do
    done = if Enum.all?(steps, &(&1 == "completed")), do: "completed", else: "active"
    plan = {done, Enum.map(steps, &if(&1 == "inProgress", do: "running", else: &1))}

    earlier =
      if state.planned,
        do: Enum.drop(state.plans, -1),
        else: Enum.map(state.plans, &replaced/1)

    %{state | plans: earlier ++ [plan], planned: true}
  end

  def next_state(state, _result, {:call, _, :report, [n, reported]}) do
    subs =
      List.update_at(state.subs, n - 1, fn
        "running" -> @shown[reported]
        ended -> ended
      end)

    %{state | subs: subs}
  end

  def next_state(state, _result, {:call, _, :own_end, [n, how]}) do
    subs =
      List.update_at(state.subs, n - 1, fn
        "running" -> @own_end[how]
        ended -> ended
      end)

    %{state | subs: subs}
  end

  # A left-over provider turn ends late: as Codex says, or interrupted with its
  # app-server, however that dies. The run stays as it was recorded; what a compaction
  # in the turn dropped goes back when Codex reports that end.
  def next_state(%{phase: :leftover} = state, _result, {:call, _, :end_turn, [kind]}) do
    dead? = kind in [:stream, :deaf, :mute, :large]
    # One already recorded as stopped (`stop_ignored/0`) stays so.
    pt =
      cond do
        state.pt != "running" -> state.pt
        dead? -> "interrupted"
        true -> Atom.to_string(kind)
      end

    state = if state.compacted and not dead?, do: restored(state), else: state
    %{state | phase: :ended, pt: pt, compacted: false}
  end

  # A compaction in a left-over turn, or a late one of a goal's, is no item of the
  # thread's.
  def next_state(%{phase: phase} = state, _result, {:call, _, :compact, []})
      when phase in [:leftover, :late],
      do: %{state | compacted: true}

  def next_state(state, _result, {:call, _, :refuse_inject, []}), do: %{state | refusing: true}

  # Codex starts a turn for a goal after the run that waited on it ended: the runtime
  # stops it, and Codex runs on until it reports the turn's end, when what a compaction
  # in it dropped goes back.
  def next_state(state, _result, {:call, _, :late_goal_turn, []}), do: %{state | phase: :late}

  def next_state(state, _result, {:call, _, :end_late, []}) do
    state = if state.compacted, do: restored(state), else: state
    %{state | phase: :reported}
  end

  def next_state(state, _result, {:call, _, :compact, []}),
    do: %{state | compactions: state.compactions ++ ["completed"], compacted: true}

  # Between turns, what a compaction dropped goes back at once, or, refused, stays due.
  def next_state(state, _result, {:call, _, :compact_idle, []}),
    do: restored(%{state | compacted: true})

  # Codex acknowledges the stop and goes on past its deadline: the run and its provider
  # turn read stopped, the turn left over.
  def next_state(state, _result, {:call, _, :stop_ignored, []}),
    do: %{
      state
      | phase: :leftover,
        run: "interrupted",
        pt: "interrupted",
        plans: planned(state, "interrupted")
    }

  # What a compaction inside the turn dropped goes back once Codex reports the turn's
  # end; an app-server gone took it along.
  def next_state(%{phase: :running} = state, _result, {:call, _, :end_turn, [kind]}) do
    state =
      cond do
        not state.compacted -> state
        kind in [:completed, :failed, :interrupted] -> restored(state)
        true -> %{state | compacted: false}
      end

    turn_ended(state, kind)
  end

  # The stream dies after Codex reported the turn's end: the run keeps how
  # the turn ended, and subagents it left running fail with the stream.
  def next_state(state, _result, {:call, _, :end_stream, []}),
    do: %{state | phase: :ended, subs: settle(state, "failed")}

  # The store refuses the turn's writes: nothing changes on the thread yet. The
  # runtime stops the turn, which Codex ends as interrupted or keeps running.
  def next_state(state, _result, {:call, _, :fail_write, [how, _scope]}),
    do: %{
      state
      | phase: :unrecorded,
        held: if(how == :stopped, do: "interrupted", else: "running"),
        searches: nil
    }

  def next_state(state, _result, {:call, _, :fail_end, [kind, _scope]}),
    do: %{state | phase: :unrecorded, held: Atom.to_string(kind), searches: nil}

  # The next message stops the left-over provider turn first. Codex ends it, and the
  # message's turn runs, after what a compaction in the left-over turn dropped went
  # back; or acknowledges the stop and goes on, and the message's run fails, the
  # provider turn still left over.
  def next_state(state, _result, {:call, _, :follow_up, [:honoured]}) do
    # Refused at the left-over turn's end, it goes back as the message's turn starts.
    state = if state.compacted, do: restored(state), else: state
    state = if state.compacted, do: restored(state), else: state

    %{
      state
      | phase: :ended,
        pt: "interrupted",
        follows: state.follows ++ ["completed"],
        log: logged(state, :start)
    }
  end

  def next_state(state, _result, {:call, _, :follow_up, [:ignored]}),
    do: %{state | phase: :leftover, follows: state.follows ++ ["failed"]}

  # The run ends outside the runtime (cancelled, rolled back) while Codex goes on with
  # its turn: the provider turn still reads running, and the next message stops it
  # first, as a left-over one (#34639).
  def next_state(state, _result, {:call, _, :abandon, [status]}),
    do: %{state | phase: :abandoned, run: status, pt: "running", searches: nil, plans: nil}

  def next_state(state, _result, {:call, _, :end_held_stream, []}), do: %{state | lost: true}

  # A hook that stopped the turn says why; one that ran to the end says nothing.
  def next_state(state, _result, {:call, _, :hook, [event, true]}),
    do: %{state | hook: "#{event} hook (project): #{@hook_reason}"}

  # The left-over turn ends as Codex said, or with the runtime its app-server went with.
  def next_state(state, _result, {:call, _, :crash_leftover, [ended]}),
    do: %{state | phase: :ended, pt: ended || "interrupted"}

  # The next turn runs; the subagents the earlier ones left running carry on, unless
  # the codex command was upgraded: the turn's new app-server does not hold them.
  # Context Codex refused to take back after the last turn goes back before this one
  # starts, on the same app-server: a new one never had the context to lose.
  def next_state(state, _result, {:call, _, :next_turn, [_n]}) do
    state =
      cond do
        not state.compacted -> state
        state.upgraded or state.phase != :reported -> %{state | compacted: false}
        true -> restored(state)
      end

    %{
      state
      | phase: :running,
        run: "running",
        held: nil,
        pt: nil,
        earlier: state.earlier ++ [state.run],
        subs: if(state.upgraded, do: settle(state, "interrupted"), else: state.subs),
        upgraded: false,
        planned: false,
        hook: nil,
        log: logged(state, :start),
        usage: state.usage && Map.update!(state.usage, :turns, &(&1 ++ [unused()]))
    }
  end

  def next_state(state, _result, {:call, _, :tokens, [who, total]}) do
    i = if who == :current, do: -1, else: -2
    named = &Map.update!(state.usage, :turns, fn turns -> List.update_at(turns, i, &1) end)
    old? = who == :earlier and state.phase == :running and List.last(state.usage.turns).used

    usage =
      case {state.usage.total, total} do
        {_, :none} ->
          named.(&%{&1 | whole: false})

        {{input, output}, {i, o}} when i >= input and o >= output ->
          %{named.(&%{&1 | used: plus(&1.used, {i - input, o - output})}) | total: total}

        _ ->
          if old?, do: state.usage, else: %{named.(&%{&1 | whole: false}) | total: total}
      end

    %{state | usage: usage}
  end

  def next_state(state, _result, {:call, _, :upgrade, []}), do: %{state | upgraded: true}

  # The run fails. A turn Codex reported completed or failed leaves its subagents
  # carrying on, reports of them still to come; an app-server gone took them with it.
  def next_state(state, _result, {:call, _, :recover, []}) do
    state = %{state | plans: planned(state, "failed")}
    failed = %{state | run: "failed", subs: settle(state, "failed"), pt: state.held}

    cond do
      state.lost ->
        pt = if state.held == "running", do: "interrupted", else: state.held
        %{failed | phase: :ended, pt: pt}

      state.held in ~w(completed failed) ->
        %{state | phase: :reported, run: "failed", pt: state.held}

      state.held == "running" ->
        %{failed | phase: :leftover}

      true ->
        %{failed | phase: :ended}
    end
  end

  def next_state(state, _result, _call), do: state

  # What a subagent of `model` (nil: none named yet) and its thread show.
  defp shown_model(model, effort),
    do: %{model: model, thread: model || "gpt-5.4", effort: effort}

  defp plus(nil, rise), do: rise
  defp plus({input, output}, {i, o}), do: {input + i, output + o}

  # Each turn's recorded usage: its status and tokens.
  defp recorded(state) do
    for {turn, run} <- Enum.zip(state.usage.turns, state.earlier ++ [state.run]) do
      case turn do
        %{used: used} when used in [nil, {0, 0}] -> {"unavailable", {nil, nil}}
        %{whole: true, used: used} when run == "completed" -> {"complete", used}
        %{used: used} -> {"partial", used}
      end
    end
  end

  # The turn running now, or last: 1 for the first.
  defp turn(state), do: length(state.earlier) + 1

  # The rest of the model's state as the running turn ends `kind` way.
  defp turn_ended(state, kind) do
    ended =
      case kind do
        :completed -> "completed"
        :interrupted -> "interrupted"
        _ -> "failed"
      end

    files =
      Map.new(state.files, fn
        {n, %{status: "running"} = file} -> {n, %{file | status: ended}}
        file -> file
      end)

    plans = planned(state, if(kind == :completed, do: "completed"))
    state = %{state | plans: plans, files: files}

    case kind do
      :completed ->
        %{state | phase: :reported, run: "completed", searches: searched(state, "cancelled")}

      :failed ->
        %{state | phase: :reported, run: "failed", searches: searched(state, "failed")}

      :interrupted ->
        %{
          state
          | phase: :reported,
            run: "interrupted",
            subs: settle(state, "interrupted"),
            searches: searched(state, "interrupted")
        }

      # A write the app-server no longer takes, or output it closed while it runs
      # on, retires it, as its death does.
      dead when dead in [:stream, :deaf, :mute, :large] ->
        %{
          state
          | phase: :ended,
            run: "failed",
            subs: settle(state, "failed"),
            searches: searched(state, "failed")
        }
    end
  end

  # The context a compaction dropped goes back to Codex, or (`refusing`) Codex refuses it
  # and it stays due.
  defp restored(%{refusing: true} = state),
    do: %{state | refusing: false, injects: state.injects + 1, log: logged(state, :inject)}

  defp restored(state),
    do: %{state | compacted: false, injects: state.injects + 1, log: logged(state, :inject)}

  defp logged(%{log: nil}, _entry), do: nil
  defp logged(state, entry), do: state.log ++ [entry]

  # The calls a request with arguments `a` may take, in start order: the running
  # turn's own, and those of subagents still running.
  defp claimable(state, a) do
    Enum.filter(state.calls, fn
      %{args: ^a, who: :parent, turn: t} -> state.phase == :running and t == turn(state)
      %{args: ^a, who: n} when is_integer(n) -> Enum.at(state.subs, n - 1) == "running"
      _ -> false
    end)
  end

  defp origin(_state, %{who: :parent, turn: t}), do: t
  defp origin(state, %{who: n}), do: Enum.at(state.sub_turns, n - 1)

  # What file change `n` of `who` shows: whose thread it is in, how it ended, the file it
  # is named after, the changed lines of its diff and how many it says there are.
  defp shown_change(who, n, change, status) do
    {name, lines, counts} =
      case change do
        :update -> {"f#{n}", ["-old", "+new"], {1, 1}}
        :add -> {"f#{n}", ["+one", "+two"], {2, 0}}
        :delete -> {"f#{n}", ["-gone"], {0, 1}}
        :move -> {"moved#{n}", ["-old", "+new"], {1, 1}}
        :two -> {"f#{n}", ["-old", "+new", "+one", "+two"], {3, 1}}
        :short -> {"f#{n}", ["-old", "+new"], {nil, nil}}
        :none -> {nil, [], {nil, nil}}
      end

    %{who: who, status: status, name: name, lines: lines, counts: counts}
  end

  # The same change as Codex tells of it.
  defp told_change(_n, :none), do: []

  defp told_change(n, :two),
    do: told_change(n, :update) ++ [codex_change("g#{n}", "add", "one\ntwo\n")]

  defp told_change(n, :add), do: [codex_change("f#{n}", "add", "one\ntwo\n")]
  defp told_change(n, :delete), do: [codex_change("f#{n}", "delete", "gone\n")]

  defp told_change(n, :short),
    do: [codex_change("f#{n}", "update", "@@ -7,2 +7,2 @@\n-old\n+new\n")]

  defp told_change(n, change) do
    told = codex_change("f#{n}", "update", "@@ -7 +7 @@\n-old\n+new\n")
    [if(change == :move, do: put_in(told["kind"]["move_path"], "moved#{n}"), else: told)]
  end

  defp codex_change(path, kind, diff),
    do: %{"path" => path, "kind" => %{"type" => kind}, "diff" => diff}

  # The searches still running end `status` with their turn.
  defp searched(%{searches: nil}, _status), do: nil

  defp searched(state, status),
    do: Enum.map(state.searches, &if(&1 == "running", do: status, else: &1))

  # An earlier turn's plan once a later one has its own.
  defp replaced({"active", steps}), do: {"superseded", steps}
  defp replaced(plan), do: plan

  # The running turn's plan as its run ends `status`; earlier turns' already ended.
  defp planned(%{planned: true, plans: [_ | _] = plans}, status) do
    List.update_at(plans, -1, fn {before, steps} ->
      {done, now} = if status == "completed", do: {status, status}, else: {before, "pending"}
      {done, Enum.map(steps, &if(&1 == "running", do: now, else: &1))}
    end)
  end

  defp planned(%{plans: plans}, _status), do: plans

  defp settle(state, status),
    do:
      Enum.map(state.subs, fn
        "running" -> status
        ended -> ended
      end)

  # The runs a request taking the first of `matching` may be for: those of every call
  # it may take, after the runs of an ambiguity the first was left waiting in.
  defp group(state, [first | _] = matching),
    do: Enum.uniq(Map.get(first, :ambiguous, []) ++ Enum.map(matching, &origin(state, &1)))

  # A request is the run of every call it may take, or ambiguous between their runs.
  # With none, it may still be guessed from calls already taken, but never ambiguous.
  def postcondition(state, {:call, _, :mcp_request, [a]}, reply) do
    case claimable(state, a) do
      [] ->
        not match?({:ambiguous, _}, reply)

      matching ->
        case group(state, matching) do
          [run] -> reply == {:ok, run}
          runs -> reply == {:ambiguous, runs}
        end
    end
  end

  def postcondition(state, {:call, _, name, _} = call, seen) do
    expected = next_state(state, nil, call)

    seen.run == expected.run and seen.subs == expected.subs and
      seen.earlier == expected.earlier and seen.apps == expected.apps and
      seen.follows == expected.follows and seen.strays == 0 and
      seen.open_children == 0 and
      (expected.searches == nil or seen.searches == expected.searches) and
      (expected.plans == nil or seen.plans == expected.plans) and
      seen.files == expected.files and seen.models == expected.models and
      seen.compactions == expected.compactions and seen.injects == expected.injects and
      (expected.log == nil or seen.log == expected.log) and
      (expected.pt == nil or seen.pt == expected.pt) and
      (name != :recover or seen.on_time) and
      (name != :next_turn or seen.restarted == (state.upgraded or state.phase == :ended)) and
      (expected.usage == nil or seen.usages == recorded(expected)) and
      stopped_by?(state, call, seen) and died?(state, call, seen)
  end

  # A run whose app-server died says how it ended.
  defp died?(%{phase: :running}, {:call, _, :end_turn, [:stream]}, seen),
    do: String.starts_with?(seen.failure || "", "Codex was terminated by SIGKILL. ")

  defp died?(%{phase: :running}, {:call, _, :end_turn, [:large]}, seen),
    do: seen.failure == "Codex sent a message too large to read."

  defp died?(_state, _call, _seen), do: true

  # A turn Codex reports interrupted reads as stopped by the hook that stopped it.
  defp stopped_by?(%{phase: :running} = state, {:call, _, :end_turn, [:interrupted]}, seen),
    do: seen.stopped_by == (state.hook || "Stopped by the provider")

  defp stopped_by?(_state, _call, _seen), do: true

  # --- commands ------------------------------------------------------------------

  # Codex starts subagent `n`, still working on its task: a command running in its
  # own thread. Its start names its `model` and `effort`, or nil.
  def spawn(n, model \\ nil, effort \\ nil) do
    started =
      n
      |> collab("inProgress", %{"status" => "running"})
      |> put_in(["item", "model"], model)
      |> put_in(["item", "reasoningEffort"], effort)

    notify("item/started", started)
    await_until(fn -> length(observed().subs) >= n end, "subagent #{n} never showed")

    notify("item/started", %{
      "threadId" => "native-child-#{n}",
      "turnId" => "native-child-turn-#{n}",
      "item" => %{"type" => "commandExecution", "id" => "child-cmd-#{n}", "command" => "ls lib"}
    })

    settle_runtime()
    observed()
  end

  # Codex tells of the spawn of subagent `n` again, now with its `model`, or nil.
  def name_model(n, model) do
    told = collab(n, "completed", %{"status" => "running"})
    notify("item/completed", put_in(told, ["item", "model"], model))
    settle_runtime()
    observed()
  end

  # The MC was updated while subagent `n` ran: what the runtime has of it is an older MC's.
  def older_mc(n) do
    {pid, _} = runtime()

    :sys.replace_state(pid, fn runtime ->
      update_in(runtime.subagents["native-child-#{n}"], &Map.delete(&1, :model_unknown))
    end)

    observed()
  end

  # Codex finishes MCP tool call `n`, naming an app whose server answers the read
  # of its document or never does. An answered app lands on the item; the
  # `:settle` call is answered either way, the read being off the runtime.
  def app(n, answered) do
    uri = if answered, do: "ui://weather/forecast.html", else: "ui://weather/slow.html"

    notify("item/completed", %{
      "threadId" => Process.get(:native_thread),
      "turnId" => Process.get(:native_turn),
      "item" => %{
        "type" => "mcpToolCall",
        "id" => "mcp-app-#{n}",
        "server" => "weather",
        "tool" => "get_forecast",
        "arguments" => %{},
        "status" => "completed",
        "result" => %{"content" => [%{"type" => "text", "text" => "Sunny"}]},
        "error" => nil,
        "mcpAppResourceUri" => uri
      }
    })

    settle_runtime()
    if answered, do: await_until(fn -> Enum.at(observed().apps, n - 1) == true end, "no app")
    observed()
  end

  # The turn (`:parent`) or subagent `n` starts an MCP tool call with arguments `a`.
  def mcp_start(who, a) do
    id = "mcp-call-#{System.unique_integer([:positive])}"

    {thread, turn} =
      if who == :parent,
        do: {Process.get(:native_thread), Process.get(:native_turn)},
        else: {"native-child-#{who}", "native-child-turn-#{who}"}

    notify("item/started", %{
      "threadId" => thread,
      "turnId" => turn,
      "item" => %{
        "type" => "mcpToolCall",
        "id" => id,
        "server" => "hal-c2",
        "tool" => "page_write",
        "arguments" => %{"a" => a},
        "status" => "inProgress"
      }
    })

    settle_runtime()
    observed()
  end

  # The MC asks which run a request with arguments `a` is for, as the page tools do:
  # each run as its turn's number, 1 for the first.
  def mcp_request(a) do
    turns = Process.get(:earlier) ++ [Process.get(:run)]

    number = fn run ->
      case Enum.find_index(turns, &(&1 == run)) do
        nil -> run
        i -> i + 1
      end
    end

    case HalC2.Codex.ThreadRuntime.mcp_origin_run_id(@tid, "page_write", %{"a" => a}) do
      {:ok, run} -> {:ok, number.(run)}
      {:ambiguous, runs} -> {:ambiguous, Enum.map(runs, number)}
      other -> other
    end
  end

  # Codex starts web search `n` in the turn, and reports it finished or never does.
  def search(n, finished) do
    item = %{
      "type" => "webSearch",
      "id" => "search-#{n}",
      "action" => %{"type" => "search", "queries" => ["query #{n}"]}
    }

    params = %{"threadId" => Process.get(:native_thread), "turnId" => Process.get(:native_turn)}
    notify("item/started", Map.put(params, "item", item))
    if finished, do: notify("item/completed", Map.put(params, "item", item))
    settle_runtime()
    observed()
  end

  # Codex starts file change `n` in the turn.
  def start_change(n, change), do: change("item/started", :parent, n, change, "inProgress")

  # Codex reports file change `n` ended, in the turn or in a subagent's.
  def end_change({who, n}, change, status),
    do: change("item/completed", who, n, change, status)

  defp change(event, who, n, change, status) do
    {thread, turn} =
      if who == :parent,
        do: {Process.get(:native_thread), Process.get(:native_turn)},
        else: {"native-child-#{who}", "native-child-turn-#{who}"}

    notify(event, %{
      "threadId" => thread,
      "turnId" => turn,
      "item" => %{
        "type" => "fileChange",
        "id" => "change-#{n}",
        "changes" => told_change(n, change),
        "status" => status
      }
    })

    settle_runtime()
    observed()
  end

  # Codex reports the conversation's running total, naming the turn running (or last), or
  # the one before.
  def tokens(who, total) do
    turn = Process.get(if who == :current, do: :native_turn, else: :earlier_native_turn)

    usage =
      case total do
        {input, output} -> %{"total" => %{"inputTokens" => input, "outputTokens" => output}}
        :none -> %{}
      end

    notify("thread/tokenUsage/updated", %{
      "threadId" => Process.get(:native_thread),
      "turnId" => turn,
      "tokenUsage" => Map.put(usage, "last", %{"totalTokens" => 7, "inputTokens" => 7})
    })

    settle_runtime()
    observed()
  end

  # Codex sends the turn's plan, `steps` its steps' statuses.
  def plan(steps) do
    notify("turn/plan/updated", %{
      "threadId" => Process.get(:native_thread),
      "turnId" => Process.get(:native_turn),
      "plan" =>
        for({status, n} <- Enum.with_index(steps, 1), do: %{"step" => "#{n}", "status" => status})
    })

    settle_runtime()
    observed()
  end

  # A Codex hook for `event` finishes its run in the turn: it stopped the turn, or (not
  # `stopped`) ran to the end, its stop entry then no reason of the turn's.
  def hook(event, stopped) do
    notify("hook/completed", %{
      "threadId" => Process.get(:native_thread),
      "turnId" => Process.get(:native_turn),
      "run" => %{
        "id" => "hook-#{System.unique_integer([:positive])}",
        "eventName" => event,
        "source" => "project",
        "status" => if(stopped, do: "stopped", else: "completed"),
        "entries" => [
          %{"kind" => "warning", "text" => "Context is nearly full"},
          %{"kind" => "stop", "text" => @hook_reason}
        ]
      }
    })

    settle_runtime()
    observed()
  end

  # Codex compacts the conversation inside the running turn. Context put back into the
  # turn reads to Codex as more of its input, so it compacts again: played while the
  # context keeps coming back, up to twice more.
  def compact, do: compact_round(2)

  defp compact_round(more) do
    before = injects()
    turn = Process.get(:late_turn) || Process.get(:native_turn)
    params = %{"threadId" => Process.get(:native_thread), "turnId" => turn}

    item = %{
      "type" => "contextCompaction",
      "id" => "compaction-#{System.unique_integer([:positive])}"
    }

    notify("item/started", Map.put(params, "item", item))
    notify("item/completed", Map.put(params, "item", item))
    settle_runtime()
    if more > 0 and injects() > before, do: compact_round(more - 1), else: observed()
  end

  # Codex compacts the conversation between turns, in no turn of its own.
  def compact_idle do
    item = %{
      "type" => "contextCompaction",
      "id" => "compaction-#{System.unique_integer([:positive])}"
    }

    params = %{"threadId" => Process.get(:native_thread), "item" => item}
    notify("item/started", params)
    notify("item/completed", params)
    settle_runtime()
    observed()
  end

  # The app-server refuses the next context put back to it.
  def refuse_inject do
    File.write!(Process.get(:refuse_inject), "")
    observed()
  end

  # Codex starts a turn for its goal, active again, after the run that waited on it
  # ended, and goes on with it when the runtime stops it.
  def late_goal_turn do
    thread = Process.get(:native_thread)
    late = "late-#{System.unique_integer([:positive])}"
    Process.put(:late_turn, late)
    File.write!(Process.get(:ignore_interrupt), "")
    goal = %{"objective" => "Keep going", "status" => "active"}
    notify("thread/goal/updated", %{"threadId" => thread, "goal" => goal})
    notify("turn/started", %{"threadId" => thread, "turn" => %{"id" => late}})
    settle_runtime()
    observed()
  end

  # Codex reports the late turn ended, and the goal gone.
  def end_late do
    thread = Process.get(:native_thread)
    late = Process.delete(:late_turn)
    turn = %{"id" => late, "status" => "interrupted"}
    notify("turn/completed", %{"threadId" => thread, "turn" => turn})
    notify("thread/goal/cleared", %{"threadId" => thread})
    File.rm(Process.get(:ignore_interrupt))
    settle_runtime()
    observed()
  end

  # The run is stopped with no user waiting on it, as for a restart, and Codex acknowledges
  # the stop but goes on with the turn past its deadline.
  def stop_ignored do
    File.write!(Process.get(:ignore_interrupt), "")
    :ok = HalC2.Codex.ThreadRuntime.interrupt(@tid, Process.get(:run))
    await_until(fn -> observed().run == "interrupted" end, "the stop never landed")
    settle_runtime()
    observed()
  end

  # Codex reports subagent `n` as `reported` (a state that ends it).
  def report(n, reported) do
    notify(
      "item/completed",
      collab(n, "completed", %{"status" => reported, "message" => "result #{n}"})
    )

    settle_runtime()
    observed()
  end

  # Subagent `n`'s own thread ends its turn, `how`: nothing more of it is to come.
  def own_end(n, how) do
    notify("turn/completed", %{
      "threadId" => "native-child-#{n}",
      "turn" => %{"id" => "native-child-turn-#{n}", "status" => how}
    })

    settle_runtime()
    observed()
  end

  # The turn ends: as Codex reports it, or with its app-server dying mid-turn.
  def end_turn(:stream) do
    kill_app_server()

    await_until(
      fn -> observed().run != "running" and observed().pt != "running" end,
      "the run never ended"
    )

    settle_runtime()
    observed()
  end

  # The app-server stops reading its input but keeps its output open; the next
  # thing written to it fails.
  def end_turn(:deaf) do
    {_, runtime} = runtime()
    {:ok, _} = HalC2.JsonRpc.Connection.call(runtime.conn, "test/deaf", %{})
    HalC2.JsonRpc.Connection.notify(runtime.conn, "test/ping", nil)

    await_until(
      fn -> observed().run != "running" and observed().pt != "running" end,
      "the run never ended"
    )

    settle_runtime()
    observed()
  end

  # The app-server closes its output and runs on: nothing more can be reported.
  def end_turn(:mute) do
    {_, runtime} = runtime()
    HalC2.JsonRpc.Connection.notify(runtime.conn, "test/mute", nil)

    await_until(
      fn -> observed().run != "running" and observed().pt != "running" end,
      "the run never ended"
    )

    settle_runtime()
    observed()
  end

  # The app-server sends a message past the longest the MC takes, and runs on.
  def end_turn(:large) do
    {_, runtime} = runtime()
    HalC2.JsonRpc.Connection.notify(runtime.conn, "test/large", %{"bytes" => 200_001})

    await_until(
      fn -> observed().run != "running" and observed().pt != "running" end,
      "the run never ended"
    )

    settle_runtime()
    observed()
  end

  def end_turn(kind) do
    status = Atom.to_string(kind)

    turn =
      %{"id" => Process.get(:native_turn), "status" => status}
      |> then(fn turn ->
        if kind == :failed,
          do: Map.put(turn, "error", %{"message" => "the turn failed"}),
          else: turn
      end)

    notify("turn/completed", %{"turn" => turn})

    await_until(
      fn -> observed().run != "running" and observed().pt != "running" end,
      "the run never ended"
    )

    settle_runtime()
    observed()
  end

  # The store refuses the thread's writes from Codex's next event on, which the
  # runtime stops the turn for: Codex ends it, or (`:ignored`) keeps it past the stop's
  # deadline. Returns once TurnWatch holds the run's end and the store refused it.
  def fail_write(how, scope) do
    if how == :ignored, do: File.write!(Process.get(:ignore_interrupt), "")
    refuse(scope)
    notify("item/started", message_item("inProgress"))
    unrecorded()
  end

  # The store refuses the thread's writes from the turn's own end on.
  def fail_end(kind, scope) do
    refuse(scope)
    turn = %{"id" => Process.get(:native_turn), "status" => Atom.to_string(kind)}

    turn =
      if kind == :failed,
        do: Map.put(turn, "error", %{"message" => "the turn failed"}),
        else: turn

    notify("turn/completed", %{"turn" => turn})
    unrecorded()
  end

  # The store takes writes again; TurnWatch's next try records the run, and with its
  # app-server gone, the runtime's (if it lives) the provider turn it left running. A
  # try that took the runtime for alive records the run alone; the try after it ends
  # the subagents that went with the app-server.
  def recover do
    HalC2.Test.Machines.refuse_changes(nil)
    File.rm(Process.get(:ignore_interrupt))

    await_until(
      fn ->
        seen = observed()

        seen.run != "running" and
          not (Process.get(:lost, false) and "running" in [seen.pt | seen.subs])
      end,
      "the run was never recorded"
    )

    settle_runtime()
    run = current(@tid) |> StreamState.list("run") |> Enum.find(&(&1["id"] == Process.get(:run)))
    Map.put(observed(), :on_time, run["completedAt"] == Process.get(:failed_at))
  end

  # The next message to the thread, while its provider turn is left over: Codex ends
  # the left-over turn when the message's stop reaches it, or (`:ignored`) goes on.
  # Either way the left-over turn first reports an answer, an approval and a subagent,
  # which the message's run, waiting for it, does not take (`strays`).
  def follow_up(how) do
    ignore = Process.get(:ignore_interrupt)
    if how == :honoured, do: File.rm(ignore), else: File.write!(ignore, "")
    File.write!(ignore <> "-reports", "")

    n = length(observed().follows) + 1
    selection = %{"instanceId" => "codex", "model" => "gpt-5.4"}

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m#{n + 1}",
        "text" => "Next",
        "attachments" => [],
        "modelSelection" => selection,
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    await_until(
      fn ->
        follows = observed().follows
        length(follows) == n and List.last(follows) in ~w(completed failed interrupted)
      end,
      "the next message's run never ended"
    )

    settle_runtime()
    observed()
  end

  # The runtime crashes while the store refuses the thread's writes, its provider turn
  # still left over, or (`ended`) with Codex's end of it refused, and the store recovers.
  def crash_leftover(ended) do
    refuse(:thread)
    {pid, runtime} = runtime()

    if ended do
      %{turn: turn, thread: thread} = runtime.leftover

      notify("turn/completed", %{
        "threadId" => thread,
        "turn" => %{"id" => turn, "status" => ended}
      })

      settle_runtime()
    end

    ref = Process.monitor(pid)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    after
      @wait_ms -> :ok
    end

    HalC2.Test.Machines.refuse_changes(nil)
    await_until(fn -> observed().pt != "running" end, "the left-over turn never ended")
    observed()
  end

  # The run and its attempt end in the store as `status`, the provider turn left
  # running and the runtime still driving it, as a cancel or rollback that missed the
  # runtime leaves them.
  def abandon(status) do
    run_id = Process.get(:run)
    at = HalC2.Orchestration.Entities.now()

    :ok =
      HalC2.Streams.transact(@tid, :thread, fn stream ->
        run = StreamState.get(stream, "run")[run_id]
        ended = &Map.merge(&1, %{"status" => status, "completedAt" => at})

        changes =
          [
            Orchestration.upsert(stream, "run", run_id, ended),
            Orchestration.upsert(stream, "run-attempt", run["activeAttemptId"], ended)
          ]
          |> Enum.filter(&is_tuple/1)

        {changes, :ok}
      end)

    HalC2.Orchestration.TurnWatch.release(run_id)
    observed()
  end

  # The next message to the thread after Codex reported its turn ended: a turn of its
  # own on the same app-server, left open. Its message is not a follow-up (`m<n>`).
  def next_turn(n) do
    {_, %{conn: conn}} = runtime()
    Process.put(:earlier, Process.get(:earlier) ++ [Process.get(:run)])
    Process.put(:earlier_native_turn, Process.get(:native_turn))
    selection = %{"instanceId" => "codex", "model" => "gpt-5.4"}

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "next-#{n}",
        "text" => "wait for it",
        "attachments" => [],
        "modelSelection" => selection,
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    await_turn("next-#{n}")
    settle_runtime()
    {_, runtime} = runtime()
    Map.put(observed(), :restarted, runtime.conn != conn)
  end

  # The codex command is upgraded in place, between turns, as a package manager does.
  def upgrade do
    File.write!(Process.get(:codex), "# upgraded\n", [:append])
    observed()
  end

  defp refuse(:thread), do: HalC2.Test.Machines.refuse_changes(@tid)

  defp refuse(:all),
    do: HalC2.Prop.put_env(:store_hook, {__MODULE__, :refuse_every, []})

  # The store refuses every stream's changes, as a full disk does.
  def refuse_every(:append_change, _stream_id) do
    if self() == Process.whereis(HalC2.Store), do: raise("the disk is full"), else: :ok
  end

  def refuse_every(_stage, _stream_id), do: :ok

  defp unrecorded do
    {:unrecorded, at} = HalC2.Orchestration.TurnWatch.attempted(Process.get(:run))
    Process.put(:failed_at, at)
    settle_runtime()
    observed()
  end

  # The app-server dies after Codex reported the turn's end, while subagents
  # that turn left running carry on in their own threads.
  def end_stream do
    kill_app_server()

    await_until(
      fn -> Enum.all?(observed().subs, &(&1 != "running")) end,
      "the subagents never settled"
    )

    settle_runtime()
    observed()
  end

  # The app-server dies while the store still refuses the run's end: the runtime,
  # failing to record what went with it, may go too.
  def end_held_stream do
    {_, runtime} = runtime()
    ref = Process.monitor(runtime.conn)
    kill_app_server()

    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    after
      @wait_ms -> :ok
    end

    Process.put(:lost, true)
    settle_runtime()
    observed()
  end

  def observe, do: observed()

  # How often the MC put the context back into Codex's history.
  defp injects, do: Enum.count(requests(), &(&1 == "thread/inject_items"))

  # The methods of the requests the MC sent the app-servers, in order, but for one whose
  # line is still being written.
  defp requests do
    case File.read(Process.get(:codex_log)) do
      {:ok, log} ->
        log |> String.split("\n") |> Enum.drop(-1) |> Enum.map(&JSON.decode!(&1)["method"])

      {:error, :enoent} ->
        []
    end
  end

  # --- the real side ---------------------------------------------------------------

  defp message_item(status) do
    %{
      "threadId" => Process.get(:native_thread),
      "turnId" => Process.get(:native_turn),
      "item" => %{
        "type" => "agentMessage",
        "id" => "msg-unrecorded",
        "text" => "",
        "status" => status
      }
    }
  end

  defp collab(n, status, agent_state) do
    %{
      "threadId" => Process.get(:native_thread),
      "turnId" => Process.get(:native_turn),
      "item" => %{
        "type" => "collabAgentToolCall",
        "id" => "collab-#{n}",
        "tool" => "spawnAgent",
        "prompt" => "List the modules in lib",
        "senderThreadId" => Process.get(:native_thread),
        "receiverThreadIds" => ["native-child-#{n}"],
        "status" => status,
        "agentsStates" => %{"native-child-#{n}" => agent_state}
      }
    }
  end

  # As the app-server would send it; the `:settle` call after rides behind it,
  # so what is read back is what its handling committed.
  defp notify(method, params) do
    {pid, runtime} = runtime()
    send(pid, {:json_rpc, runtime.conn, {:notification, method, params}})
  end

  # The fake app-server dies without ending anything, as a crashed Codex does.
  defp kill_app_server do
    {_, runtime} = runtime()
    os_pid = HalC2.Subprocess.os_pid(:sys.get_state(runtime.conn).sub)
    {_, 0} = System.cmd("kill", ["-9", Integer.to_string(os_pid)])
  end

  # A runtime going as it is asked has nothing left to settle.
  defp settle_runtime do
    case Registry.lookup(HalC2.Codex.Registry, @tid) do
      [{pid, _}] -> GenServer.call(pid, :settle)
      [] -> :ok
    end
  catch
    :exit, _ -> :ok
  end

  defp runtime do
    case Registry.lookup(HalC2.Codex.Registry, @tid) do
      [{pid, _}] -> {pid, :sys.get_state(pid)}
      [] -> nil
    end
  end

  defp observed do
    state = current(@tid)
    runs = state |> StreamState.list("run") |> Map.new(&{&1["id"], &1})
    run = runs[Process.get(:run)]
    earlier = Enum.map(Process.get(:earlier), &runs[&1]["status"])
    later = Enum.filter(Map.values(runs), &(&1["ordinal"] > run["ordinal"]))
    # A subagent finishing after a completed turn wakes the thread in a task of its own
    # (`HalC2.Orchestration.Wake`); only the messages sent here are follow-ups.
    follows = Enum.filter(later, &(&1["userMessageId"] =~ ~r/^m\d+$/))
    turn = StreamState.get(state, "provider-turn")[Process.get(:provider_turn)]

    subagents = StreamState.list(state, "subagent")
    turn_items = StreamState.get(state, "turn-item")

    %{
      run: run["status"],
      failure: run["failure"],
      stopped_by: turn_items["turn-item:run:#{run["id"]}:signal:interrupt-result"]["message"],
      earlier: earlier,
      subs: Enum.map(subagents, & &1["status"]),
      models:
        for %{"childThreadId" => child} = sub <- subagents do
          selection = StreamState.get(current(child), "thread")[child]["modelSelection"]
          effort = Enum.find(selection["options"] || [], &(&1["id"] == "reasoningEffort"))
          %{model: sub["model"], thread: selection["model"], effort: effort["value"]}
        end,
      # Subagents shown as ended whose own thread still has work running.
      open_children:
        Enum.count(subagents, fn sub ->
          sub["status"] != "running" and
            sub["childThreadId"]
            |> current()
            |> StreamState.list("turn-item")
            |> Enum.any?(&(&1["status"] == "running"))
        end),
      pt: turn && turn["status"],
      follows: follows |> Enum.sort_by(& &1["ordinal"]) |> Enum.map(& &1["status"]),
      strays:
        Enum.count(
          ~w(message runtime-request subagent turn-item),
          &Enum.any?(Map.keys(StreamState.get(state, &1)), fn id -> id =~ "leftover" end)
        ),
      compactions:
        state
        |> StreamState.list("turn-item")
        |> Enum.filter(&match?(%{"nativeItemRef" => %{"nativeId" => "compaction-" <> _}}, &1))
        |> Enum.sort_by(& &1["ordinal"])
        |> Enum.map(& &1["status"]),
      injects: injects(),
      usages:
        for turn <- state |> StreamState.list("provider-turn") |> Enum.sort_by(& &1["ordinal"]) do
          usage = turn["turnTokenUsage"]
          {usage["usageStatus"], {usage["inputTokens"], usage["outputTokens"]}}
        end,
      log:
        for(
          method <- requests(),
          method in ~w(turn/start thread/inject_items),
          do: if(method == "turn/start", do: :start, else: :inject)
        ),
      plans:
        state
        |> StreamState.list("plan")
        |> Enum.sort_by(&runs[&1["runId"]]["ordinal"])
        |> Enum.map(&{&1["status"], Enum.map(&1["steps"], fn step -> step["status"] end)}),
      searches:
        state
        |> StreamState.list("turn-item")
        |> Enum.filter(&match?(%{"nativeItemRef" => %{"nativeId" => "search-" <> _}}, &1))
        |> Enum.sort_by(& &1["ordinal"])
        |> Enum.map(& &1["status"]),
      files: shown_files(state, subagents),
      apps:
        state
        |> StreamState.list("turn-item")
        |> Enum.filter(&match?(%{"nativeItemRef" => %{"nativeId" => "mcp-app-" <> _}}, &1))
        |> Enum.sort_by(& &1["ordinal"])
        |> Enum.map(&Map.has_key?(&1, "mcpApp"))
    }
  end

  # What each file change shows, by number, in the thread's stream and its subagents'.
  defp shown_files(state, subagents) do
    children =
      for sub <- subagents do
        [_, n] = String.split(sub["nativeTaskRef"]["nativeId"], ":native-child-")
        {String.to_integer(n), current(sub["childThreadId"])}
      end

    for {who, stream} <- [{:parent, state} | children],
        %{"nativeItemRef" => %{"nativeId" => "change-" <> n}} = item <-
          StreamState.list(stream, "turn-item"),
        into: %{} do
      {String.to_integer(n),
       %{
         who: who,
         status: item["status"],
         name: item["fileName"],
         lines:
           for(
             line <- String.split(item["diffStr"] || "", "\n"),
             line =~ ~r/\A[-+](?![-+]{2} )/,
             do: line
           ),
         counts: {item["additions"], item["deletions"]}
       }}
    end
  end

  # Wakes on the stream's own commits; what it waited for never happening is
  # the failure the postcondition then shows, so it returns rather than raises.
  defp await_until(fun, _what, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + @wait_ms

    if fun.() do
      :ok
    else
      receive do
        {:hal_c2_stream, @tid, _} -> await_until(fun, nil, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> :timeout
      end
    end
  end

  defp current(tid), do: HalC2.Streams.Server.state(HalC2.Streams.ensure(tid))
end
