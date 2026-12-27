defmodule HalC2.OpencodeSteerPropTest do
  import HalC2.Test.Shell, only: [sh: 1]

  @moduledoc """
  A state machine over one OpenCode thread (`HalC2.Acp.ThreadRuntime`) driven through
  the orchestration commands a client sends: send a message whose turn runs until it is
  steered or stopped, either joining the steer into its running loop or ending that loop,
  or failing it, as the steer lands (so OpenCode answers the steer in a loop of its own);
  steer the running turn, with a message whose own loop answers, fails, or keeps working
  until the next steer joins, ends or fails it; interrupt it; rename the thread; send a
  message and stop it while its session opens, which never reaches OpenCode (#1737) and
  goes along ahead of the next message (hal-c2#4060, `HalC2.HandoffDeltaPropTest`);
  send a message whose turn ignores the stop, so the stop is marked unanswered with the
  turn still running, and finish that turn later on its own, which still ends it
  interrupted and shows its late answer (upstream #34840); stop such a turn just before
  the MC goes down, so the watch on the stop goes with it; restart the MC while such a
  turn runs, the next one adopting its program, which runs durable: a stop still
  unanswered is watched again and marked once its time is up (hal-c2#3374); stop a turn
  and have the MC go after recording the stop but before sending it, the next one
  sending it on adopting the program (hal-c2#3375); queue a
  message behind the running turn and crash the runtime running it, which fails the
  turn and runs the message on a new runtime, not the dying one (main check
  50702864003).

  Turns run on the fake `opencode acp` in `test/support/fake_acp.py`. The model checks
  that each turn ends once, with the status of the last loop it ran (a failed loop
  followed by one that answers completes the turn), and that every steer's answer is
  recorded in the thread, whichever way OpenCode ran it. A steer's
  answer follows the turn's prompt's at once, so a runtime that read them out of order
  would end the turn with the wrong one. After each command the test
  waits on the thread's stream until the runs it ended have ended and a running turn has
  started, and a loop that keeps working has shown its answer. Stopped, a turn ends at
  its prompt's answer, since a steer may never be answered, so text from a loop the MC
  had not seen yet is not the turn's: the test stops a turn only once it has seen them.

  Every turn OpenCode was prompted with is named by its own message in OpenCode's session
  (`nativeTurnRef`), where a rewind or a fork cuts, as soon as it shows any output: one
  that is stopped and never ends, or that a crash ends, is named too (upstream #24552).
  OpenCode 2 has no way to tell the message, so none of its turns is named.

  OpenCode's session carries the thread's name from each turn's prompt: a rename shows
  there at the next turn, never in the middle of one (a steer does not retitle it).

  The program is an OpenCode 1, which runs a server beside ACP, or an OpenCode 2, which
  has none and refuses to start when asked for one (#3914). A thread does the same on
  either, except that nothing can title a version 2 session: it keeps the title OpenCode
  gives it at its first prompt.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Orchestration.Recovery
  alias HalC2.Subprocess.Durable

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @tid "opencode-thread"
  @model %{"instanceId" => "opencode", "model" => "default"}
  @fake_acp Path.expand("../../test/support/fake_acp.py", __DIR__)
  @active ~w(preparing starting running waiting)
  @wait_ms 10_000
  @stop_ms 300

  property "an OpenCode thread records every steer's answer in the turn it steered",
    numtests: HalC2.Prop.numtests(20),
    max_size: 12 do
    forall cmds <- commands_on(oneof(["1.18.0", "2.4.5"])) do
      [{:init, %{version: version}} | _] = cmds

      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("opencode-steer")
            work = Path.join(home, "work")
            File.mkdir_p!(work)
            {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
            sessions = Path.join(home, "opencode-sessions")
            System.put_env("FAKE_ACP_VERSION", version)
            System.put_env("FAKE_ACP_SESSIONS", sessions)
            System.put_env("FAKE_ACP_HOLD_OPEN", Path.join(home, "hold-open"))
            System.put_env("FAKE_ACP_TRACE", Path.join(home, "opencode.trace"))
            # The MC's deadlines scaled in their order: a stop is marked unanswered
            # after an ACP agent's deadline to answer a cancel would have passed.
            Application.put_env(:hal_c2, :acp_cancel_timeout_ms, 100)
            Application.put_env(:hal_c2, :stop_unanswered_ms, @stop_ms)
            # Durable, so the program outlives the MC that started it (`restart/0`).
            {:ok, _} = Application.ensure_all_started(:erlexec)
            Application.put_env(:hal_c2, :durable_programs, true)
            bin = install_fake(home)

            HalC2.Prop.start_services([
              {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
              HalC2.Streams,
              HalC2.Shell,
              HalC2.Orchestration.TurnWatch,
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
              HalC2.Settings
            ])

            HalC2.Acp.forget("opencode")

            {:ok, _} =
              HalC2.Settings.put(
                %{"providers" => %{"opencode" => %{"binaryPath" => bin}}},
                elem(HalC2.Settings.get(), 1)
              )

            create(work)
            :ok = HalC2.Streams.subscribe(@tid, self(), nil)
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()
            HalC2.Acp.forget("opencode")
            System.delete_env("FAKE_ACP_VERSION")
            System.delete_env("FAKE_ACP_SESSIONS")
            System.delete_env("FAKE_ACP_HOLD_OPEN")
            System.delete_env("FAKE_ACP_TRACE")
            Application.delete_env(:hal_c2, :acp_cancel_timeout_ms)
            Application.delete_env(:hal_c2, :stop_unanswered_ms)
            Application.put_env(:hal_c2, :durable_programs, false)
            Recovery.leaving(false)

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate([version | command_names(cmds)])
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model ----------------------------------------------------------------------

  # runs: [{msg, status}] in the order they were made; turn: the running turn's msg,
  # and how its current loop takes a steer (:ignores: it ignores the stop); stopped:
  # whether that turn ignored a stop, marked unanswered (true) or not yet, its watch
  # gone with the MC (:unwatched); replies: the steers' and late answers, in order;
  # title: the thread's; session_title: OpenCode's session's (nil before a turn);
  # unsent: the msgs OpenCode was never prompted with.
  def initial_state, do: initial_state("1.18.0")

  defp initial_state(version),
    do: %{
      version: version,
      runs: [],
      turn: nil,
      how: nil,
      stopped: false,
      replies: [],
      next: 1,
      title: "OpenCode",
      session_title: nil,
      unsent: []
    }

  defp commands_on(version),
    do: let(version <- version, do: commands(__MODULE__, initial_state(version)))

  defp rename, do: {:call, __MODULE__, :rename, [oneof(["OpenCode", "Fix login", "Fix it"])]}

  def command(%{turn: nil, next: next}) do
    frequency([
      {4, {:call, __MODULE__, :send, ["m#{next}", oneof([:joins, :ends, :fails, :ignores])]}},
      {1, {:call, __MODULE__, :stop_opening, ["m#{next}"]}},
      {1, rename()}
    ])
  end

  def command(%{turn: turn, how: :ignores, stopped: true}),
    do:
      frequency([
        {3, {:call, __MODULE__, :finish_late, [turn]}},
        {1, {:call, __MODULE__, :restart, []}},
        {1, rename()}
      ])

  def command(%{how: :ignores, stopped: :unwatched}),
    do: {:call, __MODULE__, :restart, []}

  def command(%{how: :ignores}),
    do:
      frequency([
        {3, {:call, __MODULE__, :interrupt, [:ignores]}},
        {2, {:call, __MODULE__, :stop_before_restart, []}},
        {1, {:call, __MODULE__, :stop_unsent_before_restart, [:ignores]}},
        {1, {:call, __MODULE__, :restart, []}},
        {1, rename()}
      ])

  # `how` is the turn's, for the harness to know whether the steer ends its loop.
  def command(%{next: next, how: how}) do
    outcome = oneof([:answers, :fails, {:keeps, oneof([:joins, :ends, :fails])}])

    frequency([
      {3, {:call, __MODULE__, :steer, ["m#{next}", outcome, how]}},
      {1, {:call, __MODULE__, :interrupt, [how]}},
      {1, {:call, __MODULE__, :stop_unsent_before_restart, [how]}},
      {1, {:call, __MODULE__, :crash, ["m#{next}", oneof([:joins, :ends, :fails])]}},
      {1, rename()}
    ])
  end

  def precondition(%{turn: turn}, {:call, _, :send, _}), do: turn == nil
  def precondition(%{turn: turn}, {:call, _, :stop_opening, _}), do: turn == nil
  def precondition(_state, {:call, _, :rename, _}), do: true

  def precondition(%{turn: turn, how: how}, {:call, _, :steer, [_, _, steered]}),
    do: turn != nil and steered == how and how != :ignores

  def precondition(%{turn: turn, how: how, stopped: stopped}, {:call, _, :interrupt, [stopping]}),
    do: turn != nil and stopping == how and stopped == false

  def precondition(%{turn: turn, stopped: stopped}, {:call, _, :finish_late, [msg]}),
    do: stopped == true and turn == msg

  def precondition(%{how: how, stopped: stopped}, {:call, _, :stop_before_restart, []}),
    do: how == :ignores and stopped == false

  def precondition(%{how: how}, {:call, _, :restart, []}), do: how == :ignores

  def precondition(
        %{turn: turn, how: how, stopped: stopped},
        {:call, _, :stop_unsent_before_restart, [stopping]}
      ),
      do: turn != nil and stopping == how and stopped == false

  def precondition(%{turn: turn, how: how}, {:call, _, :crash, _}),
    do: turn != nil and how != :ignores

  def precondition(%{turn: turn}, {:call, _, _, _}), do: turn != nil

  def next_state(state, _result, {:call, _, :send, [msg, how]}) do
    runs = state.runs ++ [{msg, "running"}]

    %{
      state
      | next: state.next + 1,
        runs: runs,
        turn: msg,
        how: how,
        stopped: false,
        session_title: session_title_after(state)
    }
  end

  def next_state(state, _result, {:call, _, :rename, [title]}), do: %{state | title: title}

  # Stopped while its session opened, the turn ends interrupted and its prompt, which
  # would have named the session, never goes out.
  def next_state(state, _result, {:call, _, :stop_opening, [msg]}),
    do: %{
      state
      | next: state.next + 1,
        runs: state.runs ++ [{msg, "interrupted"}],
        unsent: [msg | state.unsent]
    }

  # A steer the turn's loop takes in answers with it; one in a loop of its own ends the
  # turn as that loop does, or keeps the turn running, its loop now the one the next
  # steer lands in. The last loop's answer is the turn's, whatever came before it.
  def next_state(state, _result, {:call, _, :steer, [msg, outcome, _how]}) do
    state = %{state | next: state.next + 1}
    answer = "steered: " <> steer_text(msg, outcome)

    case outcome do
      _ when state.how == :joins -> end_turn(state, "completed", [answer])
      :answers -> end_turn(state, "completed", [answer])
      :fails -> end_turn(state, "failed")
      {:keeps, how} -> %{state | how: how, replies: state.replies ++ [answer]}
    end
  end

  # A turn that ignores the stop keeps running, its stop marked unanswered; when it
  # finishes on its own it ends interrupted all the same, with its late answer.
  def next_state(state, _result, {:call, _, :interrupt, [:ignores]}), do: %{state | stopped: true}
  def next_state(state, _result, {:call, _, :interrupt, _}), do: end_turn(state, "interrupted")

  def next_state(state, _result, {:call, _, :finish_late, [msg]}),
    do: end_turn(state, "interrupted", [late(msg)])

  # Stopped as the MC goes down, the stop is not marked: its watch went with that MC.
  def next_state(state, _result, {:call, _, :stop_before_restart, []}),
    do: %{state | stopped: :unwatched}

  # The next MC adopts the turn, still running, and watches its stop again: one whose
  # time is up is marked unanswered.
  def next_state(%{stopped: :unwatched} = state, _result, {:call, _, :restart, []}),
    do: %{state | stopped: true}

  def next_state(state, _result, {:call, _, :restart, []}), do: state

  # The next MC sends the stop the last one recorded but never sent: the turn ends
  # interrupted, or, one that ignores it, runs on with its stop marked unanswered.
  def next_state(state, _result, {:call, _, :stop_unsent_before_restart, [:ignores]}),
    do: %{state | stopped: true}

  def next_state(state, _result, {:call, _, :stop_unsent_before_restart, _}),
    do: end_turn(state, "interrupted")

  # The crashed runtime's turn fails; the message queued behind it is the running turn.
  def next_state(state, result, {:call, _, :crash, [msg, how]}),
    do: state |> end_turn("failed") |> next_state(result, {:call, __MODULE__, :send, [msg, how]})

  # OpenCode 2 has no server to tell which message began a turn.
  defp names_turns?(version), do: not String.starts_with?(version, "2.")

  # OpenCode's session's title once a prompt reached it.
  defp session_title_after(%{version: "2." <> _}), do: "OpenCode's own title"
  defp session_title_after(state), do: state.title

  # `last`: the answer of the loop that ended the turn.
  defp end_turn(%{turn: turn} = state, status, last \\ []) do
    runs = Enum.map(state.runs, fn {m, s} -> if m == turn, do: {m, status}, else: {m, s} end)
    %{state | runs: runs, turn: nil, how: nil, stopped: false, replies: state.replies ++ last}
  end

  def postcondition(state, call, {reply, projection}) do
    model = next_state(state, nil, call)

    reply == :ok and
      projection == %{
        runs: model.runs,
        replies: model.replies,
        title: model.session_title,
        turns:
          for(
            {msg, _} <- model.runs,
            names_turns?(model.version),
            msg not in model.unsent,
            do: msg
          ),
        unanswered: if(model.stopped == true, do: [model.turn], else: [])
      }
  end

  # --- commands ---------------------------------------------------------------------

  defp create(work) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "OpenCode",
        "modelSelection" => @model,
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })
  end

  # `how`: whether the turn's loop takes a steer in (:joins), or ends (:ends) or fails
  # (:fails) as it lands, or ignores the stop (:ignores).
  def send(msg, how),
    do:
      reply(
        Orchestration.dispatch(message(msg, send_text(msg, how), "queue_after_active", "auto")),
        []
      )

  defp send_text(msg, :joins), do: "wait #{msg}"
  defp send_text(msg, :ends), do: "wait #{msg}, it ends as steered"
  defp send_text(msg, :fails), do: "wait #{msg}, it fails as steered"
  defp send_text(msg, :ignores), do: "wait #{msg}, it ignores the stop"

  defp late(msg), do: "late: " <> send_text(msg, :ignores)

  # Queues `msg` (`how` as for `send/2`) behind the running turn, then crashes the
  # runtime running it, as a bug in any of its callbacks would.
  def crash(msg, how) do
    ending = active_runs()

    queued =
      Orchestration.dispatch(message(msg, send_text(msg, how), "queue_after_active", "auto"))

    [{runtime, _}] = Registry.lookup(HalC2.Acp.Registry, @tid)
    ref = Process.monitor(runtime)

    try do
      GenServer.call(runtime, :crash)
    catch
      :exit, _ -> :ok
    end

    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    after
      @wait_ms -> :ok
    end

    reply(queued, ending, [], msg)
    await_prompted()
    reply(queued, ending, [], msg)
  end

  # Waits until the running turn's prompt is out. Its run starts just before the runtime
  # names OpenCode's session and sends the prompt, in the one call that starts the turn,
  # so once the runtime answers another it has done both. A message sent to an idle
  # thread is answered after that call; one the queue starts is not.
  defp await_prompted do
    case Registry.lookup(HalC2.Acp.Registry, @tid) do
      [{runtime, _}] -> :sys.get_state(runtime, @wait_ms)
      [] -> :ok
    end
  end

  # `outcome`: whether the steer's loop, if it runs one of its own, answers, fails, or
  # keeps working (`{:keeps, how}`, `how` as for `send/2`); `how`: the turn's.
  def steer(msg, outcome, how) do
    text = steer_text(msg, outcome)

    result = Orchestration.dispatch(message(msg, text, "start_immediately", "steer"))

    # A loop of its own that keeps working ends no run, and shows its answer.
    if match?({:keeps, _}, outcome) and how != :joins,
      do: reply(result, [], replies: "steered: " <> text),
      else: reply(result, active_runs())
  end

  defp steer_text(msg, :answers), do: "steer #{msg}"
  defp steer_text(msg, :fails), do: "steer #{msg}, its loop fails"
  defp steer_text(msg, {:keeps, :joins}), do: "steer #{msg}, it keeps working"
  defp steer_text(msg, {:keeps, :ends}), do: "steer #{msg}, it keeps working, it ends as steered"

  defp steer_text(msg, {:keeps, :fails}),
    do: "steer #{msg}, it keeps working, it fails as steered"

  def rename(title) do
    result =
      Orchestration.dispatch(%{
        "type" => "thread.metadata.update",
        "commandId" => "rename-#{System.unique_integer([:positive])}",
        "threadId" => @tid,
        "title" => title
      })

    reply(result, [])
  end

  # Sends `msg` to a runtime that must open its session again (the thread's is released,
  # as an idle one is), holds the opening in the fake, and stops the turn while it waits.
  # The reply is :ok only if both the send and the stop are, and no prompt went out.
  def stop_opening(msg) do
    case Registry.lookup(HalC2.Acp.Registry, @tid) do
      [{runtime, _}] -> :ok = GenServer.call(runtime, :release)
      [] -> :ok
    end

    hold = System.fetch_env!("FAKE_ACP_HOLD_OPEN")
    File.write!(hold, "")
    opening = trace_openings(true)
    text = "stopped #{msg}"

    sending =
      Task.async(fn ->
        Orchestration.dispatch(message(msg, text, "queue_after_active", "auto"))
      end)

    receive do
      {:trace, _, :call, _} -> :ok
    after
      @wait_ms -> :ok
    end

    trace_openings(not opening)

    stop =
      Task.async(fn ->
        Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => @tid})
      end)

    interrupt_requested(msg, System.monotonic_time(:millisecond) + @wait_ms)
    File.rm!(hold)
    sent = Task.await(sending, @wait_ms)
    stopped = Task.await(stop, @wait_ms)
    flush_traces()

    prompted? =
      case File.read(System.fetch_env!("FAKE_ACP_TRACE")) do
        {:ok, lines} -> String.contains?(lines, text)
        _ -> false
      end

    {reply, projection} = reply(sent, [])

    cond do
      prompted? -> {{:prompted, msg}, projection}
      reply != :ok -> {reply, projection}
      true -> reply(stopped, [])
    end
  end

  # Traces the runtime's session openings to this process while `on`.
  defp trace_openings(on) do
    for fun <- [:call, :ask] do
      spec =
        if on,
          do:
            for(m <- ~w(session/new session/resume session/load), do: {[:_, m, :_, :_], [], []}),
          else: false

      :erlang.trace_pattern({HalC2.JsonRpc.Connection, fun, 4}, spec, [:global])
    end

    :erlang.trace(:all, on, [:call | if(on, do: [{:tracer, self()}], else: [])])
    on
  end

  defp flush_traces do
    receive do
      {:trace, _, _, _} -> flush_traces()
    after
      0 -> :ok
    end
  end

  # Waits until the stop of `msg`'s run is recorded in the thread.
  defp interrupt_requested(msg, deadline) do
    state = current()
    items = StreamState.get(state, "turn-item")

    requested? =
      Enum.any?(
        runs(state),
        &(&1["userMessageId"] == msg and
            items["turn-item:run:#{&1["id"]}:signal:interrupt-request"] != nil)
      )

    unless requested? do
      receive do
        {:hal_c2_stream, @tid, _} -> interrupt_requested(msg, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> :timeout
      end
    end
  end

  # `how`: the turn's. One that ignores the stop keeps running until its stop is marked
  # unanswered.
  def interrupt(:ignores) do
    running = for run <- runs(current()), run["status"] in @active, do: run["userMessageId"]
    result = Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => @tid})
    reply(result, [], Enum.map(running, &{:unanswered, &1}))
  end

  def interrupt(_how) do
    ending = active_runs()
    reply(Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => @tid}), ending)
  end

  # Stops the turn, which ignores it, just before the MC goes down (`restart/0`): the
  # watch on the stop goes with the MC. That MC watches for longer than the case runs, so
  # only the next one can mark the stop; `restart/0` puts the time back.
  def stop_before_restart do
    Application.put_env(:hal_c2, :stop_unanswered_ms, 600_000)
    result = Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => @tid})
    reply(result, [])
  end

  # Records the stop of the running turn as `run.interrupt` does, and the MC goes down
  # before that stop's effect asks the runtime, so the program's save holds no stop
  # (`restart/0`). The next MC sends it on adopting the program (hal-c2#3375).
  def stop_unsent_before_restart(how) do
    ending = if how == :ignores, do: [], else: active_runs()

    :ok =
      HalC2.Streams.transact(@tid, :thread, fn state ->
        [run] = for run <- runs(state), run["status"] in @active, do: run
        id = "turn-item:run:#{run["id"]}:signal:interrupt-request"

        ids = %{
          thread: @tid,
          run: run["id"],
          root_node: run["rootNodeId"],
          provider_thread: run["providerThreadId"]
        }

        fields = %{
          "title" => "Interrupt requested",
          "message" => "Interrupt requested",
          "stoppedBy" => "user",
          "holdQueue" => true
        }

        item =
          Orchestration.Entities.turn_item(
            ids,
            id,
            "run_interrupt_request",
            Orchestration.next_ordinal(state),
            "completed",
            Orchestration.Entities.now(),
            fields
          )

        {[Orchestration.create("turn-item", id, item)], :ok}
      end)

    restart(ending)
  end

  # The MC goes down, its watch and streams too, once the program has saved where its turn is, and
  # the next one settles what it left and adopts the program (`Recovery.run/0`,
  # `Recovery.continue/0`). It shows a stop still unanswered once that stop's time is up,
  # and the runs in `ending` ended.
  def restart(ending \\ []) do
    Application.put_env(:hal_c2, :stop_unanswered_ms, @stop_ms)
    [{runtime, _}] = Registry.lookup(HalC2.Acp.Registry, @tid)
    await_saved(:sys.get_state(runtime), System.monotonic_time(:millisecond) + @wait_ms)
    %{conn: conn} = :sys.get_state(runtime)
    ref = Process.monitor(conn)
    Recovery.leaving(true)
    GenServer.stop(runtime, :shutdown)

    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    after
      @wait_ms -> raise "the connection outlived its runtime"
    end

    # In the MC's order, down and up: the watch holds the time of the turn's stop.
    :ok = HalC2.Prop.stop_service(HalC2.Orchestration.TurnWatch)
    :ok = HalC2.Prop.restart_service(HalC2.Streams)
    :ok = HalC2.Streams.subscribe(@tid, self(), nil)
    Recovery.leaving(false)
    Recovery.run()
    :ok = HalC2.Prop.start_service(HalC2.Orchestration.TurnWatch)
    :ok = Recovery.continue()

    stopped =
      for run <- runs(current()),
          run["status"] in @active,
          run["id"] not in ending,
          StreamState.get(current(), "turn-item")[
            "turn-item:run:#{run["id"]}:signal:interrupt-request"
          ],
          do: {:unanswered, run["userMessageId"]}

    reply({:ok, %{}}, ending, stopped)
  end

  # Waits until the program's checkpoint has the runtime's turn, stopped if it is.
  defp await_saved(%{turn: %{ids: %{run: run}}, interrupted: stopped} = runtime, deadline) do
    saved? =
      with %{dir: dir} <- Durable.survivors_peek()[@tid],
           {:ok, binary} <- File.read(Path.join(dir, "snapshot")),
           %{state: %{turn: %{ids: %{run: ^run}}} = saved} <- :erlang.binary_to_term(binary) do
        saved.interrupted == stopped
      else
        _ -> false
      end

    cond do
      saved? -> :ok
      System.monotonic_time(:millisecond) > deadline -> raise "no checkpoint of run #{run}"
      true -> Process.sleep(10) && await_saved(runtime, deadline)
    end
  end

  # Lets the turn of `msg`, which ignored its stop, finish on its own (the fake's
  # `stop_waiting`): it ends, and shows its late answer, only if the MC still holds
  # its connection.
  def finish_late(msg) do
    trace = System.fetch_env!("FAKE_ACP_TRACE")
    ending = active_runs()
    File.write!(trace <> ".finish", "")
    System.cmd("kill", ["-USR1", File.read!(trace <> ".waiting")], stderr_to_stdout: true)
    reply({:ok, %{}}, ending, replies: late(msg))
  end

  defp message(msg, text, mode, intent) do
    %{
      "type" => "message.dispatch",
      "threadId" => @tid,
      "messageId" => msg,
      "text" => text,
      "attachments" => [],
      "modelSelection" => @model,
      "dispatchMode" => %{"type" => mode},
      "deliveryIntent" => intent
    }
  end

  # --- the real side ----------------------------------------------------------------

  defp install_fake(home) do
    bin = Path.join([home, "bin", "opencode"])
    File.mkdir_p!(Path.dirname(bin))
    File.write!(bin, "#!/bin/sh\nexec python3 -u #{sh(@fake_acp)} \"$@\"\n")
    File.chmod!(bin, 0o755)
    bin
  end

  defp current, do: HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))

  defp runs(state), do: state |> StreamState.list("run") |> Enum.sort_by(& &1["ordinal"])

  defp active_runs, do: for(run <- runs(current()), run["status"] in @active, do: run["id"])

  # `until`: what the thread shows once it settled, an answer (`replies:`) or a running
  # turn's stop marked unanswered (`unanswered:`, its msg); `started`: a message whose
  # run must have started by then.
  defp reply(result, ending, until \\ [], started \\ nil) do
    reply =
      case result do
        {:ok, %{}} -> :ok
        {:error, message} -> {:error, message}
        other -> {:unexpected, other}
      end

    {reply, settled(ending, until, started, System.monotonic_time(:millisecond) + @wait_ms)}
  end

  # Waits until the runs in `ending` ended, `started` has a run, no run is still
  # starting, and the thread shows `until`.
  defp settled(ending, until, started, deadline) do
    flush()
    state = current()
    by_id = Map.new(runs(state), &{&1["id"], &1})

    quiet? =
      not Enum.any?(runs(state), &(&1["status"] in ~w(preparing starting))) and
        Enum.all?(ending, &(by_id[&1] == nil or by_id[&1]["status"] not in @active)) and
        (started == nil or Enum.any?(runs(state), &(&1["userMessageId"] == started)))

    projection = projection(state)

    # A running turn is named at its first output, just after its run starts, where
    # OpenCode has a server to name it from.
    quiet? =
      quiet? and
        (not names_turns?(System.get_env("FAKE_ACP_VERSION")) or
           Enum.all?(
             runs(state),
             &(&1["status"] not in @active or &1["userMessageId"] in projection.turns)
           ))

    # OpenCode 2 titles its session itself as it reads the first prompt, which the thread
    # shows nothing of.
    untitled? = projection.title == nil and active_runs() != []
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    cond do
      not quiet? or
          not Enum.all?(until, fn {key, value} -> value in Map.fetch!(projection, key) end) ->
        receive do
          {:hal_c2_stream, @tid, _} -> settled(ending, until, started, deadline)
        after
          left -> {:timeout, projection}
        end

      untitled? and left > 0 ->
        Process.sleep(10)
        settled(ending, until, started, deadline)

      true ->
        projection
    end
  end

  defp flush do
    receive do
      {:hal_c2_stream, @tid, _} -> flush()
    after
      0 -> :ok
    end
  end

  defp projection(state) do
    items = StreamState.get(state, "turn-item")

    %{
      runs: for(run <- runs(state), do: {run["userMessageId"], run["status"]}),
      replies:
        for(
          m <- state |> StreamState.list("message") |> Enum.sort_by(& &1["createdAt"]),
          m["role"] == "assistant" and String.starts_with?(m["text"] || "", ["steered:", "late:"]),
          do: m["text"] |> String.trim_trailing() |> own_answer()
        ),
      title: session_title(state),
      turns: native_turns(state),
      # The running turns whose stop is marked unanswered.
      unanswered:
        for(
          run <- runs(state),
          run["status"] in @active,
          items["turn-item:run:#{run["id"]}:signal:interrupt-request"]["unresponsiveAt"],
          do: run["userMessageId"]
        )
    }
  end

  # The turns named by the message that began them in the session the fake OpenCode keeps,
  # by their own message's id. Every text names its message (`send_text/2`).
  defp native_turns(state) do
    texts =
      for session <- Path.wildcard(Path.join(System.get_env("FAKE_ACP_SESSIONS"), "*.json")),
          %{"info" => %{"id" => id, "role" => "user"}, "parts" => [%{"text" => text} | _]} <-
            session |> File.read!() |> JSON.decode!(),
          into: %{},
          do: {id, own_text(text)}

    named =
      for turn <- StreamState.list(state, "provider-turn"),
          text = texts[get_in(turn, ["nativeTurnRef", "nativeId"])],
          into: %{},
          do: {turn["nodeId"], text}

    for run <- runs(state),
        msg = run["userMessageId"],
        (named[run["rootNodeId"]] || "") =~ ~r/^wait #{msg}\b/,
        do: msg
  end

  # What the user wrote of a prompt: a message OpenCode was never prompted with goes along
  # ahead of the next one (hal-c2#4060, `HalC2.Orchestration.Handoff.prompt/2`).
  defp own_text(prompt), do: prompt |> String.split("\n\n") |> List.last()

  # A late answer repeats the whole prompt.
  defp own_answer("late: " <> prompt), do: "late: " <> own_text(prompt)
  defp own_answer(answer), do: answer

  # The title the fake OpenCode keeps for the thread's session, nil before it has one.
  defp session_title(state) do
    with [thread | _] <- Map.values(StreamState.get(state, "thread")),
         %{} = provider_thread <-
           StreamState.get(state, "provider-thread")[thread["activeProviderThreadId"]],
         id when is_binary(id) <- get_in(provider_thread, ["nativeThreadRef", "nativeId"]),
         {:ok, title} <- File.read(Path.join(System.get_env("FAKE_ACP_SESSIONS"), "#{id}.title")) do
      title
    else
      _ -> nil
    end
  end
end
