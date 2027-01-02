defmodule HalC2.ThreadOrganizationPropTest do
  @moduledoc """
  A state machine over three threads driven through the commands that organize them
  (`features/mc/orchestration/thread-organization.feature`): settle, the automatic
  settle `HalC2.Orchestration.Settlement` sends, unsettle, snooze, unsnooze, pin, unpin,
  the two reorders and turning auto-settle off and on; with archive, unarchive and delete, a message that starts a turn
  (which brings a settled or snoozed thread back), an interrupt that ends it, a user
  message stamped by a client whose clock is off (which holds the thread from settling
  while it waits for its turn, within two minutes either way of now), and a restart of
  the streams.

  An agent can settle its own thread during its turn (`"whenTurnEnds"`): the settle waits
  as the thread's `settleRequest` for the turn to complete (upstream #17145), and an
  interrupt, a settle or an unsettle drops it, as does a message the user queues after the
  agent asked. So does a pull request watch started after it (upstream #34884): linking one,
  or subscribing a linked one to its news; dropping news from a subscription starts none and
  keeps the request. A turn completes here only when the user sends a queued message into it
  (`steer_queued/3`): the queued run is cancelled and its message steers the turn, which
  the provider answers and ends. That keeps a settle the agent asked for after the message
  was queued (upstream #36896), unless a user message stamped ahead of now still waits for
  its turn. The settle on completion is in mcp_test.exs and mcp-thread-tools.feature, and its
  other guards (an archived, deleted or moving thread drops the request) in
  orchestration_settle_test.exs.

  It also links pull requests and asks `Settlement.settled_at/4` whether a thread settles
  on its merge: a pull request linked after it already merged is only a record and never
  settles the thread (upstream #18232), and a merge settles it until the user writes again,
  however often an agent's notification (a wake) started a turn after it (upstream #15388).
  A merge can arrive before its time does (Bitbucket, upstream #19937): until the time
  arrives it holds the thread, from settling on the merge and from settling as idle too.
  A merge settles it whatever its checks say: the merged pull request's own pending
  checks never hold it (upstream #26395). A close settles it as a merge does, except
  while the pull request wakes have yet to tell the agent of it (they heard the pull
  request open, `HalC2.PullRequests.Wakes.untold_close?/2`): that holds the settle on
  the close, not the one on inactivity, until the agent is told.

  The model keeps each thread's organization at the level of what the engine promises:
  its settled override, wake time, pin and its two order keys, and whether each time
  stamp is set. After every command the test compares the thread entity with the
  model, checks that every time stamp the command does not set anew kept its value
  (re-settling keeps when it settled, a re-pin and a reorder keep when it was pinned;
  every snooze is stamped afresh, even to the same wake time), that a refused command
  and the other threads changed nothing, and that the sidebar row shows the same
  organization as the thread. A thread whose turn is running is never archived: the
  engine refuses until the user stops it. A turn its provider finished that the thread
  has not settled ("waiting", as a thread imported from T3 Code can hold) does not stop
  an archive: the archive completes it. Nor does a run still preparing its workspace,
  as a launch into a worktree leaves one: the archive cancels it with its preparation
  (upstream #20073). A task the thread delegated through the MC that is still working
  does stop an archive, which would drop its result, until it ends (upstream #26078).
  Archiving or settling an idle thread, or a turn's end settling it, stops
  every provider session it has, saying "Thread archived." or "Thread settled.", and
  leaves no runtime of it running; the session's stop is an outcome only, so a settled
  thread stays settled. Deleting a thread stops every session it has and its runtime as
  well, a session whose record says it failed included (upstream #34199).

  A snooze carries a command id, and the MC can stop while it is recorded: inside the
  store's transaction, which leaves nothing, or after the commit and before its
  outcome is recorded (the dispatcher is killed while the store holds the commit). Any
  snooze sent can be retried with its id, at any later point: one that was decided,
  refused or accepted, crashed after its commit or not, is answered as it was and
  never decided again (hal-c2/hal-c2#1743); only one whose recording failed is decided
  now.

  A visit only moves the thread's read watermark forward. A thread's first message starts
  the watermark just before it, so the turn it starts can read unread; no other command
  but a visit or a mark as unread moves it. Marking a thread unread puts the watermark a
  millisecond before its latest run finished, and is refused while no run has finished
  (upstream #15607). Visits and marks as unread are quiet: the thread's activity time
  stays put.

  Turns run on the fake Codex app-server in `test/support/fake_codex.py`; every message
  says "wait", so its turn runs until it is interrupted or the thread is deleted.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Projection.JS

  @moduletag timeout: :infinity

  @threads ~w(t1 t2 t3)
  @keys ~w(a0 b0 c0)
  @tags ~w(demo secret)
  @fake_codex Path.expand("../../test/support/fake_codex.py", __DIR__)
  @active ~w(preparing starting running waiting)
  @wait_ms 10_000
  # The settled time an automatic settle carries: the thread's last activity.
  @auto_settled_at "2026-01-01T00:00:00.000Z"
  # How far from now a client's clock stamped a user message (`stamp/3`).
  @stamped %{m5: -300_000, m30: -30_000, p30: 30_000, p5: 300_000}
  @organization ~w(settledOverride settledAt unsettledAt snoozedUntil snoozedAt pinnedAt
                   pinOrderKey activeOrderKey archivedAt deletedAt autoSettleDisabledAt
                   lastVisitedAt tags)
  # Visit times a client can send: long before any run here, and long after.
  @visits %{past: "2020-01-01T00:00:00.000Z", future: "2099-01-01T00:00:00.000Z"}
  @stamps ~w(settledAt unsettledAt snoozedAt pinnedAt archivedAt deletedAt autoSettleDisabledAt)

  setup_all do
    HalC2.Prop.trap_real_clis(codex_command: ["python3", "-u", @fake_codex])
  end

  property "organizing threads keeps the fields and times the model expects",
    numtests: HalC2.Prop.numtests(100),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("thread-organization")
            work = Path.join(home, "work")
            File.mkdir_p!(work)
            {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
            Process.put(:work, work)
            Application.put_env(:hal_c2, :codex_command, ["python3", "-u", @fake_codex])

            HalC2.Prop.start_services([
              {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
              HalC2.Streams,
              HalC2.Shell,
              HalC2.Orchestration.TurnWatch,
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
              {DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one}
            ])

            subscribe()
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

  # --- model ----------------------------------------------------------------------

  # threads: id -> %{status: :live | :archived | :deleted, running, override: nil |
  #   "settled" | "active", unsettled (whether unsettledAt is set), until: nil | :tomorrow
  #   | :next_week, pinned, pin_key, active_key, auto_off (auto-settle turned off),
  #   newest: the time of the newest user message as nil | :m5 | :m30 | :now | :p30 |
  #   :p5 (five minutes or 30 seconds before or after the sends, which all fall at
  #   :now), ran (a turn was ever requested), pr: nil | :open | :record (linked after it
  #   merged) | :untimed (merged, the host has not said when yet) | {:merged, at, typed}
  #   (at: when it merged, on the same scale as newest; typed: the user wrote after the
  #   merge) | {:closed, at, typed, untold} (closed without merging; untold: the wakes
  #   heard it open and have not told the agent of the close yet), task: nil | :working |
  #   :done (the task the thread delegated through the MC)}
  # next: numbers the messages and snoozes sent.
  # snoozes: every snooze sent, as `[tid, until, id]`, for a retry to repeat.
  # decided: command id -> the reply its receipt holds.
  def initial_state, do: %{threads: %{}, next: 1, snoozes: [], decided: %{}}

  def command(%{threads: threads, next: next, snoozes: snoozes}) do
    tid = oneof(@threads)
    key = oneof(@keys)

    always = [
      {3, {:call, __MODULE__, :create, [tid]}},
      {4, {:call, __MODULE__, :settle, [tid]}},
      {3, {:call, __MODULE__, :settle_after_turn, [tid]}},
      {3, {:call, __MODULE__, :unsettle, [tid]}},
      {4,
       {:call, __MODULE__, :snooze,
        [
          tid,
          oneof([:tomorrow, :next_week]),
          "s#{next}",
          frequency([{2, :none}, {1, :after_commit}, {1, :in_commit}])
        ]}},
      {3, {:call, __MODULE__, :unsnooze, [tid]}},
      {4, {:call, __MODULE__, :pin, [tid, oneof([nil, key])]}},
      {3, {:call, __MODULE__, :unpin, [tid]}},
      {2, {:call, __MODULE__, :pin_reorder, [tid, key]}},
      {2, {:call, __MODULE__, :active_reorder, [tid, key]}},
      {2, {:call, __MODULE__, :auto_settle_set, [tid, boolean()]}},
      {3, {:call, __MODULE__, :tag_set, [tid, oneof(@tags), boolean()]}},
      {1, {:call, __MODULE__, :archive, [tid]}},
      {1, {:call, __MODULE__, :unarchive, [tid]}},
      {1, {:call, __MODULE__, :delete, [tid]}},
      {4, {:call, __MODULE__, :stamp, [tid, oneof(Map.keys(@stamped)), "u#{next}"]}},
      {2, {:call, __MODULE__, :visit, [tid, oneof(Map.keys(@visits))]}},
      {2, {:call, __MODULE__, :mark_unread, [tid]}}
    ]

    live = for {t, %{status: s}} <- threads, s != :deleted, do: t
    idle = for {t, %{running: false}} <- threads, t in live, do: t
    running = for {t, %{running: true}} <- threads, do: t
    running_live = for t <- running, threads[t].status == :live, do: t
    # A running thread too: the sweep's snapshot may be older than the turn.
    candidates = for t <- live, threads[t].status == :live, not threads[t].pinned, do: t
    unlinked = for t <- live, threads[t].status == :live, threads[t].pr == nil, do: t
    open = for t <- live, threads[t].status == :live, threads[t].pr == :open, do: t
    # Threads whose pull request merged: the ones a wake, a stop and a decision test.
    merged = for t <- live, match?({:merged, _, _}, threads[t].pr), do: t
    closed = for t <- live, match?({:closed, _, _, _}, threads[t].pr), do: t
    untold = for t <- live, match?({:closed, _, _, true}, threads[t].pr), do: t
    untimed = for t <- live, threads[t].status == :live, threads[t].pr == :untimed, do: t
    linked = for t <- live, threads[t].status == :live, threads[t].pr != nil, do: t
    # A turn that asked to settle at its end, for a watch started after it to drop that.
    requested = for {t, %{request: true}} <- threads, t in live, do: t
    requested_unlinked = Enum.filter(requested, &(&1 in unlinked))
    requested_linked = Enum.filter(requested, &(&1 in linked))
    # Idle threads that ran a turn, whose latest run can be left "waiting" for an
    # archive that goes ahead.
    ran =
      for t <- idle,
          threads[t].status == :live,
          threads[t].ran,
          threads[t].task != :working,
          do: t

    # Threads that can delegate a task, and those whose task still works, to archive.
    delegating = for t <- live, threads[t].status == :live, do: t
    working = for t <- delegating, threads[t].task == :working, do: t
    # Idle threads a launch can leave a run preparing on, whose archive goes ahead.
    preparable = for t <- idle, threads[t].status == :live, threads[t].task != :working, do: t

    # Threads that ran a turn, whose latest run may have finished, to mark unread.
    finished = for t <- live, threads[t].ran, do: t

    frequency(
      always ++
        if(finished == [],
          do: [],
          else: [{4, {:call, __MODULE__, :mark_unread, [oneof(finished)]}}]
        ) ++
        if(snoozes == [],
          do: [],
          else: [{8, {:call, __MODULE__, :retry_snooze, oneof(snoozes)}}]
        ) ++
        if(idle == [], do: [], else: [{3, {:call, __MODULE__, :send, [oneof(idle), "m#{next}"]}}]) ++
        if(idle == [], do: [], else: [{4, {:call, __MODULE__, :wake, [oneof(idle), "m#{next}"]}}]) ++
        if(live == [],
          do: [],
          else: [{3, {:call, __MODULE__, :decide, [oneof(live), boolean()]}}]
        ) ++
        if(merged == [],
          do: [],
          else: [{8, {:call, __MODULE__, :decide, [oneof(merged), boolean()]}}]
        ) ++
        if(closed == [],
          do: [],
          else: [{8, {:call, __MODULE__, :decide, [oneof(closed), boolean()]}}]
        ) ++
        if(untold == [],
          do: [],
          else: [
            {6, {:call, __MODULE__, :tell_pr, [oneof(untold)]}},
            {8, {:call, __MODULE__, :decide, [oneof(untold), false]}}
          ]
        ) ++
        if(untimed == [],
          do: [],
          else: [
            {6, {:call, __MODULE__, :decide, [oneof(untimed), boolean()]}},
            {6, {:call, __MODULE__, :time_pr, [oneof(untimed)]}}
          ]
        ) ++
        if(merged -- running == [],
          do: [],
          else: [{8, {:call, __MODULE__, :wake, [oneof(merged -- running), "m#{next}"]}}]
        ) ++
        if(unlinked == [],
          do: [],
          else: [{6, {:call, __MODULE__, :link_pr, [oneof(unlinked), boolean()]}}]
        ) ++
        if(linked == [],
          do: [],
          else: [{6, {:call, __MODULE__, :watch_pr, [oneof(linked), boolean()]}}]
        ) ++
        if(open == [],
          do: [],
          else: [
            {12,
             {:call, __MODULE__, :merge_pr,
              [oneof(open), boolean(), oneof([nil, "pending", "failing", "passing"])]}},
            {12, {:call, __MODULE__, :close_pr, [oneof(open), boolean()]}}
          ]
        ) ++
        if(running == [], do: [], else: [{6, {:call, __MODULE__, :interrupt, [oneof(running)]}}]) ++
        if(ran == [], do: [], else: [{3, {:call, __MODULE__, :archive_waiting, [oneof(ran)]}}]) ++
        if(finished == [],
          do: [],
          else: [{2, {:call, __MODULE__, :delete_failed, [oneof(finished)]}}]
        ) ++
        if(delegating == [],
          do: [],
          else: [
            {3, {:call, __MODULE__, :delegate, [oneof(delegating), oneof([:working, :done])]}}
          ]
        ) ++
        if(working == [], do: [], else: [{3, {:call, __MODULE__, :archive, [oneof(working)]}}]) ++
        if(preparable == [],
          do: [],
          else: [{3, {:call, __MODULE__, :archive_preparing, [oneof(preparable)]}}]
        ) ++
        if(running_live == [],
          do: [],
          else: [
            {12,
             {:call, __MODULE__, :steer_queued,
              [oneof(running_live), "m#{next}", oneof([:before, :after])]}}
          ]
        ) ++
        if(running == [],
          do: [],
          else: [{6, {:call, __MODULE__, :settle_after_turn, [oneof(running)]}}]
        ) ++
        if(requested_unlinked == [],
          do: [],
          else: [{10, {:call, __MODULE__, :link_pr, [oneof(requested_unlinked), boolean()]}}]
        ) ++
        if(requested_linked == [],
          do: [],
          else: [{10, {:call, __MODULE__, :watch_pr, [oneof(requested_linked), boolean()]}}]
        ) ++
        if(candidates == [],
          do: [],
          else: [{3, {:call, __MODULE__, :auto_settle, [oneof(candidates)]}}]
        ) ++
        if(threads == %{} or running != [],
          do: [],
          else: [{2, {:call, __MODULE__, :restart, []}}]
        )
    )
  end

  # A turn starts only on an idle thread, so its message never queues; the automatic
  # settle is only sent for a thread `Settlement` finds a candidate; the streams restart
  # with no turn running, which boot recovery would end.
  def precondition(%{threads: threads}, {:call, _, fun, [tid, _]}) when fun in [:send, :wake],
    do: match?(%{running: false, status: s} when s != :deleted, threads[tid])

  def precondition(%{threads: threads}, {:call, _, :delete_failed, [tid]}),
    do: match?(%{status: s, ran: true} when s != :deleted, threads[tid])

  def precondition(%{threads: threads}, {:call, _, :decide, [tid, _]}),
    do: match?(%{status: s} when s != :deleted, threads[tid])

  def precondition(%{threads: threads}, {:call, _, :link_pr, [tid, _]}),
    do: match?(%{status: :live, pr: nil}, threads[tid])

  def precondition(%{threads: threads}, {:call, _, :watch_pr, [tid, _]}),
    do: match?(%{status: :live, pr: pr} when pr != nil, threads[tid])

  def precondition(%{threads: threads}, {:call, _, fun, [tid | _]})
      when fun in [:merge_pr, :close_pr],
      do: match?(%{status: :live, pr: :open}, threads[tid])

  def precondition(%{threads: threads}, {:call, _, :tell_pr, [tid]}),
    do: match?(%{status: :live, pr: {:closed, _, _, true}}, threads[tid])

  def precondition(%{threads: threads}, {:call, _, :time_pr, [tid]}),
    do: match?(%{status: :live, pr: :untimed}, threads[tid])

  def precondition(%{threads: threads}, {:call, _, :interrupt, [tid]}),
    do: match?(%{running: true}, threads[tid])

  def precondition(%{threads: threads}, {:call, _, :steer_queued, [tid, _, _]}),
    do: match?(%{status: :live, running: true}, threads[tid])

  def precondition(%{threads: threads}, {:call, _, :auto_settle, [tid]}),
    do: match?(%{status: :live, pinned: false}, threads[tid])

  def precondition(%{snoozes: snoozes}, {:call, _, :retry_snooze, args}), do: args in snoozes

  # The archive goes ahead too: `archive_waiting/1` leaves the run "waiting" itself, and
  # one a refused archive kept would run on for every later command. A working task's
  # refusal is `archive/1`'s.
  def precondition(%{threads: threads}, {:call, _, :archive_waiting, [tid]}),
    do:
      match?(
        %{status: :live, running: false, ran: true, task: task} when task != :working,
        threads[tid]
      )

  def precondition(%{threads: threads}, {:call, _, :delegate, [tid, _]}),
    do: match?(%{status: :live}, threads[tid])

  # The archive goes ahead, so no preparing run is left behind for later commands.
  def precondition(%{threads: threads}, {:call, _, :archive_preparing, [tid]}),
    do: match?(%{status: :live, running: false, task: task} when task != :working, threads[tid])

  def precondition(%{threads: threads}, {:call, _, :restart, []}),
    do: threads != %{} and not Enum.any?(threads, fn {_, t} -> t.running end)

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :create, [tid]}) do
    if Map.has_key?(state.threads, tid),
      do: state,
      else:
        put_in(state.threads[tid], %{
          status: :live,
          running: false,
          override: nil,
          unsettled: false,
          until: nil,
          pinned: false,
          pin_key: nil,
          active_key: nil,
          auto_off: false,
          tags: [],
          newest: nil,
          ran: false,
          pr: nil,
          request: false,
          task: nil
        })
  end

  def next_state(state, _result, {:call, _, fun, _} = call)
      when fun in [:send, :wake, :stamp, :steer_queued],
      do: %{apply_command(state, call) | next: state.next + 1}

  def next_state(state, _result, {:call, _, :snooze, [tid, until, id, crash]}) do
    state = %{state | next: state.next + 1, snoozes: [[tid, until, id] | state.snoozes]}
    decide_snooze(state, [tid, until, id], crash)
  end

  def next_state(state, _result, {:call, _, :retry_snooze, [_, _, id] = args}),
    do: if(Map.has_key?(state.decided, id), do: state, else: decide_snooze(state, args, :none))

  def next_state(state, _result, {:call, _, fun, _}) when fun in [:restart, :decide], do: state
  def next_state(state, _result, call), do: apply_command(state, call)

  defp apply_command(state, {:call, _, fun, args} = call) do
    tid = List.first(args)

    case expected_reply(state, call) do
      :ok -> update_in(state.threads[tid], &organized(&1, fun, args))
      _ -> state
    end
  end

  # What a command the thread accepts does to it.
  defp organized(thread, fun, _) when fun in [:settle, :auto_settle],
    do:
      %{thread | override: "settled", unsettled: false, until: nil, pinned: false, request: false}
      |> unplace()

  defp organized(thread, :unsettle, _),
    do: %{thread | override: "active", unsettled: true, request: false}

  # During a turn the settle waits for it; on an idle thread it is a settle.
  defp organized(%{running: true} = thread, :settle_after_turn, _),
    do: %{thread | request: true}

  defp organized(thread, :settle_after_turn, args), do: organized(thread, :settle, args)

  defp organized(thread, :snooze, [_, until, _id]), do: %{thread | until: until}
  defp organized(thread, :unsnooze, _), do: %{thread | until: nil}

  defp organized(thread, :pin, [_, key]) do
    thread = if thread.pinned, do: thread, else: %{thread | pin_key: key}

    %{
      thread
      | pinned: true,
        until: nil,
        unsettled: thread.unsettled or thread.override == "settled",
        override: if(thread.override == "settled", do: "active", else: thread.override)
    }
  end

  defp organized(thread, :unpin, _), do: %{thread | pinned: false, pin_key: nil}
  defp organized(thread, :auto_settle_set, [_, enabled]), do: %{thread | auto_off: not enabled}

  defp organized(thread, :tag_set, [_, tag, tagged]),
    do: %{
      thread
      | tags: if(tagged, do: thread.tags ++ ([tag] -- thread.tags), else: thread.tags -- [tag])
    }

  defp organized(thread, :pin_reorder, [_, key]), do: %{thread | pin_key: key}
  defp organized(thread, :active_reorder, [_, key]), do: %{thread | active_key: key}

  defp organized(thread, fun, _) when fun in [:archive, :archive_waiting, :archive_preparing],
    do: %{thread | status: :archived}

  defp organized(thread, :delegate, [_, task]), do: %{thread | task: task}

  # Read state is not organization: `watermark?/5` checks it against the real thread.
  defp organized(thread, fun, _) when fun in [:visit, :mark_unread], do: thread

  defp organized(thread, :unarchive, _), do: %{thread | status: :live}

  defp organized(thread, fun, _) when fun in [:delete, :delete_failed],
    do: %{thread | status: :deleted, running: false}

  # A message brings the thread back: no override, no snooze, and when it was settled,
  # a record of when it was unsettled.
  # The user writing after a merge is their coming back to the thread; an agent's wake
  # is not.
  defp organized(thread, fun, _) when fun in [:send, :wake] do
    pr = if fun == :send, do: typed(thread.pr, :now), else: thread.pr

    %{
      thread
      | pr: pr,
        running: true,
        override: nil,
        until: nil,
        unsettled: thread.unsettled or thread.override == "settled",
        newest: later(thread.newest, :now),
        ran: true
    }
  end

  defp organized(thread, :stamp, [_, at, _]),
    do: %{thread | newest: later(thread.newest, at), pr: typed(thread.pr, at)}

  defp organized(thread, :interrupt, _), do: %{thread | running: false, request: false}

  # The queued message brings the thread back as a message does and drops a settle the
  # agent asked for before it; one asked for after waits, and the turn the message
  # steered ends: it settles, unless a newer message still holds the thread.
  defp organized(thread, :steer_queued, [_, _, asked]) do
    thread = queued(thread, asked)
    ended = %{thread | running: false, request: false}

    if thread.request and not held?(thread),
      do: organized(ended, :settle, []),
      else: ended
  end

  # A link the user makes watches every kind of news, so it drops a settle the turn asked
  # for; subscribing to news does too, dropping news does not.
  defp organized(thread, :link_pr, [_, finished]),
    do: %{thread | pr: if(finished, do: :record, else: :open), request: false}

  defp organized(thread, :watch_pr, [_, true]), do: thread
  defp organized(thread, :watch_pr, [_, false]), do: %{thread | request: false}

  # `merge_pr/3`, `time_pr/1` and `close_pr/2` time a merge or a close no earlier than now
  # or the newest message the user wrote. A wake only ever falls at :now, so the newest
  # user message stands in for the newest typed one.
  defp organized(thread, :merge_pr, [_, false, _]), do: %{thread | pr: :untimed}

  defp organized(thread, fun, _) when fun in [:merge_pr, :time_pr],
    do: %{thread | pr: {:merged, later(thread.newest, :now), false}}

  defp organized(thread, :close_pr, [_, heard]),
    do: %{thread | pr: {:closed, later(thread.newest, :now), false, heard}}

  defp organized(%{pr: {:closed, at, typed, _}} = thread, :tell_pr, _),
    do: %{thread | pr: {:closed, at, typed, false}}

  defp unplace(thread), do: %{thread | pin_key: nil, active_key: nil}

  # A message queued behind the running turn: as `organized/3` with `:send`, the turn
  # still running, and a settle the agent asks for only after it (`asked`) left waiting.
  defp queued(thread, asked) do
    %{
      thread
      | pr: typed(thread.pr, :now),
        override: nil,
        until: nil,
        unsettled: thread.unsettled or thread.override == "settled",
        newest: later(thread.newest, :now),
        ran: true,
        request: asked == :after
    }
  end

  # The user wrote a message stamped `at` after the merge: one stamped at the merge's own
  # time comes later than it, since the merge took that time from an earlier message or
  # from the moment before it.
  defp typed({:merged, merged_at, typed}, at),
    do: {:merged, merged_at, typed or later(merged_at, at) == at}

  defp typed({:closed, closed_at, typed, untold}, at),
    do: {:closed, closed_at, typed or later(closed_at, at) == at, untold}

  defp typed(pr, _at), do: pr

  @order [nil, :m5, :m30, :now, :p30, :p5]
  defp later(a, b),
    do: Enum.max_by([a, b], &Enum.find_index(@order, fn at -> at == &1 end))

  # Whether the newest user message still waits for its turn: within two minutes of
  # now, and no turn requested since. A turn requested at :now came after a message at
  # :m30 and before one at :p30.
  defp held?(%{newest: :m30, ran: ran}), do: not ran
  defp held?(%{newest: :p30}), do: true
  defp held?(_thread), do: false

  # The same at `decide/1`'s now, three minutes on: only a message stamped five minutes
  # ahead is still within two minutes of it, and no turn can have been requested since.
  defp held_later?(thread), do: thread.newest == :p5

  # A snooze decided now: a recording that failed decides nothing, and anything else
  # leaves a receipt with its reply.
  defp decide_snooze(state, [_, _, id] = args, crash) do
    snooze = {:call, __MODULE__, :snooze, args}

    case expected_reply(state, snooze) do
      :ok when crash == :in_commit -> state
      reply -> %{apply_command(state, snooze) | decided: Map.put(state.decided, id, reply)}
    end
  end

  # The reply a snooze or its retry hears, and whether it changes the thread: a stop
  # after the commit or inside it is all the caller hears.
  defp outcome(state, {:call, _, :snooze, [tid, until, id, crash]}) do
    case {expected_reply(state, {:call, __MODULE__, :snooze, [tid, until, id]}), crash} do
      {:ok, :after_commit} -> {:crashed, true}
      {:ok, :in_commit} -> {:lost, false}
      {reply, _} -> {reply, reply == :ok}
    end
  end

  defp outcome(state, {:call, _, :retry_snooze, [_, _, id] = args}) do
    case state.decided do
      %{^id => reply} -> {reply, false}
      _ -> outcome(state, {:call, __MODULE__, :snooze, args ++ [:none]})
    end
  end

  defp outcome(state, call) do
    reply = expected_reply(state, call)
    {reply, reply == :ok}
  end

  # The command's reply, as the engine decides it from the model.
  defp expected_reply(_state, {:call, _, :restart, []}), do: :ok

  defp expected_reply(state, {:call, _, :create, [tid]}),
    do: if(state.threads[tid], do: {:error, "Thread #{tid} already exists."}, else: :ok)

  defp expected_reply(state, {:call, _, :auto_settle, [tid]}) do
    thread = state.threads[tid]

    cond do
      thread.override != nil or thread.auto_off ->
        {:error, "Thread #{tid} changed before automatic settlement."}

      thread.running or held?(thread) ->
        {:error, "Thread #{tid} is still running. Stop it before settling."}

      true ->
        :ok
    end
  end

  defp expected_reply(state, {:call, _, fun, [tid | _]}) do
    thread = state.threads[tid]

    cond do
      thread == nil and fun == :interrupt -> {:error, "no running turn"}
      thread == nil -> {:error, "unknown thread #{tid}"}
      thread.status == :deleted and fun == :delete -> :ok
      thread.status == :deleted -> {:error, "Thread #{tid} is deleted."}
      true -> refusal(thread, fun, tid)
    end
  end

  defp refusal(%{status: :archived}, :archive, tid),
    do: {:error, "Thread #{tid} is already archived."}

  # A thread whose turn is running is never archived: the user stops it first.
  defp refusal(%{running: true}, :archive, tid),
    do: {:error, "Thread #{tid} is still running. Stop it before archiving."}

  # Nor while a task it delegated through the MC still works: its result would be dropped.
  defp refusal(%{task: :working}, :archive, tid),
    do:
      {:error,
       "Thread #{tid} has delegated tasks still working. " <>
         "Wait for them or stop them before archiving."}

  defp refusal(thread, fun, tid) when fun in [:archive_waiting, :archive_preparing],
    do: refusal(thread, :archive, tid)

  defp refusal(%{status: status}, :unarchive, tid) when status != :archived,
    do: {:error, "Thread #{tid} is not archived."}

  defp refusal(%{status: :archived}, fun, tid)
       when fun in [
              :settle,
              :settle_after_turn,
              :unsettle,
              :snooze,
              :unsnooze,
              :pin,
              :unpin,
              :pin_reorder,
              :active_reorder,
              :auto_settle_set
            ],
       do: {:error, "Thread #{tid} is archived."}

  defp refusal(thread, :settle, tid) when thread.running or thread.newest in [:m30, :p30],
    do:
      if(thread.running or held?(thread),
        do: {:error, "Thread #{tid} is still running. Stop it before settling."},
        else: :ok
      )

  defp refusal(%{running: true}, :settle_after_turn, _tid), do: :ok
  defp refusal(thread, :settle_after_turn, tid), do: refusal(thread, :settle, tid)

  defp refusal(%{pinned: false}, :pin_reorder, tid),
    do: {:error, "Thread #{tid} is not pinned and cannot be reordered."}

  defp refusal(thread, :active_reorder, tid) when thread.pinned or thread.override == "settled",
    do: {:error, "Thread #{tid} is not active and cannot be reordered."}

  defp refusal(_thread, _fun, _tid), do: :ok

  # The stamps an accepted command sets anew; every other stamp keeps its value or is
  # cleared as the model says.
  defp fresh(thread, :settle, _),
    do: if(thread.override == "settled" and not thread.pinned, do: [], else: ["settledAt"])

  defp fresh(_thread, :auto_settle, _), do: ["settledAt"]
  defp fresh(%{running: true}, :settle_after_turn, _), do: []
  defp fresh(thread, :settle_after_turn, args), do: fresh(thread, :settle, args)

  defp fresh(thread, :unsettle, _),
    do: if(thread.override == "active", do: [], else: ["unsettledAt"])

  defp fresh(_thread, fun, _) when fun in [:snooze, :retry_snooze], do: ["snoozedAt"]

  defp fresh(thread, :pin, _),
    do:
      if(thread.pinned, do: [], else: ["pinnedAt"]) ++
        if(thread.override == "settled", do: ["unsettledAt"], else: [])

  defp fresh(thread, :auto_settle_set, [_, false]),
    do: if(thread.auto_off, do: [], else: ["autoSettleDisabledAt"])

  defp fresh(_thread, fun, _) when fun in [:archive, :archive_waiting, :archive_preparing],
    do: ["archivedAt"]

  defp fresh(%{status: :deleted}, :delete, _), do: []
  defp fresh(_thread, fun, _) when fun in [:delete, :delete_failed], do: ["deletedAt"]

  defp fresh(thread, fun, _) when fun in [:send, :wake],
    do: if(thread.override == "settled", do: ["unsettledAt"], else: [])

  defp fresh(thread, :steer_queued, args),
    do:
      if(thread.override == "settled", do: ["unsettledAt"], else: []) ++
        if(organized(thread, :steer_queued, args).override == "settled",
          do: ["settledAt"],
          else: []
        )

  defp fresh(_thread, _fun, _), do: []

  # A thread that may settle at all settles on the merge alone (no inactivity rule) when
  # its linked pull request merged as its own work and the user has not written since,
  # or closed so and the agent was told; as idle (an inactivity rule every thread meets)
  # unless a merge with no time holds it.
  def postcondition(%{threads: threads}, {:call, _, :decide, [tid, idle]}, settles) do
    thread = threads[tid]

    expected =
      thread.status == :live and not thread.running and thread.override == nil and
        not thread.auto_off and not thread.pinned and thread.until == nil and
        not held_later?(thread) and
        if(idle,
          do: thread.pr != :untimed,
          else:
            match?({:merged, _, false}, thread.pr) or
              match?({:closed, _, false, false}, thread.pr)
        )

    unless settles == expected,
      do:
        IO.puts(
          "decide #{tid}: expected #{expected}, got #{inspect(settles)} for #{inspect(thread)}"
        )

    settles == expected
  end

  def postcondition(state, {:call, _, fun, args} = call, {reply, before, now, window}) do
    {expected, applied?} = state |> outcome(call) |> unread_outcome(call, before)
    next = next_state(state, nil, call)
    tid = List.first(args)

    checks =
      for t <- @threads do
        thread = next.threads[t]

        cond do
          thread == nil ->
            {t, now[t] == nil}

          t == tid and applied? and fun not in [:create, :restart] ->
            {t, matches?(thread, now[t], before[t], fresh(state.threads[t], fun, args), fun)}

          fun == :create and t == tid and applied? ->
            {t, matches?(thread, now[t], %{}, [], fun)}

          true ->
            # Untouched: the same organization, and the model still describes it.
            {t, now[t] == before[t] and matches?(thread, now[t], before[t], [], nil)}
        end
      end

    # Arranging the active list, tagging and turning auto-settle off and on are not activity:
    # the thread's last activity time, and so its auto-settle idle clock, stays put.
    checks =
      if fun in [:active_reorder, :auto_settle_set, :tag_set, :visit, :mark_unread] and applied?,
        do: [{tid, now[tid].updated_at == before[tid].updated_at} | checks],
        else: checks

    checks =
      if tid in @threads,
        do: [{tid, watermark?(call, expected, before[tid], now[tid], window)} | checks],
        else: checks

    # A snooze is stamped when it is sent, replacing the stamp it finds even when it
    # snoozes to the same wake time.
    checks =
      if fun in [:snooze, :retry_snooze] and applied?,
        do: [{tid, now[tid] != nil and within?(now[tid].fields["snoozedAt"], window)} | checks],
        else: checks

    # An idle thread archived keeps nothing running: every session it had stops, the
    # ones still up saying why, and its runtime is gone; a finished turn left "waiting"
    # completes (the model's `running` is false, which `matches?/5` holds it to).
    checks =
      if fun in [:archive, :archive_waiting, :archive_preparing] and expected == :ok,
        do: [{tid, released?(tid, before[tid], now[tid], "Thread archived.")} | checks],
        else: checks

    # So does an archived thread sent a message, once that turn ends.
    checks =
      if fun == :interrupt and state.threads[tid].status == :archived,
        do: [{tid, released?(tid, before[tid], now[tid], "Thread archived.")} | checks],
        else: checks

    # A deleted thread holds no session and no runtime either, whatever its session's
    # record said.
    checks =
      if fun in [:delete, :delete_failed] and expected == :ok,
        do: [{tid, let_go?(tid, now[tid])} | checks],
        else: checks

    # So does one settled, by the user, the MC or the end of its turn: its live session
    # stops saying why, and the session's stop, an outcome only, leaves it settled.
    checks =
      if settled_idle?(state, next, call, expected),
        do: [{tid, released?(tid, before[tid], now[tid], "Thread settled.")} | checks],
        else: checks

    reply_ok? = reply == expected

    unless reply_ok?,
      do: IO.puts("#{fun} #{inspect(args)}: expected #{inspect(expected)}, got #{inspect(reply)}")

    for {t, false} <- checks,
        do:
          IO.puts(
            "#{fun} #{inspect(args)}: thread #{t}\n  before #{inspect(before[t])}\n  now    " <>
              "#{inspect(now[t])}\n  model  #{inspect(next.threads[t])}"
          )

    reply_ok? and Enum.all?(checks, fn {_, ok} -> ok end)
  end

  # Whether the thread's latest run has finished is the real thread's to say: a run
  # interrupted, steered to its end, cancelled or left preparing each end their own way.
  defp unread_outcome({:ok, true}, {:call, _, :mark_unread, [tid]}, before) do
    case before[tid] do
      %{completed: nil} -> {{:error, "Thread #{tid} has no completed run to mark unread."}, false}
      _ -> {:ok, true}
    end
  end

  defp unread_outcome(outcome, _call, _before), do: outcome

  # The read watermark after a command: a visit moves it forward only, a mark as unread
  # puts it just before the latest run finished, the first message starts it, and
  # nothing else moves it.
  defp watermark?(call, expected, %{fields: _} = before, %{fields: now}, window),
    do: watermark(call, expected, before, now["lastVisitedAt"], window)

  defp watermark?({:call, _, :create, _}, :ok, nil, %{fields: now}, _window),
    do: now["lastVisitedAt"] == nil

  defp watermark?(_call, _expected, _before, _now, _window), do: true

  defp watermark({:call, _, :mark_unread, _}, :ok, before, visited, _window),
    do: visited == JS.iso(JS.epoch_ms(before.completed) - 1)

  defp watermark({:call, _, :visit, [_, at]}, :ok, before, visited, _window) do
    previous = before.fields["lastVisitedAt"]
    sent = @visits[at]
    visited == if(is_binary(previous) and previous >= sent, do: previous, else: sent)
  end

  defp watermark({:call, _, fun, _}, :ok, %{fields: %{"lastVisitedAt" => nil}}, visited, window)
       when fun in [:send, :wake, :steer_queued] do
    {sent, replied} = window
    within?(visited, {DateTime.add(sent, -1, :millisecond), replied})
  end

  defp watermark(_call, _expected, before, visited, _window),
    do: visited == before.fields["lastVisitedAt"]

  defp settled_idle?(state, _next, {:call, _, fun, [tid | _]}, :ok)
       when fun in [:settle, :settle_after_turn, :auto_settle],
       do: not state.threads[tid].running

  defp settled_idle?(_state, next, {:call, _, :steer_queued, [tid | _]}, :ok),
    do: next.threads[tid].override == "settled"

  defp settled_idle?(_state, _next, _call, _expected), do: false

  defp released?(_tid, _before, nil, _reason), do: false

  defp released?(tid, before, now, stop_reason) do
    stopped? =
      Enum.all?(now.sessions, fn {id, {status, reason}} ->
        case before.sessions[id] do
          {"stopped", _} -> now.sessions[id] == before.sessions[id]
          _ -> status == "stopped" and reason == stop_reason
        end
      end)

    stopped? and not runtime?(tid)
  end

  defp let_go?(tid, now),
    do:
      Enum.all?(now.sessions, fn {_, {status, _}} -> status == "stopped" end) and
        not runtime?(tid)

  defp runtime?(tid),
    do:
      Enum.any?(Registry.lookup(HalC2.Codex.Registry, tid), fn {pid, _} -> Process.alive?(pid) end)

  # No tags reads the same whether the thread never had one or lost its last.
  defp untagged(fields), do: Map.update!(fields, "tags", &(&1 || []))

  # The real thread's organization against the model: its values, which stamps are
  # set, the stamps the command did not set anew kept from before, and a sidebar row
  # that shows the same.
  defp matches?(_model, nil, _before, _fresh, _fun), do: false

  defp matches?(model, %{fields: real, row: row, running: running} = now, before, fresh, fun) do
    stamps_set =
      %{
        "settledAt" => model.override == "settled",
        "unsettledAt" => model.unsettled,
        "snoozedAt" => model.until != nil,
        "pinnedAt" => model.pinned,
        "archivedAt" => model.status in [:archived],
        "deletedAt" => model.status == :deleted,
        "autoSettleDisabledAt" => model.auto_off
      }

    values? =
      real["settledOverride"] == model.override and
        real["snoozedUntil"] == wake_time(model.until) and
        real["tags"] == model.tags and
        real["pinOrderKey"] == model.pin_key and real["activeOrderKey"] == model.active_key and
        running == model.running and (model.status == :deleted or now.request == model.request)

    stamps? =
      Enum.all?(@stamps, fn stamp ->
        cond do
          # A deleted thread keeps whether it was archived.
          stamp == "archivedAt" and model.status == :deleted ->
            real[stamp] == before.fields[stamp]

          not stamps_set[stamp] ->
            real[stamp] == nil

          stamp in fresh or before == %{} ->
            is_binary(real[stamp])

          true ->
            real[stamp] == before.fields[stamp]
        end
      end)

    auto? = fun != :auto_settle or real["settledAt"] == @auto_settled_at

    values? and stamps? and auto? and row == Map.delete(real, "activeOrderKey")
  end

  # --- commands ---------------------------------------------------------------------

  def create(tid) do
    observe(fn ->
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => tid,
        "projectId" => "project-1",
        "title" => "Thread #{tid}",
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => Process.get(:work)
      })
    end)
  end

  def settle(tid), do: organize(tid, "thread.settle")

  # As the organize tool sends its caller's own settle.
  def settle_after_turn(tid), do: organize(tid, "thread.settle", %{"whenTurnEnds" => true})
  def unsettle(tid), do: organize(tid, "thread.unsettle")

  # A snooze found already stamped is backdated first, so a stamp set anew is told
  # from one kept. `crash` stops the MC while the snooze is recorded: `:in_commit`
  # fails the store's transaction, `:after_commit` kills the dispatcher once the store
  # is writing its commit, before it hears back.
  def snooze(tid, until, id, crash) do
    backdate_snooze(tid)
    command = snooze_command(tid, until, id)
    observe(fn -> dispatch_crashing(tid, command, crash) end)
  end

  # The same command id sent again, as a client retrying after a reconnect does.
  def retry_snooze(tid, until, id) do
    backdate_snooze(tid)
    observe(fn -> Orchestration.dispatch_once(snooze_command(tid, until, id)) end)
  end

  defp snooze_command(tid, until, id),
    do: %{
      "type" => "thread.snooze",
      "threadId" => tid,
      "snoozedUntil" => wake_time(until),
      "commandId" => id
    }

  defp dispatch_crashing(_tid, command, :none), do: Orchestration.dispatch_once(command)

  defp dispatch_crashing(tid, command, :in_commit) do
    Application.put_env(:hal_c2, :store_hook, {__MODULE__, :fail_append, [tid]})

    try do
      Orchestration.dispatch_once(command)
    rescue
      HalC2.Streams.Unrecorded -> :lost
    after
      Application.delete_env(:hal_c2, :store_hook)
    end
  end

  defp dispatch_crashing(tid, command, :after_commit) do
    Application.put_env(:hal_c2, :store_hook, {__MODULE__, :hold_append, [tid, self()]})
    {pid, ref} = spawn_monitor(fn -> exit({:done, Orchestration.dispatch_once(command)}) end)

    receive do
      {:appending, store} ->
        Process.exit(pid, :kill)
        bound = HalC2.Test.Wait.ms()

        assert_receive {:DOWN, ^ref, _, _, _},
                       bound,
                       "the killed dispatch of #{command["type"]} was not down after #{bound} ms"

        Application.delete_env(:hal_c2, :store_hook)
        Kernel.send(store, :go)
        :crashed

      {:DOWN, ^ref, _, _, {:done, reply}} ->
        Application.delete_env(:hal_c2, :store_hook)
        reply
    after
      HalC2.Test.Wait.ms() ->
        Application.delete_env(:hal_c2, :store_hook)
        flunk("#{command["type"]} neither reached the store's append nor replied")
    end
  end

  @doc false
  def fail_append(tid, :append_change, tid), do: raise("the MC stopped while recording")
  def fail_append(_tid, _stage, _stream), do: :ok

  @doc false
  def hold_append(tid, test, :append_change, tid) do
    Kernel.send(test, {:appending, self()})
    HalC2.Test.Hold.until(:go, test)
  end

  def hold_append(_tid, _test, _stage, _stream), do: :ok

  defp backdate_snooze(tid) do
    if is_binary(JS.get(StreamState.get(current(tid), "thread")[tid] || %{}, "snoozedAt")) do
      {:ok, _} =
        HalC2.Streams.commit(tid, :thread, [
          {"thread", tid, %{"s" => %{"snoozedAt" => "2020-01-01T00:00:00.000Z"}}}
        ])
    end
  end

  def unsnooze(tid), do: organize(tid, "thread.unsnooze")

  def pin(tid, nil), do: organize(tid, "thread.pin")
  def pin(tid, key), do: organize(tid, "thread.pin", %{"orderKey" => key})

  def unpin(tid), do: organize(tid, "thread.unpin")
  def pin_reorder(tid, key), do: organize(tid, "thread.pin.reorder", %{"orderKey" => key})
  def active_reorder(tid, key), do: organize(tid, "thread.active.reorder", %{"orderKey" => key})

  def auto_settle_set(tid, enabled),
    do: organize(tid, "thread.auto-settle.set", %{"enabled" => enabled})

  def tag_set(tid, tag, tagged),
    do: organize(tid, "thread.tag.set", %{"tag" => tag, "tagged" => tagged})

  def archive(tid), do: organize(tid, "thread.archive")

  # The thread's latest run is left as its provider finished it, not yet settled
  # ("waiting"), and then the thread is archived.
  def archive_waiting(tid) do
    observe(fn ->
      run =
        tid
        |> current()
        |> StreamState.list("run")
        |> Enum.reject(&(&1["status"] in ~w(queued cancelled)))
        |> Enum.max_by(& &1["ordinal"])

      waiting = {"run", run["id"], %{"s" => %{"status" => "waiting"}}}
      {:ok, _} = HalC2.Streams.commit(tid, :thread, [waiting])
      Orchestration.dispatch(%{"type" => "thread.archive", "threadId" => tid})
    end)
  end

  # The thread's task, delegated through the MC, still working or done, as
  # `HalC2.Orchestration.Delegation` records it on the thread that delegated it.
  def delegate(tid, task) do
    observe(fn ->
      record = %{
        "id" => "task-#{tid}",
        "origin" => "app_owned",
        "parentThreadId" => tid,
        "status" => if(task == :working, do: "running", else: "completed")
      }

      {:ok, _} =
        HalC2.Streams.commit(tid, :thread, [{"subagent", record["id"], %{"s" => record}}])

      {:ok, %{}}
    end)
  end

  # A run left preparing its workspace, as a launch into a worktree leaves it, and then
  # the thread is archived: the run and its preparation end cancelled, so the setup can
  # never start its turn.
  def archive_preparing(tid) do
    observe(fn ->
      run_id = "run:preparing-#{System.unique_integer([:positive])}"
      item_id = "turn-item:workspace-preparation:#{run_id}"
      at = JS.iso(System.os_time(:millisecond))
      ordinal = tid |> current() |> StreamState.list("run") |> Enum.map(& &1["ordinal"])
      ordinal = Enum.max(ordinal, fn -> 0 end) + 1
      ids = %{thread: tid, run: run_id, root_node: nil, provider_thread: nil}

      run = %{
        "id" => run_id,
        "threadId" => tid,
        "ordinal" => ordinal,
        "status" => "preparing",
        "providerInstanceId" => "codex",
        "requestedAt" => at,
        "startedAt" => nil
      }

      item =
        HalC2.Orchestration.Entities.turn_item(
          ids,
          item_id,
          "command_execution",
          1,
          "running",
          at,
          %{
            "title" => "Preparing workspace"
          }
        )

      {:ok, _} =
        HalC2.Streams.commit(tid, :thread, [
          {"run", run_id, %{"s" => run}},
          {"turn-item", item_id, %{"s" => item}}
        ])

      reply = Orchestration.dispatch(%{"type" => "thread.archive", "threadId" => tid})
      state = current(tid)

      ended =
        {StreamState.get(state, "run")[run_id], StreamState.get(state, "turn-item")[item_id]}

      case ended do
        {%{"status" => "cancelled"}, %{"status" => "cancelled"}} -> reply
        {run, item} -> {:preparing_left, run["status"], item["status"]}
      end
    end)
  end

  def visit(tid, at), do: organize(tid, "thread.visit", %{"visitedAt" => @visits[at]})
  def mark_unread(tid), do: organize(tid, "thread.mark-unread")

  def unarchive(tid), do: organize(tid, "thread.unarchive")
  def delete(tid), do: organize(tid, "thread.delete")

  # A thread whose session's record says it failed, as one from T3 Code can, while its
  # runtime lives on, is deleted.
  def delete_failed(tid) do
    observe(fn ->
      failed = %{"s" => %{"status" => "error", "lastError" => "The provider failed."}}

      {:ok, _} =
        HalC2.Streams.commit(
          tid,
          :thread,
          for(
            session <- StreamState.list(current(tid), "provider-session"),
            do: {"provider-session", session["id"], failed}
          )
        )

      Orchestration.dispatch(%{"type" => "thread.delete", "threadId" => tid})
    end)
  end

  # Sent as `Settlement` sends it: judged on the row as it is now.
  def auto_settle(tid) do
    snapshot_at = JS.iso(current(tid).updated_at)

    organize(tid, "thread.auto-settle", %{
      "snapshotAt" => snapshot_at,
      "settledAt" => @auto_settled_at
    })
  end

  # A user message no turn took, stamped `at` from now by its client.
  def stamp(tid, at, id) do
    observe(fn ->
      case StreamState.get(current(tid), "thread")[tid] do
        nil ->
          {:error, "unknown thread #{tid}"}

        thread ->
          if JS.get(thread, "deletedAt"),
            do: {:error, "Thread #{tid} is deleted."},
            else: commit_stamp(tid, at, id)
      end
    end)
  end

  defp commit_stamp(tid, at, id) do
    stamp = JS.iso(System.os_time(:millisecond) + @stamped[at])

    message = %{
      "id" => id,
      "threadId" => tid,
      "role" => "user",
      "text" => "stamped #{at}",
      "createdBy" => "user",
      "attachments" => [],
      "streaming" => false,
      "createdAt" => stamp,
      "updatedAt" => stamp
    }

    {:ok, _} = HalC2.Streams.commit(tid, :thread, [{"message", id, %{"s" => message}}])
    {:ok, %{}}
  end

  def send(tid, msg) do
    observe(fn ->
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => tid,
        "messageId" => msg,
        "text" => "wait #{msg}",
        "attachments" => [],
        "dispatchMode" => %{"type" => "start_immediately"}
      })
    end)
  end

  # An agent's wake, as `HalC2.Orchestration.Wake` sends one: a notification the agent
  # wrote, not the user. It starts at once here, on an idle thread, so its turn is the
  # model's to follow.
  def wake(tid, msg) do
    observe(fn ->
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => tid,
        "messageId" => msg,
        "text" => "wait #{msg}",
        "attachments" => [],
        "dispatchMode" => %{"type" => "start_immediately"},
        "createdBy" => "agent",
        "creationSource" => "provider",
        "notification" => %{
          "source" => %{"kind" => "background_command"},
          "outcome" => "completed",
          "summary" => "Background command finished"
        }
      })
    end)
  end

  # Links pull request 1, open, or already merged a moment before it was linked.
  def link_pr(tid, finished) do
    observe(fn ->
      with {:ok, _} <-
             Orchestration.dispatch(%{
               "type" => "thread.pull-request.link",
               "threadId" => tid,
               "host" => "github.com",
               "repository" => "acme/demo",
               "number" => 1,
               "url" => "https://github.com/acme/demo/pull/1",
               "source" => "manual"
             }) do
        if finished do
          [%{"linkedAt" => linked_at}] = current_row(tid)["pullRequests"]
          sync_pr(tid, "merged", %{"mergedAt" => JS.iso(JS.epoch_ms(linked_at) - 1)})
        else
          sync_pr(tid, "open", %{})
        end
      end
    end)
  end

  # Subscribes the linked pull request to every kind of news, as it was (a subscription
  # that changes what it hears would change when a close settles the thread), or, on
  # `drop`, drops no kind from it.
  def watch_pr(tid, drop) do
    change = if drop, do: %{"drop" => []}, else: %{"notify" => HalC2.PullRequests.Wakes.events()}

    observe(fn ->
      Orchestration.dispatch(
        Map.merge(change, %{
          "type" => "thread.pull-request-link.notify",
          "threadId" => tid,
          "host" => "github.com",
          "repository" => "acme/demo",
          "number" => 1,
          "url" => "https://github.com/acme/demo/pull/1"
        })
      )
    end)
  end

  # Merges the open pull request, timed or not yet timed by its host, its checks as
  # `checks` say (nil when the host does not say).
  def merge_pr(tid, true, checks),
    do:
      observe(fn ->
        sync_pr(tid, "merged", %{"mergedAt" => ended_at(tid), "checksState" => checks})
      end)

  def merge_pr(tid, false, checks),
    do: observe(fn -> sync_pr(tid, "merged", %{"checksState" => checks}) end)

  # Times the merge.
  def time_pr(tid), do: observe(fn -> sync_pr(tid, "merged", %{"mergedAt" => ended_at(tid)}) end)

  # Closes the open pull request without merging it, once the pull request wakes heard
  # it open (`heard`), so they are still to tell the agent of the close, or before they
  # ever heard of it.
  def close_pr(tid, heard) do
    observe(fn ->
      if heard, do: {:ok, _} = hear_pr(tid)
      sync_pr(tid, "closed", %{"closedAt" => ended_at(tid), "checksState" => "pending"})
    end)
  end

  # The agent is told of the close: the wakes hear it.
  def tell_pr(tid), do: observe(fn -> with {:ok, _} <- hear_pr(tid), do: {:ok, %{}} end)

  # What the wakes record once the thread heard its pull request as it is now
  # (`HalC2.PullRequests.Wakes`), quietly, as they do.
  defp hear_pr(tid) do
    thread = StreamState.get(HalC2.Streams.state(tid), "thread")[tid]

    links =
      for link <- HalC2.Projection.PullRequests.of(thread),
          do: Map.put(link, "heard", HalC2.PullRequests.Wakes.baseline(link["snapshot"]))

    HalC2.Streams.commit(tid, :thread, [
      {"thread", tid,
       %{
         "s" => %{"pullRequests" => HalC2.Projection.PullRequests.store(thread, links)},
         "q" => true
       }}
    ])
  end

  # A merge or close time no earlier than the thread was made, the user last wrote or the
  # link was made, so the thread's work is what shipped.
  defp ended_at(tid) do
    row = current_row(tid)
    [%{"linkedAt" => linked_at}] = row["pullRequests"]

    [
      System.system_time(:millisecond) - 1,
      JS.epoch_ms(linked_at)
      | Enum.map(~w(createdAt latestUserAuthoredMessageAt), &JS.epoch_ms(row[&1]))
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.max()
    |> JS.iso()
  end

  defp sync_pr(tid, state, fields) do
    snapshot =
      %{
        "state" => state,
        "title" => "PR 1",
        "syncedAt" => JS.iso(System.system_time(:millisecond))
      }
      |> Map.merge(Map.reject(fields, fn {_, value} -> value == nil end))

    Orchestration.dispatch(%{
      "type" => "thread.pull-request-link.sync",
      "threadId" => tid,
      "host" => "github.com",
      "repository" => "acme/demo",
      "number" => 1,
      "snapshot" => snapshot,
      "stack" => nil
    })
  end

  # Whether `Settlement` settles the thread now, past the moment a just-sent message waits
  # for its run: with inactivity off, so only the merge can, or `idle`, as a thread quiet
  # for longer than the inactivity rule asks (zero days), which every thread is.
  def decide(tid, idle) do
    organizations(nil)
    now = System.system_time(:millisecond) + 3 * 60_000
    rules = %{on_merge: true, after_days: if(idle, do: 0), keep: false, wakes: true}
    HalC2.Orchestration.Settlement.settled_at(current_row(tid), nil, now, rules) != nil
  end

  defp current_row(tid) do
    {"thread", row} = HalC2.Projection.row(HalC2.Store.path(), tid, current(tid))
    row
  end

  # The user queues `msg` behind the running turn, the agent asks to settle the thread
  # after its turn before or after that (`asked`), and the user sends the queued message
  # into the turn, which ends with the provider's answer to it.
  def steer_queued(tid, msg, asked) do
    observe(
      fn ->
        with {:ok, _} <- if(asked == :before, do: settle_after_turn_now(tid), else: {:ok, %{}}),
             {:ok, _} <- queue(tid, msg),
             {:ok, _} <- if(asked == :after, do: settle_after_turn_now(tid), else: {:ok, %{}}) do
          state = current(tid)
          runs = StreamState.list(state, "run")
          [running] = Enum.filter(runs, &(&1["status"] in @active))
          [queued] = Enum.filter(runs, &(&1["userMessageId"] == msg))

          Orchestration.dispatch(%{
            "type" => "queued-message.promote-to-steer",
            "threadId" => tid,
            "queuedRunId" => queued["id"],
            "targetRunId" => running["id"]
          })
        end
      end,
      tid
    )
  end

  defp settle_after_turn_now(tid),
    do:
      Orchestration.dispatch(%{
        "type" => "thread.settle",
        "threadId" => tid,
        "whenTurnEnds" => true
      })

  defp queue(tid, msg),
    do:
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => tid,
        "messageId" => msg,
        "text" => "queued #{msg}",
        "attachments" => [],
        "dispatchMode" => %{"type" => "queue_after_active"}
      })

  def interrupt(tid) do
    observe(
      fn -> Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => tid}) end,
      tid
    )
  end

  # The streams stop and come back from the store.
  def restart do
    observe(fn ->
      HalC2.Prop.restart_service(HalC2.Streams)
      subscribe()
      {:ok, %{}}
    end)
  end

  defp organize(tid, type, fields \\ %{}),
    do:
      observe(fn ->
        Orchestration.dispatch(Map.merge(%{"type" => type, "threadId" => tid}, fields))
      end)

  # --- the real side ----------------------------------------------------------------

  # Every thread before and after `dispatch`, once no run is starting, and none is
  # running on `ending`, the thread whose turn the command ends.
  defp observe(dispatch, ending \\ nil) do
    before = organizations(nil)
    sent = DateTime.utc_now() |> DateTime.truncate(:millisecond)

    reply =
      case dispatch.() do
        {:ok, %{}} -> :ok
        {:error, message} -> {:error, message}
        stopped when stopped in [:crashed, :lost] -> stopped
        other -> {:unexpected, other}
      end

    window = {sent, DateTime.utc_now()}
    {reply, before, organizations(ending), window}
  end

  defp within?(stamp, {sent, replied}) when is_binary(stamp) do
    case DateTime.from_iso8601(stamp) do
      {:ok, at, _} -> DateTime.compare(at, sent) != :lt and DateTime.compare(at, replied) != :gt
      _ -> false
    end
  end

  defp within?(_stamp, _window), do: false

  defp organizations(ending) do
    deadline = System.monotonic_time(:millisecond) + @wait_ms
    Map.new(@threads, &{&1, organization(&1, &1 == ending, deadline)})
  end

  defp subscribe, do: for(tid <- @threads, do: :ok = HalC2.Streams.subscribe(tid, self(), nil))

  defp current(tid), do: HalC2.Streams.Server.state(HalC2.Streams.ensure(tid))

  # Waits on the thread's stream until no run is on its way in or out, then reads the
  # thread's organization and the sidebar row the stream would write for it.
  defp organization(tid, ending?, deadline) do
    flush(tid)
    state = current(tid)
    statuses = for run <- StreamState.list(state, "run"), do: run["status"]
    moving = if ending?, do: @active, else: ~w(preparing starting)

    if Enum.any?(statuses, &(&1 in moving)) or (ending? and releasing?(tid, state, deadline)) do
      receive do
        {:hal_c2_stream, ^tid, _} -> organization(tid, ending?, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> {:timeout, statuses}
      end
    else
      case StreamState.get(state, "thread")[tid] do
        nil ->
          nil

        thread ->
          {"thread", row} = HalC2.Projection.row(HalC2.Store.path(), tid, state)

          %{
            fields: @organization |> Map.new(&{&1, JS.get(thread, &1)}) |> untagged(),
            row: (@organization -- ["activeOrderKey"]) |> Map.new(&{&1, row[&1]}) |> untagged(),
            running: Enum.any?(statuses, &(&1 in @active)),
            # The finish a mark as unread reads back to: the row's latest run's, or while
            # a newer one runs, the newest started run's that finished.
            completed:
              (fn runs ->
                 HalC2.Projection.Shell.latest_run(runs)["completedAt"] ||
                   runs
                   |> Enum.reject(
                     &(HalC2.Projection.Shell.held_never_started?(&1) or
                         (&1["status"] == "cancelled" and &1["startedAt"] == nil))
                   )
                   |> Enum.map(& &1["completedAt"])
                   |> Enum.filter(&is_binary/1)
                   |> Enum.max_by(&JS.epoch_ms/1, fn -> nil end)
               end).(StreamState.list(state, "run")),
            request: JS.get(thread, "settleRequest") != nil,
            sessions:
              Map.new(
                StreamState.list(state, "provider-session"),
                &{&1["id"], {&1["status"], &1["stopReason"]}}
              ),
            updated_at: state.updated_at
          }
      end
    end
  end

  # Whether a thread archived, or settled by the turn's end, still has a session to stop.
  # The release runs off the turn's end: it records the sessions stopped, then its runtime
  # goes.
  defp releasing?(tid, state, deadline) do
    thread = StreamState.get(state, "thread")[tid] || %{}

    settled? =
      thread["settledOverride"] == "settled" and
        Enum.any?(StreamState.list(state, "run"), &(&1["completedAt"] == thread["settledAt"]))

    if thread["archivedAt"] || settled? do
      up? = Enum.any?(StreamState.list(state, "provider-session"), &(&1["status"] != "stopped"))

      unless up? do
        for {pid, _} <- Registry.lookup(HalC2.Codex.Registry, tid) do
          ref = Process.monitor(pid)
          left = max(deadline - System.monotonic_time(:millisecond), 0)
          assert_receive {:DOWN, ^ref, _, _, _}, left
        end
      end

      up?
    end
  end

  defp flush(tid) do
    receive do
      {:hal_c2_stream, ^tid, _} -> flush(tid)
    after
      0 -> :ok
    end
  end

  # Wake times a case can always snooze until: 09:00 UTC tomorrow or a week later.
  defp wake_time(nil), do: nil
  defp wake_time(:tomorrow), do: "#{Date.add(Date.utc_today(), 1)}T09:00:00.000Z"
  defp wake_time(:next_week), do: "#{Date.add(Date.utc_today(), 8)}T09:00:00.000Z"
end
