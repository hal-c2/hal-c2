defmodule HalC2.ClaudeSubagentPropTest do
  @moduledoc """
  A state machine over one Claude turn (`HalC2.Claude.ThreadRuntime`) into which the
  test plays Claude's stream-json, interleaving the parent's messages with those its
  subagents send under their tool calls (`parent_tool_use_id`): the parent streams
  and says text (thought first or not: Claude sends a message one block per event, all
  under its id), its finished snapshot settling a streamed message as streamed or
  with text of its own, and runs commands; it starts a subagent and finishes it with its tool
  result; a running subagent streams, says text and runs commands; a subagent this
  runtime never saw, or one already finished, says something.

  The promise: whatever the order, the parent's turn shows exactly the parent's
  messages and commands, a streamed one once with its snapshot's text (Upstream #35037), each subagent's thread exactly its own followed by its
  result (once: a result that repeats its last message with Claude's trailer adds
  nothing), and a stray or late subagent message lands nowhere. A subagent Claude
  resumes with SendMessage though this runtime never saw it start is one like any
  other, opened by the message it was sent; a SendMessage to an agent that never
  becomes a task shows in the parent's turn as the tool call it is. A result for a
  subagent's own launch call in its own stream (a foreground fork's opening note)
  ends nothing. A subagent that completed and that Claude resumes under its own task,
  as it does once work the subagent left running ends, is the same subagent with the
  same thread, running until it completes again, never a second one (Upstream
  #23831); it ends on its task's notification, whose summary is its answer only when it
  said nothing since. An MCP call's tool use
  is a subagent's (`ThreadRuntime.subagent_tool?/2`, which refuses it `delegate_task`)
  exactly while the subagent that made it runs, never Claude's own.

  A launch may name the model. If it does not, the first message the subagent sends that
  names one is what it runs on from then on, whatever its later ones say or leave out. Its
  thread shows the same, its parent's until one is named. So it is too when the MC was
  updated from one that did not keep whether a model was still to come (`older_mc/1`).

  A subagent's command left open ends as its result says; once the user presses Stop,
  a result marked "user-rejected" ends it interrupted. A subagent that ends after the
  Stop (its own call's result, marked or not, or the turn's end) cuts the commands it
  still has open short: they end interrupted, whatever the subagent ends as (Upstream
  #29801). The commands a subagent leaves open when it finishes before any Stop are
  not promised here; a workflow's agent's are, in `claude_workflow_members_prop_test.exs`.

  A file Claude or a subagent edits is shown as the diff Claude reported beside its result,
  when it did, never as the words of the result: those of a refused edit are its failure.

  A steer first asks Claude to move each subagent the turn waits on to the background, and
  no other. One it moved runs on, its launch call answered, until its task's notification
  ends it; one it did not stays the turn's, as if never asked (Upstream #19210).

  The user may stop one background subagent (`subagent.stop`): Claude is asked for that
  one's task alone, and the subagent ends as Claude says it did, stopped or, when it had
  finished already, completed. A stop Claude does not confirm is refused and changes
  nothing. Either way the turn and the other subagents go on.

  The MC may update in place at any point (`upgrade/0`): nothing of this changes, and a
  stop that is out then still is.

  The turn runs on the fake CLI in `test/support/fake_claude.py`, which leaves a turn
  saying "wait" open; the test then sends the runtime Claude's messages itself.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}

  @moduletag timeout: :infinity

  @tid "claude-thread"
  @agents ~w(a1 a2)
  @fake_claude Path.expand("../../test/support/fake_claude.py", __DIR__)
  @wait_ms 10_000

  setup_all do
    # The fake never answers an interrupt and the runtime never settles one itself:
    # the model plays the turn's end (end_turn/0).
    System.put_env("FAKE_CLAUDE_HOLD_INTERRUPT", "1")
    # Nor does a steer end the turn: the model plays what follows it.
    System.put_env("FAKE_CLAUDE_STEER_OPEN", "1")
    timeout = Application.get_env(:hal_c2, :claude_interrupt_timeout_ms)
    Application.put_env(:hal_c2, :claude_interrupt_timeout_ms, 3_600_000)

    on_exit(fn ->
      for name <- ~w(HOLD_INTERRUPT STEER_OPEN BACKGROUND_LOG STOP_TASKS),
          do: System.delete_env("FAKE_CLAUDE_" <> name)

      if timeout,
        do: Application.put_env(:hal_c2, :claude_interrupt_timeout_ms, timeout),
        else: Application.delete_env(:hal_c2, :claude_interrupt_timeout_ms)
    end)

    HalC2.Prop.trap_real_clis(claude_command: ["python3", "-u", @fake_claude])
  end

  property "a Claude turn keeps its subagents' messages in their own threads",
    numtests: HalC2.Prop.numtests(30),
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

  # Upstream #23831, checked by the model on every run: a subagent that completed and
  # that Claude resumes is the same one, running until it completes again.
  test "a completed subagent Claude resumes is the same subagent" do
    replay([
      {:start_agent, ["a1"]},
      {:agent_says, ["a1", 1, false]},
      {:finish_agent, ["a1", nil]},
      {:resume_done, ["a1"]},
      {:agent_says, ["a1", 2, false]},
      {:check, []},
      {:notify_done, ["a1"]},
      {:check, []},
      {:resume_done, ["a1"]},
      {:notify_done, ["a1"]},
      {:check, []}
    ])
  end

  # Few of the runs above get to it, so the model checks it on every run too.
  test "a stop that is out as the MC updates in place still is" do
    replay([
      {:start_agent, ["a1"]},
      {:start_agent, ["a2"]},
      {:steer, [1, ["a1", "a2"]]},
      {:agent_opens, ["a1", 2]},
      {:stop_over_upgrade, ["a1", :stopped]},
      {:check, []},
      {:stop_over_upgrade, ["a2", :completed]},
      {:check, []}
    ])
  end

  # As rare above: a subagent of an older MC's takes the first model a message of its names,
  # unless its launch named one.
  test "a subagent of an older MC's shows the first model it is known to run on" do
    replay([
      {:start_agent, ["a1", nil]},
      {:start_agent, ["a2", "claude-opus-4-6"]},
      {:older_mc, ["a1"]},
      {:older_mc, ["a2"]},
      {:agent_replies_on, ["a1", 1, "<synthetic>"]},
      {:check, []},
      {:agent_replies_on, ["a1", 2, "claude-haiku-4-5"]},
      {:agent_replies_on, ["a2", 3, "claude-haiku-4-5"]},
      {:check, []},
      {:agent_replies_on, ["a1", 4, "claude-opus-4-6"]},
      {:check, []}
    ])
  end

  # Runs `calls` against the model.
  defp replay(calls) do
    start()

    commands =
      for {{name, args}, n} <- Enum.with_index(calls, 1),
          do: {:set, {:var, n}, {:call, __MODULE__, name, args}}

    {history, state, result} = run_commands(__MODULE__, commands)
    assert result == :ok, HalC2.Prop.report(commands, history, state, result)
  after
    HalC2.Prop.stop_services()
  end

  defp start do
    home = HalC2.Prop.scratch_home("claude-subagent")
    work = Path.join(home, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    Application.put_env(:hal_c2, :claude_command, ["python3", "-u", @fake_claude])
    # The subagents a steer asked Claude to move (`steer/2`).
    System.put_env("FAKE_CLAUDE_BACKGROUND_LOG", Path.join(home, "asked"))

    # The tasks it was asked to stop, and how each ended (`stop_agent/2`).
    System.put_env("FAKE_CLAUDE_STOP_TASKS", Path.join(home, "stops"))

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      HalC2.Orchestration.TurnWatch,
      {Registry, keys: :unique, name: HalC2.Claude.Registry},
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Codex.Registry},
        id: :codex_registry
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
    selection = %{"instanceId" => "claudeAgent", "model" => "claude-sonnet-4-6"}

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "Claude",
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

    await_session(System.monotonic_time(:millisecond) + @wait_ms)
  end

  # Until the turn runs: the runtime holds its session and turn by then.
  defp await_session(deadline) do
    run = Enum.find(StreamState.list(current(@tid), "run"), &(&1["status"] == "running"))

    with %{} <- run,
         [{pid, _}] <- Registry.lookup(HalC2.Claude.Registry, @tid),
         %{session: session, turn: %{}} when session != nil <- :sys.get_state(pid) do
      :ok
    else
      _ ->
        receive do
          {:hal_c2_stream, @tid, _} -> await_session(deadline)
        after
          max(deadline - System.monotonic_time(:millisecond), 0) -> raise "no Claude turn"
        end
    end
  end

  defp flush do
    receive do
      {:hal_c2_stream, @tid, _} -> flush()
    after
      0 -> :ok
    end
  end

  # --- model ----------------------------------------------------------------------

  # parent: the parent's texts, in order; open: the text of the message the parent is
  #   streaming, or nil; commands: how many commands the parent ran;
  # agents: name -> %{done: whether its tool result came, said: its texts in order,
  #   run_said: those since it last started or resumed, commands: how many it ran,
  #   model: the first model a message of its named, or nil;
  #   background: whether Claude resumed it after it completed, or a steer moved it to the
  #   background, so its task's notification, not its call's result, ends it};
  #   calls: the id of each tool call left waiting -> the
  #   agent that made it, :parent, or :ended once that agent ended; sends: how many SendMessage calls the parent's
  #   turn shows; n: a counter for unique ids; stopped: whether the user pressed Stop;
  #   ended: whether the turn ended, after which nothing more is said; opens: the id of
  #   each command a subagent left open -> %{agent, status}, its status :unknown when
  #   its subagent finished before any Stop. An agent's status is the subagent's; edits: the
  #   file edits, each {n, who made it, how it ended}, in no order.
  def initial_state,
    do: %{
      parent: [],
      open: nil,
      commands: 0,
      agents: %{},
      calls: %{},
      sends: 0,
      n: 1,
      stopped: false,
      ended: false,
      opens: %{},
      edits: []
    }

  def command(%{ended: true, calls: calls}) do
    frequency([
      {1, {:call, __MODULE__, :owner, [oneof(["call-unknown" | Map.keys(calls)])]}},
      {1, {:call, __MODULE__, :check, []}}
    ])
  end

  def command(%{agents: agents, calls: calls, n: n, open: open} = state) do
    running = for {a, %{done: false}} <- agents, do: a
    launched = for {a, %{done: false, background: false}} <- agents, do: a
    background = for {a, %{done: false, background: true}} <- agents, do: a
    waiting = for {id, %{agent: a, status: "running"}} <- state.opens, do: {id, a}
    done = for {a, %{done: true}} <- agents, do: a
    completed = for {a, %{status: "completed"}} <- agents, do: a
    fresh = @agents -- Map.keys(agents)

    [
      {3, {:call, __MODULE__, :parent_says, [n, boolean()]}},
      {3, {:call, __MODULE__, :parent_streams, [n, open != nil]}},
      {1, {:call, __MODULE__, :parent_runs, [n]}},
      {2, {:call, __MODULE__, :edits, [oneof([:parent | running]), n, edit_end()]}},
      {1, {:call, __MODULE__, :stray, [n]}},
      {1, {:call, __MODULE__, :parent_calls, [n]}},
      {1, {:call, __MODULE__, :send_nobody, [n]}},
      {3, {:call, __MODULE__, :owner, [oneof(["call-unknown" | Map.keys(calls)])]}},
      {2, {:call, __MODULE__, :check, []}},
      {1, {:call, __MODULE__, :upgrade, []}}
    ]
    |> Kernel.++(
      if open, do: [{2, {:call, __MODULE__, :parent_closes, [open, boolean()]}}], else: []
    )
    |> Kernel.++(
      if state.stopped,
        do: [{1, {:call, __MODULE__, :end_turn, []}}],
        else: [
          {1, {:call, __MODULE__, :stop, []}},
          {2, {:call, __MODULE__, :steer, [n, oneof([[], Enum.take(launched, 1), launched])]}}
        ]
    )
    |> Kernel.++(
      if waiting == [],
        do: [],
        else: [
          {3,
           oneof(
             for {id, a} <- waiting,
                 do: {:call, __MODULE__, :open_ends, [id, a, oneof([:rejected, :error, :ok])]}
           )}
        ]
    )
    |> Kernel.++(
      if fresh == [],
        do: [],
        else: [
          {2, {:call, __MODULE__, :start_agent, [oneof(fresh), launch_model()]}},
          {1, {:call, __MODULE__, :resume_missed, [oneof(fresh)]}}
        ]
    )
    |> Kernel.++(
      if running == [],
        do: [],
        else: [
          {4, {:call, __MODULE__, :agent_says, [oneof(running), n, boolean()]}},
          {3, {:call, __MODULE__, :agent_streams, [oneof(running), n]}},
          {2, {:call, __MODULE__, :agent_runs, [oneof(running), n]}},
          {2, {:call, __MODULE__, :agent_replies_on, [oneof(running), n, model()]}},
          {2, {:call, __MODULE__, :older_mc, [oneof(running)]}},
          {2, {:call, __MODULE__, :agent_calls, [oneof(running), n]}},
          {2, {:call, __MODULE__, :agent_opens, [oneof(running), n]}},
          {1, {:call, __MODULE__, :fork_note, [oneof(running)]}}
        ]
    )
    |> Kernel.++(
      if launched == [],
        do: [],
        else:
          [
            {2,
             oneof(
               for a <- launched,
                   repeat <- [nil | Enum.take(agents[a].run_said, -1)],
                   do: {:call, __MODULE__, :finish_agent, [a, repeat]}
             )}
          ] ++
            if(state.stopped,
              do: [{2, {:call, __MODULE__, :agent_cut, [oneof(launched), boolean()]}}],
              else: []
            )
    )
    |> Kernel.++(
      if background == [],
        do: [],
        else: [
          {2, {:call, __MODULE__, :notify_done, [oneof(background)]}},
          {2,
           {:call, __MODULE__, :stop_agent,
            [oneof(background), oneof([:stopped, :completed, nil])]}},
          {2,
           {:call, __MODULE__, :stop_over_upgrade,
            [oneof(background), oneof([:stopped, :completed])]}}
        ]
    )
    |> Kernel.++(
      if done == [],
        do: [],
        else: [{1, {:call, __MODULE__, :agent_says, [oneof(done), n, boolean()]}}]
    )
    |> Kernel.++(
      if agents == %{},
        do: [],
        else: [{2, {:call, __MODULE__, :replay_start, [oneof(Map.keys(agents))]}}]
    )
    |> Kernel.++(
      if completed == [],
        do: [],
        else: [{4, {:call, __MODULE__, :resume_done, [oneof(completed)]}}]
    )
    |> frequency()
  end

  defp launch_model, do: oneof([nil, "claude-opus-4-6"])
  defp model, do: oneof(["claude-haiku-4-5", "claude-opus-4-6", "<synthetic>"])

  # A diff placed in the file, of a new file, none (a subagent's), or a refused edit.
  defp edit_end, do: oneof([:placed, :created, :unplaced, :refused])

  def precondition(%{ended: true}, {:call, _, name, _}), do: name in [:owner, :check]

  def precondition(%{open: open}, {:call, _, :edits, [:parent, _, _]}), do: open == nil

  def precondition(%{agents: agents}, {:call, _, :edits, [a, _, _]}),
    do: match?(%{done: false}, agents[a])

  def precondition(%{stopped: stopped, open: open}, {:call, _, :end_turn, []}),
    do: stopped and open == nil

  def precondition(
        %{stopped: stopped, open: open, agents: agents},
        {:call, _, :agent_cut, [a, _]}
      ),
      do: stopped and open == nil and match?(%{done: false, background: false}, agents[a])

  def precondition(%{opens: opens, agents: agents}, {:call, _, :open_ends, [id, a, _]}),
    do: match?(%{agent: ^a, status: "running"}, opens[id]) and match?(%{done: false}, agents[a])

  def precondition(%{agents: agents}, {:call, _, name, [a | _]})
      when name in [:start_agent, :resume_missed],
      do: not is_map_key(agents, a)

  def precondition(%{agents: agents}, {:call, _, :finish_agent, [a, repeat]}),
    do:
      match?(%{done: false, background: false}, agents[a]) and
        repeat in [nil | Enum.take(agents[a].run_said, -1)]

  def precondition(%{agents: agents}, {:call, _, :notify_done, [a]}),
    do: match?(%{done: false, background: true}, agents[a])

  def precondition(%{agents: agents, open: open}, {:call, _, name, [a, _]})
      when name in [:stop_agent, :stop_over_upgrade],
      do: open == nil and match?(%{done: false, background: true}, agents[a])

  def precondition(%{agents: agents}, {:call, _, :resume_done, [a]}),
    do: match?(%{status: "completed"}, agents[a])

  def precondition(%{agents: agents}, {:call, _, name, [a | _]})
      when name in [
             :agent_streams,
             :agent_runs,
             :agent_replies_on,
             :older_mc,
             :agent_calls,
             :agent_opens,
             :fork_note
           ],
      do: match?(%{done: false}, agents[a])

  def precondition(%{agents: agents, open: open}, {:call, _, :replay_start, [a]}),
    do: is_map_key(agents, a) and open == nil

  def precondition(%{agents: agents}, {:call, _, :agent_says, [a, _, _]}),
    do: is_map_key(agents, a)

  def precondition(%{stopped: stopped, agents: agents}, {:call, _, :steer, [_, moved]}),
    do:
      not stopped and
        Enum.all?(moved, &match?(%{done: false, background: false}, agents[&1]))

  def precondition(%{open: open}, {:call, _, :parent_closes, [text, _settled]}),
    do: open != nil and open == text

  def precondition(%{open: open}, {:call, _, :parent_streams, [_, opened]}),
    do: opened == (open != nil)

  # A parent message goes after the one it is streaming.
  def precondition(%{open: open}, {:call, _, name, _})
      when name in [
             :parent_says,
             :parent_runs,
             :parent_calls,
             :send_nobody,
             :start_agent,
             :resume_missed,
             :finish_agent,
             :resume_done,
             :notify_done,
             :check
           ],
      do: open == nil

  def precondition(%{stopped: stopped, open: open}, {:call, _, :stop, []}),
    do: not stopped and open == nil

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, name, _} = call) do
    state |> Map.update!(:n, &(&1 + 1)) |> step(call, name)
  end

  defp step(state, {_, _, _, [n, _]}, :parent_says),
    do: %{state | parent: state.parent ++ ["P#{n}"]}

  defp step(state, {_, _, _, [n, _]}, :parent_streams),
    do: %{state | open: (state.open || "") <> "Q#{n} "}

  defp step(state, {_, _, _, [text, settled]}, :parent_closes),
    do: %{state | parent: state.parent ++ [snapshot(text, settled)], open: nil}

  defp step(state, _call, :parent_runs), do: %{state | commands: state.commands + 1}

  defp step(state, {_, _, _, [who, n, how]}, :edits),
    do: %{state | edits: [{n, who, how} | state.edits]}

  defp step(state, {_, _, _, [a | model]}, name) when name in [:start_agent, :resume_missed],
    do:
      put_in(state.agents[a], %{
        done: false,
        said: [],
        run_said: [],
        commands: 0,
        model: List.first(model),
        status: "running",
        background: false
      })

  # The same subagent runs again, its thread kept, with nothing said since.
  defp step(state, {_, _, _, [a]}, :resume_done),
    do:
      update_in(
        state.agents[a],
        &%{&1 | done: false, run_said: [], status: "running", background: true}
      )

  # Its summary is its answer only when it said nothing since it resumed.
  defp step(state, {_, _, _, [a]}, :notify_done) do
    said = if state.agents[a].run_said == [], do: ["R-#{a}"], else: []

    state
    |> update_in([:agents, a], &%{&1 | done: true, said: &1.said ++ said, status: "completed"})
    |> cut(a)
  end

  defp step(state, {_, _, _, [_a, nil]}, :stop_agent), do: state

  defp step(state, {_, _, _, [a, :completed]}, :stop_agent),
    do: step(state, {:call, __MODULE__, :notify_done, [a]}, :notify_done)

  # Stopped, it is cancelled, and the commands it has open are cut short.
  defp step(state, {_, _, _, [a, :stopped]}, :stop_agent) do
    said = if state.agents[a].run_said == [], do: ["R-#{a}"], else: []

    state
    |> update_in([:agents, a], &%{&1 | done: true, said: &1.said ++ said, status: "cancelled"})
    |> cut(a, "interrupted")
  end

  defp step(state, {_, _, _, args}, :stop_over_upgrade),
    do: step(state, {:call, __MODULE__, :stop_agent, args}, :stop_agent)

  defp step(state, _call, :send_nobody), do: %{state | sends: state.sends + 1}

  defp step(state, {_, _, _, [a, n, _]}, :agent_says) do
    case state.agents[a] do
      %{done: false} ->
        update_in(
          state.agents[a],
          &%{&1 | said: &1.said ++ ["S#{n}"], run_said: &1.run_said ++ ["S#{n}"]}
        )

      _ ->
        state
    end
  end

  defp step(state, {_, _, _, [a, _]}, :agent_runs),
    do: update_in(state.agents[a].commands, &(&1 + 1))

  defp step(state, {_, _, _, [a, n, model]}, :agent_replies_on) do
    named = if model != "<synthetic>", do: model

    state
    |> step({:call, __MODULE__, :agent_says, [a, n, false]}, :agent_says)
    |> update_in([:agents, a, :model], &(&1 || named))
  end

  defp step(state, {_, _, _, [n]}, :parent_calls), do: put_in(state.calls["call-#{n}"], :parent)
  defp step(state, {_, _, _, [a, n]}, :agent_calls), do: put_in(state.calls["call-#{n}"], a)

  defp step(state, {_, _, _, [a, n]}, :agent_opens) do
    state = update_in(state.agents[a].commands, &(&1 + 1))
    put_in(state.opens["open-#{n}"], %{agent: a, status: "running"})
  end

  # "user-rejected" reads as the Stop's only once the user stopped.
  defp step(state, {_, _, _, [id, _a, kind]}, :open_ends) do
    status =
      case kind do
        :rejected -> if state.stopped, do: "interrupted", else: "failed"
        :error -> "failed"
        :ok -> "completed"
      end

    put_in(state.opens[id].status, status)
  end

  defp step(state, {_, _, _, [_, moved]}, :steer),
    do: Enum.reduce(moved, state, &put_in(&2.agents[&1].background, true))

  defp step(state, _call, :stop), do: %{state | stopped: true}

  # Its result is its answer, after what it said, unless it repeats what it said last.
  defp step(state, {_, _, _, [a, repeat]}, :finish_agent) do
    said = if repeat, do: [], else: ["R-#{a}"]

    state
    |> update_in([:agents, a], &%{&1 | done: true, said: &1.said ++ said, status: "completed"})
    |> cut(a)
  end

  # Its own call errs after the Stop: marked as the Stop's, it was stopped; else it failed.
  defp step(state, {_, _, _, [a, marked]}, :agent_cut) do
    status = if marked, do: "interrupted", else: "failed"

    state
    |> update_in([:agents, a], &%{&1 | done: true, said: &1.said ++ ["C-#{a}"], status: status})
    |> cut(a)
  end

  defp step(state, _call, :end_turn) do
    state.agents
    |> Enum.filter(fn {_, agent} -> not agent.done end)
    |> Enum.reduce(state, fn {a, _}, state ->
      state
      |> update_in([:agents, a], &%{&1 | done: true, status: "interrupted"})
      |> cut(a)
    end)
    |> Map.put(:ended, true)
  end

  defp step(state, _call, _name), do: state

  # `a` ends. The commands it still has open: cut short after a Stop, else unpromised. Its
  # calls wait no longer, so resumed, it is not the one that made them.
  defp cut(state, a), do: cut(state, a, if(state.stopped, do: "interrupted", else: :unknown))

  defp cut(state, a, left) do
    opens =
      Map.new(state.opens, fn
        {id, %{agent: ^a, status: "running"} = open} -> {id, %{open | status: left}}
        other -> other
      end)

    calls = Map.new(state.calls, fn {id, by} -> {id, if(by == a, do: :ended, else: by)} end)
    %{state | opens: opens, calls: calls}
  end

  def postcondition(%{calls: calls, agents: agents}, {:call, _, :owner, [id]}, subagent?),
    do: subagent? == match?(%{done: false}, agents[calls[id]])

  def postcondition(_state, {:call, _, :resume_done, [_a]}, seen),
    do: seen == %{subagents: 1, same_thread: true, status: "running"}

  def postcondition(%{agents: agents}, {:call, _, :steer, _}, asked),
    do: asked == for({a, %{done: false, background: false}} <- agents, do: "agent-#{a}")

  def postcondition(_state, {:call, _, :stop_agent, [a, ends]}, seen),
    do: seen == {if(ends, do: :ok, else: :error), ["task-#{a}"]}

  def postcondition(_state, {:call, _, :stop_over_upgrade, [a, _]}, out),
    do: out == {["task-#{a}"], []}

  def postcondition(_state, {:call, _, :replay_start, [_a]}, {before, now}),
    do: now == before

  def postcondition(state, {:call, _, :check, []}, seen),
    do: known(seen, state) == expected(state)

  def postcondition(_state, _call, result), do: result == :ok

  defp expected(state) do
    %{
      parent: state.parent,
      commands: state.commands,
      sends: state.sends,
      edits: Map.new(state.edits, fn {n, who, how} -> {{who, n}, edited(n, how)} end),
      agents:
        Map.new(state.agents, fn {a, agent} ->
          opens =
            for {id, %{agent: ^a, status: status}} <- state.opens,
                status != :unknown,
                into: %{},
                do: {id, status}

          {a,
           %{
             prompt: "Do #{a}",
             said: agent.said,
             commands: agent.commands,
             model: {agent.model, agent.model || "claude-sonnet-4-6"},
             status: agent.status,
             opens: opens
           }}
        end)
    }
  end

  # {status, lines added and removed, failure} an edit shows, with the diff's changed lines.
  defp edited(n, :placed), do: {"completed", 1, 1, ["-old #{n}", "+new #{n}"], nil}
  defp edited(n, :created), do: {"completed", 1, 0, ["+new #{n}"], nil}
  defp edited(_n, :unplaced), do: {"completed", nil, nil, [], nil}
  defp edited(_n, :refused), do: {"failed", nil, nil, [], "String not found."}

  # What check/0 saw, less the commands the model promises nothing for.
  defp known(seen, state) do
    unknown = for {id, %{status: :unknown}} <- state.opens, do: id

    update_in(seen.agents, fn agents ->
      Map.new(agents, fn {a, agent} ->
        {a, Map.update!(agent, :opens, &Map.drop(&1, unknown))}
      end)
    end)
  end

  # --- commands -------------------------------------------------------------------

  def parent_says(n, thinks), do: says(blocks("p#{n}", "P#{n}", thinks))

  # The first delta opens the message the parent streams; parent_closes/2 ends it.
  def parent_streams(n, true), do: says([stream(delta("Q#{n} "))])

  def parent_streams(n, false) do
    Process.put(:streaming, "p#{n}")

    says([
      stream(%{"type" => "message_start", "message" => %{"id" => "p#{n}"}}),
      stream(%{
        "type" => "content_block_start",
        "index" => 0,
        "content_block" => %{"type" => "text", "text" => ""}
      }),
      stream(delta("Q#{n} "))
    ])
  end

  # The snapshot Claude sends once the message is done: the text streamed, or one it
  # settled on since (`settled`), which the message takes.
  def parent_closes(text, settled) do
    id = Process.delete(:streaming)
    says([stream(%{"type" => "message_stop"}), assistant(id, [text(snapshot(text, settled))])])
  end

  defp snapshot(text, false), do: text
  defp snapshot(text, true), do: text <> "settled"

  def parent_runs(n), do: says(run("cmd-#{n}", "make #{n}"))

  def edits(who, n, how) do
    path = "/work/f#{n}.txt"
    result = %{"type" => "tool_result", "tool_use_id" => "edit-#{n}", "content" => "Updated."}

    refused = %{
      "content" => "<tool_use_error>String not found.</tool_use_error>",
      "is_error" => true
    }

    placed = %{
      "filePath" => path,
      "originalFile" => "the whole file",
      "structuredPatch" => [
        %{
          "oldStart" => 7,
          "oldLines" => 1,
          "newStart" => 7,
          "newLines" => 1,
          "lines" => ["-old #{n}", "+new #{n}"]
        }
      ]
    }

    created = %{
      "type" => "create",
      "filePath" => path,
      "content" => "new #{n}\n",
      "structuredPatch" => []
    }

    ended =
      case how do
        :placed -> [result] |> user() |> Map.put("tool_use_result", placed)
        :created -> [result] |> user() |> Map.put("tool_use_result", created)
        :unplaced -> user([result])
        :refused -> user([Map.merge(result, refused)])
      end

    input = %{"file_path" => path, "old_string" => "old #{n}", "new_string" => "new #{n}"}
    messages = [assistant("m-edit-#{n}", [tool_use("edit-#{n}", "Edit", input)]), ended]
    says(if who == :parent, do: messages, else: Enum.map(messages, &under(who, &1)))
  end

  # Claude starts a subagent on `model`, or names none.
  def start_agent(a, model \\ nil) do
    input = Map.reject(%{"prompt" => "Do #{a}", "model" => model}, &(elem(&1, 1) == nil))

    says([
      assistant("start-#{a}", [tool_use("agent-#{a}", "Agent", input)]),
      %{
        "type" => "system",
        "subtype" => "task_started",
        "uuid" => "started-#{a}",
        "task_id" => "task-#{a}",
        "tool_use_id" => "agent-#{a}",
        "prompt" => "Do #{a}",
        "task_type" => "local_agent"
      },
      under(a, user("Do #{a}"))
    ])
  end

  # Claude resumes, with SendMessage, an agent this runtime never saw start: the call's
  # task makes it a subagent, its thread opened by what it was sent. The call has the
  # agent's tool id, so its messages come under it like a started agent's.
  def resume_missed(a) do
    says([
      assistant("send-#{a}", [
        tool_use("agent-#{a}", "SendMessage", %{"to" => "task-#{a}", "message" => "Do #{a}"})
      ]),
      %{
        "type" => "system",
        "subtype" => "task_started",
        "uuid" => "started-#{a}",
        "task_id" => "task-#{a}",
        "tool_use_id" => "agent-#{a}",
        "description" => "Resumed #{a}",
        "task_type" => "local_agent",
        "is_backgrounded" => false
      },
      under(a, user("Do #{a}"))
    ])
  end

  # Claude resumes an agent that completed, under its own task and tool id, with no
  # message of its own: the subagent it was, in the thread it had, runs again.
  def resume_done(a) do
    [child] = for sub <- subagents(a), do: sub["childThreadId"]

    says([
      %{
        "type" => "system",
        "subtype" => "task_started",
        "uuid" => "resumed-#{a}-#{System.unique_integer([:positive])}",
        "task_id" => "task-#{a}",
        "tool_use_id" => "agent-#{a}",
        "description" => "Resumed #{a}",
        "task_type" => "local_agent",
        "is_backgrounded" => true
      }
    ])

    sync()
    subs = subagents(a)

    %{
      subagents: length(subs),
      same_thread: Enum.all?(subs, &(&1["childThreadId"] == child)),
      status: subs |> Enum.map(& &1["status"]) |> Enum.uniq() |> Enum.join(",")
    }
  end

  # Claude sends the agent's first start again, whatever the agent did since: nothing
  # changes, a finished one above all. The subagent before it, and now.
  def replay_start(a) do
    sync()
    before = subagents(a)

    says([
      %{
        "type" => "system",
        "subtype" => "task_started",
        "uuid" => "started-#{a}",
        "task_id" => "task-#{a}",
        "tool_use_id" => "agent-#{a}",
        "prompt" => "Do #{a}",
        "task_type" => "local_agent"
      }
    ])

    sync()
    {before, subagents(a)}
  end

  # Claude says the resumed agent's task completed.
  def notify_done(a) do
    says([
      %{
        "type" => "system",
        "subtype" => "task_notification",
        "task_id" => "task-#{a}",
        "tool_use_id" => "agent-#{a}",
        "status" => "completed",
        "summary" => "R-#{a}"
      }
    ])
  end

  # The user stops the agent, which Claude says ended as `ends`, or not at all. The
  # answer, and the tasks Claude was asked to stop.
  def stop_agent(a, ends) do
    stops = System.fetch_env!("FAKE_CLAUDE_STOP_TASKS")
    File.write!(stops, "")
    notice = %{"task-#{a}" => %{"status" => ends, "summary" => "R-#{a}"}}
    File.write!(stops <> ".ends", JSON.encode!(if(ends, do: notice, else: %{})))
    # Only a stop no end follows is waited out.
    Application.put_env(:hal_c2, :claude_stop_outcome_ms, if(ends, do: @wait_ms, else: 20))
    sync()
    [%{"id" => id, "runId" => run}] = subagents(a)

    answer =
      Orchestration.dispatch(%{
        "type" => "subagent.stop",
        "threadId" => @tid,
        "runId" => run,
        "subagentId" => id
      })

    Application.delete_env(:hal_c2, :claude_stop_outcome_ms)
    {elem(answer, 0), stops |> File.read!() |> String.split()}
  end

  # The MC updates in place between the user's stop of the agent and Claude's word of how
  # it ended. The stops out after the update, and after its caller had its answer.
  def stop_over_upgrade(a, ends) do
    sync()
    [%{"id" => id}] = subagents(a)
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, @tid)
    {:ok, _session, task} = GenServer.call(pid, {:stop_subagent, id})
    :ok = upgrade()
    out = Map.keys(sync().stopping)

    says([
      %{
        "type" => "system",
        "subtype" => "task_notification",
        "task_id" => task,
        "status" => to_string(ends),
        "summary" => "R-#{a}"
      }
    ])

    send(pid, {:stop_answered, task})
    {out, Map.keys(sync().stopping)}
  end

  def upgrade do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, @tid)
    :ok = :sys.suspend(pid)
    :ok = :sys.change_code(pid, HalC2.Claude.ThreadRuntime, nil, nil)
    :sys.resume(pid)
  end

  defp subagents(a) do
    for %{"nativeTaskRef" => %{"nativeId" => native}} = sub <-
          StreamState.list(current(@tid), "subagent"),
        native == "agent-#{a}",
        do: sub
  end

  # A SendMessage to an agent that is no task (a teammate, say): its result shows it.
  def send_nobody(n) do
    says([
      assistant("m-send-#{n}", [
        tool_use("send-#{n}", "SendMessage", %{"to" => "teammate", "message" => "Hi #{n}"})
      ]),
      user([%{"type" => "tool_result", "tool_use_id" => "send-#{n}", "content" => "Sent"}])
    ])
  end

  # A foreground fork's stream opens with a placeholder result for its own launch call.
  def fork_note(a) do
    says([
      under(
        a,
        user([
          %{
            "type" => "tool_result",
            "tool_use_id" => "agent-#{a}",
            "content" => "Fork started — that fork is you."
          }
        ])
      )
    ])
  end

  def agent_says(a, n, thinks),
    do: says(Enum.map(blocks("s#{n}", "S#{n}", thinks), &under(a, &1)))

  # A message that names the model it came from, as Claude's do.
  def agent_replies_on(a, n, model) do
    said = put_in(assistant("s#{n}", [text("S#{n}")])["message"]["model"], model)
    says([under(a, said)])
  end

  # The MC was updated while the subagent ran: what the runtime has of it is an older MC's.
  def older_mc(a) do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, @tid)

    :sys.replace_state(pid, fn runtime ->
      work =
        Map.new(runtime.work, fn {tool, work} ->
          {tool, if(tool == "agent-#{a}", do: Map.delete(work, :model_unknown), else: work)}
        end)

      %{runtime | work: work}
    end)

    :ok
  end

  def agent_streams(a, n) do
    says(
      Enum.map(
        [
          %{"type" => "message_start", "message" => %{"id" => "s#{n}"}},
          %{
            "type" => "content_block_start",
            "index" => 0,
            "content_block" => %{"type" => "text", "text" => ""}
          },
          delta("not said yet")
        ],
        &under(a, stream(&1))
      )
    )
  end

  def agent_runs(a, n), do: says(Enum.map(run("sub-#{n}", "make #{n}"), &under(a, &1)))

  # Its own answer, or (Claude's foreground Agent result) the last thing it said with
  # the agent's id after it.
  def finish_agent(a, repeat) do
    content =
      if repeat,
        do: [text(repeat), text("agentId: #{a} (for resuming this agent)")],
        else: "R-#{a}"

    says([
      user([%{"type" => "tool_result", "tool_use_id" => "agent-#{a}", "content" => content}])
    ])
  end

  # An MCP tool call left waiting, as a call to HAL-C2's server is while it runs.
  def parent_calls(n), do: says([assistant("m-call-#{n}", [mcp_call("call-#{n}")])])

  def agent_calls(a, n), do: says([under(a, assistant("m-call-#{n}", [mcp_call("call-#{n}")]))])

  # A command the subagent starts that has not ended.
  def agent_opens(a, n) do
    use = tool_use("open-#{n}", "Bash", %{"command" => "sleep #{n}"})
    says([under(a, assistant("m-open-#{n}", [use]))])
  end

  # The result of a subagent's open command: an error marked as the user's Stop's, an
  # error of its own, or its output.
  def open_ends(id, a, kind) do
    result = %{"type" => "tool_result", "tool_use_id" => id, "content" => "Done"}
    result = if kind == :ok, do: result, else: Map.put(result, "is_error", true)
    says([under(a, user([result]) |> stopped_mark(id, kind == :rejected))])
  end

  def stop do
    {:ok, _} = Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => @tid})
    sync()
    :ok
  end

  # The user steers, and Claude moves the subagents `moved` to the background: their calls
  # return as a background launch's does. Returns the calls it was asked to move.
  def steer(n, moved) do
    asked = System.fetch_env!("FAKE_CLAUDE_BACKGROUND_LOG")
    File.write!(asked, "")
    File.write!(asked <> ".moves", Enum.map_join(moved, " ", &"agent-#{&1}"))

    [%{"id" => run}] = StreamState.list(current(@tid), "run")
    :ok = HalC2.Claude.ThreadRuntime.steer(@tid, run, %{text: "T#{n}", attachments: []})

    for a <- moved do
      launched = %{"type" => "tool_result", "tool_use_id" => "agent-#{a}"}
      says([user([Map.put(launched, "content", "Async agent launched successfully.")])])
    end

    asked |> File.read!() |> String.split() |> Enum.sort()
  end

  # The subagent's own call errs after the Stop, marked as the Stop's or not.
  def agent_cut(a, marked) do
    id = "agent-#{a}"

    result = %{
      "type" => "tool_result",
      "tool_use_id" => id,
      "is_error" => true,
      "content" => "C-#{a}"
    }

    says([user([result]) |> stopped_mark(id, marked)])
  end

  # Claude ends the stopped turn.
  def end_turn do
    says([%{"type" => "result", "subtype" => "error_during_execution", "is_error" => true}])
    sync()
    :ok
  end

  def owner(id) do
    sync()
    HalC2.Claude.ThreadRuntime.subagent_tool?(@tid, id)
  end

  def stray(n), do: says([under("gone", assistant("x#{n}", [text("X#{n}")]))])

  # What the parent's turn and each subagent's thread show.
  def check do
    sync()
    state = current(@tid)
    items = StreamState.list(state, "turn-item")

    agents =
      for %{"childThreadId" => child} = sub <- StreamState.list(state, "subagent"), into: %{} do
        "agent-" <> a = sub["nativeTaskRef"]["nativeId"]
        child_items = StreamState.list(current(child), "turn-item")

        [{"user_message", prompt} | said] =
          for %{"type" => type} = item <- Enum.sort_by(child_items, & &1["ordinal"]),
              type in ["user_message", "assistant_message"],
              do: {type, item["text"]}

        {a,
         %{
           edits: file_changes(child_items),
           prompt: prompt,
           said: Enum.map(said, &elem(&1, 1)),
           commands: Enum.count(child_items, &(&1["type"] == "command_execution")),
           model:
             {sub["model"],
              StreamState.get(current(child), "thread")[child]["modelSelection"]["model"]},
           status: sub["status"],
           opens:
             for(
               %{"id" => "turn-item:claudeAgent:open-" <> n} = item <- child_items,
               into: %{},
               do: {"open-" <> n, item["status"]}
             )
         }}
      end

    {edits, agents} =
      Enum.reduce(agents, {%{parent: file_changes(items)}, %{}}, fn {a, agent}, {edits, agents} ->
        {mine, agent} = Map.pop(agent, :edits)
        {Map.put(edits, a, mine), Map.put(agents, a, agent)}
      end)

    %{
      edits: for({who, mine} <- edits, {n, edit} <- mine, into: %{}, do: {{who, n}, edit}),
      parent:
        for(
          %{"type" => "assistant_message"} = item <- Enum.sort_by(items, & &1["ordinal"]),
          do: item["text"]
        ),
      commands: Enum.count(items, &(&1["type"] == "command_execution")),
      sends: Enum.count(items, &(&1["toolName"] == "SendMessage")),
      agents: agents
    }
  end

  # Each file edit by its number, as `edited/2` has it.
  defp file_changes(items) do
    for %{"type" => "file_change", "id" => id} = item <- items do
      [n] = Regex.run(~r/edit-(\d+)\z/, id, capture: :all_but_first)
      n = String.to_integer(n)

      changed =
        for <<sign, _::binary>> = line <- String.split(item["diffStr"] || "", "\n"),
            sign in ~c"+-",
            line not in ["--- a//work/f#{n}.txt", "--- /dev/null", "+++ b//work/f#{n}.txt"],
            do: line

      {n, {item["status"], item["additions"], item["deletions"], changed, item["failure"]}}
    end
  end

  # --- Claude's messages ------------------------------------------------------------

  defp says(messages) do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, @tid)
    session = :sys.get_state(pid).session
    for message <- messages, do: send(pid, {:claude, session, {:message, message}})
    flush()
  end

  # Every message sent so far is handled once the runtime answers.
  defp sync do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, @tid)
    :sys.get_state(pid)
  end

  # A message saying `said`, after a thought when `thinks`: one event per block, as
  # Claude sends them, all under the message's id.
  defp blocks(id, said, thinks) do
    thought = if thinks, do: [%{"type" => "thinking", "thinking" => "Thinking of #{said}"}]
    for block <- List.wrap(thought) ++ [text(said)], do: assistant(id, [block])
  end

  defp under(a, message), do: Map.put(message, "parent_tool_use_id", "agent-#{a}")

  defp stopped_mark(message, _id, false), do: message

  defp stopped_mark(message, id, true),
    do:
      Map.put(message, "tool_result_meta", [
        %{"id" => id, "non_execution_kind" => "user-rejected"}
      ])

  defp run(id, command) do
    [
      assistant("m-#{id}", [tool_use(id, "Bash", %{"command" => command})]),
      user([%{"type" => "tool_result", "tool_use_id" => id, "content" => "ok"}])
    ]
  end

  defp assistant(id, content),
    do: %{"type" => "assistant", "message" => %{"id" => id, "content" => content}}

  defp user(content),
    do: %{"type" => "user", "message" => %{"role" => "user", "content" => content}}

  defp mcp_call(id), do: tool_use(id, "mcp__hal-c2__delegate_task", %{"task" => "Fan out"})

  defp text(text), do: %{"type" => "text", "text" => text}

  defp tool_use(id, name, input),
    do: %{"type" => "tool_use", "id" => id, "name" => name, "input" => input}

  defp stream(event), do: %{"type" => "stream_event", "event" => event}

  defp delta(text),
    do: %{
      "type" => "content_block_delta",
      "index" => 0,
      "delta" => %{"type" => "text_delta", "text" => text}
    }

  defp current(tid), do: HalC2.Streams.Server.state(HalC2.Streams.ensure(tid))
end
