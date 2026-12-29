defmodule HalC2.OrchestrationPropTest do
  @moduledoc """
  A state machine over two threads driven through the orchestration commands a client
  sends: create, rename, archive, unarchive and delete a thread; send a message that
  starts a turn, waits in the queue, steers the running turn or restarts it; have the
  MC send the agent a message of its own (a `notification`, as a delegated task's
  result is); send a message again with its message id, as a client retrying after a
  reconnect does, or send the same steer twice at once, which Codex takes or refuses:
  the repeat hears it is still being sent, and the first hears how it went, one sent to
  be delivered automatically that it waits in the queue, which it resumes, unless the
  user stopped the turn while Codex was asked, which holds it too; have another agent
  send one, which joins the turn or waits, and never resumes a queue the user holds;
  restart a turn that had ended, which starts a new one, unless another runs since, or
  ran and ended;
  cancel, edit, reorder and promote queued messages (and have Codex refuse to take a
  promoted one, also one whose thread a client tries to archive while Codex is asked,
  which is refused as the turn still runs); archive a thread, which is refused while
  its turn runs or its provider waits on a question; send a
  queued message now on an idle thread, held or not; resume a held queue; interrupt a turn, or the run of a message as a
  client that read it as active does (#403, #474), or as an agent does, which records
  the agent and its reason as who stopped the run; interrupt a run the thread does
  not have, which is refused and changes nothing, also not the task of a child that
  has not started (#461); interrupt a turn whose runtime is in a write of the MC's
  slow to finish when the stop reaches it, which still stops it (#648), or while the
  store holds a write on the thread's own stream as the stop's try starts, which the
  try answers before it is given up and which still stops it (#2822); interrupt a turn
  whose runtime is in a write the store holds past the stop's try's limit, which Codex
  answers as not delivered and cancels, so the user stops it again (#2836), or whose
  stop's first try is cut off after it stopped the turn, whose retry finding no turn is
  that try's work (#2822);
  crash a provider runtime mid-turn, or end only its provider stream (the app-server
  exiting), which fails the run, unless the MC is shutting down, when the run is left
  for the next boot's recovery to settle; turn the bundled Codex plugin off, under a
  queue or a running turn (#2240), or have its supervisor give up after crashing
  repeatedly (#2268), which fails the running run naming the plugin and each queued
  message that comes up naming its provider, and on again (restarted, after giving
  up); stop a run
  nothing drives any more, which
  settles it as interrupted with its checkpoint, or one whose Codex takes the stop and
  never ends the turn, which the runtime settles as interrupted at its deadline,
  closing the questions the turn waited on and their cards (upstream #30695); release a thread's provider session as
  IdleSessions does; stop a thread as the plugin that started it does, after which no
  message queued at the stop ever starts, on it or on a task delegated from it, and the
  thread goes on as any other once the stop has passed it, also while a task below it
  is held up; and restart the MC mid-turn (boot recovery), also after a turn that had
  ended and was still capturing its checkpoint, which completes, or killed outright
  between a thread's commits and the sidebar row made from them, after which the boot
  settles what the log says was running and every row is its thread's before a client is
  served (#3888). A message can also
  stop its turn on a usage limit, which holds the queue behind it; the user can then
  choose to resume at the reset, and the limit recovery sweep at the reset resumes the
  held queue, or sends "Continue where you left off." when nothing was held.

  Codex can ask the user a question in its running turn, one it waits on or one
  answered by message, which the user answers (also with context its text links to,
  taken and refused as any answer, and kept on the message an answer by message
  sends), answers with a number where text belongs, or dismisses. A question Codex waits on is cancelled when the turn it was
  asked in ends however it ends, and at a restart, which ends the program that waited
  on it, is answered by message from then on (#19229); one answered by message
  outlives both, and its answer reaches the agent as the user's message, steering the
  running turn or starting the next. A closed question refuses an answer and a
  dismissal. A message the user writes, an answer by
  message too, closes the questions asked before it and still open for a message once
  the agent gets it (its run starts, or the running turn takes it): the agent reads it
  instead. A message still queued, the MC's own and a steer Codex refuses close none.
  A question no one could answer (Codex asks with no question in it) is shown to no
  one, so the MC dismisses it at once: it is cancelled and the turn does not wait on it.
  So is any question in a thread its plugin says nobody watches (`@unattended`), except
  in a run the user started: who writes there is there to answer (#4224).

  A turn that cannot read the thread's state on any try of its start, as a locked
  store fails it, fails its run, and the queue behind it goes on (#35013). Its
  provider never had the message, so it closes no question (#2801).

  A thread can hold a proposed plan, which a message to it or to the other thread
  implements (the composer's "Implement it" and "Implement in a new thread"): the plan
  is completed once, and a second message for it is refused, also one sent while Codex
  still holds the first one's steer. A message that was refused gives its plan back,
  and a resend of one that implemented a plan is a resend like any other. The plan
  records the message that implemented it: a send that stops after claiming the plan,
  as at a crash, sends when it is resent, and only that message may.

  Each message names one of two Codex instances (`codex`, and `codex-work` from the
  settings); a message for the instance the running turn is not on never joins it, and
  the thread is on the instance of the run that started last. The agent can switch the
  thread to an instance, as `hal_c2_thread_configure` does: the turn in progress
  finishes where it is, and the MC's own messages, which name no instance, run on the
  one the thread is on when they start, never taking it back (#1048).

  Every change of the instance a thread is on moves its selection revision on by one.
  A queued message gives way to such a change and runs where the thread then is, unless
  the change is a queued message's own instance taken as it starts: those queued
  behind it keep theirs. A client can switch the thread too, naming the revision it
  showed (`selectionBase`); against one the thread has moved past, a switch to an
  instance the thread is not on is refused as stale and changes nothing.

  A message the user sends names the interaction mode its client showed, as each client
  does; the user switches the thread's while messages wait. Each run works in the mode
  its message named, the one Codex is told as its turn starts, whatever the thread's
  became and however the message came up from the queue; one that names none (the MC's
  own, another agent's, an answer) works in the thread's as it starts, and keeps it when
  the thread is switched meanwhile. What continues a stopped run works in that run's mode, but for one the user picked since (#4315).

  Turns run on the fake Codex app-server in `test/support/fake_codex.py`, through the
  bundled Codex plugin as on an MC. Every
  message says "wait", so its turn runs until it is interrupted or steered, and the
  model knows exactly which turn runs; only a "usage limit" message, whose turn fails
  as it starts, and the continuation, which completes, do not. After each command the test waits on the
  threads' streams until nothing is starting and the runs the command ended have
  ended, then compares each thread's projection with the model: thread state, runs
  and their statuses in ordinal order (the order they started), the queue's order and
  positions, at most one active run, and every user message exactly once, in the run
  it belongs to, and the run a restart or a promote interrupted names the message's
  run (`steeredByRunId`). A message that steered a turn reached Codex once (the fake logs every
  `turn/steer`) and is in the transcript ahead of the answer it got. A message of the
  MC's own is in the transcript as a notification, never as a user message; it queues
  behind what was queued before it, as every message does (upstream #34620), and while
  it is queued it cannot be edited, moved or made to steer, nor a message moved ahead
  of it from behind it. A restart, and a message put first, go ahead of the queue but
  behind the MC's own messages at its head. The user's Stop of a turn holds the
  queue behind it, and any other interrupt all but the MC's own messages, delegated
  results, which go on once the turn has stopped (hal-c2#3173); a message the user sends
  (not a restart, nor the MC's own) resumes a held queue, and starts ahead of it when
  nothing runs (upstream #21473), but for what waits for the limit of another instance
  than it names (upstream #22425). One sent as a turn ends on its own, before the
  queue behind it advanced, waits behind the queue it found ready (upstream #33857). A
  steer sent while the thread's turn waits for its workspace joins that turn once it
  starts (upstream #34581). While a turn is being stopped (its provider slow to answer
  the stop), a steer or restart into it and a promote are refused, and any other message
  waits in the queue (#16926), an agent's held with the rest (upstream #17885). Once the
  newest run has completed, the MC's own messages held in the queue go on, and the
  user's stay held (upstream #27221). The
  queue of an archived thread cannot be resumed. A provider thread's unconfirmed mark,
  which a switch between the instances sets as it hands the thread's history over,
  names a run of that provider thread that has not completed, and an earlier run
  through which its conversation holds the thread. A plugin's steer meant only for
  its run (`steerOnly`) that names no run (or "") is refused, steering nothing and
  starting no turn.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}

  @moduletag timeout: :infinity

  @plugin "prop-plugin"
  # The thread its plugin says nobody watches.
  @unattended "t1"
  @threads ~w(t1 t2)
  @instances ~w(codex codex-work)
  @modes ~w(default plan)
  @ended [:completed, :failed, :interrupted]
  # An instance switched to but turned off in settings, which refuses the switch.
  @disabled "codex-off"
  @fake_codex Path.expand("../../test/support/fake_codex.py", __DIR__)
  @active ~w(preparing starting running waiting)
  @wait_ms 10_000
  @restarts [:restart, :restart_killed, :restart_stuck, :restart_capturing, :end_stream_leaving]

  setup_all do
    HalC2.Prop.trap_real_clis(codex_command: ["python3", "-u", @fake_codex])
  end

  property "orchestration keeps the queue, runs and messages the model expects",
    numtests: HalC2.Prop.numtests(100),
    max_size: 60 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            {history, state, result} = run_case(cmds)

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # #4224: a question in a run nobody watches is refused as it is asked and the turn goes
  # on, whichever way it is asked; once the user writes there, their run asks as any does,
  # as does a run of the MC's own in a thread somebody watches.
  test "a question where nobody watches is refused at once, and one in the user's run is asked" do
    state =
      replay([
        {:create, ["t1"]},
        {:send, ["t1", "m1", :notice, "codex"]},
        {:ask, ["t1", :live, "ask-1"]},
        {:ask, ["t1", :message, "ask-2"]},
        {:interrupt, ["t1"]},
        {:send, ["t1", "m2", :auto, "codex"]},
        {:ask, ["t1", :live, "ask-3"]},
        {:create, ["t2"]},
        {:send, ["t2", "m3", :notice, "codex"]},
        {:ask, ["t2", :live, "ask-4"]}
      ])

    assert %{"ask-1" => %{status: "cancelled"}, "ask-2" => %{status: "cancelled"}} =
             state.threads["t1"].requests

    assert state.threads["t1"].requests["ask-3"].status == "pending"
    assert state.threads["t2"].requests["ask-4"].status == "pending"
  end

  # A question the provider waited on expires with its session, however that is lost, and
  # an answer after says so.
  test "a question expires with the session that asked it" do
    replay([
      {:create, ["t2"]},
      {:send, ["t2", "m1", :auto, "codex"]},
      {:ask, ["t2", :live, "ask-1"]},
      {:end_stream, ["t2"]},
      {:answer, ["t2", "ask-1", :full]},
      {:send, ["t2", "m2", :auto, "codex"]},
      {:ask, ["t2", :live, "ask-2"]},
      {:crash, ["t2"]},
      {:answer, ["t2", "ask-2", :full]},
      {:send, ["t2", "m3", :auto, "codex"]},
      {:ask, ["t2", :live, "ask-3"]},
      {:plugin, [:gave_up]}
    ])
  end

  # #4348: Codex has been asked to stop when the question's cancelling waits behind the
  # thread's held write, so the stop is under way, not undelivered.
  test "a stop behind a write on the thread's stream goes with a question open" do
    replay([
      {:create, ["t2"]},
      {:send, ["t2", "m5", :auto, "codex"]},
      {:ask, ["t2", :live, "ask-11"]},
      {:interrupt_behind_thread_write, ["t2"]}
    ])
  end

  # #4315: the mode switched while a message waits is not the one it runs in.
  test "a queued message runs in the mode it was sent in" do
    state =
      replay([
        {:create, ["t1"]},
        {:send, ["t1", "m1", :auto, "codex"]},
        {:send, ["t1", "m2", :queue, "codex"]},
        {:switch_mode, ["t1", "plan"]},
        {:send, ["t1", "m3", :queue, "codex"]},
        {:interrupt, ["t1"]},
        {:start_queued, ["t1", "m2"]},
        {:interrupt, ["t1"]},
        {:switch_mode, ["t1", "default"]},
        {:start_queued, ["t1", "m3"]}
      ])

    assert state.threads["t1"].ran == %{"m1" => "default", "m2" => "default", "m3" => "plan"}
  end

  defp replay(steps) do
    Process.flag(:trap_exit, true)

    cmds =
      for {{name, args}, i} <- Enum.with_index(steps, 1),
          do: {:set, {:var, i}, {:call, __MODULE__, name, args}}

    {history, state, result} = run_case(cmds)
    assert result == :ok, HalC2.Prop.report(cmds, history, state, result)
    state
  end

  # The commands against services of their own.
  defp run_case(cmds) do
    home = HalC2.Prop.scratch_home("orchestration")
    work = Path.join(home, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    Process.put(:work, work)
    log = Path.join(home, "codex-requests.log")
    Process.put(:codex_log, log)
    Process.put(:reject_steer, Path.join(home, "reject-steer"))
    Process.put(:hold_steer, Path.join(home, "hold-steer"))
    Process.put(:hold_interrupt, Path.join(home, "hold-interrupt"))
    Process.put(:ignore_interrupt, Path.join(home, "ignore-interrupt"))
    Process.put(:refused_steers, [])
    Process.put(:steer_log, {0, []})
    Process.put(:start_log, {0, []})
    # The plugin starts enabled each run; a run that ended with it gone must not leak.
    Process.put(:gone, false)
    Process.put(:gave_up, false)

    Application.put_env(:hal_c2, :bundled_plugins, [HalC2.Plugins.Bundled.Codex])

    Application.put_env(:hal_c2, :codex_command, [
      "env",
      "FAKE_CODEX_LOG=#{log}",
      "FAKE_CODEX_REJECT_STEER=#{Process.get(:reject_steer)}",
      "FAKE_CODEX_HOLD_STEER=#{Process.get(:hold_steer)}",
      "FAKE_CODEX_IGNORE_INTERRUPT_FILE=#{Process.get(:ignore_interrupt)}",
      "python3",
      "-u",
      @fake_codex
    ])

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      HalC2.Orchestration.TurnWatch,
      HalC2.Orchestration.Effects,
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
      HalC2.Settings,
      HalC2.Plugins
    ])

    # A call behind the plugin host's first scan: Codex runs as the bundled plugin
    # it is on an MC, so its runtime is the plugin's module.
    _ = :sys.get_state(HalC2.Plugins, 60_000)

    # Each instance's fake Codex names its threads and turns after the instance and
    # cannot resume another's thread, as a Codex in another home cannot.
    named = &[%{"name" => "FAKE_CODEX_INSTANCE", "value" => &1}]

    {:ok, _} =
      HalC2.Settings.put(
        %{
          "providerInstances" => %{
            "codex" => %{"environment" => named.("codex")},
            "codex-work" => %{
              "driver" => "codex",
              "enabled" => true,
              "environment" => named.("codex-work")
            },
            @disabled => %{"driver" => "codex", "enabled" => false}
          },
          # The model's restart continues nothing; `continuation_delivery_prop_test.exs`
          # has the ones that do.
          "continueThreadsAfterServerUpdate" => false
        },
        elem(HalC2.Settings.get(), 1)
      )

    subscribe()
    ran = run_commands(__MODULE__, cmds)
    File.rm(Process.get(:hold_interrupt))
    HalC2.Prop.stop_services()
    Application.delete_env(:hal_c2, :bundled_plugins)
    ran
  end

  # --- model ----------------------------------------------------------------------

  # threads: id -> %{status: :live | :archived | :deleted, title, instance, runs, queue,
  #   messages}
  #   instance: the instance of the run that started last, else the one it was created on;
  #   mode: the interaction mode the user last switched the thread to;
  #   ran: msg -> the mode Codex was told as the message's turn started (a continuation,
  #     whose text names no message, is left out; its run has its mode);
  #   runs: [%{msg, status, held, instance, mode}] in ordinal order: a run is made last, and
  #     when it starts it goes after every run that left the queue, with the runs still
  #     queued after it in queue order (`in_start_order/2`); `mode` is the one its
  #     message was sent in, or the thread's as it started; nil while a message that named
  #     none waits, and once the user picked another after it ended;
  #   queue: queued messages, first to start first;
  #   recovery: %{msg, instance}, the limit stop the user chose to resume at its reset and
  #     the agent the thread was on as they chose it, or nil;
  #   messages: msg -> %{text, run: the message whose run it joined, shown: in transcript,
  #     notice: the MC's own message to the agent}
  #   held_up: the thread whose last stop left a task held up, whose next commands favour it
  #   row_held: the thread whose sidebar row was held last (`hold_row/1`), favoured likewise
  #   plans: plan -> %{status, by: the message that implemented it}
  #   off: the project turned codex-work off (every thread is project-1's)
  # lost: {thread, msg} -> {plan's thread, plan}, sends that stopped after claiming the plan
  # off: the project's own switch has codex-work off
  # gone: the bundled Codex plugin, the only provider plugin there is, is turned off, so no
  #   runtime serves any instance (`:none`; every thread's `gone` copies it)
  def initial_state,
    do: %{
      threads: %{},
      next: 1,
      held_up: nil,
      row_held: nil,
      lost: %{},
      off: false,
      gone: false
    }

  # With the plugin gone, only what comes up from the queue and the way back are drawn:
  # a new message, a switch or a steer is refused up front (`instance_refusal/2`), which
  # is not what is under test.
  def command(%{gone: true, threads: threads}) do
    queued = for {t, thread} <- threads, thread.status == :live, m <- thread.queue, do: {t, m}

    frequency(
      [{3, {:call, __MODULE__, :plugin, [:back]}}] ++
        if(queued == [],
          do: [],
          else: [
            {8, let({t, m} <- oneof(queued), do: {:call, __MODULE__, :start_queued, [t, m]})},
            {1, let({t, m} <- oneof(queued), do: {:call, __MODULE__, :cancel, [t, m]})}
          ]
        )
    )
  end

  def command(%{threads: threads, next: next, held_up: held_up, lost: lost, off: off} = model) do
    tid = oneof(@threads)
    msg = "m#{next}"

    always = [
      {3, {:call, __MODULE__, :create, [tid]}},
      {8,
       {:call, __MODULE__, :send,
        [
          tid,
          msg,
          oneof([
            :queue,
            :queue,
            :auto,
            :restart,
            :notice,
            :scheduled,
            :agent,
            :late_restart,
            :limit,
            :limit
          ]),
          oneof(@instances)
        ]}},
      {2,
       {:call, __MODULE__, :steer_twice,
        [tid, msg, oneof(@instances), oneof([:taken, :taken, :refused])]}},
      {1, {:call, __MODULE__, :steer_unnamed, [tid, msg, oneof(@instances), oneof([nil, ""])]}},
      {1, {:call, __MODULE__, :rename, [tid, oneof(["Alpha", "Beta"])]}},
      {2, {:call, __MODULE__, :switch, [tid, oneof(@instances)]}},
      {4, {:call, __MODULE__, :switch_mode, [tid, oneof(@modes)]}},
      {2,
       let(
         [t <- oneof(@threads), i <- oneof(@instances), stale <- boolean()],
         do: {:call, __MODULE__, :switch_seen, [t, i, seen(threads, t, stale)]}
       )},
      {1, {:call, __MODULE__, :switch, [tid, @disabled]}},
      {1, {:call, __MODULE__, :recover, [tid]}},
      {1, {:call, __MODULE__, :sweep, []}},
      {1, {:call, __MODULE__, :archive, [tid]}},
      {1, {:call, __MODULE__, :unarchive, [tid]}},
      {1, {:call, __MODULE__, :delete, [tid]}},
      {3, {:call, __MODULE__, :interrupt, [tid]}},
      {2, {:call, __MODULE__, :interrupt_by_agent, [tid]}},
      {1, {:call, __MODULE__, :interrupt_unknown, [tid]}},
      {2, {:call, __MODULE__, :stop, [tid, oneof([:alone, :with_task, :with_held_up_task])]}},
      {1, {:call, __MODULE__, :resume, [tid]}},
      {1, {:call, __MODULE__, :send_unreadable, [tid, msg, oneof(@instances)]}},
      {1, {:call, __MODULE__, :release, [tid]}},
      {4, {:call, __MODULE__, :hold_row, [tid]}},
      {2, {:call, __MODULE__, :turn, [oneof([:off, :on])]}}
    ]

    # A message started and one queued behind it, and the end of the first, while the task
    # is still held up: too rare a run of commands to draw otherwise.
    after_held_up =
      if held_up,
        do: [
          {20,
           {:call, __MODULE__, :send, [held_up, msg, oneof([:queue, :auto]), oneof(@instances)]}},
          {10, {:call, __MODULE__, :interrupt, [held_up]}}
        ],
        else: []

    # A turn started on a thread whose row still shows it idle, and the kill that leaves the
    # row so (#3888): too rare a run of commands to draw otherwise.
    row_held = threads[model.row_held]

    after_row_held =
      cond do
        row_held == nil or row_held.status != :live ->
          []

        running(row_held) ->
          [{40, {:call, __MODULE__, :restart_killed, []}}]

        true ->
          [{40, {:call, __MODULE__, :send, [model.row_held, msg, :auto, oneof(@instances)]}}]
      end

    # The test's own messages; the continuation's real id is not "resume:<msg>".
    sent =
      for {t, %{messages: m}} <- threads,
          id <- Map.keys(m),
          not String.starts_with?(id, "resume:"),
          not String.starts_with?(id, "async-answer:"),
          do: {t, id}

    # A resend repeats the plan the message implemented.
    plan_of = fn t, m -> Map.get(threads[t].messages[m], :plan) end

    on_messages =
      if sent == [],
        do: [],
        else: [
          {3, let({t, m} <- oneof(sent), do: {:call, __MODULE__, :cancel, [t, m]})},
          {2,
           let(
             [{t, m} <- oneof(sent), mode <- oneof([:queue, :auto, :restart])],
             do: {:call, __MODULE__, :resend, [t, m, mode, plan_of.(t, m)]}
           )},
          {2,
           let(
             [{t, m} <- oneof(sent), k <- range(1, 3)],
             do: {:call, __MODULE__, :edit, [t, m, "wait #{m} edit #{k}"]}
           )},
          {2,
           let(
             [{t, m} <- oneof(sent), {_, before} <- oneof([{nil, nil} | sent])],
             do: {:call, __MODULE__, :reorder, [t, m, before]}
           )},
          {3,
           let(
             [{t, m} <- oneof(sent), how <- oneof([:taken, :taken, :refused, :compacting])],
             do: {:call, __MODULE__, :promote, [t, m, how]}
           )},
          {2, let({t, m} <- oneof(sent), do: {:call, __MODULE__, :interrupt_run, [t, m]})}
        ]

    live = for {t, %{status: :live}} <- threads, do: t

    plans =
      for {t, %{status: s} = thread} <- threads,
          s != :deleted,
          p <- Map.keys(thread.plans),
          do: {t, p}

    implemented = for {t, m} <- sent, plan_of.(t, m), do: {t, m}

    on_plans =
      if(live == [],
        do: [],
        else: [{4, {:call, __MODULE__, :propose, [oneof(live), "plan-#{next}"]}}]
      ) ++
        if(plans == [],
          do: [],
          else: [
            {12,
             let(
               [{pt, p} <- oneof(plans), mode <- oneof([:queue, :auto]), i <- oneof(@instances)],
               do: {:call, __MODULE__, :implement, [tid, msg, mode, i, pt, p]}
             )},
            {8,
             let(
               [{pt, p} <- oneof(plans), t <- oneof(live ++ [tid])],
               do: {:call, __MODULE__, :implement_twice, [t, msg, pt, p]}
             )},
            {4,
             let(
               {pt, p} <- oneof(plans),
               do: {:call, __MODULE__, :implement_lost, [tid, msg, pt, p]}
             )}
          ]
        ) ++
        if(lost == %{},
          do: [],
          else: [
            {8,
             let(
               [{{t, m}, {pt, p}} <- oneof(Map.to_list(lost)), mode <- oneof([:queue, :auto])],
               do: {:call, __MODULE__, :implement, [t, m, mode, "codex", pt, p]}
             )}
          ]
        ) ++
        if(implemented == [],
          do: [],
          else: [
            {8,
             let(
               [{t, m} <- oneof(implemented), mode <- oneof([:queue, :auto])],
               do: {:call, __MODULE__, :resend, [t, m, mode, plan_of.(t, m)]}
             )}
          ]
        )

    # A promote is worth aiming at a message that is still queued.
    queued = for {t, thread} <- threads, m <- thread.queue, do: {t, m}

    on_queued =
      if queued == [],
        do: [],
        else: [
          {3,
           let(
             [{t, m} <- oneof(queued), how <- oneof([:taken, :refused, :compacting])],
             do: {:call, __MODULE__, :promote, [t, m, how]}
           )},
          {4, let({t, m} <- oneof(queued), do: {:call, __MODULE__, :start_queued, [t, m]})}
        ]

    # Archiving while Codex is asked needs Codex to be asked: a running turn that can
    # take the message, which is why the archive is refused.
    steerable = for {t, thread} <- threads, m <- thread.queue, steers?(thread, m), do: {t, m}

    on_queued =
      if steerable == [],
        do: on_queued,
        else: [
          {2,
           let(
             {t, m} <- oneof(steerable),
             do: {:call, __MODULE__, :promote, [t, m, :archive_asked]}
           )}
          | on_queued
        ]

    running =
      for {t, thread} <- threads, Enum.any?(thread.runs, &(&1.status == :running)), do: t

    stopping =
      for {t, thread} <- threads,
          run = running(thread),
          how <- [:steer, :restart, :auto, :notice, :agent] do
        {t, "m#{next}", how, run.instance}
      end ++
        for {t, thread} <- threads, running(thread), m <- thread.queue do
          {t, m, :promote, nil}
        end

    # Runs nobody watches are few: their questions are favoured.
    unwatched = for t <- running, nobody_there?(t, threads[t], running(threads[t])), do: t

    on_unwatched =
      if unwatched == [],
        do: [],
        else: [
          {20,
           {:call, __MODULE__, :ask, [oneof(unwatched), oneof([:live, :message]), "ask-#{next}"]}}
        ]

    on_running =
      if running == [],
        do: [],
        else: [
          {8,
           let(
             {t, m, how, i} <- oneof(stopping),
             do: {:call, __MODULE__, :send_stopping, [t, m, how, i]}
           )},
          {2, {:call, __MODULE__, :crash, [oneof(running)]}},
          {3,
           let(
             [t <- oneof(running), i <- oneof(@instances)],
             do: {:call, __MODULE__, :steer_compacting, [t, "m#{next}", i]}
           )},
          {2,
           let(
             t <- oneof(running),
             do:
               {:call, __MODULE__, :steer_twice,
                [
                  t,
                  "m#{next}",
                  running(threads[t]).instance,
                  oneof([:refused, :refused_steer])
                ]}
           )},
          {4,
           let(
             t <- oneof(running),
             do:
               {:call, __MODULE__, :steer_stopped, [t, "m#{next}", running(threads[t]).instance]}
           )},
          {4, {:call, __MODULE__, :end_stream, [oneof(running)]}},
          {4, {:call, __MODULE__, :end_stream_leaving, [oneof(running)]}},
          {4, {:call, __MODULE__, :stop_undriven, [oneof(running)]}},
          {4, {:call, __MODULE__, :stop_stalled, [oneof(running)]}},
          {4, {:call, __MODULE__, :interrupt_unknown, [oneof(running)]}},
          {2, {:call, __MODULE__, :interrupt_behind_write, [oneof(running)]}},
          {1, {:call, __MODULE__, :interrupt_behind_thread_write, [oneof(running)]}},
          {2,
           {:call, __MODULE__, :interrupt_past_try,
            [oneof(running), oneof([:undelivered, :retried])]}},
          {2, {:call, __MODULE__, :restart, []}},
          {4, {:call, __MODULE__, :restart_killed, []}},
          {1, {:call, __MODULE__, :restart_stuck, [oneof(running)]}},
          {1, {:call, __MODULE__, :restart_capturing, [oneof(running)]}},
          {14,
           {:call, __MODULE__, :ask,
            [oneof(running), oneof([:live, :message, :unanswerable]), "ask-#{next}"]}}
          | on_unwatched
        ]

    asked = for {t, thread} <- threads, rid <- Map.keys(thread.requests), do: {t, rid}

    on_requests =
      if asked == [],
        do: [],
        else: [
          {12,
           let(
             [
               {t, r} <- oneof(asked),
               how <- oneof([:full, :with_context, :with_file, :lost_file, :number])
             ],
             do: {:call, __MODULE__, :answer, [t, r, how]}
           )},
          {5, let({t, r} <- oneof(asked), do: {:call, __MODULE__, :dismiss, [t, r]})}
        ]

    # A limit stop is worth choosing to resume, and an armed resume worth reaching.
    limited = for {t, thread} <- threads, limited(thread) != nil, do: t
    armed = for {_, thread} <- threads, thread.recovery != nil, do: thread

    on_limits =
      if(limited == [], do: [], else: [{4, {:call, __MODULE__, :recover, [oneof(limited)]}}]) ++
        if armed == [], do: [], else: [{4, {:call, __MODULE__, :sweep, []}}]

    # A queue held by a stop, whose instance then hits its limit, and a send on the other instance
    # while messages wait behind it: too rare a run of commands to draw otherwise.
    held =
      for {t, %{status: :live} = thread} <- threads,
          running(thread) == nil,
          %{held: true, msg: m, instance: i} <- thread.runs,
          m in thread.queue,
          do: {t, i}

    busy = for {t, %{status: :live} = th} <- threads, run = running(th), do: {t, run.instance}
    behind = for {t, _} <- busy, threads[t].queue != [], do: t

    # The mode switched while a message waits on a stopped thread, and that message started
    # (#4315): too rare a run of commands to draw otherwise.
    moded =
      for {t, %{status: :live} = thread} <- threads,
          %{status: :queued, mode: mode, msg: m} when mode != nil <- thread.runs,
          m in thread.queue,
          do: {t, m, mode}

    on_moded =
      for {t, m, mode} <- moded, running(threads[t]) == nil do
        if threads[t].mode == mode,
          do: {120, {:call, __MODULE__, :switch_mode, [t, hd(@modes -- [mode])]}},
          else: {400, {:call, __MODULE__, :start_queued, [t, m]}}
      end

    on_held =
      if(busy == [],
        do: [],
        else: [
          {15, let({t, i} <- oneof(busy), do: {:call, __MODULE__, :send, [t, msg, :queue, i]})}
        ]
      ) ++
        if(behind == [], do: [], else: [{20, {:call, __MODULE__, :interrupt, [oneof(behind)]}}]) ++
        if held == [],
          do: [],
          else: [
            {100, let({t, i} <- oneof(held), do: {:call, __MODULE__, :send, [t, msg, :limit, i]})}
          ]

    behind_limit =
      for {t, %{status: :live} = thread} <- threads,
          i <- @instances,
          waits_for_limit(thread, i) != [],
          do: {t, i}

    on_limits =
      if behind_limit == [],
        do: on_limits,
        else: [
          {100,
           let(
             [
               {t, i} <- oneof(behind_limit),
               how <- oneof([:queue, :queue, :late_restart, :agent])
             ],
             do: {:call, __MODULE__, :send, [t, "m#{next}", how, i]}
           )}
          | on_limits
        ]

    # A restart that missed its turn, with nothing running since: too rare to draw
    # otherwise (upstream #32899).
    missed =
      for {t, %{status: :live} = thread} <- threads,
          running(thread) == nil and ended?(thread),
          do: t

    on_missed =
      if missed == [],
        do: [],
        else: [
          {3,
           {:call, __MODULE__, :send,
            [oneof(missed), "m#{next}", :late_restart, oneof(@instances)]}}
        ]

    # A restart that missed its turn and the one after it.
    stale = for {t, %{status: :live} = thread} <- threads, stale_run?(thread), do: t

    on_missed =
      if stale == [],
        do: on_missed,
        else: [
          {3,
           {:call, __MODULE__, :send,
            [oneof(stale), "m#{next}", :stale_restart, oneof(@instances)]}}
          | on_missed
        ]

    # A switch away while the MC's own notice or scheduled message waits, which then
    # starts on the instance switched to: too rare a run of commands to draw otherwise
    # (#1048, #34149).
    switchable =
      for {t, %{status: :live} = thread} <- threads,
          Enum.any?(thread.queue, &(thread.messages[&1].notice or thread.messages[&1].scheduled)),
          do: {t, hd(@instances -- [thread.instance])}

    on_notices =
      if switchable == [],
        do: [],
        else: [{6, let({t, i} <- oneof(switchable), do: {:call, __MODULE__, :switch, [t, i]})}]

    # codex-work turned off under a turn queued or running on it, then that message
    # promoted, or a question there answered by message: too rare to draw otherwise.
    work = for {t, th} <- threads, m <- th.queue, instance_of(th, m) == "codex-work", do: {t, m}
    on_work? = Enum.any?(threads, fn {_, th} -> th.instance == "codex-work" end)

    on_off =
      cond do
        not off and (work != [] or on_work?) ->
          [{6, {:call, __MODULE__, :turn, [:off]}}]

        off and work != [] ->
          [
            {6,
             let(
               [{t, m} <- oneof(work), how <- oneof([:taken, :refused])],
               do: {:call, __MODULE__, :promote, [t, m, how]}
             )}
          ]

        true ->
          []
      end

    # The plugin removed under a queue nothing is running ahead of (a held one), so that
    # the next turn to come up finds no provider, or under a running turn, most of all
    # one with a queue behind it (#2240): too rare to draw otherwise.
    live_queue? = fn th -> th.status == :live and th.queue != [] end

    on_gone =
      cond do
        Enum.any?(threads, fn {_, th} -> running(th) != nil and live_queue?.(th) end) ->
          [
            {20, {:call, __MODULE__, :plugin, [:gone]}},
            {10, {:call, __MODULE__, :plugin, [:gave_up]}}
          ]

        running != [] ->
          [
            {3, {:call, __MODULE__, :plugin, [:gone]}},
            {2, {:call, __MODULE__, :plugin, [:gave_up]}}
          ]

        Enum.any?(threads, fn {_, th} -> live_queue?.(th) end) ->
          [{40, {:call, __MODULE__, :plugin, [:gone]}}]

        true ->
          []
      end

    # A send that lands as a turn ends on its own, before the queue behind it advanced
    # (upstream #33857), and a steer sent while a turn waits for its workspace (upstream
    # #34581): each on the thread's own instance, with no question open.
    racing = for {t, _} <- threads, racing?(model, t), do: t
    preparing = for {t, _} <- threads, preparing?(model, t), do: t

    on_turn_edges =
      if(racing == [],
        do: [],
        else: [
          {40,
           let(
             t <- oneof(racing),
             do: {:call, __MODULE__, :send_racing, [t, msg, threads[t].instance]}
           )}
        ]
      ) ++
        if(preparing == [],
          do: [],
          else: [{4, {:call, __MODULE__, :steer_preparing, [oneof(preparing), msg]}}]
        )

    frequency(
      always ++
        on_turn_edges ++
        on_gone ++
        on_off ++
        after_held_up ++
        after_row_held ++
        on_messages ++
        on_queued ++
        on_moded ++
        on_running ++
        on_requests ++
        on_limits ++
        on_notices ++
        on_missed ++
        on_held ++ on_plans
    )
  end

  def precondition(%{threads: threads}, {:call, _, :crash, [tid]}),
    do: threads[tid] != nil and running(threads[tid]) != nil

  def precondition(%{threads: threads}, {:call, _, fun, [tid]})
      when fun in [:end_stream, :end_stream_leaving, :stop_undriven, :stop_stalled],
      do: threads[tid] != nil and running(threads[tid]) != nil

  def precondition(%{threads: threads}, {:call, _, :steer_compacting, [tid, msg, _]}),
    do:
      match?(%{status: :live}, threads[tid]) and running(threads[tid]) != nil and
        not Map.has_key?(threads[tid].messages, msg)

  # A restart for a turn that ended names one.
  def precondition(%{threads: threads}, {:call, _, :send, [tid, _msg, :late_restart, _]}),
    do: threads[tid] != nil and ended?(threads[tid])

  # One for a turn that ended before another ran names that one.
  def precondition(%{threads: threads}, {:call, _, :send, [tid, _msg, :stale_restart, _]}),
    do: threads[tid] != nil and stale_run?(threads[tid])

  def precondition(%{threads: threads}, {:call, _, :steer_stopped, [tid, msg, i]}),
    do:
      match?(%{status: :live}, threads[tid]) and
        match?(%{instance: ^i}, running(threads[tid])) and
        not Map.has_key?(threads[tid].messages, msg)

  # A steer for a turn on its own instance, the one it names.
  def precondition(%{threads: threads}, {:call, _, :steer_twice, [tid, _, i, :refused_steer]}),
    do: match?(%{instance: ^i}, threads[tid] && running(threads[tid]))

  def precondition(%{threads: threads}, {:call, _, :send_stopping, [tid, msg, how, _]}),
    do:
      match?(%{status: :live}, threads[tid]) and running(threads[tid]) != nil and
        (how != :promote or msg in threads[tid].queue)

  def precondition(%{threads: threads}, {:call, _, :release, [tid]}),
    do: threads[tid] != nil

  def precondition(%{threads: threads}, {:call, _, :recover, [tid]}),
    do: match?(%{status: :live}, threads[tid])

  def precondition(%{threads: threads}, {:call, _, :hold_row, [tid]}),
    do: threads[tid] != nil

  def precondition(%{threads: threads}, {:call, _, fun, []})
      when fun in [:restart, :restart_killed],
      do: Enum.any?(threads, fn {_, t} -> running(t) != nil end)

  def precondition(%{threads: threads}, {:call, _, fun, [tid]})
      when fun in [:interrupt_behind_write, :interrupt_behind_thread_write],
      do: threads[tid] != nil and running(threads[tid]) != nil

  def precondition(%{threads: threads}, {:call, _, :interrupt_past_try, [tid, _how]}),
    do: threads[tid] != nil and running(threads[tid]) != nil

  def precondition(%{threads: threads}, {:call, _, :restart_stuck, [tid]}),
    do: threads[tid] != nil and running(threads[tid]) != nil

  # A queue behind the turn would wait on the user at boot, as after any restart. A
  # question the ended turn waited on was cancelled at its end, not kept for a message.
  def precondition(%{threads: threads}, {:call, _, :restart_capturing, [tid]}),
    do:
      threads[tid] != nil and running(threads[tid]) != nil and threads[tid].queue == [] and
        not Enum.any?(
          Map.values(threads[tid].requests),
          &(&1.kind == :live and &1.status == "pending")
        )

  # The provider asks in the turn it runs.
  def precondition(%{threads: threads}, {:call, _, :ask, [tid, _, _]}),
    do: match?(%{status: :live}, threads[tid]) and running(threads[tid]) != nil

  # An answer by message joins the running turn when it runs on the thread's instance,
  # or starts the thread's next when nothing runs and nothing is held.
  def precondition(%{threads: threads}, {:call, _, :answer, [tid, rid, how]}) do
    case threads[tid] do
      %{status: :live, requests: %{^rid => request}} = thread ->
        how == :number or request.kind == :live or request.status != "pending" or
          (not held_queue?(thread) and
             case running(thread) do
               nil -> thread.queue == []
               run -> run.instance == thread.instance
             end)

      _ ->
        false
    end
  end

  def precondition(%{gone: true}, {:call, _, fun, [how | _]}) when fun == :plugin,
    do: how == :back

  # As when the plugin is present: the message must exist, so a shrink that drops its send
  # also drops these.
  def precondition(%{gone: true, threads: threads}, {:call, _, fun, [tid, msg | _]})
      when fun in [:start_queued, :cancel],
      do: Map.has_key?((threads[tid] || %{messages: %{}}).messages, msg)

  def precondition(%{gone: true}, _), do: false

  def precondition(_state, {:call, _, :plugin, [how]}), do: how in [:gone, :gave_up]

  def precondition(%{threads: threads}, {:call, _, :dismiss, [tid, rid]}),
    do: match?(%{status: :live, requests: %{^rid => _}}, threads[tid])

  def precondition(%{threads: threads}, {:call, _, :propose, [tid, _]}),
    do: match?(%{status: :live}, threads[tid])

  # A plan is implemented from a thread of its project; one that was deleted is gone.
  def precondition(%{threads: threads}, {:call, _, :implement, [tid, _, _, _, pt, plan]}),
    do: threads[tid] != nil and planned?(threads, pt, plan)

  def precondition(%{threads: threads}, {:call, _, :implement_lost, [tid, _, pt, plan]}),
    do: threads[tid] != nil and planned?(threads, pt, plan)

  def precondition(%{threads: threads}, {:call, _, :implement_twice, [tid, _, pt, plan]}),
    do: match?(%{status: :live}, threads[tid]) and planned?(threads, pt, plan)

  def precondition(%{threads: threads}, {:call, _, :promote, [tid, msg, :archive_asked]}),
    do:
      match?(%{status: :live}, threads[tid]) and msg in threads[tid].queue and
        steers?(threads[tid], msg) and
        off_refusal(threads[tid], instance_of(threads[tid], msg)) == nil

  def precondition(%{threads: threads}, {:call, _, fun, [tid, msg | _]})
      when fun in [:cancel, :edit, :reorder, :promote, :resend, :interrupt_run, :start_queued],
      do: Map.has_key?((threads[tid] || %{messages: %{}}).messages, msg)

  # An agent switches the thread it runs in; one put away has no agent to switch it.
  def precondition(%{threads: threads}, {:call, _, fun, [tid | _]})
      when fun in [:switch, :switch_seen, :switch_mode],
      do: match?(%{status: :live}, threads[tid])

  def precondition(state, {:call, _, :send_racing, [tid, _msg, instance]}),
    do: racing?(state, tid) and state.threads[tid].instance == instance

  def precondition(state, {:call, _, :steer_preparing, [tid, _msg]}), do: preparing?(state, tid)

  def precondition(_state, _call), do: true

  # A thread a message can be sent to on its own instance, with no question open.
  defp sendable?(state, tid) do
    match?(%{status: :live}, state.threads[tid]) and
      not Enum.any?(Map.values(state.threads[tid].requests), &(&1.status == "pending")) and
      send_refusal(state, tid, :queue, state.threads[tid].instance) == nil
  end

  # A running turn that can end on its own with a queue behind it ready to advance.
  defp racing?(state, tid) do
    sendable?(state, tid) and running(state.threads[tid]) != nil and
      Enum.any?(state.threads[tid].runs, &(&1.msg in state.threads[tid].queue and not &1.held))
  end

  # An idle thread with nothing queued, whose next turn can wait for its workspace.
  defp preparing?(state, tid) do
    sendable?(state, tid) and running(state.threads[tid]) == nil and
      state.threads[tid].queue == []
  end

  defp planned?(threads, pt, plan),
    do: match?(%{status: status, plans: %{^plan => _}} when status != :deleted, threads[pt])

  # A restart ended the program that waited on a question, so the question is answered
  # by message from then on (#19229); whatever else ended a turn cancelled the ones it
  # waited on. One answered by message outlives both.
  def next_state(state, result, {:call, _, fun, _} = call) do
    state
    |> then(&if(fun in @restarts, do: expire_requests(%{&1 | row_held: nil}), else: &1))
    |> step(result, call)
    |> close_requests()
  end

  # Whether the thread is one nobody watches and the run is not the user's. A message the
  # user steers with needs no looking for: the fake ends the turn it reaches.
  defp nobody_there?(tid, thread, run),
    do: tid == @unattended and Map.get(thread.messages[run.msg], :ours, false)

  defp step(state, _result, {:call, _, :ask, [tid, kind, rid]}) do
    run = running(state.threads[tid])

    %{state | next: state.next + 1}
    |> update(tid, fn thread ->
      # The messages written before it, which do not answer it (`close_written_over/2`).
      seen = MapSet.new(Map.keys(thread.messages))

      # One no one could answer is dismissed as it is asked.
      status =
        if kind == :unanswerable or nobody_there?(tid, thread, run),
          do: "cancelled",
          else: "pending"

      kind = if kind == :unanswerable, do: :live, else: kind
      put_in(thread.requests[rid], %{kind: kind, status: status, run: run.msg, seen: seen})
    end)
  end

  # An answer by message goes to the agent as the user's message: into the running
  # turn, or as the thread's next one.
  defp step(state, _result, {:call, _, :answer, [tid, rid, how]})
       when how not in [:number, :lost_file] do
    case state.threads[tid].requests[rid] do
      %{status: "pending", kind: :message} ->
        if off_refusal(state.threads[tid], state.threads[tid].instance),
          do: state,
          else: answered(state, tid, rid, :message, how)

      %{status: "pending", kind: kind} ->
        answered(state, tid, rid, kind, how)

      _ ->
        state
    end
  end

  defp step(state, _result, {:call, _, :answer, _}), do: state

  defp step(state, _result, {:call, _, :dismiss, [tid, rid]}) do
    case state.threads[tid].requests[rid] do
      %{status: "pending"} -> update(state, tid, &put_in(&1.requests[rid].status, "cancelled"))
      _ -> state
    end
  end

  # A steer into a turn that compacts (`/compact` or `/logout`) waits in the queue
  # instead, as a message the user queues (upstream #20184). It is still a steer, not
  # the user sending a message, so it leaves a held queue held (`:steer_queued`).
  defp step(state, _result, {:call, _, :steer_compacting, [tid, msg, instance]}) do
    state = %{state | next: state.next + 1}
    mode = if running(state.threads[tid]) == nil, do: :queue, else: :steer_queued

    case send_refusal(state, tid, :queue, instance) do
      nil -> update(state, tid, &sent(&1, msg, mode, instance))
      _ -> state
    end
  end

  # A send racing the queue's advance after a turn ended on its own is decided as one
  # sent while the turn still ran: the queue it found ready starts first, and the send
  # waits behind it (upstream #33857).
  defp step(state, _result, {:call, _, :send_racing, [tid, msg, instance]}) do
    refused? = send_refusal(state, tid, :queue, instance) != nil
    state = %{state | next: state.next + 1}

    update(state, tid, fn thread ->
      thread = if refused?, do: thread, else: sent(thread, msg, :queue, instance)
      thread |> end_running(:completed) |> start_next()
    end)
  end

  # A steer sent while the thread's turn waits for its workspace waits for that turn to
  # start, then joins it as a steer of the running turn would (upstream #34581).
  defp step(state, _result, {:call, _, :steer_preparing, [tid, msg]}) do
    state = %{state | next: state.next + 1}
    steer = msg <> "-steer"

    update(state, tid, fn thread ->
      thread
      |> sent(msg, :queue, thread.instance)
      |> sent(steer, :queue, thread.instance)
      |> promoted(steer, :taken)
    end)
  end

  defp step(state, _result, {:call, _, :send, [tid, msg, mode, instance]}) do
    state = %{state | next: state.next + 1}

    if send_refusal(state, tid, mode, instance) || late_refusal(state, tid, mode),
      do: state,
      else: update(state, tid, &sent(&1, msg, mode, instance))
  end

  # A message sent as any queued one, whose turn, if it starts now, cannot read the
  # thread's state on any try: its run fails and the queue behind it goes on (#35013).
  # Its provider never had it, so it closes none of the questions its start would have
  # (`close_written_over/2`), as a start Codex refuses closes none (#2801).
  defp step(state, result, {:call, m, :send_unreadable, [tid, msg, instance]}) do
    # It fails before Codex is told anything: no question asked, and no mode.
    before = Map.take(state.threads[tid] || %{}, [:requests, :ran])
    state = step(state, result, {:call, m, :send, [tid, msg, :queue, instance]})

    if match?(%{msg: ^msg}, state.threads[tid] && running(state.threads[tid])),
      do: update(state, tid, &(&1 |> Map.merge(before) |> end_running(:failed) |> start_next())),
      else: state
  end

  # The project's switch is every thread's: each is project-1's.
  defp step(state, _result, {:call, _, :turn, [how]}) do
    off = how == :off
    %{state | off: off, threads: Map.new(state.threads, fn {t, th} -> {t, %{th | off: off}} end)}
  end

  # The plugin goes (turned off, or its supervisor gave up) or comes back, for every
  # thread. Going, it stops the runtimes: a
  # running turn fails as at a crash, and the queue behind it comes up, each message
  # failing as it finds no provider (`started/2`), but for those held.
  defp step(state, _result, {:call, _, :plugin, [how]}) do
    gone = how != :back

    threads =
      Map.new(state.threads, fn {t, th} ->
        th = Map.put(th, :gone, gone)

        if gone and running(th) != nil,
          do: {t, th |> lose_session() |> start_next()},
          else: {t, th}
      end)

    %{state | gone: gone, threads: threads}
  end

  # A steer meant only for its run that names none leaves the thread as it was.
  defp step(state, _result, {:call, _, :steer_unnamed, _}), do: %{state | next: state.next + 1}

  # The second of two identical sends finds the first: they are one send. A steer Codex
  # refuses leaves the thread as it was, but for one sent to be delivered automatically,
  # which queues as the user's message (upstream #15691).
  defp step(state, result, {:call, m, :steer_twice, [tid, msg, instance, how]}) do
    refused? = steer_refused?(state, tid, instance, how)

    cond do
      refused? and how == :refused_steer -> %{state | next: state.next + 1}
      refused? -> step(state, result, {:call, m, :send, [tid, msg, :queue, instance]})
      true -> step(state, result, {:call, m, :send, [tid, msg, :auto, instance]})
    end
  end

  # A message the thread already has was sent: sending it again changes nothing, in
  # whatever state the first one is now (running, queued, steered, cancelled, edited).
  defp step(state, _result, {:call, _, :resend, _}), do: state

  defp step(state, _result, {:call, _, :propose, [tid, plan]}),
    do: update(%{state | next: state.next + 1}, tid, &put_in(&1.plans[plan], open_plan()))

  # A message that implements a plan is sent as any other and completes it. One the
  # thread refuses gives back the plan it claimed, also one that claimed it before.
  defp step(state, result, {:call, m, :implement, [tid, msg, mode, instance, pt, plan]}) do
    case implement_refusal(state, tid, msg, pt, plan, instance) do
      nil ->
        state
        |> step(result, {:call, m, :send, [tid, msg, mode, instance]})
        |> update(pt, &put_in(&1.plans[plan], %{status: "completed", by: msg}))
        |> update(
          tid,
          &update_in(&1, [:messages, msg], fn sent -> Map.put(sent, :plan, {pt, plan}) end)
        )
        |> Map.update!(:lost, &Map.delete(&1, {tid, msg}))

      {:error, "Proposed plan" <> _} ->
        %{state | next: state.next + 1}

      _ ->
        %{state | next: state.next + 1}
        |> update(pt, fn thread ->
          if thread.plans[plan].by == msg,
            do: put_in(thread.plans[plan], open_plan()),
            else: thread
        end)
        |> Map.update!(:lost, &Map.delete(&1, {tid, msg}))
    end
  end

  # The send stops once it has claimed the plan: the plan is completed by a message the
  # thread does not have.
  defp step(state, _result, {:call, _, :implement_lost, [tid, msg, pt, plan]}) do
    state = %{state | next: state.next + 1}

    case implement_refusal(state, tid, msg, pt, plan, "codex") do
      {:error, "Proposed plan" <> _} ->
        state

      _ ->
        state
        |> update(pt, &put_in(&1.plans[plan], %{status: "completed", by: msg}))
        |> Map.update!(:lost, &Map.put(&1, {tid, msg}, {pt, plan}))
    end
  end

  # The second message is refused whatever the first's outcome.
  defp step(state, result, {:call, m, :implement_twice, [tid, msg, pt, plan]}),
    do: step(state, result, {:call, m, :implement, [tid, msg, :auto, "codex", pt, plan]})

  defp step(state, _result, {:call, _, :create, [tid]}) do
    if Map.has_key?(state.threads, tid),
      do: state,
      else:
        put_in(state.threads[tid], %{
          status: :live,
          title: "Thread #{tid}",
          instance: "codex",
          mode: "default",
          ran: %{},
          rev: 0,
          runs: [],
          queue: [],
          messages: %{},
          recovery: nil,
          requests: %{},
          plans: %{},
          off: state.off,
          gone: state.gone
        })
  end

  defp step(state, _result, {:call, _, :rename, [tid, title]}) do
    case refusal(state, tid, :rename) do
      nil -> update(state, tid, &%{&1 | title: title})
      _ -> state
    end
  end

  defp step(state, _result, {:call, _, :archive, [tid]}) do
    case refusal(state, tid, :archive) do
      nil -> update(state, tid, &(&1 |> cancel_queue() |> Map.put(:status, :archived)))
      _ -> state
    end
  end

  defp step(state, _result, {:call, _, :unarchive, [tid]}) do
    case refusal(state, tid, :unarchive) do
      nil -> update(state, tid, &%{&1 | status: :live})
      _ -> state
    end
  end

  defp step(state, _result, {:call, _, :delete, [tid]}) do
    case refusal(state, tid, :delete) do
      nil ->
        update(state, tid, fn thread ->
          thread
          |> cancel_queue()
          |> set_runs(&if(&1.status == :running, do: %{&1 | status: :cancelled}, else: &1))
          |> Map.update!(:requests, &cancel_pending/1)
          |> Map.put(:status, :deleted)
        end)

      _ ->
        state
    end
  end

  # An agent's stop ends the turn and holds the queue as a client's does; who asked is
  # the wrapper's to check on the run's interrupt items (`interrupt_by_agent/1`).
  defp step(state, result, {:call, module, :interrupt_by_agent, [tid]}),
    do: step(state, result, {:call, module, :interrupt, [tid]})

  # The store's slow write is not Codex's to answer in: the stop goes as any other.
  defp step(state, result, {:call, module, fun, [tid]})
       when fun in [:interrupt_behind_write, :interrupt_behind_thread_write],
       do: step(state, result, {:call, module, :interrupt, [tid]})

  # A stop Codex could not take before its try's limit, then the user's next, or one
  # whose cut off try stopped the turn: either way the turn stops as at any stop.
  defp step(state, result, {:call, module, :interrupt_past_try, [tid, _how]}),
    do: step(state, result, {:call, module, :interrupt, [tid]})

  # An interrupt that is not the user's Stop holds what is queued until the user resumes
  # it or sends, but for the results of delegated tasks, which go on (hal-c2#3173).
  defp step(state, _result, {:call, _, :interrupt, [tid]}) do
    case refusal(state, tid, :interrupt) do
      nil ->
        # The stop of a limit stop is the user giving up the resume scheduled for it;
        # the stop of a running turn holds the queue.
        update(state, tid, fn thread ->
          thread = if limit_stop(thread), do: %{thread | recovery: nil}, else: thread
          thread = if running(thread), do: hold_sent(thread), else: thread
          thread |> end_running(:interrupted) |> start_next()
        end)

      _ ->
        state
    end
  end

  # Sent while the stop is under way: a steer, restart or promote is refused; any other
  # message queues and resumes the held queue, which starts once the turn has stopped.
  # A message naming an instance the project turned off is refused as any send is. The
  # MC's own message, a delegated result, is not held and leaves the rest held
  # (hal-c2#3173); an agent's automatic one joins the hold (upstream #17885, #34163).
  defp step(state, _result, {:call, _, :send_stopping, [tid, msg, how, instance]}) do
    state = if how == :promote, do: state, else: %{state | next: state.next + 1}
    refused? = how != :notice and send_refusal(state, tid, how, instance) != nil

    update(state, tid, fn thread ->
      thread = hold_sent(thread)

      thread =
        cond do
          refused? ->
            thread

          how == :notice ->
            sent(thread, msg, :notice, instance)

          # Nothing goes into the turn, so the agent's waits as one never meant to.
          how == :agent ->
            thread |> sent(msg, :scheduled, instance) |> hold_sent()

          how == :auto ->
            sent(thread, msg, :queue, instance)

          true ->
            thread
        end

      thread |> end_running(:interrupted) |> start_next()
    end)
  end

  # Sent before the stop and refused by Codex after it: the message waits in the queue
  # the stop holds, which it does not resume.
  defp step(state, _result, {:call, _, :steer_stopped, [tid, msg, instance]}) do
    refused? = send_refusal(state, tid, :auto, instance) != nil

    update(%{state | next: state.next + 1}, tid, fn thread ->
      thread = if refused?, do: thread, else: sent(thread, msg, :steer_queued, instance)
      thread |> hold_sent() |> end_running(:interrupted) |> start_next()
    end)
  end

  # A plugin's stop ends the turn and starts nothing: what was queued is cancelled.
  defp step(state, _result, {:call, _, :stop, [tid, how]}) do
    case state.threads[tid] do
      %{status: status} = thread when status != :deleted ->
        held_up = if how == :with_held_up_task and running(thread), do: tid

        %{state | held_up: held_up}
        |> update(tid, &(&1 |> cancel_queue() |> end_running(:interrupted)))

      _ ->
        %{state | held_up: nil}
    end
  end

  # A stop pinned to a message's run ends only that run's turn: one that ended, or
  # never started, leaves whatever runs now.
  defp step(state, _result, {:call, _, :interrupt_run, [tid, msg]}) do
    cond do
      pinned_running?(state, tid, msg) ->
        update(state, tid, &(&1 |> hold_sent() |> end_running(:interrupted) |> start_next()))

      # Stopping the limit stop's own run gives up the resume scheduled for it.
      pinned_limited?(state, tid, msg) ->
        update(state, tid, &%{&1 | recovery: nil})

      true ->
        state
    end
  end

  defp step(state, _result, {:call, _, :interrupt_unknown, _args}), do: state

  defp step(state, _result, {:call, _, :crash, [tid]}),
    do: update(state, tid, &(&1 |> lose_session() |> start_next()))

  # The provider's stream ending mid-turn fails the run, as its runtime crashing does.
  defp step(state, result, {:call, module, :end_stream, [tid]}),
    do: step(state, result, {:call, module, :crash, [tid]})

  # One ending while the MC shuts down leaves the run; the next boot interrupts it.
  defp step(state, result, {:call, module, :end_stream_leaving, [_tid]}),
    do: step(state, result, {:call, module, :restart, []})

  # The user's Stop settles a run nothing drives as it settles any run, and so does their
  # Force stop of one Codex took the stop of and never ended. It holds the whole
  # queue: nothing starts until they resume it or send.
  defp step(state, _result, {:call, _, fun, [tid]}) when fun in [:stop_undriven, :stop_stalled],
    do: update(state, tid, &(&1 |> hold_queue() |> end_running(:interrupted) |> start_next()))

  defp step(state, _result, {:call, _, :restart, []}) do
    threads =
      Map.new(state.threads, fn {tid, thread} ->
        # Boot recovery opens the threads whose sidebar row shows a run in flight: one
        # running, or a latest run still queued. Their queues wait for the user to
        # resume them; an idle queue elsewhere starts nothing at boot anyway.
        opened? = running(thread) != nil or match?(%{status: :queued}, latest(thread))
        held = if opened?, do: MapSet.new(thread.queue), else: MapSet.new()

        thread =
          set_runs(thread, fn run ->
            cond do
              run.status == :running -> %{run | status: :interrupted}
              MapSet.member?(held, run.msg) -> %{run | held: true}
              true -> run
            end
          end)

        {tid, thread}
      end)

    %{state | threads: threads}
  end

  # What a boot settles goes by the log, whatever the sidebar rows a kill left say.
  defp step(state, result, {:call, module, :restart_killed, []}),
    do: step(state, result, {:call, module, :restart, []})

  # A sidebar row behind its thread changes nothing about the thread.
  defp step(state, _result, {:call, _, :hold_row, [tid]}), do: %{state | row_held: tid}

  # A runtime killed by the stop reads the same as one that stopped.
  defp step(state, result, {:call, module, :restart_stuck, [_tid]}),
    do: step(state, result, {:call, module, :restart, []})

  # The turn had ended; the checkpoint captured at boot completes it.
  defp step(state, result, {:call, module, :restart_capturing, [tid]}) do
    state = update(state, tid, &end_running(&1, :completed))
    step(state, result, {:call, module, :restart, []})
  end

  # The session goes and the next message starts it again; no run changes.
  defp step(state, _result, {:call, _, :release, [_tid]}), do: state

  # The thread's next turn runs on the instance; the turn in progress finishes where it is.
  defp step(state, _result, {:call, _, :switch, [tid, instance]}) do
    if switch_refusal(state.threads[tid], instance),
      do: state,
      else: update(state, tid, &move_to(&1, instance, false))
  end

  # The messages already sent keep the mode they named. A run that is over gives its own
  # up to the pick, which is for what continues it too.
  defp step(state, _result, {:call, _, :switch_mode, [tid, mode]}) do
    update(state, tid, fn thread ->
      over = thread.runs |> Enum.reverse() |> Enum.find(&(&1.status not in [:queued, :cancelled]))
      # A new mode is a change of what the thread runs on, to which a queued message's
      # instance gives way as to any; its mode does not.
      thread = if thread.mode == mode, do: thread, else: moved_on(%{thread | mode: mode}, false)

      if over != nil and over.status != :running,
        do: set_runs(thread, &if(&1.msg == over.msg, do: %{&1 | mode: nil}, else: &1)),
        else: thread
    end)
  end

  defp step(state, _result, {:call, _, :switch_seen, [tid, instance, base]}) do
    if stale?(state.threads[tid], instance, base),
      do: state,
      else: step(state, nil, {:call, __MODULE__, :switch, [tid, instance]})
  end

  # Resume at the reset: armed for the limit stop that is the thread's latest run, and
  # for the agent the thread is on as the choice is made.
  defp step(state, _result, {:call, _, :recover, [tid]}) do
    case limited(state.threads[tid]) do
      %{msg: msg} -> update(state, tid, &%{&1 | recovery: %{msg: msg, instance: &1.instance}})
      nil -> state
    end
  end

  # At the reset, a live thread armed for its current limit stop resumes the queue the
  # stop held, or is sent a continuation (which completes) when it held none. A choice
  # made for one agent waits while the thread is switched to another, and is carried
  # out once it is back on that agent.
  defp step(state, _result, {:call, _, :sweep, []}) do
    threads =
      Map.new(state.threads, fn {tid, thread} ->
        case limited(thread) do
          %{msg: msg}
          when thread.status == :live and
                 thread.recovery == %{msg: msg, instance: thread.instance} ->
            {tid, recovered(thread, msg)}

          _ ->
            {tid, thread}
        end
      end)

    %{state | threads: threads}
  end

  defp step(state, _result, {:call, _, :resume, [tid]}) do
    case refusal(state, tid, :resume) do
      nil ->
        update(state, tid, fn thread ->
          thread
          |> set_runs(&if(&1.msg in thread.queue, do: %{&1 | held: false}, else: &1))
          |> start_next()
        end)

      _ ->
        state
    end
  end

  # Sent now, the queued message starts ahead of the rest, which stay as they were.
  defp step(state, _result, {:call, _, :start_queued, [tid, msg]}) do
    case start_refusal(state, tid, msg) do
      nil ->
        update(state, tid, fn thread ->
          %{thread | queue: List.delete(thread.queue, msg)}
          |> set_runs(&if(&1.msg == msg, do: %{&1 | held: false}, else: &1))
          |> move_to(instance_of(thread, msg), true)
          |> put_in([:messages, msg, :shown], true)
          |> started(msg)
        end)

      _ ->
        state
    end
  end

  defp step(state, _result, {:call, _, :cancel, [tid, msg]}) do
    case refusal(state, tid, :queue) do
      nil ->
        update(state, tid, fn thread ->
          if msg in thread.queue,
            do:
              %{thread | queue: List.delete(thread.queue, msg)}
              |> set_runs(&if(&1.msg == msg, do: %{&1 | status: :cancelled}, else: &1)),
            else: thread
        end)

      _ ->
        state
    end
  end

  defp step(state, _result, {:call, _, :edit, [tid, msg, text]}) do
    case refusal(state, tid, :queue) do
      nil ->
        update(state, tid, fn thread ->
          if msg in thread.queue and not thread.messages[msg].notice,
            do: put_in(thread.messages[msg].text, text),
            else: thread
        end)

      _ ->
        state
    end
  end

  defp step(state, _result, {:call, _, :reorder, [tid, msg, before]}) do
    case refusal(state, tid, :queue) || reorder_refusal(state, tid, msg, before) do
      nil ->
        update(state, tid, fn thread ->
          if msg in thread.queue do
            rest = List.delete(thread.queue, msg)

            queue =
              case Enum.find_index(rest, &(&1 == before)) do
                nil -> rest ++ [msg]
                index -> List.insert_at(rest, index, msg)
              end

            %{thread | queue: queue}
          else
            thread
          end
        end)

      _ ->
        state
    end
  end

  # Codex is asked to take the message, a client tries to archive the thread meanwhile,
  # which is refused as its turn still runs, and then Codex refuses the message: it goes
  # back first in the queue as any refused promote's does.
  defp step(state, _result, {:call, _, :promote, [tid, msg, :archive_asked]}),
    do: update(state, tid, &promoted(&1, msg, :refused))

  defp step(state, _result, {:call, _, :promote, [tid, msg, how]}) do
    case promote_refusal(state, tid, msg) do
      nil -> update(state, tid, &promoted(&1, msg, how))
      _ -> state
    end
  end

  def postcondition(state, {:call, _, fun, args}, {reply, projection}) do
    expected = expected_reply(state, fun, args)
    next = next_state(state, nil, {:call, __MODULE__, fun, args})
    wanted = Map.new(@threads, &{&1, model_projection(next.threads[&1])})

    wanted =
      if fun in [:archive, :unarchive, :delete],
        do: Map.put(wanted, :archived, archived(next)),
        else: wanted

    reply_ok? = reply_matches?(expected, reply)

    unless reply_ok?,
      do: IO.puts("#{fun} #{inspect(args)}: expected #{inspect(expected)}, got #{inspect(reply)}")

    unless projection == wanted,
      do:
        IO.puts(
          "#{fun} #{inspect(args)}: projection\n  #{inspect(projection)}\nmodel\n  #{inspect(wanted)}"
        )

    reply_ok? and projection == wanted
  end

  # --- the model's rules ------------------------------------------------------------

  # The provider plugin is gone (`plugin(:gone)`): nothing starts on any instance
  # (`:provider_gone`). The project turned the instance off: no new message names it,
  # and no turn starts on it, whatever set the turn going (`:provider_off`).
  defp off_refusal(%{gone: true}, _instance), do: {:error, :provider_gone}
  defp off_refusal(%{off: true}, "codex-work"), do: {:error, :provider_off}
  defp off_refusal(_thread, _instance), do: nil

  # The MC's own delivery of a result is recorded whatever the switch says; its run
  # fails to start instead (`started/2`).
  defp send_refusal(state, tid, mode, instance) do
    thread = state.threads[tid]
    target = if mode in [:scheduled, :agent] and thread, do: thread.instance, else: instance

    refusal(state, tid, :send) ||
      if mode != :notice, do: off_refusal(thread, target)
  end

  # A restart naming an ended turn is no restart of the one that runs since, and none at
  # all once another ran after it.
  defp late_refusal(state, tid, mode) do
    if mode == :stale_restart or (mode == :late_restart and running(state.threads[tid]) != nil),
      do: {:error, :not_its_turn}
  end

  defp ended?(thread), do: Enum.any?(thread.runs, &(&1.status in @ended))

  # Whether a run ended before another that ran and ended (one that failed may never have
  # started).
  defp stale_run?(thread) do
    thread.runs
    |> Enum.drop_while(&(&1.status not in @ended))
    |> Enum.drop(1)
    |> Enum.any?(&(&1.status in [:completed, :interrupted]))
  end

  # A switch to the instance the thread is on changes nothing; a disabled instance is
  # refused before the project's own switches are asked.
  defp switch_refusal(%{instance: instance}, instance), do: nil

  defp switch_refusal(_thread, @disabled),
    do: {:error, "The target provider instance is unavailable."}

  defp switch_refusal(thread, instance), do: off_refusal(thread, instance)

  defp instance_of(thread, msg), do: Enum.find(thread.runs, &(&1.msg == msg)).instance

  # The revision a client showed: the thread's, or, once it has moved on, the one before.
  defp seen(threads, tid, stale?) do
    rev = (threads[tid] || %{rev: 0}).rev
    if stale? and rev > 0, do: rev - 1, else: rev
  end

  # A pick made against a revision the thread has moved past, of an instance it is not on.
  defp stale?(thread, instance, base), do: base != thread.rev and instance != thread.instance

  # The thread comes to run on `instance`: its selection revision moves on, and its
  # queued messages give way, all but the MC's own (which take the thread's instance as
  # they start) and, when the change is a queued message's own instance taken as it
  # starts (`taken?`), those still picked (`Selection.stamp/2`).
  defp move_to(%{instance: instance} = thread, instance, _taken?), do: thread

  defp move_to(thread, instance, taken?), do: moved_on(%{thread | instance: instance}, taken?)

  defp moved_on(%{instance: instance} = thread, taken?) do
    %{thread | rev: thread.rev + 1}
    |> set_runs(fn run ->
      notice? = match?(%{notice: true}, thread.messages[run.msg])
      kept? = taken? and Map.get(run, :picked, true)

      if run.status == :queued and not notice? and not kept?,
        do: Map.merge(run, %{instance: instance, picked: false}),
        else: run
    end)
  end

  # Why the thread refuses the command, or nil.
  defp refusal(state, tid, command) do
    case state.threads[tid] do
      nil when command == :interrupt ->
        {:error, "no running turn"}

      nil ->
        {:error, "unknown thread #{tid}"}

      %{status: :deleted} when command == :interrupt ->
        {:error, "no running turn"}

      %{status: :deleted} when command == :delete ->
        nil

      %{status: :deleted} ->
        {:error, "Thread #{tid} is deleted."}

      %{status: :archived, title: title} when command == :archive ->
        {:error, "#{title} is already archived."}

      %{status: status, title: title} when command == :unarchive and status != :archived ->
        {:error, "#{title} is not archived."}

      # Stopping a thread on a limit stop gives up its resume instead of stopping a turn.
      thread when command == :interrupt ->
        if running(thread) || limit_stop(thread), do: nil, else: {:error, "no running turn"}

      %{status: :archived} when command == :resume ->
        {:error, "Thread #{tid} is not active."}

      thread when command == :archive ->
        archive_refusal(thread)

      _ ->
        nil
    end
  end

  # Archiving leaves the turn to the user: a thread whose provider waits on a question
  # or still runs a turn is not archived.
  defp archive_refusal(%{title: title} = thread) do
    cond do
      Enum.any?(Map.values(thread.requests), &(&1.kind == :live and &1.status == "pending")) ->
        {:error,
         "#{title} is waiting on an approval or question. " <>
           "Answer it or stop the thread before archiving."}

      running(thread) ->
        {:error, "#{title} is still running. Stop it before archiving."}

      true ->
        nil
    end
  end

  # A queued message is sent now only on a live thread with no turn running.
  defp start_refusal(state, tid, msg) do
    thread = state.threads[tid]

    cond do
      refused = refusal(state, tid, :resume) -> refused
      own = agents_own(state, tid, msg) -> own
      msg not in thread.queue -> {:error, :not_queued}
      running(thread) -> {:error, :another_turn}
      true -> nil
    end
  end

  defp promote_refusal(state, tid, msg) do
    case state.threads[tid] do
      nil ->
        {:error, "unknown thread #{tid}"}

      %{status: :live} = thread ->
        if msg in thread.queue,
          do: agents_own(state, tid, msg) || off_refusal(thread, instance_of(thread, msg)),
          else: {:error, :not_queued}

      _ ->
        {:error, "Thread #{tid} is not active."}
    end
  end

  # A queued message of the MC's own is refused an edit and a promotion.
  defp agents_own(state, tid, msg) do
    case state.threads[tid] do
      %{queue: queue, messages: %{^msg => %{notice: true}}} ->
        if msg in queue, do: {:error, :agents_own}

      _ ->
        nil
    end
  end

  # The agent's queued result is not the user's to move, nor to move a message ahead of.
  defp reorder_refusal(state, tid, msg, before) do
    thread = state.threads[tid]

    cond do
      agents_own(state, tid, msg) -> {:error, :agents_own}
      passes_result?(thread, msg, before) -> {:error, :ahead_of_result}
      true -> nil
    end
  end

  defp expected_reply(_state, :plugin, _args), do: :ok

  defp expected_reply(state, :create, [tid]),
    do: if(state.threads[tid], do: {:error, "Thread #{tid} already exists."}, else: :ok)

  defp expected_reply(state, :steer_compacting, [tid, _msg, instance]),
    do: send_refusal(state, tid, :queue, instance) || :ok

  defp expected_reply(state, :send, [tid, _msg, mode, instance]),
    do: send_refusal(state, tid, mode, instance) || late_refusal(state, tid, mode) || :ok

  defp expected_reply(state, :send_unreadable, [tid, _msg, instance]),
    do: send_refusal(state, tid, :queue, instance) || :ok

  defp expected_reply(state, :steer_twice, [tid, _msg, instance, how]) do
    cond do
      refused = send_refusal(state, tid, :auto, instance) -> refused
      how == :refused -> :ok
      steer_refused?(state, tid, instance, how) -> {:error, :steer_refused}
      true -> :ok
    end
  end

  defp expected_reply(state, :steer_unnamed, [tid, _msg, instance, _target]),
    do: send_refusal(state, tid, :auto, instance) || {:error, :unnamed}

  defp expected_reply(state, :rename, [tid, _]), do: refusal(state, tid, :rename) || :ok

  defp expected_reply(state, :switch, [tid, instance]),
    do: switch_refusal(state.threads[tid], instance) || :ok

  defp expected_reply(state, :switch_seen, [tid, instance, base]),
    do:
      if(stale?(state.threads[tid], instance, base),
        do: {:error, :stale},
        else: expected_reply(state, :switch, [tid, instance])
      )

  defp expected_reply(state, fun, [tid])
       when fun in [:archive, :unarchive, :delete, :interrupt],
       do: refusal(state, tid, fun) || :ok

  defp expected_reply(state, fun, [tid])
       when fun in [
              :interrupt_by_agent,
              :interrupt_behind_write,
              :interrupt_behind_thread_write,
              :stop_stalled
            ],
       do: refusal(state, tid, :interrupt) || :ok

  defp expected_reply(state, :interrupt_past_try, [tid, _how]),
    do: refusal(state, tid, :interrupt) || :ok

  defp expected_reply(state, :stop, [tid, _]),
    do: if(state.threads[tid], do: :ok, else: {:error, "unknown thread #{tid}"})

  defp expected_reply(state, :edit, [tid, msg, _]),
    do: refusal(state, tid, :queue) || agents_own(state, tid, msg) || :ok

  defp expected_reply(state, :resume, [tid]), do: refusal(state, tid, :resume) || :ok

  defp expected_reply(state, :cancel, [tid | _]), do: refusal(state, tid, :queue) || :ok

  defp expected_reply(state, :start_queued, [tid, msg]), do: start_refusal(state, tid, msg) || :ok

  defp expected_reply(state, :reorder, [tid, msg, before]),
    do: refusal(state, tid, :queue) || reorder_refusal(state, tid, msg, before) || :ok

  defp expected_reply(state, :promote, [tid, _msg, :archive_asked]),
    do: {refusal(state, tid, :archive), :ok}

  defp expected_reply(state, :promote, [tid, msg, _how]),
    do: promote_refusal(state, tid, msg) || :ok

  defp expected_reply(state, :recover, [tid]),
    do:
      if(limited(state.threads[tid]),
        do: :ok,
        else: {:error, "The provider limit changed before recovery could be configured."}
      )

  defp expected_reply(_state, :resend, _args), do: :ok

  defp expected_reply(state, :implement, [tid, msg, _, instance, pt, plan]),
    do: implement_refusal(state, tid, msg, pt, plan, instance) || :ok

  defp expected_reply(state, :implement_twice, [tid, msg, pt, plan]),
    do: implement_refusal(state, tid, msg, pt, plan, "codex") || :ok

  defp expected_reply(state, :implement_lost, [tid, msg, pt, plan]) do
    case implement_refusal(state, tid, msg, pt, plan, "codex") do
      {:error, "Proposed plan" <> _} = refused -> refused
      _ -> :lost
    end
  end

  # A stop for the latest run, which completed as the stop arrived, counts as
  # done: the provider had nothing active to stop (commands.feature).
  defp expected_reply(state, :interrupt_run, [tid, msg]) do
    cond do
      pinned_running?(state, tid, msg) or pinned_completed?(state, tid, msg) or
          pinned_limited?(state, tid, msg) ->
        :ok

      # A failed run is refused as not interruptible: it has nothing left to stop.
      pinned_failed?(state, tid, msg) ->
        {:error, "This run is not interruptible: it has already failed."}

      true ->
        {:error, "no running turn"}
    end
  end

  defp expected_reply(_state, :interrupt_unknown, _args), do: {:error, "no running turn"}

  defp expected_reply(state, :send_stopping, [tid, msg, how, instance]) do
    off = how not in [:promote, :notice] && send_refusal(state, tid, how, instance)

    cond do
      off -> off
      how in [:auto, :notice, :agent] -> :ok
      how == :promote and agents_own(state, tid, msg) -> {:error, :agents_own}
      true -> {:error, :stopping}
    end
  end

  defp expected_reply(state, :steer_stopped, [tid, _msg, instance]),
    do: send_refusal(state, tid, :auto, instance) || :ok

  defp expected_reply(state, :release, [tid]),
    do: if(running(state.threads[tid]), do: {:error, :busy}, else: :ok)

  # Answers are refused before they reach a provider when the request cannot be
  # resumed, which says why, or the answers are not text; a closed question refuses the
  # rest, except an answer by message sent again. A file that was never uploaded refuses
  # the answer, and leaves the question as it was.
  defp expected_reply(state, :answer, [tid, rid, how]) do
    request = state.threads[tid].requests[rid]

    cond do
      request[:with_session] ->
        {:error, "Provider session failed before this runtime request was resolved."}

      request.status == "expired" ->
        {:error, "The server restarted before this runtime request was resolved."}

      how in [:with_file, :lost_file] and request.kind != :message and
          request.status != "pending" ->
        {:error, "This question is no longer pending."}

      how == :lost_file and request.status == "pending" ->
        {:error,
         "Attachment 'a.txt' was not uploaded." <>
           if(request.kind == :message, do: "", else: " Attach it again.")}

      how == :number ->
        {:error, "Each answer must be text or a list of chosen options."}

      request.status == "pending" and request.kind == :message ->
        off_refusal(state.threads[tid], state.threads[tid].instance) || :ok

      request.status == "pending" ->
        :ok

      request.kind == :message and request.status == "resolved" ->
        :ok

      request.kind == :message ->
        {:error, "This question has already been answered."}

      true ->
        {:error, :closed}
    end
  end

  defp expected_reply(state, :dismiss, [tid, rid]) do
    if state.threads[tid].requests[rid].status == "pending",
      do: :ok,
      else: {:error, "This question has already been answered."}
  end

  defp expected_reply(_state, _fun, _args), do: :ok

  defp reply_matches?({:error, :stale}, {:error, refusal}),
    do: match?(%{"code" => "selection-stale"}, refusal)

  defp reply_matches?({:error, :not_queued}, {:error, message}),
    do: message =~ ~r/^Queued run \S+ is not queued\.$/

  defp reply_matches?({:error, :another_turn}, {:error, message}),
    do: message =~ "Another turn started first, so the message stays queued."

  defp reply_matches?({:error, :agents_own}, {:error, message}),
    do: message =~ ~r/^Automatic completion deliveries cannot be/

  defp reply_matches?({:error, :ahead_of_result}, {:error, message}),
    do: message == "Queued messages cannot be reordered ahead of automatic completion delivery."

  defp reply_matches?({:error, :steer_refused}, {:error, message}),
    do: message =~ "did not take the message into its running turn (turn moved on)"

  defp reply_matches?({:error, :not_its_turn}, {:error, message}),
    do: message == "Codex cannot deliver a message that way right now."

  defp reply_matches?({:error, :stopping}, {:error, message}),
    do: message =~ "is being stopped and cannot be steered into"

  # The provider's runtime refuses a question it no longer waits on.
  defp reply_matches?({:error, :closed}, {:error, message}),
    do: is_binary(message) and message =~ "no pending request"

  defp reply_matches?({:error, :provider_off}, {:error, message}),
    do:
      message ==
        "Codex is turned off for this project. Turn it on in the project's provider settings or pick another provider."

  defp reply_matches?({:error, :unnamed}, {:error, message}),
    do: message == "A steer meant only for its run must name the run."

  defp reply_matches?(expected, reply), do: expected == reply

  # An answer by message goes to the agent as the user's message: into the running
  # turn, or as the thread's next one.
  defp answered(state, tid, rid, kind, how) do
    update(state, tid, fn thread ->
      thread = put_in(thread.requests[rid].status, "resolved")

      if kind == :message do
        id = answer_id(thread.requests[rid], rid)
        mode = if running(thread), do: :auto, else: :queue

        thread
        |> sent(id, mode, thread.instance)
        |> put_in([:messages, id, :text], answer_text(rid, how))
      else
        thread
      end
    end)
  end

  defp update(state, tid, fun), do: update_in(state.threads[tid], fun)

  defp open_plan, do: %{status: "active", by: nil}

  # The plan is checked before the message is sent; a message refused gives it back.
  defp implement_refusal(state, tid, msg, pt, plan, instance) do
    claimed = state.threads[pt].plans[plan]

    if claimed.status == "active" or claimed.by == msg,
      do: send_refusal(state, tid, :queue, instance),
      else: {:error, "Proposed plan #{plan} is not active."}
  end

  defp expire_requests(state) do
    threads =
      Map.new(state.threads, fn {tid, thread} ->
        requests =
          Map.new(thread.requests, fn
            {rid, %{kind: :live, status: "pending"} = r} ->
              {rid, Map.merge(r, %{kind: :message, restarted: true})}

            other ->
              other
          end)

        {tid, %{thread | requests: requests}}
      end)

    %{state | threads: threads}
  end

  # The questions a message the user wrote closes as the agent gets it (its run starts,
  # or the running turn takes it): those still open for a message and asked before it
  # was written; the user did not see a later one. One the message answers is resolved
  # already (`answered/4`). The MC's own message and scheduled messages close none.
  defp close_written_over(thread, msg) do
    if thread.messages[msg].notice or thread.messages[msg].scheduled,
      do: thread,
      else: close_asked_before(thread, msg)
  end

  # A steer is written and taken in one step, after every question asked.
  defp close_written_over(thread), do: close_asked_before(thread, nil)

  defp close_asked_before(thread, msg) do
    requests =
      Map.new(thread.requests, fn
        {rid, %{kind: :message, status: "pending", seen: seen} = r} ->
          if MapSet.member?(seen, msg), do: {rid, r}, else: {rid, %{r | status: "cancelled"}}

        other ->
          other
      end)

    %{thread | requests: requests}
  end

  # A deleted thread's questions are all closed, those answered by message too.
  defp cancel_pending(requests),
    do:
      Map.new(requests, fn
        {rid, %{status: "pending"} = r} -> {rid, %{r | status: "cancelled"}}
        other -> other
      end)

  # A question the provider waited on is cancelled when the turn it was asked in ends.
  defp close_requests(state) do
    threads =
      Map.new(state.threads, fn {tid, thread} ->
        ran = Map.new(thread.runs, &{&1.msg, &1.status})

        requests =
          Map.new(thread.requests, fn
            {rid, %{kind: :live, status: "pending", run: msg} = r} ->
              if ran[msg] == :running, do: {rid, r}, else: {rid, %{r | status: "cancelled"}}

            other ->
              other
          end)

        {tid, %{thread | requests: requests}}
      end)

    %{state | threads: threads}
  end

  # The message an answer by message is sent as, and its text: the question, then the
  # answer. The question says "wait", so a turn the answer starts runs on.
  defp answer_id(%{restarted: true}, rid), do: "async-answer:runtime-request:codex:" <> rid
  defp answer_id(_request, rid), do: "async-answer:runtime-request:codex:async:" <> rid

  defp answer_text(rid, :with_context),
    do: answer_text(rid, :full) <> " [it](hal-c2-context://v1/preview-annotation/a1)"

  defp answer_text(rid, :with_file), do: answer_text(rid, :full) <> "\nAttached: a.txt"

  defp answer_text(rid, _how), do: "wait #{rid}\nRed"

  defp set_runs(thread, fun), do: %{thread | runs: Enum.map(thread.runs, fun)}

  defp running(thread), do: Enum.find(thread.runs, &(&1.status == :running))

  defp pinned_running?(state, tid, msg),
    do:
      refusal(state, tid, :interrupt) == nil and
        match?(%{msg: ^msg}, running(state.threads[tid]))

  # The thread's latest run is this message's limit stop.
  defp pinned_limited?(state, tid, msg) do
    thread = state.threads[tid]
    thread != nil and thread.status != :deleted and match?(%{msg: ^msg}, limit_stop(thread))
  end

  # The message's first run, the one a stop pinned to it names, failed.
  defp pinned_failed?(state, tid, msg) do
    thread = state.threads[tid]

    thread != nil and thread.status != :deleted and
      match?(%{status: :failed}, Enum.find(thread.runs, &(&1.msg == msg)))
  end

  defp pinned_completed?(state, tid, msg) do
    thread = state.threads[tid]
    last = thread && List.last(thread.runs)

    thread != nil and thread.status != :deleted and last != nil and
      last.status == :completed and last.msg == msg
  end

  # This steer reaches a running turn on its instance, and Codex refuses it there.
  defp steer_refused?(state, tid, instance, how) do
    thread = state.threads[tid]

    how in [:refused, :refused_steer] and send_refusal(state, tid, :auto, instance) == nil and
      match?(%{instance: ^instance}, thread && running(thread))
  end

  # A promote of this queued message asks the running turn's provider to take it.
  defp steers?(thread, msg) do
    run = running(thread)

    run != nil and not thread.messages[msg].notice and
      Enum.find(thread.runs, &(&1.msg == msg)).instance == run.instance
  end

  # The running turn is interrupted for `msg`, which it names (`steeredByRunId`).
  defp steered_by(thread, msg),
    do: set_runs(thread, &if(&1.status == :running, do: Map.put(&1, :by, msg), else: &1))

  defp end_running(thread, status),
    do: set_runs(thread, &if(&1.status == :running, do: %{&1 | status: status}, else: &1))

  # The running turn fails with its provider's session, and a question the provider
  # waited on expires with it (`TurnWriter.close_requests/3`).
  defp lose_session(thread) do
    run = running(thread)

    requests =
      Map.new(thread.requests, fn
        {rid, %{kind: :live, status: "pending"} = request} when request.run == run.msg ->
          {rid, Map.merge(request, %{status: "expired", with_session: true})}

        other ->
          other
      end)

    end_running(%{thread | requests: requests}, :failed)
  end

  defp cancel_queue(thread) do
    queued = MapSet.new(thread.queue)

    %{thread | queue: []}
    |> set_runs(&if(MapSet.member?(queued, &1.msg), do: %{&1 | status: :cancelled}, else: &1))
  end

  # The thread's first queued message that is not held starts, when nothing runs. An
  # archived thread starts nothing from its queue until it is unarchived.
  defp start_next(thread) do
    thread = if running(thread) == nil, do: release_unattended(thread), else: thread
    held = for run <- thread.runs, run.held, into: MapSet.new(), do: run.msg

    with :live <- thread.status,
         nil <- running(thread),
         next when next != nil <- Enum.find(thread.queue, &(not MapSet.member?(held, &1))) do
      # The MC's own message runs on the thread's instance as it starts, which a switch
      # since it was queued may have changed; anything else takes the thread over.
      thread =
        if thread.messages[next].notice,
          do:
            set_runs(thread, &if(&1.msg == next, do: %{&1 | instance: thread.instance}, else: &1)),
          else: thread

      %{thread | queue: List.delete(thread.queue, next)}
      |> move_to(Enum.find(thread.runs, &(&1.msg == next)).instance, true)
      |> put_in([:messages, next, :shown], true)
      |> started(next)
    else
      _ -> thread
    end
  end

  # Once the thread's newest run has completed, the MC's own messages and bound scheduled
  # runs held in the queue go on; the user's stay held (upstream #27221).
  defp release_unattended(thread) do
    newest = thread.runs |> Enum.reverse() |> Enum.find(&(&1.status not in [:queued, :cancelled]))

    if match?(%{status: :completed}, newest) do
      limited = waits_for_limit(thread, newest.instance)

      set_runs(
        thread,
        &if(
          &1.msg in (thread.queue -- limited) and
            (thread.messages[&1.msg].notice or thread.messages[&1.msg].scheduled),
          do: %{&1 | held: false},
          else: &1
        )
      )
    else
      thread
    end
  end

  # The held messages for an instance whose newest run ended on its usage limit, while
  # the thread goes on with another: they wait for the user (upstream #22425). The MC's
  # own messages run wherever the thread is, so no limit holds them.
  defp waits_for_limit(thread, next) do
    for %{held: true, msg: msg, instance: instance} <- thread.runs,
        msg in thread.queue,
        not thread.messages[msg].notice,
        instance != next,
        stopped = Enum.find(Enum.reverse(thread.runs), &started_on?(&1, instance)),
        stopped.status == :failed and limit_text?(thread.messages[stopped.msg].text),
        do: msg
  end

  # A run on an instance turned off never started there.
  defp started_on?(run, instance),
    do:
      run.instance == instance and run.status not in [:queued, :cancelled] and
        not is_map_key(run, :off)

  # A message's run starts and runs, or, for a "usage limit" message, fails at once and
  # holds every queued message for the user.
  # A run on an instance the project turned off fails as it starts, and the queue goes on.
  defp started(thread, msg) do
    thread = in_start_order(thread, msg)
    off = off_refusal(thread, instance_of(thread, msg))
    thread = begun(thread, msg)
    thread = if off, do: thread, else: thread |> close_written_over(msg) |> told(msg)

    cond do
      off ->
        thread
        |> set_runs(
          &if(&1.msg == msg, do: Map.merge(&1, %{status: :failed, off: true}), else: &1)
        )
        |> start_next()

      limit_text?(thread.messages[msg].text) ->
        thread
        |> set_runs(fn run ->
          cond do
            run.msg == msg -> %{run | status: :failed}
            run.msg in thread.queue -> %{run | held: true}
            true -> run
          end
        end)

      true ->
        set_runs(thread, &if(&1.msg == msg, do: %{&1 | status: :running}, else: &1))
    end
  end

  # A run whose message named no mode keeps the thread's as it began.
  defp begun(thread, msg),
    do: set_runs(thread, &if(&1.msg == msg, do: %{&1 | mode: &1.mode || thread.mode}, else: &1))

  # Codex is told the mode the run began in.
  defp told(thread, msg),
    do: put_in(thread.ran[msg], Enum.find(thread.runs, &(&1.msg == msg)).mode)

  defp limit_text?(text), do: String.starts_with?(text, "usage limit")

  # Runs are numbered in the order they start: the starting run takes the ordinal after
  # every run that left the queue (started, or cancelled while queued), and the runs
  # still queued move up behind it in queue order.
  defp in_start_order(thread, msg) do
    {[run], others} = Enum.split_with(thread.runs, &(&1.msg == msg))
    {waiting, left} = Enum.split_with(others, &(&1.status == :queued))
    position = thread.queue |> Enum.with_index() |> Map.new()
    waiting = Enum.sort_by(waiting, &Map.get(position, &1.msg))
    %{thread | runs: left ++ [run] ++ waiting}
  end

  # The thread's latest run, passing over runs held for the user that never started
  # (still queued, or cancelled while held).
  defp latest(thread),
    do:
      thread.runs
      |> Enum.reverse()
      |> Enum.find(&(not &1.held or &1.status not in [:queued, :cancelled]))

  # The thread's latest run when it is a limit stop it can resume from, else nil. A
  # question still waiting on the user, one answered by message too, keeps the thread
  # from resuming at the reset.
  defp limited(nil), do: nil

  defp limited(thread) do
    if not Enum.any?(Map.values(thread.requests), &(&1.status == "pending")),
      do: limit_stop(thread)
  end

  # The thread's latest run when it is a limit stop, whatever waits on the user: what a
  # stop gives up the resume of.
  defp limit_stop(nil), do: nil

  defp limit_stop(thread) do
    case latest(thread) do
      %{status: :failed, msg: msg} = run when not is_map_key(run, :off) ->
        if limit_text?(thread.messages[msg].text), do: run

      _ ->
        nil
    end
  end

  # The recovery at the reset: the held queue resumes, or a continuation runs to its end.
  # The run the resumed queue starts continues the stop (`continues`), as the
  # continuation's message does. A continuation the thread's instance cannot take,
  # turned off meanwhile, is refused.
  defp recovered(thread, msg) do
    cond do
      Enum.any?(thread.runs, &(&1.msg in thread.queue and &1.held)) ->
        [next | _] = thread.queue

        thread
        |> set_runs(&if(&1.msg in thread.queue, do: %{&1 | held: false}, else: &1))
        |> set_runs(&if(&1.msg == next, do: Map.put(&1, :continues, msg), else: &1))
        |> start_next()

      off_refusal(thread, thread.instance) ->
        thread

      true ->
        continued(thread, msg)
    end
  end

  defp continued(thread, msg) do
    resume = "resume:#{msg}"
    # In the mode the stopped run kept, or the thread's if the user picked one since.
    mode = Enum.find(thread.runs, &(&1.msg == msg)).mode || thread.mode
    run = %{msg: resume, status: :completed, held: false, instance: thread.instance, mode: mode}

    message = %{
      text: "Continue where you left off.",
      run: resume,
      shown: true,
      notice: false,
      scheduled: false
    }

    %{thread | runs: thread.runs ++ [run]}
    |> in_start_order(resume)
    |> put_in([:messages, resume], message)
  end

  defp sent(thread, msg, mode, instance) do
    active = running(thread)
    text = if mode == :limit, do: "usage limit #{msg}", else: "wait #{msg}"

    message = %{
      text: text,
      run: msg,
      shown: false,
      notice: mode == :notice,
      scheduled: mode in [:scheduled, :agent],
      # Whether the MC or an agent wrote it. A bound scheduled task's prompt is the user's.
      ours: mode in [:notice, :agent]
    }

    # The MC's own message, a bound scheduled run and another agent's send name no
    # instance: each takes the thread's, and a queued one but the MC's keeps following switches (`picked: false`,
    # upstream #18467 / #34149).
    instance = if mode in [:notice, :scheduled, :agent], do: thread.instance, else: instance

    run = %{
      msg: msg,
      status: :queued,
      held: false,
      instance: instance,
      mode: if(names_mode?(msg, mode), do: thread.mode),
      picked: mode not in [:scheduled, :agent]
    }

    # A message the user sends resumes a held queue; a restart, or the agent's own
    # result (`:notice`), does not, nor does a steer queued behind a compaction
    # (`:steer_queued`). A steer into the running turn starts no run.
    by_user? = mode in [:queue, :limit, :auto]

    cond do
      active == nil ->
        thread = if by_user?, do: release_queue(thread, instance), else: thread

        thread
        |> move_to(instance, false)
        |> Map.update!(:runs, &(&1 ++ [run]))
        |> put_in([:messages, msg], %{message | shown: true})
        |> started(msg)

      mode in [:auto, :agent] and active.instance == instance ->
        # The fake ends a turn it is steered into. Only the user writing answers what the
        # user was asked by message.
        thread = if mode == :auto, do: close_written_over(thread), else: thread

        thread
        |> put_in([:messages, msg], %{message | run: active.msg, shown: true})
        |> end_running(:completed)
        |> start_next()

      mode == :restart ->
        %{thread | runs: thread.runs ++ [run], queue: enqueue(thread, msg, mode)}
        |> put_in([:messages, msg], message)
        |> steered_by(msg)
        |> end_running(:interrupted)
        |> start_next()

      true ->
        thread = if by_user?, do: release_queue(thread, instance), else: thread

        %{thread | runs: thread.runs ++ [run], queue: enqueue(thread, msg, mode)}
        |> put_in([:messages, msg], message)
    end
  end

  # Only what a client sends names a mode; an answer is sent by the MC.
  defp names_mode?("async-answer:" <> _, _mode), do: false
  defp names_mode?(_msg, mode), do: mode not in [:notice, :scheduled, :agent]

  defp hold_queue(thread),
    do: set_runs(thread, &if(&1.msg in thread.queue, do: %{&1 | held: true}, else: &1))

  # A message sent to `instance` resumes the queue, but for what waits for another
  # instance's limit.
  defp release_queue(thread, instance) do
    released = thread.queue -- waits_for_limit(thread, instance)
    set_runs(thread, &if(&1.msg in released, do: %{&1 | held: false}, else: &1))
  end

  # All the queue but the results of delegated tasks.
  defp hold_sent(thread) do
    set_runs(
      thread,
      &if(&1.msg in thread.queue and not thread.messages[&1.msg].notice,
        do: %{&1 | held: true},
        else: &1
      )
    )
  end

  defp held_queue?(thread),
    do: Enum.any?(thread.runs, &(&1.held and &1.msg in thread.queue))

  # Whether moving queued `msg` before `before` (last when `before` is not queued) puts it
  # ahead of an agent's result that was ahead of it.
  defp passes_result?(thread, msg, before) do
    results_ahead = fn queue ->
      queue |> Enum.take_while(&(&1 != msg)) |> Enum.filter(&thread.messages[&1].notice)
    end

    rest = List.delete(thread.queue, msg)

    moved =
      case Enum.find_index(rest, &(&1 == before)) do
        nil -> rest ++ [msg]
        index -> List.insert_at(rest, index, msg)
      end

    msg in thread.queue and results_ahead.(thread.queue) -- results_ahead.(moved) != []
  end

  # Where a newly queued message goes: last, the agent's results too, so the queue runs in
  # the order it was asked (upstream #34620). A restart goes first (`first/2`).
  defp enqueue(thread, msg, :restart), do: first(%{thread | queue: thread.queue ++ [msg]}, msg)
  defp enqueue(thread, msg, _mode), do: thread.queue ++ [msg]

  # A message put first in the queue goes behind only the agent's results at its head.
  defp first(thread, msg) do
    {results, rest} =
      thread.queue |> List.delete(msg) |> Enum.split_while(&thread.messages[&1].notice)

    results ++ [msg | rest]
  end

  # A queued message steers the running turn, or goes first in the queue when no turn
  # runs. One for another instance, or one the provider refuses to take, interrupts the
  # running turn and goes first, held or not: the rest of a held queue stays held.
  defp promoted(thread, msg, how) do
    instance = Enum.find(thread.runs, &(&1.msg == msg)).instance

    case running(thread) do
      nil ->
        %{thread | queue: first(thread, msg)}

      # A turn that compacts cannot take it: Send now stops the compaction (upstream #25837).
      %{instance: other} when other != instance or how in [:refused, :compacting] ->
        %{thread | queue: first(thread, msg)}
        |> set_runs(&if(&1.msg == msg, do: %{&1 | held: false}, else: &1))
        |> steered_by(msg)
        |> end_running(:interrupted)
        |> start_next()

      active ->
        %{thread | queue: List.delete(thread.queue, msg)}
        |> close_written_over(msg)
        |> set_runs(&if(&1.msg == msg, do: %{&1 | status: :cancelled}, else: &1))
        |> update_in([:messages, msg], &%{&1 | run: active.msg, shown: true})
        |> end_running(:completed)
        |> start_next()
    end
  end

  defp archived(state),
    do: for({tid, %{status: :archived}} <- state.threads, do: tid) |> Enum.sort()

  defp model_projection(nil), do: nil

  defp model_projection(thread) do
    %{
      status: thread.status,
      title: thread.title,
      instance: thread.instance,
      rev: thread.rev,
      runs:
        for(
          run <- thread.runs,
          do:
            {run.msg, Atom.to_string(run.status), run.held, run.instance, Map.get(run, :by),
             Map.get(run, :continues), run.mode}
        ),
      mode: thread.mode,
      ran: thread.ran,
      queue: thread.queue,
      foreign: [],
      marks: [],
      messages:
        Map.new(thread.messages, fn {id, m} ->
          shown = if m.shown, do: {m.run, if(m.notice, do: "notification", else: "user_message")}
          {id, {m.text, m.run, shown}}
        end),
      steered: for({id, m} <- thread.messages, m.run != id, do: m.text) |> Enum.sort(),
      requests: Map.new(thread.requests, fn {rid, r} -> {rid, r.status} end),
      plans: thread.plans
    }
  end

  # --- commands ---------------------------------------------------------------------

  # Every thread is a plugin's, so that it can be stopped; a client creating one that
  # exists gets the same answer whoever started it.
  def create(tid) do
    fields = %{
      "threadId" => tid,
      "projectId" => "project-1",
      "title" => "Thread #{tid}",
      "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
      "runtimeMode" => "full-access",
      "interactionMode" => "default"
    }

    if StreamState.get(current(tid), "thread")[tid] do
      reply(Orchestration.dispatch(Map.put(fields, "type", "thread.create")), [])
    else
      fields
      |> Map.put("workspaceStrategy", %{
        "type" => "existing_worktree",
        "worktreePath" => Process.get(:work)
      })
      |> Orchestration.launch_thread(plugin: mark(tid))
      |> reply([])
    end
  end

  defp mark(@unattended), do: %{"id" => @plugin, "unattended" => "Go on without."}
  defp mark(_tid), do: %{"id" => @plugin}

  def send(tid, msg, mode, instance),
    do: deliver(tid, message(tid, msg, mode, instance), mode, instance)

  # A message queued as the thread's running turn ends on its own, before the queue
  # behind the turn advanced: the advance (`TurnWriter` starts it off the runtime's
  # process) is held until the send has been decided.
  def send_racing(tid, msg, instance) do
    test = self()
    {:ok, gate} = Agent.start_link(fn -> {:closed, []} end)
    # Deep enough to find `start_next/1` under the stream read (`hold_advance/5`).
    depth = :erlang.system_flag(:backtrace_depth, 64)
    Application.put_env(:hal_c2, :streams_hook, {__MODULE__, :hold_advance, [tid, test, gate]})
    ending = active_runs(tid)

    result =
      try do
        [{pid, _}] = Registry.lookup(HalC2.Codex.Registry, tid)
        runtime = :sys.get_state(pid)
        turn = %{"id" => runtime.turn.native_turn_id, "status" => "completed"}
        send(pid, {:json_rpc, runtime.conn, {:notification, "turn/completed", %{"turn" => turn}}})

        receive do
          {:advance_held, ^tid} -> :ok
        after
          @wait_ms -> raise("#{tid}'s queue never advanced after its turn completed")
        end

        Orchestration.dispatch(message(tid, msg, :queue, instance))
      after
        Application.delete_env(:hal_c2, :streams_hook)
        :erlang.system_flag(:backtrace_depth, depth)

        for held <- Agent.get_and_update(gate, fn {_, held} -> {held, {:open, []}} end),
            do: send(held, :go)

        Agent.stop(gate)
      end

    reply(result, ending)
  end

  # A `:streams_hook`: holds the thread's queue advance (`Orchestration.start_next/1`)
  # at its first read of the thread until `send_racing/3` lets it go.
  def hold_advance(tid, test, gate, :ensured, tid) do
    me = self()
    {:current_stacktrace, stack} = Process.info(me, :current_stacktrace)

    if me != test and Enum.any?(stack, &match?({Orchestration, :start_next, 1, _}, &1)) and
         Agent.get_and_update(gate, fn
           {:open, held} -> {false, {:open, held}}
           {:closed, held} -> {true, {:closed, [me | held]}}
         end) do
      send(test, {:advance_held, tid})

      receive do
        :go -> :ok
      after
        @wait_ms -> raise("#{tid}'s held queue advance was never let go")
      end
    end

    :ok
  end

  def hold_advance(_tid, _test, _gate, _stage, _stream), do: :ok

  # A message whose turn waits for its workspace, as a launch into a worktree leaves it,
  # steered before its workspace is ready; then the workspace is ready.
  def steer_preparing(tid, msg) do
    instance = StreamState.get(current(tid), "thread")[tid]["modelSelection"]["instanceId"]
    run_id = prepared(tid, msg, instance)

    result =
      Orchestration.dispatch(%{
        message(tid, msg <> "-steer", :auto, instance)
        | "deliveryIntent" => "steer",
          "dispatchMode" => %{"type" => "steer_active"}
      })

    Orchestration.release_prepared(tid, run_id)
    reply(result, [run_id])
  end

  # Commits message `msg`'s run as preparing its workspace, as a launch's deferred start
  # does; returns the run's id.
  defp prepared(tid, msg, instance) do
    alias HalC2.Orchestration.Entities
    mode = thread_mode(tid)

    {:ok, run_id} =
      HalC2.Streams.transact(tid, :thread, fn state ->
        at = Entities.now()
        run_id = Entities.new_id("run")
        selection = %{"instanceId" => instance, "model" => "gpt-5.4"}
        text = "wait #{msg}"

        ids = %{
          driver: "codex",
          instance: instance,
          thread: tid,
          run: run_id,
          attempt: nil,
          root_node: nil,
          provider_thread: Entities.provider_thread_id(instance, tid),
          message: msg
        }

        ordinal = state |> StreamState.list("run") |> Enum.map(&(&1["ordinal"] || 0))
        ordinal = Enum.max(ordinal, fn -> 0 end) + 1

        run =
          Entities.run(ids, ordinal, selection, at)
          |> Map.merge(%{
            "status" => "preparing",
            "selectionPicked" => true,
            "interactionMode" => mode,
            "workspacePreparation" => %{"type" => "worktree"}
          })

        message =
          Entities.message(ids, msg, "user", text, false, at)
          |> Map.merge(%{
            "attachments" => [],
            "createdBy" => "user",
            "creationSource" => "web",
            "modelSelection" => selection
          })

        item =
          Entities.turn_item(
            ids,
            "turn-item:user:#{msg}",
            "user_message",
            Orchestration.next_ordinal(state),
            "completed",
            at,
            %{
              "createdBy" => "user",
              "creationSource" => "web",
              "messageId" => msg,
              "inputIntent" => "turn_start",
              "text" => text,
              "attachments" => []
            }
          )

        {[
           Orchestration.create("run", run_id, run),
           Orchestration.create("message", msg, message),
           Orchestration.create("turn-item", item["id"], item)
         ], {:ok, run_id}}
      end)

    run_id
  end

  # A queued message whose turn start fails on every try, as a locked store fails its
  # read of the thread: the first turn the thread starts while it is sent (this
  # message's, when nothing runs) raises in each try; any other starts as usual.
  def send_unreadable(tid, msg, instance) do
    {:ok, claimed} = Agent.start_link(fn -> nil end)
    Application.put_env(:hal_c2, :effects_hook, {__MODULE__, :unreadable, [tid, claimed]})

    try do
      send(tid, msg, :queue, instance)
    after
      Application.delete_env(:hal_c2, :effects_hook)
      Agent.stop(claimed)
    end
  end

  def unreadable(tid, claimed, :execute, %{
        "type" => "provider-turn.start",
        "threadId" => tid,
        "args" => %{"runId" => run}
      }) do
    if Agent.get_and_update(claimed, fn first -> {first || run, first || run} end) == run,
      do: raise("database is locked")

    :ok
  end

  def unreadable(_tid, _claimed, _stage, _record), do: :ok

  # A plugin's steer meant only for its run (`Plugins.Host.steer/4`) that names none,
  # or names "".
  def steer_unnamed(tid, msg, instance, target) do
    tid
    |> message(msg, :auto, instance)
    |> Map.merge(%{
      "createdBy" => "system",
      "creationSource" => "server",
      "deliveryIntent" => "steer",
      "dispatchMode" => %{"type" => "steer_active", "targetRunId" => target},
      "steerOnly" => true
    })
    |> Orchestration.dispatch()
    |> reply([])
  end

  # A message implementing a proposed plan, as the composer sends one.
  def implement(tid, msg, mode, instance, pt, plan),
    do: deliver(tid, planned(message(tid, msg, mode, instance), {pt, plan}), mode, instance)

  # A second message for the plan, sent while Codex holds the first one's steer
  # (`hold-steer`), when the first has claimed the plan but is not in the thread yet;
  # one sent after the first was decided when there is no turn to steer.
  def implement_twice(tid, msg, pt, plan) do
    steers = active_runs(tid, "codex")
    second = planned(message(tid, msg <> "-again", :queue, "codex"), {pt, plan})
    File.touch!(Process.get(:hold_steer))

    task =
      Task.async(fn ->
        Orchestration.dispatch(planned(message(tid, msg, :auto, "codex"), {pt, plan}))
      end)

    {first, again} =
      case asked(tid, msg, task) do
        {:done, first} ->
          File.rm!(Process.get(:hold_steer))
          {first, Orchestration.dispatch(second)}

        _ ->
          again = Orchestration.dispatch(second)
          File.rm!(Process.get(:hold_steer))
          {Task.await(task, @wait_ms), again}
      end

    result =
      if again == {:error, "Proposed plan #{plan} is not active."},
        do: first,
        else: {:unexpected, {first, again}}

    reply(result, if(match?({:ok, _}, result), do: steers, else: []))
  end

  # A message implementing the plan whose send stops once it has claimed the plan, as
  # at a crash: a streams hook ends the dispatching process at its next call into a
  # stream. The send can also be refused before it claims anything.
  def implement_lost(tid, msg, pt, plan) do
    command = planned(message(tid, msg, :queue, "codex"), {pt, plan})
    Application.put_env(:hal_c2, :streams_hook, {__MODULE__, :lose_after_claim, [pt, plan]})

    {pid, ref} =
      spawn_monitor(fn ->
        Process.put(:lose_after_claim, msg)
        exit({:sent, Orchestration.dispatch(command)})
      end)

    result =
      receive do
        {:DOWN, ^ref, :process, ^pid, :lost_after_claim} -> :lost
        {:DOWN, ^ref, :process, ^pid, {:sent, sent}} -> sent
        {:DOWN, ^ref, :process, ^pid, other} -> {:unexpected, other}
      after
        @wait_ms -> {:unexpected, :timeout}
      end

    Application.delete_env(:hal_c2, :streams_hook)
    reply(result, [])
  end

  def lose_after_claim(pt, plan, :ensured, _stream_id) do
    msg = Process.get(:lose_after_claim)
    claimed = pt |> HalC2.Streams.ensure() |> HalC2.Streams.Server.state()

    if msg &&
         match?(%{"implementedByMessageId" => ^msg}, StreamState.fetch(claimed, "plan", plan)),
       do: exit(:lost_after_claim),
       else: :ok
  end

  def lose_after_claim(_pt, _plan, _stage, _stream_id), do: :ok

  def propose(tid, plan) do
    now = DateTime.utc_now() |> DateTime.to_iso8601()

    entity = %{
      "id" => plan,
      "threadId" => tid,
      "runId" => nil,
      "nodeId" => nil,
      "kind" => "proposed_plan",
      "status" => "active",
      "markdown" => "# #{plan}",
      "createdAt" => now,
      "updatedAt" => now
    }

    :ok =
      HalC2.Streams.transact(tid, :thread, fn state ->
        {[Orchestration.upsert(state, "plan", plan, fn _ -> entity end)], :ok}
      end)

    reply({:ok, %{}}, [])
  end

  defp planned(command, nil), do: command

  defp planned(command, {pt, plan}),
    do: Map.put(command, "sourcePlanRef", %{"threadId" => pt, "planId" => plan})

  defp deliver(tid, command, mode, instance) do
    ending = active_runs(tid)
    steers = active_runs(tid, if(mode == :agent, do: thread_instance(tid), else: instance))
    result = Orchestration.dispatch(command)
    # Only a run the message steered or restarted ends.
    reply(
      result,
      cond do
        not match?({:ok, _}, result) -> []
        mode == :restart -> ending
        mode in [:auto, :agent] -> steers
        true -> []
      end
    )
  end

  # The same steer sent twice at once, as a client retrying while the first is still on
  # its way: Codex holds the first (`hold-steer`, as a promote whose archive is refused does)
  # until the repeat has been decided, so the overlap does not depend on the
  # scheduler. `how` has Codex refuse it (`:refused`) once it lets it go. A repeat of a
  # steer Codex holds hears it is still being sent, whatever Codex goes on to answer;
  # any other repeat is answered as the first was. The messages are sent to be delivered
  # automatically, but for `:refused_steer`, which the user asked to steer.
  def steer_twice(tid, msg, instance, how) do
    steers = active_runs(tid, instance)
    command = message(tid, msg, :auto, instance)

    command =
      if how == :refused_steer, do: %{command | "deliveryIntent" => "steer"}, else: command

    refused? = how != :taken
    before = steer_requests()
    if refused?, do: File.touch!(Process.get(:reject_steer))
    File.touch!(Process.get(:hold_steer))
    first = Task.async(fn -> Orchestration.dispatch(command) end)

    {one, repeat, held?} =
      case asked(tid, msg, first) do
        :asked ->
          repeat = Orchestration.dispatch(command)
          File.rm!(Process.get(:hold_steer))
          {Task.await(first, @wait_ms), repeat, steers != []}

        {:done, one} ->
          File.rm!(Process.get(:hold_steer))
          {one, Orchestration.dispatch(command), false}

        :timeout ->
          File.rm!(Process.get(:hold_steer))
          {Task.await(first, @wait_ms), Orchestration.dispatch(command), false}
      end

    if refused?, do: codex_refused(Process.get(:reject_steer), before)

    result =
      cond do
        held? and
            match?({:error, %{"message" => "This message is still being sent" <> _}}, repeat) ->
          one

        not held? and outcome(one) == outcome(repeat) ->
          one

        true ->
          {:unexpected, {one, repeat}}
      end

    reply(result, if(match?({:ok, _}, result) and not refused?, do: steers, else: []))
  end

  # The user sends into the running turn and stops it while Codex holds the message, which
  # Codex refuses once the stop is recorded; then the turn stops.
  def steer_stopped(tid, msg, instance) do
    [run | _] = ending = active_runs(tid)
    before = steer_requests()

    for file <- [:ignore_interrupt, :reject_steer, :hold_steer],
        do: File.touch!(Process.get(file))

    Application.put_env(:hal_c2, :codex_interrupt_deadline_ms, 600_000)

    send = Task.async(fn -> Orchestration.dispatch(message(tid, msg, :auto, instance)) end)
    asked = asked(tid, msg, send)

    stop =
      Task.async(fn ->
        Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => tid})
      end)

    stop_id = "turn-item:run:#{run}:signal:interrupt-request"
    await_stream(tid, &(StreamState.get(&1, "turn-item")[stop_id] != nil))
    File.rm!(Process.get(:hold_steer))
    result = with :asked <- asked, do: {:done, Task.await(send, @wait_ms)}
    {:ok, _} = Task.await(stop, @wait_ms)
    codex_refused(Process.get(:reject_steer), before)
    File.rm!(Process.get(:ignore_interrupt))
    stopped(tid)

    outcome = reply(with({:done, result} <- result, do: result), ending)
    Application.delete_env(:hal_c2, :codex_interrupt_deadline_ms)
    outcome
  end

  # The user steers the running turn while it compacts.
  def steer_compacting(tid, msg, instance) do
    ending = active_runs(tid)

    steer =
      Map.merge(message(tid, msg, :auto, instance), %{
        "deliveryIntent" => "steer",
        "dispatchMode" => %{"type" => "steer_active"}
      })

    tid |> compacting(ending, fn -> Orchestration.dispatch(steer) end) |> reply([])
  end

  # Runs `fun` while the message of the running turn in `ending` reads "/compact", as a
  # compaction's does (the fake Codex compacts nothing), and puts its text back after.
  defp compacting(_tid, [], fun), do: fun.()

  defp compacting(tid, [run_id | _], fun) do
    id = StreamState.get(current(tid), "run")[run_id]["userMessageId"]
    text = StreamState.get(current(tid), "message")[id]["text"]

    {:ok, _} =
      HalC2.Streams.commit(tid, :thread, [{"message", id, %{"s" => %{"text" => "/compact"}}}])

    try do
      fun.()
    after
      {:ok, _} =
        HalC2.Streams.commit(tid, :thread, [{"message", id, %{"s" => %{"text" => text}}}])
    end
  end

  # The same message again, as first sent; a message the thread has ends no run.
  def resend(tid, msg, mode, plan),
    do: reply(Orchestration.dispatch(planned(message(tid, msg, mode, "codex"), plan)), [])

  defp message(tid, msg, mode, instance) do
    extra =
      case mode do
        mode when mode in [:queue, :limit] ->
          %{"dispatchMode" => %{"type" => "queue_after_active"}}

        # As `Delegation` sends a task's result: for the agent, once the thread is free.
        :notice ->
          %{
            "dispatchMode" => %{"type" => "queue_after_active"},
            "createdBy" => "system",
            "creationSource" => "server",
            "notification" => %{
              "source" => %{"kind" => "delegated_task", "taskIds" => ["task-#{msg}"]},
              "outcome" => "completed",
              "summary" => "#{msg} finished"
            },
            "delegatedCompletion" => %{
              "parentRunId" => nil,
              "taskIds" => ["task-#{msg}"],
              "acceptedAt" => nil
            }
          }

        # As `AgentSend.deliver/4` sends a bound scheduled task's prompt: no model override,
        # queued behind any active turn (upstream #18467 / #34149).
        :scheduled ->
          %{
            "dispatchMode" => %{"type" => "queue_after_active"},
            "scheduledTaskId" => "task-#{msg}"
          }

        :auto ->
          %{"dispatchMode" => %{"type" => "start_immediately"}, "deliveryIntent" => "auto"}

        # As `hal_c2_thread_send` sends for another agent: into the turn it read as
        # running, which the MC decides.
        :agent ->
          Map.merge(
            %{"createdBy" => "agent", "creationSource" => "mcp"},
            case active_runs(tid) do
              [run | _] ->
                %{
                  "dispatchMode" => %{"type" => "steer_active", "targetRunId" => run},
                  "deliveryIntent" => "auto"
                }

              [] ->
                %{"dispatchMode" => %{"type" => "start_immediately"}}
            end
          )

        # A client that still showed the thread's last ended turn as running.
        :late_restart ->
          %{"dispatchMode" => %{"type" => "restart_active", "targetRunId" => ended_run(tid)}}

        # One that still showed a turn before that.
        :stale_restart ->
          %{"dispatchMode" => %{"type" => "restart_active", "targetRunId" => stale_run(tid)}}

        :restart ->
          %{"dispatchMode" => %{"type" => "start_immediately"}, "deliveryIntent" => "restart"}
      end

    %{
      "type" => "message.dispatch",
      "threadId" => tid,
      "messageId" => msg,
      "text" => if(mode == :limit, do: "usage limit #{msg}", else: "wait #{msg}"),
      "attachments" => [],
      "modelSelection" => %{"instanceId" => instance, "model" => "gpt-5.4"}
    }
    # A client names the mode it shows, which is the thread's.
    |> Map.put("interactionMode", thread_mode(tid))
    # `Delegation`, bound scheduled tasks and agents name no model and no mode: the
    # message takes the thread's.
    |> then(
      &if(mode in [:notice, :scheduled, :agent],
        do: Map.drop(&1, ["modelSelection", "interactionMode"]),
        else: &1
      )
    )
    |> Map.merge(extra)
  end

  # The provider asks the user a question in its running turn: one it waits on
  # (`item/tool/requestUserInput`), or one answered by message (an async agent
  # message carrying questions), or one it waits on with no question in it, which
  # no one could answer: the MC dismisses that one, and the turn must not wait on it. Nor
  # on any it asks where nobody watches (`nobody_there?/2`).
  def ask(tid, kind, rid) do
    [{pid, _}] = Registry.lookup(HalC2.Codex.Registry, tid)
    runtime = :sys.get_state(pid)
    refused? = kind == :unanswerable or nobody_there?(tid, runtime.turn.ids.run)

    case kind do
      :live ->
        send(
          pid,
          {:json_rpc, runtime.conn,
           {:request, System.unique_integer([:positive]), "item/tool/requestUserInput",
            %{
              "itemId" => rid,
              "questions" => [
                %{
                  "id" => "q1",
                  "header" => "Question",
                  "question" => "wait #{rid}",
                  "options" => [%{"label" => "Red"}]
                }
              ]
            }}}
        )

      :unanswerable ->
        send(
          pid,
          {:json_rpc, runtime.conn,
           {:request, System.unique_integer([:positive]), "item/tool/requestUserInput",
            %{"itemId" => rid, "questions" => []}}}
        )

      :message ->
        send(
          pid,
          {:json_rpc, runtime.conn,
           {:notification, "item/completed",
            %{
              "threadId" => runtime.native_thread_id,
              "turnId" => runtime.turn.native_turn_id,
              "item" => %{
                "type" => "agentMessage",
                "id" => rid,
                "delivery" => "async",
                "text" => "",
                "questions" => [%{"title" => "wait #{rid}", "options" => ["Red"]}]
              }
            }}}
        )
    end

    if refused? do
      await_stream(tid, &(request_of(&1, rid)["status"] not in [nil, "pending"]))
      state = current(tid)
      request = request_of(state, rid)

      # Its node is settled, so nothing shows the turn waiting on the user.
      case StreamState.get(state, "node")[request["nodeId"]]["status"] do
        "waiting" -> reply({:error, "the turn still waits on #{rid}"}, [])
        _ -> reply({:ok, %{}}, [])
      end
    else
      await_stream(tid, &(request_of(&1, rid)["status"] == "pending"))
      reply({:ok, %{}}, [])
    end
  end

  # The same, as the thread's stream has it.
  defp nobody_there?(tid, run) do
    tid == @unattended and
      not Enum.any?(
        StreamState.list(current(tid), "message"),
        &(&1["runId"] == run and &1["role"] == "user" and &1["createdBy"] == "user")
      )
  end

  # Answers in text (`:full`), in text linking to context (`:with_context`), with a file
  # (`:with_file`) or one that was never uploaded (`:lost_file`), or a number where text
  # belongs (`:number`). An answer by message keeps its context, and its file once: sent
  # again, or refused, it leaves no other copy.
  def answer(tid, rid, how) do
    request = request_of(current(tid), rid)
    # A question asked to be answered by message is "0"; one Codex waited on keeps its
    # own, also once a restart has it answered by message.
    question = if request["id"] =~ ":async:", do: "0", else: "q1"
    by_message? = request["responseCapability"]["type"] == "message"
    ending = active_runs(tid)
    message_id = "async-answer:" <> request["id"]
    earlier = StreamState.get(current(tid), "message")[message_id]
    file = if how in [:with_file, :lost_file], do: upload(how == :with_file)
    stored = length(attachment_files())

    context = %{
      "version" => 1,
      "records" => [%{"contextId" => "a1", "kind" => "preview-annotation", "comment" => "Big"}]
    }

    result =
      Orchestration.dispatch(
        %{
          "type" => "runtime-request.respond",
          "threadId" => tid,
          "requestId" => request["id"],
          "answers" => %{
            question =>
              case how do
                :number -> 5432
                how when how in [:full, :with_file, :lost_file] -> "Red"
                :with_context -> "Red [it](hal-c2-context://v1/preview-annotation/a1)"
              end
          }
        }
        |> then(&if(how == :with_context, do: Map.put(&1, "context", context), else: &1))
        |> then(
          &if(file, do: Map.put(&1, "attachmentsByQuestionId", %{question => [file]}), else: &1)
        )
      )

    # Only an answer by message steers the running turn, and so ends it.
    steers? =
      match?({:ok, _}, result) and how != :number and by_message? and
        request["status"] == "pending"

    message = StreamState.get(current(tid), "message")[message_id]
    files = (message || %{})["attachments"] || []
    sent_file? = steers? and how == :with_file

    result =
      cond do
        steers? and how == :with_context and message["context"] != context ->
          {:error, {:context_lost, message}}

        sent_file? and
            not match?([%{"name" => "a.txt"}], Enum.filter(files, &stored?/1)) ->
          {:error, {:file_lost, message}}

        earlier != nil and message != nil and files != (earlier["attachments"] || []) ->
          {:error, {:files_changed, earlier, message}}

        by_message? and length(attachment_files()) != stored + if(sent_file?, do: 1, else: 0) ->
          {:error, {:copies_left, stored, attachment_files()}}

        true ->
          result
      end

    reply(result, if(steers?, do: ending, else: []))
  end

  defp stored?(file), do: File.exists?(HalC2.Attachments.path(file) || "")

  defp attachment_files, do: HalC2.Attachments.dir() |> Path.join("*") |> Path.wildcard()

  defp upload(stored?) do
    {:ok, %{"attachmentId" => id, "relativeUrl" => "/api/attachments/upload/" <> token}} =
      HalC2.Attachments.create_upload_url(%{
        "type" => "file",
        "name" => "a.txt",
        "mimeType" => "text/plain",
        "sizeBytes" => 1
      })

    if stored?, do: :ok = HalC2.Attachments.store(token, "a")

    %{
      "type" => "file",
      "id" => id,
      "name" => "a.txt",
      "mimeType" => "text/plain",
      "sizeBytes" => 1
    }
  end

  def dismiss(tid, rid) do
    request = request_of(current(tid), rid)

    reply(
      Orchestration.dispatch(%{
        "type" => "thread.user-input.dismiss",
        "threadId" => tid,
        "requestId" => request["id"]
      }),
      []
    )
  end

  defp request_of(state, rid) do
    requests = StreamState.get(state, "runtime-request")
    requests["runtime-request:codex:" <> rid] || requests["runtime-request:codex:async:" <> rid]
  end

  # A client's switch, naming the selection revision it showed.
  def switch_seen(tid, instance, base),
    do:
      thread_command(%{
        "type" => "provider.switch",
        "threadId" => tid,
        "modelSelection" => %{"instanceId" => instance, "model" => "gpt-5.4"},
        "selectionBase" => base
      })

  def switch_mode(tid, mode),
    do:
      thread_command(%{
        "type" => "thread.interaction-mode.set",
        "threadId" => tid,
        "interactionMode" => mode
      })

  # As `hal_c2_thread_configure` switches the agent's own thread.
  def switch(tid, instance),
    do:
      thread_command(%{
        "type" => "provider.switch",
        "threadId" => tid,
        "modelSelection" => %{"instanceId" => instance, "model" => "gpt-5.4"}
      })

  # The project's own switch for codex-work, as its provider settings write it.
  def turn(how) do
    {:ok, _} =
      HalC2.Settings.update(fn settings ->
        put_in(
          settings,
          [
            Access.key("projectSettingsOverrides", %{}),
            Access.key("project-1", %{}),
            Access.key("providerInstances", %{}),
            Access.key("codex-work", %{}),
            "enabled"
          ],
          how == :on
        )
      end)

    reply({:ok, %{}}, [])
  end

  def rename(tid, title),
    do: thread_command(%{"type" => "thread.metadata.update", "threadId" => tid, "title" => title})

  def archive(tid), do: archive_command(%{"type" => "thread.archive", "threadId" => tid})
  def unarchive(tid), do: archive_command(%{"type" => "thread.unarchive", "threadId" => tid})
  def delete(tid), do: archive_command(%{"type" => "thread.delete", "threadId" => tid})
  def resume(tid), do: thread_command(%{"type" => "queue.resume", "threadId" => tid})

  # Resume at the reset, as the limit banner asks for the thread's current stop.
  def recover(tid) do
    shell = HalC2.Projection.Shell.thread_shell(current(tid))

    thread_command(%{
      "type" => "thread.metadata.update",
      "commandId" => "recover-#{System.unique_integer([:positive])}",
      "threadId" => tid,
      "limitRecovery" => %{
        "runId" => shell["latestRunId"],
        "resetAt" => shell["usageLimitResetAt"],
        "autoResume" => true
      }
    })
  end

  # The limit recovery sweep a week on, when every reset the fake reports has passed.
  def sweep do
    for tid <- @threads, do: HalC2.Streams.flush_shell(tid)

    {_, ended} =
      ended_during(fn ->
        HalC2.Orchestration.LimitRecovery.sweep(System.system_time(:millisecond) + 7 * 86_400_000)
      end)

    reply({:ok, %{}}, ended)
  end

  def interrupt(tid) do
    ending = active_runs(tid)
    reply(Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => tid}), ending)
  end

  # The user stops the running turn while its runtime is in a write of the MC's that the
  # store holds past the stop's time limit (#648), as a runtime busy saving Codex's
  # output is. The runtime is held still until the stop is in its mailbox, then makes
  # the write (`:sys.replace_state/3` runs in a suspended process), so the stop's own
  # write lands first and the store's wait falls inside the stop's limit. The store
  # lets go once the limit has run out on the stop with the store busy, and then Codex
  # takes the stop as any other.
  def interrupt_behind_write(tid) do
    case Registry.lookup(HalC2.Codex.Registry, tid) do
      [] -> interrupt(tid)
      [{pid, _}] -> interrupt_behind_write(tid, pid)
    end
  end

  defp interrupt_behind_write(tid, pid) do
    test = self()
    Code.ensure_loaded!(HalC2.RuntimeStop)
    :erlang.trace_pattern({HalC2.RuntimeStop, :await, 3}, true, [:local])
    :erlang.trace_pattern({HalC2.RuntimeStop, :call, 3}, [{:_, [], [{:return_trace}]}], [:local])
    :erlang.trace(:all, true, [:call, {:tracer, test}])
    # Long enough for Codex's own answer once the store lets go.
    Application.put_env(:hal_c2, :runtime_stop_budget_ms, 500)
    :ok = :sys.suspend(pid)
    ending = active_runs(tid)
    # Only the stop runs apart: `reply/2` reads this process's dictionary.
    stop =
      Task.async(fn ->
        Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => tid})
      end)

    with :waiting <- await_stop(stop) do
      Application.put_env(:hal_c2, :store_hook, {__MODULE__, :hold_slow_write, [test]})

      spawn(fn ->
        write = fn runtime ->
          {:ok, _} = HalC2.Store.append([{:thread, "slow-" <> tid, [slow_change()]}])
          runtime
        end

        :sys.replace_state(pid, write, :infinity)
      end)

      store = receive do: ({:appending, store} -> store)
      await_stop(stop)
      Application.delete_env(:hal_c2, :store_hook)
      send(store, :go)
    end

    :ok = :sys.resume(pid, :infinity)
    reply(Task.await(stop, :infinity), ending)
  after
    :erlang.trace(:all, false, [:call])
    :erlang.trace_pattern({HalC2.RuntimeStop, :await, 3}, false, [:local])
    :erlang.trace_pattern({HalC2.RuntimeStop, :call, 3}, false, [:local])
    Application.delete_env(:hal_c2, :store_hook)
    Application.delete_env(:hal_c2, :runtime_stop_budget_ms)
    flush_stop_traces()
  end

  # The user stops the running turn while the store holds a write on the thread's own
  # stream past the stop's try's limit (#2822). The try is held as it starts, given 2 s
  # past the time it keeps for its answer (`HalC2.RuntimeStop`), and the write made: the
  # try still answers before it is given up, while the store holds, and the stop goes
  # as any other once the store lets go.
  def interrupt_behind_thread_write(tid) do
    test = self()
    :erlang.trace_pattern({Orchestration, :execute_effect, 3}, [{:_, [], [{:return_trace}]}], [])
    Application.put_env(:hal_c2, :effects_hook, {__MODULE__, :hold_try, [test, tid]})
    ending = active_runs(tid)

    stop =
      Task.async(fn ->
        Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => tid})
      end)

    {try, deadline} = receive do: ({:try, try, deadline} -> {try, deadline})
    :erlang.trace(try, true, [:call, {:tracer, test}])
    Application.put_env(:hal_c2, :store_hook, {__MODULE__, :hold_thread_write, [test, tid]})
    # An entity of a kind nothing reads, so the thread is as it was.
    spawn(fn -> HalC2.Streams.commit(tid, :thread, [{"probe", "held", %{"s" => %{}}}]) end)
    store = receive do: ({:appending, store} -> store)
    send(try, :go)

    receive do
      {:trace, ^try, :return_from, {Orchestration, :execute_effect, 3}, _} -> :ok
    after
      max(deadline - System.monotonic_time(:millisecond), 0) ->
        raise "the stop's try did not answer before its limit"
    end

    Application.delete_env(:hal_c2, :store_hook)
    send(store, :go)
    reply(Task.await(stop, :infinity), ending)
  after
    :erlang.trace_pattern({Orchestration, :execute_effect, 3}, false, [])
    Application.delete_env(:hal_c2, :effects_hook)
    Application.delete_env(:hal_c2, :store_hook)
  end

  # The effects hook (`HalC2.Orchestration.Effects`): holds the thread's stop try as it
  # starts, with a limit short enough to wait out.
  def hold_try(test, tid, :execute, %{"type" => "provider-turn.interrupt", "threadId" => tid}) do
    deadline = System.monotonic_time(:millisecond) + 3_000
    Process.put(:hal_c2_effect_deadline, deadline)
    send(test, {:try, self(), deadline})
    receive do: (:go -> :ok)
  end

  def hold_try(_test, _tid, _stage, _record), do: :ok

  # The store hook: holds a write on the thread's stream until the test lets go.
  def hold_thread_write(test, tid, :append_change, tid) do
    send(test, {:appending, self()})
    receive do: (:go -> :ok)
  end

  def hold_thread_write(_test, _tid, _stage, _stream), do: :ok

  # The stop waiting on its runtime (first within its limit, then past it for the time
  # the store was busy), or done with it: the runtime answered or the stop gave up on
  # it, which a stop that waited out the store's time does not do while the store is
  # held. A stop answered without its runtime answers, kept for `Task.await/2`.
  defp await_stop(%Task{ref: ref}) do
    receive do
      {:trace, _, :call, {HalC2.RuntimeStop, :await, _}} ->
        :waiting

      {:trace, _, :return_from, {HalC2.RuntimeStop, :call, 3}, _} ->
        :answered

      {^ref, _} = answer ->
        send(self(), answer)
        :answered
    end
  end

  defp flush_stop_traces do
    receive do
      {:trace, _, _, {HalC2.RuntimeStop, _, _}} -> flush_stop_traces()
      {:trace, _, :return_from, {HalC2.RuntimeStop, _, _}, _} -> flush_stop_traces()
      {:trace, _, _, {HalC2.Codex.ThreadRuntime, _, _}} -> flush_stop_traces()
      {:trace, _, :return_from, {HalC2.Codex.ThreadRuntime, _, _}, _} -> flush_stop_traces()
    after
      0 -> :ok
    end
  end

  defp slow_change, do: {"turn-item", "progress", %{"s" => %{"n" => 1}}}

  # The store hook (`HalC2.Store`): holds the runtime's slow write until the test lets go.
  def hold_slow_write(test, :append_change, "slow-" <> _) do
    send(test, {:appending, self()})
    receive do: (:go -> :ok)
  end

  def hold_slow_write(_test, _stage, _stream), do: :ok

  # The stop's try's limit while a stop is driven past it (`:effect_attempt_limits`):
  # past the second `HalC2.RuntimeStop` keeps of it for the answer, with time left for
  # the store's hold to begin inside it.
  @short_try_ms 2_000

  # The user stops the running turn and the stop's try runs out of time on Codex (#2836).
  # `:undelivered`: Codex's runtime is in a write the store holds (made as in
  # `interrupt_behind_write/1`) until the try's limit is near, so Codex cancels the stop
  # and the user reads that it did not start the queued turn, as Effects records it.
  # Once the store lets go, the runtime takes the stop as cancelled, the turn runs on,
  # and the user stops it again. `:retried`: the stop's first try reaches Codex, which
  # stops the turn, and is cut off before it answers; the next try finds no turn, which
  # is the first one's work, so the stop is done and Effects keeps no failure of it.
  def interrupt_past_try(tid, how) do
    case Registry.lookup(HalC2.Codex.Registry, tid) do
      [] ->
        interrupt(tid)

      [{pid, _}] ->
        limits = %{"provider-turn.interrupt" => @short_try_ms}
        Application.put_env(:hal_c2, :effect_attempt_limits, limits)

        try do
          interrupt_past_try(tid, pid, how)
        after
          Application.delete_env(:hal_c2, :effect_attempt_limits)
        end
    end
  end

  defp interrupt_past_try(tid, pid, :undelivered) do
    test = self()
    Code.ensure_loaded!(HalC2.RuntimeStop)
    :erlang.trace_pattern({HalC2.RuntimeStop, :await, 3}, true, [:local])
    :erlang.trace_pattern({HalC2.RuntimeStop, :call, 3}, [{:_, [], [{:return_trace}]}], [:local])
    # Codex's answer, which returns once it has cancelled the stop it was not heard take.
    Code.ensure_loaded!(HalC2.Codex.ThreadRuntime)

    :erlang.trace_pattern(
      {HalC2.Codex.ThreadRuntime, :interrupt, 2},
      [{:_, [], [{:return_trace}]}],
      [:local]
    )

    :erlang.trace(:all, true, [:call, {:tracer, test}])
    :ok = :sys.suspend(pid)
    ending = active_runs(tid)
    cancelled = Map.keys(cancelled_stops())
    recorded = effect_ids(tid)

    stop =
      Task.async(fn ->
        Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => tid})
      end)

    case await_stop(stop) do
      :waiting ->
        Application.put_env(:hal_c2, :store_hook, {__MODULE__, :hold_slow_write, [test]})

        spawn(fn ->
          write = fn runtime ->
            {:ok, _} = HalC2.Store.append([{:thread, "slow-" <> tid, [slow_change()]}])
            runtime
          end

          :sys.replace_state(pid, write, :infinity)
        end)

        Process.put(:held_store, receive(do: ({:appending, store} -> store)))
        held = receive do: ({:trace, _, :return_from, {HalC2.RuntimeStop, :call, 3}, a} -> a)

        answer =
          receive do: ({:trace, _, :return_from, {HalC2.Codex.ThreadRuntime, _, 2}, a} -> a)

        stops = Map.keys(cancelled_stops()) -- cancelled

        unless held == :held and match?({:error, _}, answer) and length(stops) == 1,
          do:
            raise(
              "a stop held past its try answered #{inspect(held)} to Codex, which answered " <>
                "#{inspect(answer)}, cancelling #{inspect(stops)}"
            )

        Application.delete_env(:hal_c2, :store_hook)
        send(Process.delete(:held_store), :go)
        result = Task.await(stop, :infinity)
        check_undelivered(tid, result, recorded, ending)
        :ok = :sys.resume(pid, :infinity)
        _ = :sys.get_state(pid, :infinity)

        if Map.has_key?(cancelled_stops(), hd(stops)) or
             not Enum.all?(ending, &(&1 in active_runs(tid))),
           do:
             raise(
               "Codex took the cancelled stop of #{tid} as a stop: #{inspect(runs(current(tid)))}"
             )

        interrupt(tid)

      :answered ->
        :ok = :sys.resume(pid, :infinity)
        reply(Task.await(stop, :infinity), ending)
    end
  after
    :erlang.trace(:all, false, [:call])
    :erlang.trace_pattern({HalC2.RuntimeStop, :await, 3}, false, [:local])
    :erlang.trace_pattern({HalC2.RuntimeStop, :call, 3}, false, [:local])
    :erlang.trace_pattern({HalC2.Codex.ThreadRuntime, :interrupt, 2}, false, [:local])
    Application.delete_env(:hal_c2, :store_hook)
    # A step that failed with the write held lets the store go, or it holds the teardown.
    if store = Process.delete(:held_store), do: send(store, :go)
    flush_stop_traces()
  end

  defp interrupt_past_try(tid, _pid, :retried) do
    Application.put_env(:hal_c2, :effects_hook, {__MODULE__, :cut_off_try, [self(), tid]})
    ending = active_runs(tid)
    recorded = effect_ids(tid)

    %Task{ref: ref} =
      stop =
      Task.async(fn ->
        Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => tid})
      end)

    receive do
      {:cut_off, try, :ok} ->
        given_up = Process.monitor(try)

        await_stream(tid, fn state ->
          not Enum.any?(runs(state), &(&1["id"] in ending and &1["status"] in @active))
        end)

        retry = receive do: ({:retry, retry} -> retry)
        receive do: ({:DOWN, ^given_up, _, _, :killed} -> :ok)
        send(retry, :go)
        result = Task.await(stop, :infinity)

        case new_stops(tid, recorded) do
          [] ->
            reply(result, ending)

          failed ->
            raise("a retried stop of #{tid} that found no turn failed: #{inspect(failed)}")
        end

      {:cut_off, _try, answer} ->
        raise("the first try of a stop of #{tid} did not reach Codex: #{inspect(answer)}")

      {^ref, _} = answer ->
        send(self(), answer)
        reply(Task.await(stop, :infinity), ending)
    end
  after
    Application.delete_env(:hal_c2, :effects_hook)
  end

  # The user reads that Codex did not take the stop, and Effects records the stop's try
  # as failed with what the user read.
  defp check_undelivered(tid, result, recorded, ending) do
    with {:error, "Codex did not start the queued turn" <> _ = message} <- result,
         [%{"status" => "failed", "error" => ^message}] <- new_stops(tid, recorded) do
      :ok
    else
      _ ->
        raise(
          "a stop of #{tid} held past its try answered #{inspect(result)}, recorded as " <>
            "#{inspect(new_stops(tid, recorded))}, with #{inspect(ending)} running"
        )
    end
  end

  defp cancelled_stops,
    do: :persistent_term.get({HalC2.Codex.ThreadRuntime, :cancelled_stops}, %{})

  defp effect_ids(tid), do: for(e <- HalC2.Orchestration.Effects.effects(tid), do: e["id"])

  # The stops recorded on `tid` since `recorded`: one that ran to done leaves no record.
  defp new_stops(tid, recorded),
    do:
      for(
        %{"type" => "provider-turn.interrupt"} = e <- HalC2.Orchestration.Effects.effects(tid),
        e["id"] not in recorded,
        do: e
      )

  # The effects hook: the stop's first try stops the turn on Codex, then never answers
  # (Effects gives it up at its limit); the second waits until the test lets it go.
  def cut_off_try(
        test,
        tid,
        :execute,
        %{"type" => "provider-turn.interrupt", "threadId" => tid} = record
      ) do
    case record["attempts"] do
      1 ->
        stopped = HalC2.Codex.ThreadRuntime.interrupt(tid, record["args"]["runId"])
        send(test, {:cut_off, self(), stopped})
        receive do: (:go -> :ok)

      2 ->
        send(test, {:retry, self()})
        receive do: (:go -> :ok)

      _ ->
        :ok
    end
  end

  def cut_off_try(_test, _tid, _stage, _record), do: :ok

  # An agent's stop, as `hal_c2_thread_interrupt` sends it: the run it ended records
  # the agent as who asked, with its reason, and its outcome says so (upstream
  # #24299). A request an earlier stop already recorded is that stop's, not this one's.
  def interrupt_by_agent(tid) do
    ending = active_runs(tid)

    asked =
      MapSet.new(
        StreamState.list(current(tid), "turn-item"),
        & &1["id"]
      )

    result =
      Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => tid,
        "requestedBy" => "agent",
        "reason" => "wrong branch"
      })

    reply = reply(result, ending)
    if match?({:ok, _}, result), do: check_agent_stop(tid, ending, asked)
    reply
  end

  defp check_agent_stop(tid, ending, asked) do
    state = current(tid)
    items = StreamState.list(state, "turn-item")
    by_id = Map.new(runs(state), &{&1["id"], &1})

    for run_id <- ending, by_id[run_id]["status"] == "interrupted" do
      request_id = "turn-item:run:#{run_id}:signal:interrupt-request"
      request = Enum.find(items, &(&1["id"] == request_id))

      # `reply/2` waited for `ending` to settle, so an interrupted run this stop ended
      # must say who stopped it; only a request an earlier stop made is skipped.
      if request == nil, do: raise("an agent's stop of #{tid} left #{run_id} with no request")

      unless MapSet.member?(asked, request_id) do
        unless request["stoppedBy"] == "agent" and request["message"] == "wrong branch",
          do: raise("an agent's stop of #{tid} was recorded as #{inspect(request)}")

        outcome =
          Enum.find(items, &(&1["id"] == "turn-item:run:#{run_id}:signal:interrupt-result"))

        unless outcome != nil and outcome["message"] == "Stopped by an agent: wrong branch",
          do: raise("an agent's stop of #{tid} read as #{inspect(outcome && outcome["message"])}")
      end
    end
  end

  # What was queued when the stop began never starts, on the thread or on a task delegated
  # from it (`:with_task`, when the thread has a turn to delegate from): a run that did
  # carries an attempt, or ended as something other than cancelled, whatever a later command
  # makes of it. A task's thread is no thread of the model's, so nothing else looks at it.
  def stop(tid, how) do
    # A task held up by an earlier stop goes now.
    File.rm(Process.get(:hold_interrupt))

    child =
      case how do
        :alone -> nil
        :with_task -> delegate_with_queue(tid)
        :with_held_up_task -> delegate_held_up(tid)
      end

    held_up = how == :with_held_up_task and child != nil
    ending = active_runs(tid)
    queued = for run <- runs(current(tid)), run["status"] == "queued", do: run["id"]

    child_queued =
      child && for run <- runs(current(child)), run["status"] == "queued", do: run["id"]

    result =
      case Orchestration.stop_plugin_thread(tid, @plugin, if(held_up, do: 100, else: 15_000)) do
        :ok -> {:ok, %{}}
        # The stop goes on, for the task only: what follows sees the thread as it left it.
        :busy when held_up -> await_passed(tid, child, child_queued)
        :busy -> {:error, :busy}
        error -> error
      end

    refute_started(tid, queued)
    if child, do: refute_started(child, child_queued)

    reply(result, ending)
  end

  # A task whose Codex, alone of them, answers no interrupt while the file exists.
  defp delegate_held_up(tid) do
    hold = Process.get(:hold_interrupt)
    command = Application.get_env(:hal_c2, :codex_command)

    Application.put_env(:hal_c2, :codex_command, [
      "env",
      "FAKE_CODEX_HOLD_INTERRUPT=#{hold}" | command
    ])

    child = delegate_with_queue(tid)

    if child do
      File.write!(hold, "")
      :ok = HalC2.Streams.watch(child, self())
      await_stream(child, fn state -> Enum.any?(runs(state), &(&1["status"] == "running")) end)
    end

    Application.put_env(:hal_c2, :codex_command, command)
    child
  end

  defp await_passed(tid, child, child_queued) do
    await_stream(child, fn state ->
      Enum.all?(runs(state), &(&1["id"] not in child_queued or &1["status"] == "cancelled"))
    end)

    await_stream(tid, fn state ->
      not Enum.any?(runs(state), &(&1["status"] in @active)) and
        Enum.all?(StreamState.list(state, "provider-session"), &(&1["status"] == "stopped"))
    end)

    {:ok, %{}}
  end

  defp await_stream(tid, done?) do
    unless done?.(current(tid)) do
      receive do
        {:hal_c2_stream, ^tid, _} -> await_stream(tid, done?)
      after
        @wait_ms -> raise("#{tid} never got there: #{inspect(runs(current(tid)))}")
      end
    end
  end

  # A task that stays at work, with a message queued behind its turn.
  defp delegate_with_queue(tid) do
    with %{"providerInstanceId" => instance} <-
           Enum.find(runs(current(tid)), &(&1["status"] in ~w(running waiting))),
         {:ok, %{"childThreadId" => child}} <-
           HalC2.Orchestration.Delegation.delegate(%{"id" => tid}, instance, %{"task" => "wait"}) do
      {:ok, _} =
        Orchestration.dispatch(%{
          "type" => "message.dispatch",
          "threadId" => child,
          "messageId" => "behind-#{child}",
          "text" => "wait behind",
          "attachments" => [],
          "dispatchMode" => %{"type" => "queue_after_active"}
        })

      child
    else
      _ -> nil
    end
  end

  defp refute_started(tid, queued) do
    for run <- runs(current(tid)),
        run["id"] in queued,
        run["status"] != "cancelled" or run["startedAt"] != nil,
        do: raise("a run queued at the stop of #{tid} started: #{inspect(run)}")
  end

  # The user stops the running turn while Codex is slow to stop it (the fake answers no
  # interrupt while `ignore-interrupt` exists), and sends while it stops: a steer into
  # it, a restart, a promote of a queued message, or a message as `:auto` sends it. Then
  # the turn stops.
  def send_stopping(tid, msg, how, instance) do
    ending = active_runs(tid)
    File.touch!(Process.get(:ignore_interrupt))
    Application.put_env(:hal_c2, :codex_interrupt_deadline_ms, 600_000)
    {:ok, _} = Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => tid})

    result =
      case how do
        :promote ->
          Orchestration.dispatch(%{
            "type" => "queued-message.promote-to-steer",
            "threadId" => tid,
            "queuedRunId" => run_of(tid, msg),
            "targetRunId" => List.first(ending)
          })

        :steer ->
          Orchestration.dispatch(%{
            message(tid, msg, :auto, instance)
            | "deliveryIntent" => "steer",
              "dispatchMode" => %{"type" => "steer_active"}
          })

        how ->
          Orchestration.dispatch(message(tid, msg, how, instance))
      end

    File.rm!(Process.get(:ignore_interrupt))
    stopped(tid)
    outcome = reply(result, ending)
    Application.delete_env(:hal_c2, :codex_interrupt_deadline_ms)
    outcome
  end

  # Codex, which was asked to stop the turn, ends it.
  defp stopped(tid) do
    [{pid, _}] = Registry.lookup(HalC2.Codex.Registry, tid)
    runtime = :sys.get_state(pid)
    turn = %{"id" => runtime.turn.native_turn_id, "status" => "interrupted"}
    send(pid, {:json_rpc, runtime.conn, {:notification, "turn/completed", %{"turn" => turn}}})
  end

  def interrupt_run(tid, msg) do
    run_id = run_of(tid, msg)
    ending = Enum.filter(active_runs(tid), &(&1 == run_id))

    reply(
      Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => tid, "runId" => run_id}),
      ending
    )
  end

  # The projection leaves out stop requests, so one the refused stop recorded is told
  # by the reply: it would refuse every steer into the running turn.
  def interrupt_unknown(tid) do
    asked = stop_requests(tid)
    stop = %{"type" => "run.interrupt", "threadId" => tid, "runId" => "run:unknown"}
    result = Orchestration.dispatch(stop)

    result =
      cond do
        stop_requests(tid) != asked -> {:error, :stop_recorded}
        not unstarted_task_survives?(stop) -> {:error, :task_cancelled}
        true -> result
      end

    reply(result, [])
  end

  # The same stop sent to the child of a task that has started no run, which any stop
  # getting past the refusal cancels. Neither thread is the model's.
  defp unstarted_task_survives?(stop) do
    parent = "unknown-stop-#{System.unique_integer([:positive])}"
    child = parent <> "-child"
    lineage = %{"relationshipToParent" => "subagent", "parentThreadId" => parent}

    task = %{
      "id" => "task",
      "origin" => "app_owned",
      "childThreadId" => child,
      "status" => "running"
    }

    {:ok, _} =
      HalC2.Streams.commit(child, :thread, [
        {"thread", child, %{"s" => %{"id" => child, "lineage" => lineage}}}
      ])

    {:ok, _} =
      HalC2.Streams.commit(parent, :thread, [
        {"subagent", "task", %{"s" => task}},
        {"node", "task", %{"s" => %{"id" => "task", "status" => "running"}}}
      ])

    Orchestration.dispatch(%{stop | "threadId" => child})
    StreamState.get(current(parent), "subagent")["task"]["status"] == "running"
  end

  defp stop_requests(tid) do
    for %{"type" => "run_interrupt_request", "id" => id} <-
          StreamState.list(current(tid), "turn-item"),
        into: MapSet.new(),
        do: id
  end

  def start_queued(tid, msg) do
    reply =
      thread_command(%{
        "type" => "queued-run.start",
        "threadId" => tid,
        "runId" => run_of(tid, msg)
      })

    if Process.get(:gone) == true and elem(reply, 0) == :ok, do: gone_start_checked(tid, msg)
    reply
  end

  # The plugin is gone: the run that came up failed naming its provider, and no
  # runtime of any thread was started in its place.
  defp gone_start_checked(tid, msg) do
    case Enum.find(runs(current(tid)), &(&1["userMessageId"] == msg)) do
      %{"status" => "failed", "providerInstanceId" => instance, "failure" => failure} = run ->
        # The project's own switch is read first (`begin_turn_now/2`), and says so.
        unless is_binary(failure) and
                 (failure =~ ~s(provider "#{instance}") or failure =~ "is turned off for this"),
               do:
                 raise(
                   "the run #{run["id"]} failed without naming its provider: #{inspect(failure)}"
                 )

      other ->
        raise("a run came up with the plugin gone and did not fail: #{inspect(other)}")
    end

    for t <- @threads,
        [] != Registry.lookup(HalC2.Codex.Registry, t),
        do: raise("a Codex runtime for #{t} started with its plugin gone")
  end

  # The bundled Codex plugin, the only provider plugin, is turned off or on again
  # (what removing and reinstalling it comes to for the turns that come up), or its
  # supervisor gives up after a process of its crashes repeatedly (#2268), and the
  # user restarts it. A turn running as it goes fails naming the plugin, its runtime
  # gone with it.
  def plugin(how) do
    ending = if how != :back, do: Enum.flat_map(@threads, &active_runs/1), else: []

    case how do
      :gone ->
        {:ok, _} = HalC2.Plugins.handle("disable", %{"id" => "codex"})

      :gave_up ->
        give_up()

      :back ->
        action = if Process.get(:gave_up) == true, do: "restart", else: "enable"
        {:ok, _} = HalC2.Plugins.handle(action, %{"id" => "codex"})
    end

    Process.put(:gone, how != :back)
    Process.put(:gave_up, how == :gave_up)
    result = reply({:ok, %{}}, ending)

    for tid <- @threads, run <- runs(current(tid)), run["id"] in ending do
      unless run["status"] == "failed" and is_binary(run["failure"]) and
               run["failure"] =~ ~s(plugin "Codex"),
             do:
               raise(
                 "the run #{run["id"]} running as its plugin went did not fail naming it: " <>
                   inspect(Map.take(run, ["status", "failure"]))
               )
    end

    result
  end

  # A process of the plugin's that crashes as soon as it starts: its supervisor restarts
  # it until it gives up, and the host hears of it once its processes are gone.
  defp give_up do
    %{plugins: %{"codex" => %{sup: run}}} = :sys.get_state(HalC2.Plugins)
    ref = Process.monitor(run)
    crash = %{id: :crash, start: {Task, :start_link, [fn -> exit(:crash) end]}}
    _ = Supervisor.start_child(run, Map.put(crash, :restart, :permanent))

    receive do
      {:DOWN, ^ref, :process, ^run, _} -> :ok
    after
      @wait_ms -> raise("the Codex plugin's supervisor did not give up")
    end
  end

  def cancel(tid, msg),
    do:
      thread_command(%{
        "type" => "queued-run.cancel",
        "threadId" => tid,
        "runId" => run_of(tid, msg)
      })

  def edit(tid, msg, text),
    do:
      thread_command(%{
        "type" => "queued-run.edit",
        "threadId" => tid,
        "runId" => run_of(tid, msg),
        "text" => text
      })

  def reorder(tid, msg, before),
    do:
      thread_command(%{
        "type" => "queued-run.reorder",
        "threadId" => tid,
        "runId" => run_of(tid, msg),
        "beforeRunId" => before && run_of(tid, before)
      })

  # Codex holds the promoted message's `turn/steer` while a client tries to archive the
  # thread, then refuses it. The reply is the archive's and the promote's.
  def promote(tid, msg, :archive_asked) do
    ending = active_runs(tid)
    asked = steer_requests()
    File.touch!(Process.get(:hold_steer))
    File.touch!(Process.get(:reject_steer))

    task =
      Task.async(fn ->
        Orchestration.dispatch(%{
          "type" => "queued-message.promote-to-steer",
          "threadId" => tid,
          "queuedRunId" => run_of(tid, msg),
          "targetRunId" => List.first(active_runs(tid))
        })
      end)

    {archived, result} =
      case asked(tid, msg, task) do
        {:done, result} ->
          File.rm!(Process.get(:hold_steer))
          {:not_asked, result}

        asked ->
          archived =
            if asked == :asked,
              do:
                outcome(Orchestration.dispatch(%{"type" => "thread.archive", "threadId" => tid})),
              else: asked

          File.rm!(Process.get(:hold_steer))
          {archived, Task.await(task, @wait_ms)}
      end

    File.rm!(Process.get(:reject_steer))
    Process.put(:refused_steers, Process.get(:refused_steers) ++ (steer_requests() -- asked))
    {promoted, projection} = reply(result, if(match?({:ok, _}, result), do: ending, else: []))
    {{archived, promoted}, projection}
  end

  # A refused promote has Codex refuse every `turn/steer` it is sent meanwhile; their
  # texts are taken back off the ones Codex took (`provider_steers/1`). A `:compacting`
  # one is sent while the running turn reads as a compaction (`compacting/3`).
  def promote(tid, msg, how) do
    ending = active_runs(tid)
    reject = Process.get(:reject_steer)
    asked = steer_requests()
    if how == :refused, do: File.touch!(reject)

    promote = fn ->
      Orchestration.dispatch(%{
        "type" => "queued-message.promote-to-steer",
        "threadId" => tid,
        "queuedRunId" => run_of(tid, msg),
        "targetRunId" => List.first(ending)
      })
    end

    result = if how == :compacting, do: compacting(tid, ending, promote), else: promote.()

    if how == :refused do
      codex_refused(reject, asked)
    end

    reply(result, if(match?({:ok, _}, result), do: ending, else: []))
  end

  # Codex takes steers again; what it was asked since `before` it refused.
  defp codex_refused(reject, before) do
    File.rm!(reject)
    Process.put(:refused_steers, Process.get(:refused_steers) ++ (steer_requests() -- before))
  end

  # `:asked` once the promote put the message in the turn, and so asks Codex; its reply
  # if it ended first.
  defp asked(tid, msg, %Task{ref: ref} = task) do
    if StreamState.get(current(tid), "turn-item")["turn-item:user:#{msg}"] do
      :asked
    else
      receive do
        {:hal_c2_stream, ^tid, _} ->
          asked(tid, msg, task)

        {^ref, result} ->
          Process.demonitor(ref, [:flush])
          {:done, result}
      after
        @wait_ms -> :timeout
      end
    end
  end

  def release(tid) do
    case Orchestration.release_session(tid) do
      :ok ->
        # Released means gone from the registry too, not only dead: the next message
        # looks the session up first.
        case Registry.lookup(HalC2.Codex.Registry, tid) do
          [] -> :ok
          held -> raise("the released session of #{tid} is still registered: #{inspect(held)}")
        end

        reply({:ok, %{}}, [])

      :busy ->
        reply({:error, :busy}, [])
    end
  end

  # The runtime driving the thread's turn dies, as a crash in its adapter would.
  def crash(tid) do
    ending = active_runs(tid)

    case Registry.lookup(HalC2.Codex.Registry, tid) do
      [{pid, _}] -> Process.exit(pid, :kill)
      [] -> :ok
    end

    reply({:ok, %{}}, ending)
  end

  # Only the provider's stream ends (the app-server exits), the runtime living on.
  def end_stream(tid) do
    ending = active_runs(tid)
    kill_stream(tid)
    reply({:ok, %{}}, ending)
  end

  # The same while the MC is shutting down: the run is left as it is for the next boot
  # (checked before the boot), which settles it as interrupted.
  def end_stream_leaving(tid) do
    [run_id] = active_runs(tid)
    HalC2.Orchestration.Recovery.leaving(true)
    kill_stream(tid)
    still_active? = run_id in active_runs(tid)
    result = restart()

    if still_active?,
      do: result,
      else: reply({:error, "the run was ended while the MC was stopping"}, [])
  end

  # A run whose runtime was killed as the MC stopped, which nothing drives any more
  # (the MC kept running), is stopped by the user: it settles as interrupted and keeps
  # a checkpoint of what it changed.
  def stop_undriven(tid) do
    [run_id] = active_runs(tid)
    ending = [run_id]
    HalC2.Orchestration.Recovery.leaving(true)
    [{pid, _}] = Registry.lookup(HalC2.Codex.Registry, tid)
    gone = Process.monitor(pid)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^gone, :process, _, _} -> :ok
    end

    _ = :sys.get_state(HalC2.Orchestration.TurnWatch)
    HalC2.Orchestration.Recovery.leaving(false)

    result = Orchestration.dispatch(user_stop(tid))
    {outcome, projection} = reply(result, ending)
    run = current(tid) |> StreamState.get("run") |> Map.fetch!(run_id)
    checkpoint = StreamState.get(current(tid), "checkpoint")[run["checkpointId"]]

    if run["status"] == "interrupted" and checkpoint == nil,
      do: {{:error, "the stopped run kept no checkpoint"}, projection},
      else: {outcome, projection}
  end

  defp user_stop(tid),
    do: %{"type" => "run.interrupt", "threadId" => tid, "stopDelegated" => true}

  # The user stops the running turn and Codex takes the stop but never ends the turn
  # (the fake ends none while `ignore-interrupt` exists): it goes on until the user's
  # Force stop (upstream #36331). Each question it waited on closes at the Stop, its card
  # too, so no client offers an answer to it (upstream #30695).
  def stop_stalled(tid) do
    ending = active_runs(tid)
    File.touch!(Process.get(:ignore_interrupt))
    [run] = ending
    {:ok, _} = Orchestration.dispatch(user_stop(tid))
    state = current(tid)

    {outcome, projection} =
      %{"type" => "run.force-stop", "threadId" => tid, "runId" => run}
      |> Orchestration.dispatch()
      |> reply(ending)

    File.rm!(Process.get(:ignore_interrupt))

    cancelled =
      for r <- StreamState.list(state, "runtime-request"), r["status"] == "cancelled", do: r["id"]

    open =
      for item <- StreamState.list(state, "turn-item"),
          item["requestId"] in cancelled,
          item["status"] in ~w(pending running waiting),
          do: item

    if open == [],
      do: {outcome, projection},
      else: {{:error, "cards of cancelled questions still open: #{inspect(open)}"}, projection}
  end

  defp kill_stream(tid) do
    [{pid, _}] = Registry.lookup(HalC2.Codex.Registry, tid)
    conn = :sys.get_state(pid).conn
    gone = Process.monitor(conn)
    Process.exit(conn, :kill)

    receive do
      {:DOWN, ^gone, :process, _, _} -> :ok
    end

    _ = :sys.get_state(pid)
    :ok
  end

  # The MC stops with turns running and boots again: provider runtimes go without
  # ending their turns, the streams come back from the store, and boot recovery
  # settles what was running.
  def restart do
    stop_providers()
    HalC2.Prop.restart_service(HalC2.Streams)
    # The streams wrote their sidebar rows as they stopped.
    _ = :sys.get_state(HalC2.Shell)
    subscribe()
    HalC2.Orchestration.Recovery.run()
    HalC2.Orchestration.Recovery.continue()
    reply({:ok, %{}}, [])
  end

  # The MC is killed with turns running (SIGKILL, a power cut): what the streams committed
  # is in the log, and the sidebar rows they had still to write are not (`hold_row/1`).
  # Before a client is served, every row is its thread's again.
  def restart_killed do
    stop_providers()

    HalC2.Prop.stop_service(HalC2.Shell)
    kill_streams()
    HalC2.Prop.restart_service(HalC2.Streams)
    HalC2.Prop.start_service(HalC2.Shell)
    subscribe()
    HalC2.Orchestration.Recovery.run()
    behind = Enum.reject(@threads, &row_current?/1)
    HalC2.Orchestration.Recovery.continue()
    reply(if(behind == [], do: {:ok, %{}}, else: {:rows_behind, behind}), [])
  end

  # The thread's sidebar row is written now and then not again before the MC stops: its next
  # write stays due, so a kill falls between the commits that follow and their row.
  def hold_row(tid) do
    :ok = HalC2.Streams.flush_shell(tid)
    :sys.replace_state(HalC2.Streams.ensure(tid), &%{&1 | shell_scheduled: make_ref()})
    reply({:ok, %{}}, [])
  end

  defp kill_streams do
    for {_, pid, _, _} <- DynamicSupervisor.which_children(HalC2.Streams.Supervisor) do
      gone = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^gone, :process, _, _}, @wait_ms
    end
  end

  # A thread not created yet has neither a state nor a row.
  defp row_current?(tid) do
    :ok = HalC2.Shell.sync()
    state = current(tid)

    StreamState.get(state, "thread")[tid] == nil or
      HalC2.Shell.row(node(), tid) == HalC2.Projection.row(HalC2.Store.path(), tid, state)
  end

  defp stop_providers do
    # The MC stops (`Recovery.stopping?/0`; its boot's recovery says it no longer is):
    # a plugin's run stopping with it leaves its turns to that recovery, as `:init`
    # stopping does, instead of failing them as a run stopping alone does.
    HalC2.Orchestration.Recovery.leaving(true)
    HalC2.Prop.restart_service(HalC2.Codex.Supervisor)
    # The bundled Codex plugin's sessions live under the plugin host.
    HalC2.Prop.restart_service(HalC2.Plugins)
    _ = :sys.get_state(HalC2.Plugins, 60_000)
    HalC2.Prop.restart_service(HalC2.Orchestration.TurnWatch)
  end

  # The MC stops with one runtime stuck past its shutdown limit, which kills it.
  def restart_stuck(tid) do
    HalC2.Orchestration.Recovery.leaving(true)

    case Registry.lookup(HalC2.Codex.Registry, tid) do
      [{pid, _}] ->
        gone = Process.monitor(pid)
        Process.exit(pid, :kill)

        receive do
          {:DOWN, ^gone, :process, _, _} -> :ok
        end

      [] ->
        :ok
    end

    _ = :sys.get_state(HalC2.Orchestration.TurnWatch)
    restart()
  end

  # The MC stops after `tid`'s provider turn ended, while its checkpoint was still to
  # be captured: the effect's record is left running. Boot recovery leaves the run to
  # the effect sweep, which captures the checkpoint and completes it.
  def restart_capturing(tid) do
    [run_id] = active_runs(tid)
    run = current(tid) |> StreamState.get("run") |> Map.fetch!(run_id)
    at = HalC2.Orchestration.Entities.now()
    id = "effect:checkpoint-#{System.unique_integer([:positive])}"

    HalC2.Store.put_meta(
      "effect:#{tid}:#{id}",
      JSON.encode!(%{
        "id" => id,
        "threadId" => tid,
        "type" => "checkpoint.capture",
        "lane" => "checkpoint",
        "status" => "running",
        "attempts" => 1,
        "delays" => [],
        "error" => nil,
        "args" => %{
          "cwd" => Process.get(:work),
          "scopeId" => tid,
          "runOrdinal" => run["ordinal"],
          "runId" => run_id,
          "rootNodeId" => run["rootNodeId"],
          "at" => at
        },
        "createdAt" => at,
        "updatedAt" => at
      })
    )

    {:ok, _} = restart()
    # Effects start after recovery, as at boot, and sweep the record.
    HalC2.Prop.restart_service(HalC2.Orchestration.Effects)
    :ok = HalC2.Orchestration.Effects.drain(tid)
    reply({:ok, %{}}, [run_id])
  end

  defp thread_command(command) do
    {result, ended} = ended_during(fn -> Orchestration.dispatch(command) end)
    reply(result, ended)
  end

  # `fun`'s result, and the runs that ended while it ran. A queued run the command
  # starts on an instance the project turned off fails as it starts, inside the
  # command, and its end starts the next queued one off the runtime's process: the
  # command waits on that as on any run it ends (`settled/3`). A run cancelled from the
  # queue starts nothing.
  defp ended_during(fun) do
    open =
      for tid <- @threads,
          run <- runs(current(tid)),
          open?(run),
          into: MapSet.new(),
          do: run["id"]

    result = fun.()

    ended =
      for tid <- @threads,
          run <- runs(current(tid)),
          run["id"] in open,
          not open?(run) and run["status"] != "cancelled",
          do: run["id"]

    {result, ended}
  end

  defp open?(run), do: run["status"] in ["queued" | @active]

  # The archived threads as a client that asks right after the command's reply gets
  # them (`orchestration.getArchivedShellSnapshot`): no waiting on the sidebar rows.
  defp archive_command(command) do
    result = Orchestration.dispatch(command)

    {:ok, %{"threads" => threads}} =
      Orchestration.handle("orchestration.getArchivedShellSnapshot", %{})

    {reply, projection} = reply(result, [])
    {reply, Map.put(projection, :archived, threads |> Enum.map(& &1["id"]) |> Enum.sort())}
  end

  # --- the real side ----------------------------------------------------------------

  defp subscribe, do: for(tid <- @threads, do: :ok = HalC2.Streams.subscribe(tid, self(), nil))

  defp current(tid), do: HalC2.Streams.Server.state(HalC2.Streams.ensure(tid))

  defp runs(state), do: state |> StreamState.list("run") |> Enum.sort_by(& &1["ordinal"])

  defp active_runs(tid, instance \\ nil),
    do:
      for(
        run <- runs(current(tid)),
        run["status"] in @active and instance in [nil, run["providerInstanceId"]],
        do: run["id"]
      )

  # The thread's newest run that ended, nil when none has.
  defp ended_run(tid) do
    ended = Enum.map(@ended, &to_string/1)

    runs(current(tid))
    |> Enum.filter(&(&1["status"] in ended))
    |> Enum.max_by(& &1["ordinal"], fn -> %{} end)
    |> Map.get("id")
  end

  # The thread's first run that ended; `stale_run?/1` says another ran since.
  defp stale_run(tid) do
    ended = Enum.map(@ended, &to_string/1)
    Enum.find(runs(current(tid)), &(&1["status"] in ended))["id"]
  end

  defp thread_instance(tid) do
    thread = StreamState.get(current(tid), "thread")[tid] || %{}
    thread["modelSelection"]["instanceId"] || thread["providerInstanceId"]
  end

  defp thread_mode(tid),
    do: (StreamState.get(current(tid), "thread")[tid] || %{})["interactionMode"]

  defp run_of(tid, msg) do
    case Enum.find(runs(current(tid)), &(&1["userMessageId"] == msg)) do
      %{"id" => id} -> id
      nil -> "run-of-#{msg}"
    end
  end

  # The command's reply, and every thread as it is once the command's effects landed.
  defp reply(result, ending) do
    reply = outcome(result)
    deadline = System.monotonic_time(:millisecond) + @wait_ms
    {reply, Map.new(@threads, &{&1, settled(&1, ending, deadline)})}
  end

  defp outcome({:ok, %{}}), do: :ok
  defp outcome(:lost), do: :lost
  defp outcome({:error, message}), do: {:error, message}
  defp outcome(other), do: {:unexpected, other}

  # Waits on the thread's stream until no run is starting and the runs in `ending` have
  # ended. A run's end starts the next queued one off the runtime's process, so when
  # one of this thread's runs ended, it also waits until a thread with nothing running
  # has no queued run that could start (an archived one starts none).
  defp settled(tid, ending, deadline) do
    flush(tid)
    state = current(tid)
    runs = runs(state)
    by_id = Map.new(runs, &{&1["id"], &1})
    ending = Enum.filter(ending, &Map.has_key?(by_id, &1))
    archived? = (StreamState.get(state, "thread")[tid] || %{})["archivedAt"] != nil
    texts = StreamState.get(state, "message")

    # Only a "wait" message's turn runs on; the rest (a limit stop, the continuation) end.
    ending? = fn run ->
      run["status"] in @active and
        not String.contains?((texts[run["userMessageId"]] || %{})["text"] || "", "wait")
    end

    quiet? =
      not Enum.any?(runs, &(&1["status"] in ~w(preparing starting))) and
        not Enum.any?(runs, ending?) and
        Enum.all?(ending, &(by_id[&1]["status"] not in @active)) and
        (ending == [] or archived? or Enum.any?(runs, &(&1["status"] in ~w(running waiting))) or
           not Enum.any?(runs, &(&1["status"] == "queued" and &1["queueHeld"] != true)))

    if quiet? do
      projection(state, tid)
    else
      receive do
        {:hal_c2_stream, ^tid, _} -> settled(tid, ending, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) ->
          {:timeout, projection(state, tid)}
      end
    end
  end

  defp flush(tid) do
    receive do
      {:hal_c2_stream, ^tid, _} -> flush(tid)
    after
      0 -> :ok
    end
  end

  defp projection(state, tid) do
    case StreamState.get(state, "thread")[tid] do
      nil ->
        nil

      thread ->
        # The continuation's id names the stop it continues; the model calls it
        # "resume:<the stop's message>".
        stops = Map.new(runs(state), &{&1["id"], &1["userMessageId"]})

        rename = fn
          "limit-resume:" <> rest = id ->
            case Regex.run(~r/^[^:]+:(run:[^:]+):/, rest) do
              [_, run] -> "resume:#{stops[run]}"
              nil -> id
            end

          id ->
            id
        end

        runs = Enum.map(runs(state), &Map.update(&1, "userMessageId", nil, rename))
        by_id = Map.new(runs, &{&1["id"], &1})
        items = StreamState.get(state, "turn-item")
        queued = Enum.filter(runs, &(&1["status"] == "queued"))
        positions = queued |> Enum.map(& &1["queuePosition"]) |> Enum.sort()

        # Positions are 1..n over the queued runs and nil on the rest.
        queue =
          if positions == Enum.to_list(1..length(queued)//1) and
               Enum.all?(runs, &(&1["status"] == "queued" or &1["queuePosition"] == nil)),
             do: queued |> Enum.sort_by(& &1["queuePosition"]) |> Enum.map(& &1["userMessageId"]),
             else:
               {:bad_positions,
                Enum.map(runs, &{&1["userMessageId"], &1["status"], &1["queuePosition"]})}

        user_messages =
          for {id, %{"role" => "user"} = m} <- StreamState.get(state, "message"), do: {id, m}

        messages =
          for {id, m} <- user_messages, into: %{} do
            item = items["turn-item:user:#{id}"]
            steered? = by_id[m["runId"]]["userMessageId"] != rename.(id)

            # Where the transcript has the message, and as what; a notification says
            # what the message reports and none of its text.
            shown =
              cond do
                item == nil ->
                  nil

                item["type"] == "notification" and item["summary"] != m["notification"]["summary"] ->
                  {:bad_item, item}

                item["type"] == "notification" and Map.has_key?(item, "text") ->
                  {:bad_item, item}

                # The fake answers a steer in the turn it joined, after it.
                steered? and not answered_after?(items, item, for_provider(m)) ->
                  {:unanswered, item}

                true ->
                  {by_id[item["runId"]]["userMessageId"], item["type"]}
              end

            {rename.(id), {m["text"], by_id[m["runId"]]["userMessageId"], shown}}
          end

        %{
          status:
            cond do
              thread["deletedAt"] -> :deleted
              thread["archivedAt"] -> :archived
              true -> :live
            end,
          title: thread["title"],
          instance: thread["modelSelection"]["instanceId"],
          rev: thread["selectionRevision"],
          runs:
            for(
              run <- runs,
              do:
                {run["userMessageId"], run["status"], run["queueHeld"] == true,
                 run["providerInstanceId"], by_id[run["steeredByRunId"]]["userMessageId"],
                 by_id[run["usageLimitContinuationOfRunId"]]["userMessageId"],
                 run["interactionMode"]}
            ),
          mode: thread["interactionMode"],
          ran: told_modes(runs),
          queue: queue,
          foreign: foreign(state, runs),
          marks: marks(state, by_id),
          messages: messages,
          steered: provider_steers(Enum.map(user_messages, fn {_, m} -> m end)),
          requests:
            for(
              {id, request} <- StreamState.get(state, "runtime-request"),
              [_, rid] <- [Regex.run(~r/^runtime-request:codex:(?:async:)?(ask-\d+)$/, id)],
              into: %{},
              do: {rid, request["status"]}
            ),
          plans:
            for(
              {"plan-" <> _ = id, %{"kind" => "proposed_plan"} = plan} <-
                StreamState.get(state, "plan"),
              into: %{},
              do: {id, %{status: plan["status"], by: plan["implementedByMessageId"]}}
            )
        }
    end
  end

  # The runs whose provider turn or provider thread another instance's Codex made: a
  # run's turn runs on its own instance, in a provider thread of that instance's. A run
  # names its provider turn through its active attempt; one not started yet has none.
  # The provider thread of runs whose conversation a later run replaced has no native
  # thread when that run failed before Codex opened the new one (`unopened?/2`).
  defp foreign(state, runs) do
    attempts = StreamState.get(state, "run-attempt")
    turns = StreamState.get(state, "provider-turn")
    threads = StreamState.get(state, "provider-thread")

    for %{"providerInstanceId" => instance} = run <- runs,
        turn = turns[(attempts[run["activeAttemptId"]] || %{})["providerTurnId"]],
        thread = threads[run["providerThreadId"]] || %{},
        not String.starts_with?(native(turn["nativeTurnRef"]), "#{instance}-turn-") or
          not (unopened?(thread, run) or
                 String.starts_with?(native(thread["nativeThreadRef"]), "#{instance}-thread-")) or
          thread["providerInstanceId"] != instance,
        do: {run["userMessageId"], instance, thread["id"], native(thread["nativeThreadRef"])}
  end

  # Whether the provider thread waits for a new conversation that began after `run`: a
  # run in the conversation it is at has had its native thread named.
  defp unopened?(thread, run),
    do:
      thread["nativeThreadRef"] == nil and
        run["ordinal"] < (thread["nativeSinceRunOrdinal"] || 0)

  defp native(ref), do: (ref || %{})["nativeId"] || ""

  # The provider threads whose unconfirmed mark (`unconfirmedRunId`) is wrong. A mark
  # names a run of its own provider thread that the provider has not been seen to
  # answer: never one that completed (its history would be handed over again for
  # nothing), nor another provider thread's (nothing would take it off). It says
  # through which earlier run the conversation holds the thread (`unconfirmedSince`),
  # and nothing does without one.
  defp marks(state, by_id) do
    for {id, thread} <- StreamState.get(state, "provider-thread"),
        wrong_mark?(id, thread["unconfirmedRunId"], thread["unconfirmedSince"], by_id),
        do: {id, thread["unconfirmedRunId"], thread["unconfirmedSince"]}
  end

  defp wrong_mark?(_id, nil, nil, _by_id), do: false

  defp wrong_mark?(id, run_id, since, by_id) do
    case by_id[run_id] do
      %{"providerThreadId" => ^id, "status" => status, "ordinal" => ordinal}
      when status != "completed" and is_integer(since) and since < ordinal ->
        false

      _ ->
        true
    end
  end

  defp answered_after?(items, item, text) do
    Enum.any?(Map.values(items), fn answer ->
      answer["text"] == "steered: " <> text and answer["runId"] == item["runId"] and
        answer["ordinal"] > item["ordinal"]
    end)
  end

  # The texts of the messages whose `turn/steer` requests Codex took, once for every
  # request. Every generated text names its message (`wait m3`, `wait m3 edit 1`), so a
  # text is one message's, and a message steered twice is in the list twice.
  defp provider_steers(messages) do
    texts = Map.new(messages, &{for_provider(&1), &1["text"]})

    (steer_requests() -- Process.get(:refused_steers))
    |> Enum.flat_map(&List.wrap(texts[&1]))
    |> Enum.sort()
  end

  # What Codex is sent for a message: its text with the context it links to (#3089), then
  # where each of its files is saved.
  defp for_provider(message) do
    files = message["attachments"] || []

    message["text"]
    |> HalC2.ComposerContext.for_provider(message["context"], files)
    |> HalC2.Attachments.prompt_text(
      for file <- files do
        %{
          type: file["type"],
          name: file["name"],
          source: file["source"],
          path: HalC2.Attachments.path(file)
        }
      end
    )
  end

  # The texts of every `turn/steer` Codex was sent, in order.
  defp steer_requests,
    do: requests(:steer_log, "turn/steer", &hd(&1["input"])["text"])

  # The mode Codex was told at each turn it was asked to start, by the message its text
  # ends with (a switch between instances puts the history it hands over ahead of it).
  defp told_modes(runs) do
    starts =
      requests(:start_log, "turn/start", fn params ->
        text = Enum.map_join(params["input"], "\n", &(&1["text"] || ""))
        {text, params["collaborationMode"]["mode"]}
      end)

    for %{"userMessageId" => msg} <- runs,
        {text, mode} <- starts,
        starts?(text, msg),
        into: %{},
        do: {msg, mode}
  end

  # Whether a turn's text is this message's own: "wait m3", "usage limit m3", "wait m3 edit
  # 1", or a question's answer ("wait ask-1").
  defp starts?(text, msg) do
    own = Regex.replace(~r/\A(?:<(\w+)>\n.*?\n<\/\1>\n\n)+/s, text, "")
    id = msg |> String.split(":") |> List.last()
    not String.starts_with?(msg, "resume:") and own =~ ~r/^(?:wait|usage limit) #{id}(?![\w-])/
  end

  # What Codex was asked under `method`, in order, as `read` takes it from the params.
  # Each call reads only the lines the log gained since the last (`key` holds where it
  # stopped and what it read), up to the last complete one.
  defp requests(key, method, read) do
    {offset, taken} = Process.get(key)

    added =
      case File.open(Process.get(:codex_log), [:read, :binary]) do
        {:ok, io} ->
          {:ok, _} = :file.position(io, offset)
          data = IO.binread(io, :eof)
          File.close(io)
          if is_binary(data), do: data, else: ""

        {:error, :enoent} ->
          ""
      end

    complete =
      case :binary.matches(added, "\n") do
        [] -> ""
        newlines -> binary_part(added, 0, elem(List.last(newlines), 0) + 1)
      end

    taken =
      taken ++
        for line <- String.split(complete, "\n", trim: true),
            %{"method" => ^method, "params" => params} <- [JSON.decode!(line)],
            do: read.(params)

    Process.put(key, {offset + byte_size(complete), taken})
    taken
  end
end
