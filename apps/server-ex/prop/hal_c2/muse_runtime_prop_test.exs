defmodule HalC2.MuseRuntimePropTest do
  import HalC2.Test.Shell, only: [sh: 1]

  @moduledoc """
  A state machine over one supervised Muse Code thread (`HalC2.Muse.ThreadRuntime`)
  driven through the orchestration commands a client sends: send a message whose turn
  replies, runs until stopped, starts a subagent (reported in progress, in a state of
  Muse's own the runtime does not know, or finishing before the turn does) and runs
  until stopped, asks to run a
  command (once, or for two requirements in turn) or asks a question; steer the running
  turn, or steer it with a message Muse accepts but keeps queued and never takes in, which
  a stop then quotes back to the user (hal-c2#3340), as does Muse failing the turn or
  `muse serve` exiting under it (hal-c2#3469); have Muse fail the waiting turn; approve or
  decline the command;
  answer the question; have Muse retry a waiting turn's model request, which the timeline
  says until the turn ends; switch the running turn's access, which on full access answers its
  open command prompt; interrupt the
  turn; crash the runtime mid-turn; have `muse serve` exit under it, idle or mid-turn;
  release the idle thread's session as IdleSessions does; have Muse lose the history of
  the released session, whose next turn runs in a new one; trust or distrust the
  idle thread's project, which the next turn's `muse serve` starts under (with or
  without `--trust-workspace`) while the session goes on; send a message whose turn
  Muse reports its context usage for only as the next turn starts; have the store
  refuse one of a waiting turn's writes (a full disk, hal-c2#1285) while Muse ignores
  the stop that sends, so the turn runs on unrecorded and Muse refuses the user's stop
  of it after, or the time Muse has to end that turn runs out; send a message after whose
  turn Muse goes on by itself (hal-c2#1684), and ends that turn or runs until stopped,
  steered, failed, crashed or killed as any turn; or which another message of the user's
  gets to before its run does, so that message's run shows it; or which the thread
  refuses, so Muse is stopped at it; or send a message whose turn Muse refuses to start,
  which goes along with the next one it takes, and with no other after that.

  Turns run on the fake `muse serve` in `test/support/fake_muse_msp.py`, which keeps
  its sessions on disk. A turn that replies names every message Muse's session has
  seen, so the model checks the thread continues one Muse session across crashes and
  releases. After each command the test waits on the thread's stream until the turn
  reached the point the fake stops at (a reply, a pending request, or the end of the
  runs the command ended) and compares the runs, the pending request, the replies and
  the thread's subagents with the model.

  A subagent goes on after a turn that completed, until it answers or fails, its host
  goes or the user stops the idle thread; a turn that ends any other way ends its own.
  What Muse says of one is handed to the runtime as from `muse serve`, at any point: that
  it goes on, under its item's id or its session's, what it answered, an item said again,
  and approvals, also of one that ended and said more than once. One that ends between
  turns, with none to follow, is reported to whoever waits on the thread. A request is open until
  the user answers, its subagent ends or `muse serve` goes, which it then says, and Muse gets
  one answer to it at most. Only a turn
  Muse reported that late usage for carries it; whether the report lands depends on the
  process living on to the next turn, so the model names where it may.

  A file a turn edits shows what Muse was asked to change as its diff once that was made,
  and only the reason when it was not; however the turn then ends, it stays so.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}

  @moduletag timeout: :infinity

  @tid "muse-thread"
  @fake_muse Path.expand("../../test/support/fake_muse_msp.py", __DIR__)
  @active ~w(preparing starting running waiting)
  # The turns waiting on a request of their own.
  @asking [:shell, :guarded, :workflow, :ask]
  @wait_ms 10_000
  @late_tokens 4321

  @turns [
    %{"match" => "wait", "steps" => [%{"text" => "Working on it."}, %{"waitInterrupt" => true}]},
    %{
      "match" => "delegate",
      "steps" => [
        # Muse names items within a turn: every turn's subagent has the same id.
        %{
          "subagent" => %{
            "objective" => "Look around",
            "progress" => "Looking",
            "itemId" => "item-look"
          }
        },
        %{"text" => "Working on it."},
        %{"waitInterrupt" => true}
      ]
    },
    %{
      "match" => "finish",
      "steps" => [
        %{
          "subagent" => %{
            "objective" => "Look around",
            "progress" => "Looking",
            "answer" => "All clear.",
            "itemId" => "item-look"
          }
        },
        %{"text" => "Working on it."},
        %{"waitInterrupt" => true}
      ]
    },
    %{
      "match" => "hold",
      "steps" => [
        %{
          "subagent" => %{
            "objective" => "Look around",
            "progress" => "Waiting for a slot",
            "progressStatus" => "queued",
            "itemId" => "item-look"
          }
        },
        %{"text" => "Working on it."},
        %{"waitInterrupt" => true}
      ]
    },
    %{"match" => "shell", "steps" => [%{"shell" => "npm test"}, %{"text" => "Ran it."}]},
    %{
      "match" => "guarded",
      "steps" => [%{"shell" => "npm test", "requirements" => 2}, %{"text" => "Ran it."}]
    },
    %{
      "match" => "workflow",
      "steps" => [
        %{"childShell" => "make", "approvable" => true, "requirements" => 2},
        %{"text" => "Ran it."}
      ]
    },
    # Muse refuses the turn on the subscription quota (hal-c2#1287): the run fails as a
    # usage limit and the thread reads its reset.
    %{
      "match" => "quota",
      "steps" => [
        %{
          "fail" => %{
            "kind" => "modelError",
            "message" => "API error 429: quota exhausted (rate_limit_error)",
            "quota" => %{"limitKind" => "tierLimit", "resetsAtMs" => 1_794_096_057_000}
          }
        }
      ]
    },
    %{
      "match" => "ask",
      "steps" => [%{"question" => %{"question" => "Pick", "options" => ~w(red green)}}]
    },
    # Muse reports this turn's context usage as the next turn starts.
    %{
      "match" => "count_late",
      "steps" => [
        %{"text" => "Counted."},
        %{
          "contextAfter" => %{"usedTokens" => @late_tokens, "windowTokens" => 200_000},
          "late" => true
        }
      ]
    },
    # Muse goes on by itself once this turn is over: to an end, or until stopped.
    %{
      "match" => "wake",
      "steps" => [
        %{"text" => "Started it."},
        %{"ownTurn" => %{"steps" => [%{"text" => "It is done."}]}}
      ]
    },
    %{
      "match" => "rouse",
      "steps" => [
        %{"text" => "Started it."},
        %{
          "ownTurn" => %{"steps" => [%{"text" => "Working on it."}, %{"waitInterrupt" => true}]}
        }
      ]
    }
  ]
  # Muse says how full its context is, so a long thread stays in its session.
  @config %{
    "turns" => @turns,
    "context" => %{"usedTokens" => 1_000, "windowTokens" => 1_000_000}
  }

  property "a Muse Code thread keeps its runs, requests and session as the model expects",
    numtests: HalC2.Prop.numtests(30),
    max_size: 25 do
    forall cmds <- commands(__MODULE__) do
      run(cmds)
    end
  end

  # The same model, playing only the edits of waiting turns and the ways those end.
  property "a Muse edit shows a diff only when it was made",
    numtests: HalC2.Prop.numtests(20),
    max_size: 14 do
    forall cmds <- commands(__MODULE__, Map.put(initial_state(), :focus, :edits)) do
      run(cmds)
    end
  end

  defp run(cmds) do
    trap_exit do
      HalC2.Prop.explain(
        fn ->
          home = HalC2.Prop.scratch_home("muse-runtime")
          work = Path.join(home, "work")
          File.mkdir_p!(work)
          {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
          Process.put(:work, work)
          Process.put(:mode, "approval-required")
          Process.delete(:settled)
          bin = install_fake(home)

          HalC2.Prop.start_services([
            {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
            HalC2.Streams,
            HalC2.Shell,
            HalC2.Orchestration.TurnWatch,
            # A request's answer is offered to every built-in runtime.
            {Registry, keys: :unique, name: HalC2.Muse.Registry},
            Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Codex.Registry},
              id: :codex_registry
            ),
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
            HalC2.Orchestration.Wake,
            HalC2.Settings
          ])

          HalC2.Acp.forget("muse")

          # The thread's project; a new project begins untrusted.
          {:ok, %{"trusted" => false}} =
            HalC2.Projects.mutate(%{
              "type" => "project.create",
              "projectId" => "project-1",
              "workspaceRoot" => work
            })

          HalC2.Streams.flush_shell("project-1")

          {:ok, _} =
            HalC2.Settings.put(
              %{"providers" => %{"muse" => %{"enabled" => true, "binaryPath" => bin}}},
              elem(HalC2.Settings.get(), 1)
            )

          create()
          :ok = HalC2.Streams.subscribe(@tid, self(), nil)
          Application.put_env(:hal_c2, :muse_interrupt_timeout_ms, 3_600_000)
          Application.put_env(:hal_c2, :muse_follow_up_ms, 0)
          Application.put_env(:hal_c2, :delegation_hook, {__MODULE__, :reported, [self()]})
          {history, state, result} = run_commands(__MODULE__, cmds)
          HalC2.Prop.stop_services()
          Application.delete_env(:hal_c2, :muse_interrupt_timeout_ms)
          Application.delete_env(:hal_c2, :muse_follow_up_ms)
          Application.delete_env(:hal_c2, :delegation_hook)
          Application.delete_env(:hal_c2, :wake_hook)
          Application.delete_env(:hal_c2, :wake_pause)
          HalC2.Test.Machines.refuse_changes(nil)
          HalC2.Acp.forget("muse")

          (result == :ok)
          |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
          |> aggregate(command_names(cmds))
        end,
        fn -> %{cmds: cmds} end
      )
    end
  end

  # --- model ----------------------------------------------------------------------

  # runs: [{msg, status}] in the order they were made, a turn Muse started by itself as
  # own(the message of the run before it);
  # subs: [{msg, status}] the subagent each :delegate, :hold or :finish turn started,
  # with its status (a :finish turn's already completed while the turn runs on);
  # turn: the running turn's %{msg, kind}, kind :wait | :delegate | :hold | :finish | :shell | :ask, :guarded for a
  # command with two requirements (:shell once the first is approved), or :workflow for a
  # workflow child's :guarded command, or :dry for a :wait turn the store failed;
  # mode: the thread's runtime mode; full access runs every command without asking, and
  # switching a running :shell turn to it answers the open prompt;
  # quota: the last run was refused on the quota, so the thread is limited;
  # history: what Muse's session has been sent, oldest first;
  # replies: the replies naming that history, in order;
  # host: the {mode, trust} the live `muse serve` runs under, or nil;
  # known: the messages whose subagents that host ran; unsure: those last heard of in a
  # status Muse is not known to use, which end with their turn;
  # said: [{id, msg}] the approvals that host's subagents asked for; asks: those open;
  # decided: [{id, choice}] the answers Muse got to them, ever;
  # closed: [{asked, status, how}] the requests still open as their provider session ended,
  # by the approval of a subagent's or the message of the turn that asked, and what they
  # say of that end;
  # late: the messages whose turns Muse reports usage for as the next turn starts;
  # refused: the messages whose turns Muse refused to start; owed: those its session has
  # not been told of since;
  # the turn's held: the steers Muse accepted and keeps queued, never taken in; retried:
  # whether Muse said it retries the turn's model request;
  # notices: [{msg, texts}] the steers each stopped or failed run quoted as never read;
  # edits: what each edited file shows (`edited/2`), by number;
  # trusted: the project's workspace trust; host_trusted: the trust the `muse serve`
  # the last turn ran on started under (nil before any turn).
  def initial_state,
    do: %{
      runs: [],
      subs: [],
      turn: nil,
      history: [],
      replies: [],
      next: 1,
      mode: "approval-required",
      quota: false,
      late: [],
      refused: [],
      owed: [],
      trusted: false,
      host_trusted: nil,
      notices: [],
      died: [],
      host: nil,
      known: [],
      unsure: [],
      said: [],
      asks: [],
      decided: [],
      closed: [],
      edits: %{}
    }

  def command(%{focus: :edits, turn: nil, next: next}),
    do: {:call, __MODULE__, :send, ["m#{next}", :wait]}

  # A text for another, a patch, one whose hunk is short of a line, or one not made.
  def command(%{focus: :edits, edits: edits}) do
    how = oneof([:replaced, :patched, :short, :failed])

    frequency([
      {6, {:call, __MODULE__, :edit, [map_size(edits) + 1, how]}}
      | for(ends <- [:interrupt, :fail, :crash], do: {1, {:call, __MODULE__, ends, []}})
    ])
  end

  def command(%{turn: turn, next: next} = state) do
    msg = "m#{next}"
    children = if match?(%{kind: :dry}, turn), do: [], else: child_commands(state)

    idle = [
      {6,
       {:call, __MODULE__, :send,
        [
          msg,
          oneof([
            :say,
            :quota,
            :wait,
            :delegate,
            :hold,
            :finish,
            :shell,
            :guarded,
            :workflow,
            :ask,
            :count_late,
            :wake,
            :rouse
          ])
        ]}},
      {1, {:call, __MODULE__, :send_crossing, [msg, "m#{next + 1}"]}},
      {1, {:call, __MODULE__, :send_refused, [msg]}},
      {2, {:call, __MODULE__, :send_unstarted, [msg]}},
      {1, {:call, __MODULE__, :set_mode, [oneof(~w(approval-required full-access)), false]}},
      {1, {:call, __MODULE__, :release, []}},
      {1, {:call, __MODULE__, :set_trust, [boolean()]}},
      {1, {:call, __MODULE__, :host_exit, []}}
      | if(state.history == [], do: [], else: [{2, {:call, __MODULE__, :lose_history, []}}])
    ]

    busy =
      [
        {2, {:call, __MODULE__, :interrupt, []}},
        {1, {:call, __MODULE__, :crash, []}},
        {1, {:call, __MODULE__, :host_exit, []}}
      ] ++
        case turn && turn.kind do
          nil ->
            []

          kind when kind in [:wait, :delegate, :hold, :finish] ->
            held = Map.get(turn, :held, [])

            [
              {3, {:call, __MODULE__, :steer, [msg]}},
              {3, {:call, __MODULE__, :retry, []}},
              # A failure with steers Muse keeps queued must quote them, so a turn is
              # often given one and then often fails.
              {if(held == [], do: 6, else: 2), {:call, __MODULE__, :queue_steer, [msg]}},
              {if(held == [], do: 1, else: 8), {:call, __MODULE__, :fail, []}},
              {1,
               {:call, __MODULE__, :set_mode, [oneof(~w(approval-required full-access)), false]}}
            ] ++ if(kind == :wait, do: [{2, {:call, __MODULE__, :fail_write, []}}], else: [])

          # Unrecorded: the run ends with the stop, a crash, the host going, or Muse
          # not ending the turn it answered the stop of in time.
          :dry ->
            [{2, {:call, __MODULE__, :outlast, []}}]

          # Full access answers the command's open prompt, so the turn runs to its end.
          :shell ->
            [
              {3, {:call, __MODULE__, :approve, [true]}},
              {3, {:call, __MODULE__, :decline, []}},
              {1, {:call, __MODULE__, :set_mode, ["full-access", true]}},
              {1, {:call, __MODULE__, :set_mode, ["approval-required", false]}}
            ]

          kind when kind in [:guarded, :workflow] ->
            [
              {3, {:call, __MODULE__, :approve, [false]}},
              {3, {:call, __MODULE__, :decline, []}}
            ]

          :ask ->
            [
              {3, {:call, __MODULE__, :answer, [oneof(~w(red green purple))]}},
              {1, {:call, __MODULE__, :dismiss, []}}
            ]
        end

    frequency(if(turn == nil, do: idle, else: busy) ++ children)
  end

  defp child_commands(%{known: []}), do: []

  defp child_commands(state) do
    child = oneof(state.known)

    events =
      frequency([
        {3, :repeat},
        {2, :progress} | for(event <- ~w(queued renamed answer fail)a, do: {1, event})
      ])

    [
      {5, {:call, __MODULE__, :child, [child, events]}},
      {4, {:call, __MODULE__, :child_asks, [child, "child-#{state.next}"]}}
    ] ++
      if(state.said == [],
        do: [],
        else: [{2, {:call, __MODULE__, :child_asks_again, [oneof(ids(state.said))]}}]
      ) ++
      if(state.asks == [],
        do: [],
        else: [
          {4, {:call, __MODULE__, :decide, [oneof(ids(state.asks)), oneof(~w(accept decline))]}}
        ]
      ) ++
      if(state.turn == nil and live(state) != [],
        do: [{1, {:call, __MODULE__, :stop_idle, []}}],
        else: []
      )
  end

  defp ids(asks), do: for({id, _msg} <- asks, do: id)
  defp live(state), do: for({msg, "running"} <- state.subs, msg in state.known, do: msg)

  def precondition(%{turn: turn}, {:call, _, fun, _})
      when fun in [:send, :send_crossing, :send_refused, :send_unstarted, :release, :set_trust],
      do: turn == nil

  # A running turn takes a new mode at once; `ends?` says full access answered its prompt.
  def precondition(%{turn: turn}, {:call, _, :set_mode, [mode, ends?]}),
    do:
      (turn == nil or turn.kind in [:wait, :delegate, :hold, :finish, :shell]) and
        ends? == (match?(%{kind: :shell}, turn) and mode == "full-access")

  def precondition(state, {:call, _, :edit, [n, _how]}),
    do: match?(%{kind: :wait}, state.turn) and not Map.has_key?(state.edits, n)

  def precondition(state, {:call, _, :lose_history, _}),
    do: state.turn == nil and state.history != []

  def precondition(%{turn: turn}, {:call, _, fun, _})
      when fun in [:steer, :queue_steer, :fail, :retry],
      do: match?(%{kind: k} when k in [:wait, :delegate, :hold, :finish], turn)

  def precondition(%{turn: turn}, {:call, _, :approve, [last?]}),
    do:
      match?(%{kind: :shell}, turn) == last? and
        match?(%{kind: k} when k in [:shell, :guarded, :workflow], turn)

  def precondition(%{turn: turn}, {:call, _, :decline, _}),
    do: match?(%{kind: k} when k in [:shell, :guarded, :workflow], turn)

  def precondition(%{turn: turn}, {:call, _, fun, _}) when fun in [:answer, :dismiss],
    do: match?(%{kind: :ask}, turn)

  # A turn the store failed is left out once it holds a steer: its end records apart.
  def precondition(%{turn: turn}, {:call, _, :fail_write, _}),
    do: match?(%{kind: :wait}, turn) and Map.get(turn, :held, []) == []

  def precondition(%{turn: turn}, {:call, _, :outlast, _}), do: match?(%{kind: :dry}, turn)

  def precondition(%{turn: %{kind: :dry}}, {:call, _, fun, _})
      when fun in [:child, :child_asks, :child_asks_again, :decide],
      do: false

  def precondition(state, {:call, _, fun, [msg, _]}) when fun in [:child, :child_asks],
    do: msg in state.known

  def precondition(state, {:call, _, :child_asks_again, [id]}), do: id in ids(state.said)
  def precondition(state, {:call, _, :decide, [id, _]}), do: id in ids(state.asks)

  def precondition(state, {:call, _, :stop_idle, _}),
    do: state.turn == nil and live(state) != []

  def precondition(_state, {:call, _, :host_exit, _}), do: true
  def precondition(%{turn: turn}, {:call, _, _, _}), do: turn != nil

  def next_state(state, _result, {:call, _, :send, [msg, kind]}) do
    text = "#{kind} #{msg}"
    state = on_host(state)
    known = if kind in [:delegate, :hold, :finish], do: [msg], else: []

    state = %{
      state
      | next: state.next + 1,
        history: state.history ++ [text],
        owed: [],
        known: state.known ++ known,
        unsure: if(kind == :hold, do: [msg | state.unsure], else: state.unsure)
    }

    case kind do
      # The quota refusal fails the run at once, and the thread is limited until the reset.
      :quota ->
        %{state | runs: state.runs ++ [{msg, "failed"}], quota: true}

      kind when kind in [:shell, :guarded, :workflow] and state.mode == "full-access" ->
        %{state | runs: state.runs ++ [{msg, "completed"}]}

      :count_late ->
        %{state | runs: state.runs ++ [{msg, "completed"}], late: state.late ++ [msg]}

      :say ->
        reply = "Reply to #{text} after [#{Enum.join(state.history -- [text], " | ")}]"
        %{state | runs: state.runs ++ [{msg, "completed"}], replies: state.replies ++ [reply]}

      :wake ->
        %{state | runs: state.runs ++ [{msg, "completed"}, {own(msg), "completed"}]}

      :rouse ->
        %{
          state
          | runs: state.runs ++ [{msg, "completed"}, {own(msg), "running"}],
            turn: %{msg: own(msg), kind: :wait}
        }

      kind when kind in [:delegate, :hold] ->
        %{
          state
          | runs: state.runs ++ [{msg, "running"}],
            subs: state.subs ++ [{msg, "running"}],
            turn: %{msg: msg, kind: kind}
        }

      # Its subagent answered before the turn settled where the fake waits, so it is
      # already completed while the turn runs on.
      :finish ->
        %{
          state
          | runs: state.runs ++ [{msg, "running"}],
            subs: state.subs ++ [{msg, "completed"}],
            turn: %{msg: msg, kind: kind}
        }

      _ ->
        %{state | runs: state.runs ++ [{msg, "running"}], turn: %{msg: msg, kind: kind}}
    end
  end

  # Muse answered the turn's start with a refusal. A session it has read nothing in yet is
  # handed the whole thread, with every message it refused before.
  def next_state(state, _result, {:call, _, :send_unstarted, [msg]}) do
    state = on_host(state)
    refused = state.refused ++ [msg]
    owed = if state.history == [], do: refused, else: state.owed ++ [msg]
    runs = state.runs ++ [{msg, "failed"}]
    %{state | next: state.next + 1, runs: runs, refused: refused, owed: owed}
  end

  # `b` took over the turn Muse went on with after `a`, and replied once that failed; the
  # run that came for that turn after all has nothing to show.
  def next_state(state, _result, {:call, _, :send_crossing, [a, b]}) do
    state = next_state(state, nil, {:call, __MODULE__, :send, [a, :rouse]})
    [_ | _] = runs = Enum.drop(state.runs, -1)
    state = next_state(%{state | runs: runs, turn: nil}, nil, {:call, nil, :send, [b, :say]})
    %{state | runs: state.runs ++ [{own(b), "completed"}]}
  end

  # The thread refused the turn Muse went on with: no run shows it, and Muse is stopped.
  def next_state(state, _result, {:call, _, :send_refused, [msg]}) do
    state = next_state(state, nil, {:call, __MODULE__, :send, [msg, :rouse]})
    %{state | runs: Enum.drop(state.runs, -1), turn: nil}
  end

  def next_state(state, _result, {:call, _, :edit, [n, how]}),
    do: put_in(state.edits[n], edited(n, how))

  def next_state(state, _result, {:call, _, :steer, _}),
    do: end_turn(%{state | next: state.next + 1}, "completed")

  def next_state(state, _result, {:call, _, :queue_steer, [msg]}) do
    held = Map.get(state.turn, :held, []) ++ ["queued #{msg}"]
    %{state | next: state.next + 1, turn: Map.put(state.turn, :held, held)}
  end

  # Approving the first of two requirements leaves the request open for the second.
  def next_state(state, _result, {:call, _, :approve, [false]}),
    do: %{state | turn: %{state.turn | kind: :shell}}

  def next_state(state, _result, {:call, _, fun, _})
      when fun in [:approve, :decline, :answer, :dismiss],
      do: end_turn(state, "completed")

  # The store took nothing of the turn since, so the run still reads as running.
  def next_state(state, _result, {:call, _, :fail_write, _}),
    do: %{state | turn: %{state.turn | kind: :dry}}

  # A turn the store failed fails, however it ends, and the next run records as usual.
  # Its end is recorded apart, with the host's: the subagents of earlier turns that went
  # with the host end as the run does.
  def next_state(%{turn: %{kind: :dry}} = state, _result, {:call, _, :interrupt, _}),
    do: state |> end_turn("failed") |> lose("failed")

  def next_state(state, _result, {:call, _, :outlast, _}),
    do: state |> end_turn("failed") |> lose("failed")

  # A stop, a failure or the host going quotes the steers Muse never took in; a crash
  # takes the runtime's word with it, and a turn that completes took its last steer in.
  def next_state(state, _result, {:call, _, :interrupt, _}),
    do: state |> quote_held() |> end_turn("interrupted")

  def next_state(state, _result, {:call, _, :fail, _}),
    do: state |> quote_held() |> end_turn("failed")

  def next_state(state, _result, {:call, _, :crash, _}),
    do: state |> close_asked("failed") |> end_turn("failed") |> lose("failed")

  def next_state(state, _result, {:call, _, :retry, _}),
    do: %{state | turn: Map.put(state.turn, :retried, true)}

  def next_state(state, _result, {:call, _, :release, _}), do: lose(state, "interrupted")

  def next_state(state, _result, {:call, _, :lose_history, _}),
    do: lose(%{state | history: []}, "interrupted")

  def next_state(state, _result, {:call, _, :stop_idle, _}), do: lose(state, "cancelled")

  def next_state(state, _result, {:call, _, :set_trust, [trusted]}),
    do: %{state | trusted: trusted}

  def next_state(state, _result, {:call, _, :set_mode, [mode, true]}),
    do: %{state | mode: mode} |> accept_asks() |> end_turn("completed")

  def next_state(state, _result, {:call, _, :set_mode, [mode, false]}),
    do: accept_asks(%{state | mode: mode})

  def next_state(%{turn: nil} = state, _result, {:call, _, :host_exit, _}),
    do: lose(state, "failed")

  # The run says how `muse serve` ended.
  def next_state(state, _result, {:call, _, :host_exit, _}) do
    died = if state.turn.kind == :dry, do: [], else: [state.turn.msg]

    %{state | died: state.died ++ died}
    |> quote_held()
    |> close_asked("failed")
    |> end_turn("failed")
    |> lose("failed")
  end

  def next_state(state, _result, {:call, _, :child, [_msg, :repeat]}), do: state

  def next_state(state, _result, {:call, _, :child, [msg, event]}) do
    ended = %{answer: "completed", fail: "failed"}[event]

    cond do
      msg not in live(state) -> state
      ended -> end_subs(state, [msg], ended)
      event == :queued -> %{state | unsure: Enum.uniq([msg | state.unsure])}
      true -> %{state | unsure: state.unsure -- [msg]}
    end
  end

  # Nobody waits for the answer to a subagent that ended.
  def next_state(state, _result, {:call, _, :child_asks, [msg, id]}) do
    state = %{state | next: state.next + 1, said: state.said ++ [{id, msg}]}

    cond do
      msg not in live(state) -> decided(state, id, "decline")
      state.mode == "full-access" -> decided(state, id, "accept")
      true -> %{state | asks: state.asks ++ [{id, msg}]}
    end
  end

  def next_state(state, _result, {:call, _, :child_asks_again, _}), do: state

  def next_state(state, _result, {:call, _, :decide, [id, decision]}),
    do: decided(state, id, decision)

  defp decided(state, id, decision) do
    choice = %{"accept" => "once", "decline" => "reject"}[decision]
    asks = Enum.reject(state.asks, &(elem(&1, 0) == id))
    %{state | asks: asks, decided: state.decided ++ [{id, choice}]}
  end

  defp accept_asks(%{mode: "full-access"} = state),
    do: Enum.reduce(ids(state.asks), state, &decided(&2, &1, "accept"))

  defp accept_asks(state), do: state

  # The subagents of `msgs` still running end as `status`, and what they ask with them.
  defp end_subs(state, msgs, status) do
    subs =
      for {m, s} <- state.subs, do: {m, if(s == "running" and m in msgs, do: status, else: s)}

    %{state | subs: subs, asks: Enum.reject(state.asks, &(elem(&1, 1) in msgs))}
  end

  # The `muse serve` a message's turn runs on: another access or trust takes another one.
  defp on_host(state) do
    host = {state.mode, state.trusted}
    state = if state.host in [nil, host], do: state, else: lose(state, "interrupted")
    %{state | quota: false, host_trusted: state.trusted, host: host}
  end

  # The host is gone.
  defp lose(state, status) do
    state = close_asked(state, status)
    %{end_subs(state, state.known, status) | host: nil, known: [], said: []}
  end

  # What was still asked goes with the host, whichever turn or subagent asked it.
  defp close_asked(state, status) do
    own = for %{msg: msg, kind: kind} when kind in @asking <- [state.turn], do: msg

    {ends, how} =
      if status == "failed", do: {"expired", "failed"}, else: {"cancelled", "was closed"}

    closed = for asked <- ids(state.asks) ++ own, do: {asked, ends, how}
    %{state | asks: [], closed: state.closed ++ closed}
  end

  defp own(msg), do: "own after #{msg}"

  defp quote_held(state) do
    case Map.get(state.turn, :held, []) do
      [] -> state
      held -> %{state | notices: state.notices ++ [{state.turn.msg, held}]}
    end
  end

  # A turn that completed leaves its subagent running; any other end is its end too.
  defp end_turn(%{turn: %{msg: msg}} = state, status) do
    ended = fn {m, s} -> {m, if(m == msg, do: status, else: s)} end
    state = %{state | runs: Enum.map(state.runs, ended), turn: nil}

    cond do
      status != "completed" -> end_subs(state, [msg], status)
      msg in state.unsure -> end_subs(state, [msg], "interrupted")
      true -> state
    end
  end

  # A wait that timed out (`{:timeout, projection}`) fails it.
  def postcondition(state, call, {reply, %{counted: counted} = projection}) do
    model = next_state(state, nil, call)
    projection = Map.delete(projection, :counted)

    expected = %{
      runs: model.runs,
      request:
        case model.turn do
          %{kind: kind} when kind in [:shell, :guarded, :workflow] -> "command"
          %{kind: :ask} -> "user_input"
          _ -> nil
        end,
      replies: model.replies,
      subs: model.subs,
      asks: Enum.sort(ids(model.asks)),
      decided: Enum.sort(model.decided),
      closed: Enum.sort(model.closed),
      limited: model.quota,
      host_trusted: model.host_trusted,
      notices: model.notices,
      died: model.died,
      told: for(msg <- model.refused, do: {msg, if(msg in model.owed, do: 0, else: 1)}),
      retrying: for(%{msg: msg, retried: true} <- [model.turn], do: msg),
      edits: model.edits
    }

    reply == :ok and projection == expected and counted -- model.late == []
  end

  def postcondition(_state, _call, _result), do: false

  # What edit `n` shows, ended `how`: its status, diff, counts, what Muse said of it and
  # why it was not made.
  defp edited(n, :failed),
    do: {"failed", nil, {nil, nil}, nil, "No such text.\nAbout edit #{n}."}

  defp edited(n, :short), do: {"completed", nil, {nil, nil}, "About edit #{n}.", nil}

  defp edited(n, how) do
    hunk = if how == :patched, do: hunk(n, how), else: "@@ -1,1 +1,1 @@\n-old #{n}\n+new #{n}\n"
    header = "diff --git a/f#{n} b/f#{n}\n--- a/f#{n}\n+++ b/f#{n}\n"
    {"completed", header <> hunk, {1, 1}, "About edit #{n}.", nil}
  end

  defp hunk(n, :short), do: "@@ -#{n},2 +#{n},2 @@\n-old #{n}\n+new #{n}\n"
  defp hunk(n, _how), do: "@@ -#{n} +#{n} @@\n-old #{n}\n+new #{n}\n"

  # --- commands ---------------------------------------------------------------------

  defp create do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "Muse",
        "modelSelection" => %{"instanceId" => "muse", "model" => "fake/one"},
        "runtimeMode" => "approval-required",
        "interactionMode" => "default",
        "worktreePath" => Process.get(:work)
      })
  end

  def send(msg, kind) do
    configure(fn _config -> @config end)

    result = Orchestration.dispatch(message(msg, "#{kind} #{msg}", "queue_after_active"))
    # A reply ends its run, as does a command in full access; the others stop where the
    # fake waits.
    ends? =
      kind in [:say, :quota, :count_late, :wake, :rouse] or
        (kind in [:shell, :guarded, :workflow] and Process.get(:mode) == "full-access")

    ending = if(ends?, do: [run_of(msg)], else: [])
    reply = reply(result, ending ++ if(kind in [:wake, :rouse], do: [{:own, msg}], else: []))
    if kind in [:delegate, :hold, :finish], do: learn_child(msg)
    reply
  end

  # The names Muse gave the subagent the turn of `msg` just started.
  defp learn_child(msg) do
    [{runtime, _}] = Registry.lookup(HalC2.Muse.Registry, @tid)
    %{native: turn, children: children} = :sys.get_state(runtime)
    live = for(%{turn: ^turn} = child <- Map.values(children.live), do: child)
    ids = for(%{names: names} <- live, do: names)
    ended = for(%{turn: ^turn, ids: ids} <- children.ended, do: ids)
    names = List.flatten(ids ++ ended)

    Process.put({:child, msg}, %{
      turn: turn,
      agent: Enum.find(names, &String.starts_with?(&1, "sub-")),
      session: Enum.find(names, &String.starts_with?(&1, "child-")),
      # The item Muse last said of it: the last its turn did, as the runtime has it.
      last: {"item-look", for(%{items: %{"item-look" => at}} <- live, do: at) |> List.first(1)},
      revision: 10
    })
  end

  # Muse's next word of the subagent the turn of `msg` started.
  def child(msg, event) do
    child = Process.get({:child, msg})

    {id, revision} =
      case event do
        :repeat -> child.last
        :renamed -> {child.session, child.revision + 1}
        _ -> {"item-look", child.revision + 1}
      end

    Process.put(
      {:child, msg},
      %{child | last: {id, revision}, revision: max(revision, child.revision)}
    )

    item = %{
      "kind" => "subagent",
      "itemId" => id,
      "turnId" => child.turn,
      "childSessionId" => child.session,
      "revision" => revision,
      "status" => "inProgress",
      "fallbackText" => "Looking at #{revision}"
    }

    {method, fields} =
      case event do
        :answer -> {"item/completed", %{"status" => "completed", "result" => %{"text" => "Ok."}}}
        :fail -> {"item/completed", %{"status" => "failed", "failureReason" => "Lost."}}
        # The last item said again, with another end.
        :repeat -> {"item/completed", %{"status" => "cancelled"}}
        :queued -> {"item/updated", %{"status" => "queued"}}
        _ -> {"item/updated", %{}}
      end

    running = fn ->
      for(s <- StreamState.list(current(), "subagent"), s["status"] == "running", do: s["id"])
    end

    before = running.()
    idle? = active_runs() == []
    forget_reports()
    heard(method, %{"item" => Map.merge(item, fields)})
    if(idle? and running.() != before, do: await_report(), else: :ok) |> reply_to_child()
  end

  defp reply_to_child(:ok), do: reply({:ok, %{}}, [])
  defp reply_to_child(:unreported), do: reply({:error, :unreported}, [])

  # Asked whether the thread's task is over (`Delegation.settle_if_quiet/1`).
  def reported(test, :settling, @tid), do: Kernel.send(test, :reported)
  def reported(_test, _stage, _id), do: :ok

  defp await_report do
    receive do
      :reported -> :ok
    after
      @wait_ms -> :unreported
    end
  end

  # Those of the runs that ended before, which report in tasks of their own.
  defp forget_reports do
    for task <- Task.Supervisor.children(HalC2.Streams.Tasks) do
      ref = Process.monitor(task)

      receive do
        {:DOWN, ^ref, _, _, _} -> :ok
      after
        @wait_ms -> Process.demonitor(ref, [:flush])
      end
    end

    drop_reports()
  end

  defp drop_reports do
    receive do
      :reported -> drop_reports()
    after
      0 -> :ok
    end
  end

  # Muse edits file `n` in the waiting turn.
  def edit(n, how) do
    [{runtime, _}] = Registry.lookup(HalC2.Muse.Registry, @tid)
    change = %{"old_string" => "old #{n}", "new_string" => "new #{n}"}
    change = if how in [:patched, :short], do: %{"patch" => hunk(n, how)}, else: change

    item = %{
      "itemId" => "edit-#{n}",
      "turnId" => :sys.get_state(runtime).native,
      "kind" => "toolCall",
      "tool" => "edit_file",
      "args" => JSON.encode!(Map.put(change, "file_path", "f#{n}")),
      "status" => "inProgress",
      "revision" => 1
    }

    ended =
      if how == :failed,
        do: %{"status" => "failed", "failureReason" => "No such text."},
        else: %{"status" => "completed"}

    ended = Map.merge(ended, %{"visibleOutput" => "About edit #{n}.", "revision" => 2})
    heard("item/started", %{"item" => item})
    flush()
    asked = edits(current())[n]
    heard("item/completed", %{"item" => Map.merge(item, ended)})
    # Until Muse made it, an edit is only something Muse was asked for.
    asked? = asked == {"running", nil, {nil, nil}, nil, nil}
    reply(if(asked?, do: {:ok, %{}}, else: {:error, asked}), [])
  end

  # What each file Muse edited shows, by number.
  defp edits(state) do
    for %{"type" => "file_change", "fileName" => "f" <> n} = item <-
          StreamState.list(state, "turn-item"),
        into: %{},
        do:
          {String.to_integer(n),
           {item["status"], item["diffStr"], {item["additions"], item["deletions"]},
            item["output"], item["failure"]}}
  end

  def child_asks(msg, id) do
    child = Process.get({:child, msg})

    approval = %{
      "approvalId" => id,
      "turnId" => child.turn,
      "currentRequirementId" => "req-1",
      "subject" => %{"kind" => "shell", "command" => "make"},
      "availableChoices" => [
        %{"choiceId" => "once", "decision" => "approved", "scope" => "once"},
        %{"choiceId" => "reject", "decision" => "abort", "scope" => "once"}
      ],
      "subagentOrigin" => %{"agentId" => child.agent}
    }

    Process.put({:asked, id}, approval)
    heard("approval/requested", approval)
    reply({:ok, %{}}, [])
  end

  # Muse lists an approval again as it changes, and what it had asked as it reconnects.
  def child_asks_again(id) do
    approval = Process.get({:asked, id})
    heard("approval/updated", approval)
    heard("approval/requested", approval)
    reply({:ok, %{}}, [])
  end

  def decide(id, decision) do
    request = Enum.find(pending(current()), &String.ends_with?(&1["id"], ":approval:" <> id))
    request |> respond_to(%{"decision" => decision}) |> reply([])
  end

  # The user stops a thread whose turn is over and whose subagents are not.
  def stop_idle,
    do: reply(Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => @tid}), [])

  # Hands the runtime what Muse says, and returns once it took it in.
  defp heard(method, params) do
    [{runtime, _}] = Registry.lookup(HalC2.Muse.Registry, @tid)
    %{conn: conn, session: session} = :sys.get_state(runtime)
    params = Map.put(params, "sessionId", session)
    Kernel.send(runtime, {:json_rpc, conn, {:notification, method, params}})
    :sys.get_state(runtime)
  end

  # Muse settles each approval of a subagent's it got an answer to.
  defp settle_approvals do
    # An access switch reaches the runtime as a cast.
    with [{runtime, _}] <- Registry.lookup(HalC2.Muse.Registry, @tid), do: runtime_state(runtime)
    settled = Process.get(:settled, [])
    ids = for {id, _} <- decisions(), do: id
    Process.put(:settled, ids)

    with [_ | _] = ids <- ids -- settled,
         [{runtime, _}] <- Registry.lookup(HalC2.Muse.Registry, @tid),
         %{conn: conn} when is_pid(conn) <- runtime_state(runtime) do
      for id <- ids, do: heard("approval/resolved", %{"approvalId" => id})
    end
  end

  # What Muse was answered to the approvals of subagents, in order.
  defp decisions do
    for %{"recv" => %{"method" => "approval/decide", "params" => params}} <- fake_log(),
        "child-" <> _ = id <- [params["approvalId"]],
        do: {id, params["choiceId"]}
  end

  defp pending(state),
    do: for(r <- StreamState.list(state, "runtime-request"), r["status"] == "pending", do: r)

  # The requests of the running turn itself.
  defp own_pending(state),
    do: Enum.reject(pending(state), &String.contains?(&1["id"], ":approval:child-"))

  # Muse goes on by itself after `a`, and `b` gets to the thread before that turn's run
  # does; Muse then fails the turn, and runs `b`'s.
  def send_crossing(a, b) do
    test = self()
    Application.put_env(:hal_c2, :wake_hook, {__MODULE__, :hold_wake, [test]})
    {:ok, %{}} = rouse(a)

    held =
      receive do
        {:wake_held, task} -> task
      after
        @wait_ms -> nil
      end

    settled([run_of(a)], deadline())
    result = Orchestration.dispatch(message(b, "say #{b}", "queue_after_active"))
    settled([], deadline())
    Application.delete_env(:hal_c2, :wake_hook)
    if held, do: Kernel.send(held, :go)
    Orchestration.Wake.drain()
    {_, 0} = System.cmd("kill", ["-USR1", "#{host_pid()}"])
    reply(result, [run_of(a), run_of(b), {:own, b}])
  end

  # The thread takes the wake of the turn Muse went on with after `msg` at no try: Muse
  # is stopped at it, and the runtime is idle.
  def send_refused(msg) do
    Application.put_env(:hal_c2, :wake_hook, {__MODULE__, :refuse_wake, [self()]})
    Application.put_env(:hal_c2, :wake_pause, {__MODULE__, :no_pause, []})
    result = rouse(msg)

    receive do
      :wake_refused -> :ok
    after
      @wait_ms -> :ok
    end

    Orchestration.Wake.drain()
    forget_refusals()
    Application.delete_env(:hal_c2, :wake_hook)
    Application.delete_env(:hal_c2, :wake_pause)
    [{runtime, _}] = Registry.lookup(HalC2.Muse.Registry, @tid)
    %{turn: nil, wakes: []} = :sys.get_state(runtime)
    reply(result, [run_of(msg)])
  end

  # Muse refuses the turn's start, so it has not read the message.
  def send_unstarted(msg) do
    refusal = %{"message" => "The session is busy."}
    configure(fn _config -> Map.put(@config, "refuseStart", refusal) end)
    result = Orchestration.dispatch(message(msg, "refused #{msg}", "queue_after_active"))
    reply = reply(result, [run_of(msg)])
    configure(fn _config -> @config end)
    reply
  end

  # Every try sends one: those after the first would pass for the next wake's.
  defp forget_refusals do
    receive do
      :wake_refused -> forget_refusals()
    after
      0 -> :ok
    end
  end

  defp rouse(msg) do
    configure(fn _config -> @config end)
    Orchestration.dispatch(message(msg, "rouse #{msg}", "queue_after_active"))
  end

  def hold_wake(test, _command) do
    ref = Process.monitor(test)
    Kernel.send(test, {:wake_held, self()})

    receive do
      :go -> :ok
      {:DOWN, ^ref, _, _, _} -> {:error, "the case ended"}
    after
      60_000 -> {:error, "never let go"}
    end
  end

  def refuse_wake(test, _command) do
    Kernel.send(test, :wake_refused)
    {:error, "refused"}
  end

  def no_pause(_attempt), do: 0

  def set_mode(mode, ends?) do
    Process.put(:mode, mode)
    ending = if ends?, do: active_runs(), else: []

    Orchestration.dispatch(%{
      "type" => "thread.runtime-mode.set",
      "commandId" => "cmd-#{System.unique_integer([:positive])}",
      "threadId" => @tid,
      "runtimeMode" => mode
    })
    |> reply(ending)
  end

  def steer(msg) do
    ending = active_runs()
    reply(Orchestration.dispatch(message(msg, "steer #{msg}", "start_immediately")), ending)
  end

  # Muse accepts the steer and keeps it queued: its turn never takes it in.
  def queue_steer(msg) do
    configure(&Map.put(&1, "queueSteers", true))
    result = Orchestration.dispatch(message(msg, "queued #{msg}", "start_immediately"))
    configure(&Map.delete(&1, "queueSteers"))
    reply(result, [])
  end

  defp message(msg, text, mode) do
    %{
      "type" => "message.dispatch",
      "threadId" => @tid,
      "messageId" => msg,
      "text" => text,
      "attachments" => [],
      "modelSelection" => %{"instanceId" => "muse", "model" => "fake/one"},
      "dispatchMode" => %{"type" => mode},
      "deliveryIntent" => "auto"
    }
  end

  # `last?`: the approval answers the command's last requirement, so its run ends.
  def approve(last?), do: respond(%{"decision" => "accept"}, last?)
  def decline, do: respond(%{"decision" => "decline"})
  def answer(choice), do: respond(%{"answers" => %{"q1" => choice}})

  # Muse is told the question was dismissed, and the turn goes on.
  def dismiss do
    ending = active_runs()

    request = List.first(own_pending(current()))

    Orchestration.dispatch(%{
      "type" => "thread.user-input.dismiss",
      "threadId" => @tid,
      "requestId" => request && request["id"]
    })
    |> reply(ending)
  end

  defp respond(response, ends? \\ true) do
    ending = if ends?, do: active_runs(), else: []

    current() |> own_pending() |> List.first() |> respond_to(response) |> reply(ending)
  end

  defp respond_to(request, response) do
    Orchestration.dispatch(
      Map.merge(
        %{
          "type" => "runtime-request.respond",
          "commandId" => "cmd-#{System.unique_integer([:positive])}",
          "threadId" => @tid,
          "requestId" => request && request["id"]
        },
        response
      )
    )
  end

  def interrupt do
    ending = active_runs()
    reply(Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => @tid}), ending)
  end

  # Muse ends the turn it waits in failed, as the fake does on SIGUSR1.
  def fail do
    ending = active_runs()
    {_, 0} = System.cmd("kill", ["-USR1", "#{host_pid()}"])
    reply({:ok, %{}}, ending)
  end

  # Muse is about to send the turn's request to its model again.
  def retry do
    [{runtime, _}] = Registry.lookup(HalC2.Muse.Registry, @tid)
    count = Process.get(:retries, 0) + 1
    Process.put(:retries, count)

    heard("turn/modelRetryScheduled", %{
      "turnId" => :sys.get_state(runtime).native,
      "attempt" => count,
      "maxAttempts" => 10,
      "httpStatus" => 529
    })

    reply({:ok, %{}}, [])
  end

  # The store refuses the turn's next write, a todo list Muse sends, and Muse answers
  # the stop the runtime sends for it but goes on with the turn. Returns once the
  # runtime drives the turn dry and the store takes writes again; Muse refuses the
  # user's stop from then on, so that stop ends the turn inside the runtime's call.
  def fail_write do
    configure(&Map.put(&1, "interruptIgnored", true))
    [{runtime, _}] = Registry.lookup(HalC2.Muse.Registry, @tid)
    %{conn: conn, session: session} = :sys.get_state(runtime)
    todos = %{"sessionId" => session, "items" => [%{"text" => "Save", "status" => "inProgress"}]}
    HalC2.Test.Machines.refuse_changes(@tid)
    Kernel.send(runtime, {:json_rpc, conn, {:notification, "session/todoListChanged", todos}})
    %{unrecorded: %{}} = :sys.get_state(runtime)
    HalC2.Test.Machines.refuse_changes(nil)
    configure(&Map.put(&1, "interruptFails", true))
    reply({:ok, %{}}, [])
  end

  # The time Muse has to end a turn whose stop it answered runs out: the runtime ends
  # the turn and closes the host. The property's bound is an hour, so only this ends it.
  def outlast do
    ending = active_runs()
    [{runtime, _}] = Registry.lookup(HalC2.Muse.Registry, @tid)
    %{turn: %{ids: %{run: run}}} = :sys.get_state(runtime)
    Kernel.send(runtime, {:settle_interrupt, run})
    reply({:ok, %{}}, ending)
  end

  # The runtime driving the turn dies, as a crash in the adapter would; its host goes
  # with it.
  def crash do
    ending = active_runs()

    case Registry.lookup(HalC2.Muse.Registry, @tid) do
      [{pid, _}] -> Process.exit(pid, :kill)
      [] -> :ok
    end

    reply({:ok, %{}}, ending)
  end

  # `muse serve` dies on its own (killed by its OS pid, from the fake's log); the
  # runtime has seen it once the connection is down and the runtime answered after.
  def host_exit do
    ending = active_runs()

    with [{runtime, _}] <- Registry.lookup(HalC2.Muse.Registry, @tid),
         %{conn: conn} when is_pid(conn) <- runtime_state(runtime) do
      ref = Process.monitor(conn)
      {_, 0} = System.cmd("kill", ["-9", "#{host_pid()}"])

      receive do
        {:DOWN, ^ref, _, _, _} -> :ok
      after
        @wait_ms -> :ok
      end

      _ = runtime_state(runtime)
    end

    reply({:ok, %{}}, ending)
  end

  # A runtime killed by `crash` stays registered until Registry sees it go.
  defp runtime_state(runtime) do
    :sys.get_state(runtime)
  catch
    :exit, _ -> nil
  end

  defp host_pid, do: with(%{"pid" => pid} <- last_host(), do: pid)

  # The fake's last thread host start (not a read-only one, as titles use), or nil.
  defp last_host do
    for %{"start" => %{"argv" => argv} = start} <- fake_log(),
        "--disable-write" not in argv,
        reduce: nil,
        do: (_ -> start)
  end

  # A last line without its newline is one the fake is still writing.
  defp fake_log do
    log = Path.join(Process.get(:fake_dir), "log.jsonl")
    HalC2.Test.Jsonl.decode(if(File.exists?(log), do: File.read!(log), else: ""))
  end

  def set_trust(trusted) do
    {:ok, %{"trusted" => ^trusted}} =
      HalC2.Projects.mutate(%{
        "type" => "project.update",
        "projectId" => "project-1",
        "trusted" => trusted
      })

    HalC2.Streams.flush_shell("project-1")
    reply({:ok, %{}}, [])
  end

  def release do
    held = Registry.lookup(HalC2.Muse.Registry, @tid)
    ref = with [{runtime, _}] <- held, do: Process.monitor(runtime)

    case Orchestration.release_session(@tid) do
      :ok ->
        # Released means gone from the registry too, not only dead: the next message
        # looks the session up first.
        case Registry.lookup(HalC2.Muse.Registry, @tid) do
          [] -> :ok
          held -> raise("the released session of #{@tid} is still registered: #{inspect(held)}")
        end

        # It ends what it left running after it answered.
        if is_reference(ref) do
          receive do
            {:DOWN, ^ref, _, _, _} -> :ok
          after
            @wait_ms -> :ok
          end
        end

        reply({:ok, %{}}, [])

      :busy ->
        reply({:error, :busy}, [])
    end
  end

  # The session has a history Muse will not show the host that resumes it.
  def lose_history do
    reply = release()

    for path <- Path.wildcard(Path.join([Process.get(:fake_dir), "sessions", "*.json"])) do
      session = path |> File.read!() |> JSON.decode!()
      File.write!(path, JSON.encode!(Map.put(session, "noView", true)))
    end

    reply
  end

  # --- the real side ----------------------------------------------------------------

  defp install_fake(home) do
    dir = Path.join(home, "fake-muse")
    File.mkdir_p!(dir)
    Process.put(:fake_dir, dir)
    File.write!(Path.join(dir, "config.json"), JSON.encode!(@config))
    bin = Path.join([dir, "bin", "muse"])
    File.mkdir_p!(Path.dirname(bin))

    File.write!(bin, """
    #!/bin/sh
    export FAKE_DIR=#{sh(dir)}
    exec python3 -u #{sh(@fake_muse)} "$@"
    """)

    File.chmod!(bin, 0o755)
    bin
  end

  defp configure(fun) do
    path = Path.join(Process.get(:fake_dir), "config.json")
    File.write!(path, JSON.encode!(fun.(JSON.decode!(File.read!(path)))))
  end

  defp current, do: HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))

  defp runs(state), do: state |> StreamState.list("run") |> Enum.sort_by(& &1["ordinal"])

  defp active_runs, do: for(run <- runs(current()), run["status"] in @active, do: run["id"])

  defp run_of(msg) do
    case Enum.find(runs(current()), &(&1["userMessageId"] == msg)) do
      %{"id" => id} -> id
      nil -> "run-of-#{msg}"
    end
  end

  defp reply(result, ending) do
    reply =
      case result do
        {:ok, %{}} -> :ok
        {:error, message} -> {:error, message}
        other -> {:unexpected, other}
      end

    settle_approvals()
    {reply, settled(ending, deadline())}
  end

  defp deadline, do: System.monotonic_time(:millisecond) + @wait_ms

  # Waits until nothing is starting, the runs in `ending` ended, the turn Muse went on
  # with after each `{:own, msg}` has its run, and a running turn stopped where the fake
  # waits: on a pending request, or after "Working on it.".
  defp settled(ending, deadline) do
    flush()
    state = current()
    runs = runs(state)
    by_id = Map.new(runs, &{&1["id"], &1})

    waiting? = fn run ->
      own_pending(state) != [] or
        Enum.any?(
          StreamState.list(state, "message"),
          &(&1["runId"] == run["id"] and &1["text"] == "Working on it.")
        )
    end

    ended? = fn
      {:own, msg} -> Enum.any?(labelled(state, runs), &(elem(&1, 0) == own(msg)))
      id -> by_id[id] == nil or by_id[id]["status"] not in @active
    end

    quiet? =
      not Enum.any?(runs, &(&1["status"] in ~w(preparing starting queued))) and
        Enum.all?(ending, ended?) and
        Enum.all?(runs, &(&1["status"] not in @active or waiting?.(&1)))

    if quiet? do
      projection(state)
    else
      receive do
        {:hal_c2_stream, @tid, _} -> settled(ending, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> {:timeout, projection(state)}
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

  # The runs by the message that started each, a run of a turn Muse started by itself by
  # the message of the run before it.
  defp labelled(state, runs) do
    runs
    |> Enum.map_reduce(nil, fn %{"userMessageId" => id} = run, before ->
      own? = StreamState.fetch(state, "message", id)["providerWake"] == true
      {{if(own?, do: own(before), else: id), run}, id}
    end)
    |> elem(0)
  end

  # The fake quotes what it was sent. A failed turn of Muse's own, which it was sent
  # nothing for, is handed to it again before the user's next message, and a new session is
  # handed the thread, with what the fake had quoted of an earlier one in it.
  defp without_history(text) do
    innermost =
      ~r"<conversation_history>((?!<conversation_history>).)*?</conversation_history>\n\n"s

    case Regex.replace(innermost, text, "") do
      ^text -> text
      less -> without_history(less)
    end
  end

  # Each message Muse refused to start a turn with, and how many of the turns it did start
  # in the session it was last asked for told it that message.
  defp told do
    asked =
      for %{"recv" => %{"method" => "turn/start", "params" => params}} <- fake_log(),
          text = Enum.map_join(params["input"], &(&1["text"] || "")),
          do: {params["sessionId"], text, refusal(text)}

    session = with({id, _, _} <- List.last(asked), do: id)
    taken = for {^session, text, nil} <- asked, do: text

    for {_, _, msg} when msg != nil <- asked,
        do: {msg, Enum.count(taken, &(&1 =~ ~r/refused #{msg}\b/))}
  end

  # The message a turn/start that Muse refused was for.
  defp refusal(text) do
    with [_, msg] <- Regex.run(~r/refused (m\d+)\z/, text), do: msg
  end

  # The requests that say they went with their provider session.
  defp closed(state, runs) do
    for %{"responseCapability" => %{"type" => "not_resumable", "reason" => reason}} = request <-
          StreamState.list(state, "runtime-request") do
      [_, how] =
        Regex.run(~r/^Provider session (.+) before this runtime request was resolved\.$/, reason)

      asked =
        case String.split(request["id"], ":approval:child-") do
          [_, id] ->
            "child-" <> id

          _ ->
            run = StreamState.fetch(state, "node", request["nodeId"])["runId"]
            Enum.find_value(runs, fn {msg, r} -> if r["id"] == run, do: msg end)
        end

      {asked, request["status"], how}
    end
  end

  defp projection(state) do
    runs = labelled(state, runs(state))

    %{
      runs: for({msg, run} <- runs, do: {msg, run["status"]}),
      request:
        case own_pending(state) do
          [] -> nil
          [request] -> request["kind"]
          many -> {:many, Enum.map(many, & &1["kind"])}
        end,
      replies:
        for(
          m <- state |> StreamState.list("message") |> Enum.sort_by(& &1["createdAt"]),
          m["role"] == "assistant" and String.starts_with?(m["text"] || "", "Reply to"),
          do: without_history(m["text"])
        ),
      subs:
        for(
          {msg, run} <- runs,
          sub <- StreamState.list(state, "subagent"),
          sub["runId"] == run["id"],
          do: {msg, sub["status"]}
        ),
      asks:
        (pending(state) -- own_pending(state))
        |> Enum.map(&(&1["id"] |> String.split(":") |> List.last()))
        |> Enum.sort(),
      decided: Enum.sort(decisions()),
      closed: Enum.sort(closed(state, runs)),
      limited: HalC2.Projection.Shell.thread_shell(state)["lastErrorClass"] == "usage_limit",
      host_trusted: with(%{"argv" => argv} <- last_host(), do: "--trust-workspace" in argv),
      died:
        for(
          {msg, %{"failure" => "Muse Code was terminated by SIGKILL. " <> _}} <- runs,
          do: msg
        ),
      told: told(),
      edits: edits(state),
      # The runs whose entry reads that Muse is retrying.
      retrying:
        for(
          {msg, run} <- runs,
          %{"type" => "error", "status" => "running"} = item <-
            StreamState.list(state, "turn-item"),
          item["runId"] == run["id"],
          do: msg
        ),
      # What each run's notice of steers Muse never read quotes.
      notices:
        for(
          {msg, run} <- runs,
          item <- StreamState.list(state, "turn-item"),
          item["runId"] == run["id"] and item["type"] == "system_notice",
          String.starts_with?(item["title"] || "", "Muse Code never read"),
          do: {msg, for([_, q] <- Regex.scan(~r/"([^"]*)"/, item["message"]), do: q)}
        ),
      # The runs whose provider turns carry the usage Muse reports late.
      counted:
        for(
          {msg, run} <- runs,
          {id, turn} <- StreamState.get(state, "provider-turn"),
          String.ends_with?(id, run["id"]),
          get_in(turn, ["tokenUsage", "usedTokens"]) == @late_tokens,
          do: msg
        )
    }
  end
end
