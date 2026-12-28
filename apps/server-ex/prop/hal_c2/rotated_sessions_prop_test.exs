defmodule HalC2.RotatedSessionsPropTest do
  @moduledoc """
  A state machine over two threads, each on its own Codex instance (`t1` on `codex`,
  `t2` on `codex-work`), whose sessions see their instances' secrets change
  (`Orchestration.release_instances/2`, as a Settings refresh and a ChatGPT sign-out
  call it) while a turn runs or while idle (hal-c2#2994):

  - an idle session on a changed instance stops at once, and the call names its thread;
  - a session mid-turn goes on in the same runtime, and stops once that turn ends, so
    the thread's next turn starts afresh; a second change while the turn still runs
    stops it once, not twice;
  - a message queued behind that turn starts in a new runtime when the turn ends, not
    in the old one (`Orchestration.start_next/1`), and one queued behind a turn whose
    secrets did not change goes on in the same runtime;
  - a message sent straight to the thread once that turn ended, before what follows the
    end has run, starts in a new runtime too (hal-c2#3048), and what follows the end,
    running late, leaves that runtime alone;
  - a session mid-turn that stops for another reason first (its runtime crashes) needs
    nothing more: the thread's next session is not stopped at the end of its turn;
  - the idle release (`Orchestration.release_session/2`) stops an idle session and
    leaves a busy one, which a change of secrets before it still stops at its turn's end;
  - a change on the other instance touches neither the thread nor its mark;
  - a session the thread has on another provider (`claudeAgent`, a stand-in), left with
    work of its own, goes on through every change of the Codex instances' secrets, and
    stops for its own instance's: at once when the thread is idle, once its turn ends
    when one runs, together with the Codex one if that is marked too. The idle release
    stops both.

  Turns run on the fake Codex app-server in `test/support/fake_codex.py`, through the
  bundled Codex plugin. Every message waits for a gate file of its own, so its turn runs
  until the test opens that gate (the turn completes) or interrupts it; a thread holds
  at most one queued message, and is interrupted only with none, since a stop holds the
  queue for the user. After each command the test waits on the threads' streams (and, for a
  session it stops, the runtime's exit), then compares each thread with the model: its
  runtime alive or not, the same runtime as before or a new one, a turn running or not,
  a mark held for it or not, a message queued or not, and the other provider's session up,
  marked or gone.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @fake_codex Path.expand("../../test/support/fake_codex.py", __DIR__)
  @threads %{"t1" => "codex", "t2" => "codex-work"}
  @active ~w(preparing starting running waiting)
  @reason "Its secrets changed."
  @marks HalC2.Orchestration.IdleSessions.Marks
  @wait_ms 15_000
  @guest "claudeAgent"

  # A thread's session on another provider, as far as a release goes.
  defmodule Guest do
    use GenServer

    @impl true
    def init(thread_id) do
      {:ok, _} = Registry.register(HalC2.Claude.Registry, thread_id, nil)
      {:ok, thread_id}
    end

    # As the runtime does, it leaves the registry before it answers.
    @impl true
    def handle_call(:release, _from, thread_id) do
      :ok = Registry.unregister(HalC2.Claude.Registry, thread_id)
      {:stop, :normal, :ok, thread_id}
    end

    # Between turns, it has nothing to stop.
    def handle_call(_interrupt, _from, thread_id),
      do: {:reply, {:error, "no running turn"}, thread_id}
  end

  setup_all do
    HalC2.Prop.trap_real_clis(codex_command: ["python3", "-u", @fake_codex])
  end

  property "a session whose secrets change mid-turn stops once that turn ends",
    numtests: HalC2.Prop.numtests(30),
    max_size: 25 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            setup()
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

  defp setup do
    home = HalC2.Prop.scratch_home("rotated-sessions")
    work = Path.join(home, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    gate = Path.join(home, "codex-gate")
    File.mkdir_p!(gate)
    HalC2.Prop.put_system_env("FAKE_CODEX_GATE", gate)
    Process.put(:work, work)
    Process.put(:runtimes, %{})
    for {tid, _} <- @threads, do: Process.delete({:guest, tid})
    Process.put(:sent, 0)

    HalC2.Prop.put_env(:bundled_plugins, [HalC2.Plugins.Bundled.Codex])
    HalC2.Prop.put_env(:idle_session_check_ms, nil)

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      HalC2.Orchestration.TurnWatch,
      HalC2.Orchestration.Effects,
      {Registry, keys: :unique, name: HalC2.Codex.Registry},
      {Registry, keys: :unique, name: HalC2.Claude.Registry},
      {DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one},
      HalC2.Settings,
      HalC2.Plugins,
      HalC2.Orchestration.IdleSessions
    ])

    _ = :sys.get_state(HalC2.Plugins, 60_000)

    {:ok, _} =
      HalC2.Settings.put(
        %{"providerInstances" => %{"codex-work" => %{"driver" => "codex", "enabled" => true}}},
        elem(HalC2.Settings.get(), 1)
      )

    for {tid, instance} <- @threads do
      :ok = HalC2.Streams.subscribe(tid, self(), nil)

      {:ok, _} =
        Orchestration.launch_thread(%{
          "threadId" => tid,
          "projectId" => "project-1",
          "title" => "Thread #{tid}",
          "modelSelection" => %{"instanceId" => instance, "model" => "gpt-5.4"},
          "runtimeMode" => "full-access",
          "interactionMode" => "default",
          "workspaceStrategy" => %{"type" => "existing_worktree", "worktreePath" => work}
        })
    end
  end

  # --- the model ------------------------------------------------------------------
  #
  # Per thread: `session`, the generation of its runtime (nil while none runs; a new
  # runtime is the next generation), `busy`, a turn running, and `marked`, its session
  # is to stop once that turn ends, and `queued`, a message waits for that turn's end.
  # `guest` is its session on the other provider: nil, `:up`, or `:marked` like the first.

  def initial_state,
    do:
      Map.new(@threads, fn {tid, _} ->
        {tid, %{session: nil, gen: 0, busy: false, marked: false, queued: false, guest: nil}}
      end)

  def command(state) do
    tid = oneof(Map.keys(@threads))
    busy = for {t, %{busy: true}} <- state, do: t
    unqueued = for {t, %{busy: true, queued: false}} <- state, do: t
    alone = for {t, %{guest: nil}} <- state, do: t

    frequency(
      [
        {3, {:call, __MODULE__, :send, [tid]}},
        {3,
         {:call, __MODULE__, :rotate, [oneof([["codex"], ["codex-work"], Map.values(@threads)])]}},
        {2, {:call, __MODULE__, :rotate, [oneof([[@guest], [@guest, "codex"]])]}},
        {1, {:call, __MODULE__, :release, [tid]}}
      ] ++
        if(alone == [], do: [], else: [{3, {:call, __MODULE__, :visit, [oneof(alone)]}}]) ++
        if(busy == [],
          do: [],
          else: [
            {3, {:call, __MODULE__, :finish, [oneof(busy)]}}
          ]
        ) ++
        if(unqueued == [],
          do: [],
          else: [
            {2, {:call, __MODULE__, :queue, [oneof(unqueued)]}},
            {2, {:call, __MODULE__, :finish_and_send, [oneof(unqueued)]}},
            {2, {:call, __MODULE__, :stop, [oneof(unqueued)]}},
            {1, {:call, __MODULE__, :crash, [oneof(unqueued)]}}
          ]
        )
    )
  end

  def precondition(state, {:call, _, :send, [tid]}), do: not state[tid].busy
  def precondition(state, {:call, _, :visit, [tid]}), do: state[tid].guest == nil
  def precondition(state, {:call, _, :finish, [tid]}), do: state[tid].busy

  def precondition(state, {:call, _, :queue, [tid]}),
    do: state[tid].busy and not state[tid].queued

  def precondition(state, {:call, _, :stop, [tid]}), do: state[tid].busy and not state[tid].queued

  def precondition(state, {:call, _, :finish_and_send, [tid]}),
    do: state[tid].busy and not state[tid].queued

  def precondition(state, {:call, _, :crash, [tid]}),
    do: state[tid].busy and not state[tid].queued

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :visit, [tid]}),
    do: put_in(state[tid].guest, :up)

  # A marked session of the other provider stops as the turn ends, however it ends and
  # whatever starts next.
  def next_state(state, result, {:call, mod, ending, [tid]})
      when ending in [:finish, :finish_and_send, :stop, :crash] and
             :erlang.map_get(:guest, :erlang.map_get(tid, state)) == :marked,
      do: next_state(put_in(state[tid].guest, nil), result, {:call, mod, ending, [tid]})

  # A message on an idle thread starts its turn, in its session or a new one.
  def next_state(state, _result, {:call, _, :send, [tid]}) do
    Map.update!(state, tid, fn
      %{session: nil, gen: gen} = t -> %{t | session: gen + 1, gen: gen + 1, busy: true}
      t -> %{t | busy: true}
    end)
  end

  def next_state(state, _result, {:call, _, :queue, [tid]}),
    do: Map.update!(state, tid, &%{&1 | queued: true})

  # A turn that ends stops a marked session; the queued message, if any, then starts
  # its turn, in a new session when the old one stopped.
  def next_state(state, _result, {:call, _, :finish, [tid]}) do
    Map.update!(state, tid, fn
      %{marked: true, queued: true, gen: gen} = t ->
        %{t | session: gen + 1, gen: gen + 1, marked: false, queued: false}

      %{marked: true} = t ->
        %{t | session: nil, busy: false, marked: false}

      %{queued: true} = t ->
        %{t | queued: false}

      t ->
        %{t | busy: false}
    end)
  end

  # A turn that ends and a message that starts the next one at once: a marked session
  # stops between them, so the new turn runs in a new session.
  def next_state(state, _result, {:call, _, :finish_and_send, [tid]}) do
    Map.update!(state, tid, fn
      %{marked: true, gen: gen} = t -> %{t | session: gen + 1, gen: gen + 1, marked: false}
      t -> t
    end)
  end

  def next_state(state, result, {:call, mod, :stop, [tid]}),
    do: next_state(state, result, {:call, mod, :finish, [tid]})

  def next_state(state, _result, {:call, _, :crash, [tid]}),
    do: Map.update!(state, tid, &%{&1 | session: nil, busy: false, marked: false})

  def next_state(state, _result, {:call, _, :rotate, [instances]}) do
    Map.new(state, fn {tid, t} ->
      guest =
        cond do
          @guest not in instances or t.guest == nil -> t.guest
          t.busy -> :marked
          true -> nil
        end

      t = %{t | guest: guest}

      cond do
        @threads[tid] not in instances or t.session == nil -> {tid, t}
        t.busy -> {tid, %{t | marked: true}}
        true -> {tid, %{t | session: nil}}
      end
    end)
  end

  def next_state(state, _result, {:call, _, :release, [tid]}) do
    Map.update!(state, tid, fn
      %{busy: false} = t -> %{t | session: nil, guest: nil}
      t -> t
    end)
  end

  def postcondition(state, {:call, _, :rotate, [instances]} = call, {released, threads}) do
    expected =
      for {tid, t} <- state,
          not t.busy,
          (@threads[tid] in instances and t.session != nil) or
            (@guest in instances and t.guest != nil),
          do: tid

    Enum.sort(released) == Enum.sort(expected) and matches?(next_state(state, nil, call), threads)
  end

  def postcondition(state, {:call, _, :release, [tid]} = call, {result, threads}) do
    result == if(state[tid].busy, do: :busy, else: :ok) and
      matches?(next_state(state, nil, call), threads)
  end

  def postcondition(state, call, threads), do: matches?(next_state(state, nil, call), threads)

  defp matches?(model, threads) do
    Enum.all?(model, fn {tid, t} ->
      threads[tid] == {t.session, t.busy, t.marked, t.queued, t.guest}
    end)
  end

  # --- commands -------------------------------------------------------------------

  def send(tid) do
    n = Process.get(:sent) + 1
    Process.put(:sent, n)
    Process.put({:turn, tid}, "m#{n}")

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => tid,
        "messageId" => "m#{n}",
        "text" => "answer from gate file g-m#{n}",
        "attachments" => [],
        "modelSelection" => %{"instanceId" => @threads[tid], "model" => "gpt-5.4"},
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    await(tid, &running?/1)
    observe()
  end

  # The thread gets a session on the other provider, as a run there leaves one whose
  # background work goes on.
  def visit(tid) do
    {:ok, pid} = GenServer.start(Guest, tid)
    Process.put({:guest, tid}, pid)
    id = guest_session(tid)
    session = %{"id" => id, "providerInstanceId" => @guest, "status" => "ready"}
    {:ok, _} = HalC2.Streams.commit(tid, :thread, [{"provider-session", id, %{"s" => session}}])
    observe()
  end

  # A message sent while the thread's turn runs waits behind it, as the composer's
  # queue sends it.
  def queue(tid) do
    n = Process.get(:sent) + 1
    Process.put(:sent, n)
    Process.put({:queued, tid}, "m#{n}")

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => tid,
        "messageId" => "m#{n}",
        "text" => "answer from gate file g-m#{n}",
        "attachments" => [],
        "modelSelection" => %{"instanceId" => @threads[tid], "model" => "gpt-5.4"},
        "dispatchMode" => %{"type" => "queue_after_active"}
      })

    await(tid, &(run_of(&1, "m#{n}")["status"] == "queued"))
    observe()
  end

  # The provider completes the turn; a marked session then stops too, which its
  # runtime's exit and its stopped session record show. A queued message then starts
  # its turn; the marked runtime has exited by then, so that turn runs in a new one.
  def finish(tid) do
    stopping = stopping(tid)
    guest = stopping_guest(tid)

    File.write!(
      Path.join(System.get_env("FAKE_CODEX_GATE"), "g-" <> Process.get({:turn, tid})),
      ""
    )

    case Process.delete({:queued, tid}) do
      nil ->
        await(tid, &(not active?(&1)))
        if stopping, do: await_stop(tid, stopping)

      queued ->
        Process.put({:turn, tid}, queued)
        await(tid, &(run_of(&1, queued)["status"] == "running"))
        if stopping, do: await_down(tid, stopping)
    end

    if guest, do: await_down(tid, guest)
    observe()
  end

  # The provider completes the turn, and a message sent straight to the thread starts
  # the next before what follows the end has run: `HalC2.Streams.Tasks`, which runs it,
  # is held (its name taken away, so nothing starts) until that turn runs. Then what
  # follows the end runs late, as `TurnWriter` would have started it.
  def finish_and_send(tid) do
    tasks = Process.whereis(HalC2.Streams.Tasks)
    Process.unregister(HalC2.Streams.Tasks)

    try do
      File.write!(
        Path.join(System.get_env("FAKE_CODEX_GATE"), "g-" <> Process.get({:turn, tid})),
        ""
      )

      await(tid, &(not active?(&1)))
      send(tid)
    after
      Process.register(tasks, HalC2.Streams.Tasks)
    end

    _ = Orchestration.start_next(tid)
    observe()
  end

  # The user stops the turn, with nothing queued behind it; a marked session then stops.
  def stop(tid) do
    stopping = stopping(tid)
    guest = stopping_guest(tid)
    {:ok, _} = Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => tid})
    await(tid, &(not active?(&1)))
    if stopping, do: await_stop(tid, stopping)
    if guest, do: await_down(tid, guest)
    observe()
  end

  # The runtime driving the turn dies, as a crash in its adapter would.
  def crash(tid) do
    guest = stopping_guest(tid)
    [{pid, _}] = Registry.lookup(HalC2.Codex.Registry, tid)
    gone = Process.monitor(pid)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^gone, :process, _, _} -> :ok
    after
      @wait_ms -> raise "the runtime of #{tid} did not die"
    end

    await(tid, &(not active?(&1)))
    if guest, do: await_down(tid, guest)
    observe()
  end

  def rotate(instances) do
    released = Orchestration.release_instances(instances, @reason)
    {released, observe()}
  end

  def release(tid), do: {Orchestration.release_session(tid), observe()}

  # --- the real side ----------------------------------------------------------------

  # Each thread as `{session, busy, marked, queued, guest}`: the generation of its live
  # runtime (a pid seen before keeps its generation, a new one takes the next), a turn
  # running, a mark that names that runtime, a message queued, and its session on the
  # other provider: up, marked or gone, its record as its runtime is.
  defp observe do
    Map.new(@threads, fn {tid, _} ->
      state = current(tid)
      {tid, {generation(tid), active?(state), marked?(tid), queued?(state), guest(tid, state)}}
    end)
  end

  defp guest(tid, state) do
    pid = Process.get({:guest, tid})
    up? = pid != nil and Process.alive?(pid)
    status = (StreamState.get(state, "provider-session")[guest_session(tid)] || %{})["status"]

    case {up?, status} do
      {true, "ready"} -> if pid in marked(tid), do: :marked, else: :up
      {false, status} when status in [nil, "stopped"] -> nil
      differ -> differ
    end
  end

  defp guest_session(tid),
    do: HalC2.Orchestration.Entities.provider_session_id(@guest, tid)

  defp generation(tid) do
    live =
      for {pid, _} <- Registry.lookup(HalC2.Codex.Registry, tid), Process.alive?(pid), do: pid

    case live do
      [] ->
        nil

      [pid] ->
        runtimes = Process.get(:runtimes)

        Map.get_lazy(runtimes, pid, fn ->
          gen = Enum.count(runtimes, fn {_, {t, _}} -> t == tid end) + 1
          Process.put(:runtimes, Map.put(runtimes, pid, {tid, gen}))
          {tid, gen}
        end)
        |> elem(1)
    end
  end

  defp marked?(tid),
    do: Enum.any?(Registry.lookup(HalC2.Codex.Registry, tid), &(elem(&1, 0) in marked(tid)))

  # The live runtimes the thread's mark names.
  defp marked(tid) do
    case if(:ets.whereis(@marks) == :undefined, do: [], else: :ets.lookup(@marks, tid)) do
      [{_, _, pids, @reason}] -> Enum.filter(pids, &Process.alive?/1)
      [] -> []
    end
  end

  # The runtime a turn's end is to stop: the thread's, when it holds a live mark.
  defp stopping(tid) do
    if marked?(tid) do
      [{pid, _}] = Registry.lookup(HalC2.Codex.Registry, tid)
      pid
    end
  end

  defp stopping_guest(tid), do: Enum.find(marked(tid), &(&1 == Process.get({:guest, tid})))

  defp await_stop(tid, pid) do
    await(tid, fn state ->
      StreamState.list(state, "provider-session")
      |> Enum.reject(&(&1["id"] == guest_session(tid)))
      |> Enum.all?(&(&1["status"] == "stopped"))
    end)

    await_down(tid, pid)
  end

  defp await_down(tid, pid) do
    gone = Process.monitor(pid)

    receive do
      {:DOWN, ^gone, :process, _, _} -> :ok
    after
      @wait_ms -> raise "the marked session of #{tid} did not stop"
    end
  end

  defp current(tid), do: HalC2.Streams.Server.state(HalC2.Streams.ensure(tid))

  defp active?(state), do: Enum.any?(StreamState.list(state, "run"), &(&1["status"] in @active))

  defp queued?(state), do: Enum.any?(StreamState.list(state, "run"), &(&1["status"] == "queued"))

  # The run of the message `message_id`, or an empty map.
  defp run_of(state, message_id),
    do: Enum.find(StreamState.list(state, "run"), %{}, &(&1["userMessageId"] == message_id))

  defp running?(state),
    do: Enum.any?(StreamState.list(state, "run"), &(&1["status"] == "running"))

  # Waits on the thread's stream until `done?` holds of its state.
  defp await(tid, done?) do
    deadline = System.monotonic_time(:millisecond) + @wait_ms
    await(tid, done?, deadline)
  end

  defp await(tid, done?, deadline) do
    flush(tid)

    if done?.(current(tid)) do
      :ok
    else
      receive do
        {:hal_c2_stream, ^tid, _} -> await(tid, done?, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) ->
          raise "#{tid} never reached the awaited state"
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
end
