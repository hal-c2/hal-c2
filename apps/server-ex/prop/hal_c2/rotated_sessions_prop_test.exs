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
  - a session mid-turn that stops for another reason first (its runtime crashes) needs
    nothing more: the thread's next session is not stopped at the end of its turn;
  - the idle release (`Orchestration.release_session/2`) stops an idle session and
    leaves a busy one, which a change of secrets before it still stops at its turn's end;
  - a change on the other instance touches neither the thread nor its mark.

  Turns run on the fake Codex app-server in `test/support/fake_codex.py`, through the
  bundled Codex plugin. Every message says "wait", so its turn runs until it is
  interrupted. After each command the test waits on the threads' streams (and, for a
  session it stops, the runtime's exit), then compares each thread with the model: its
  runtime alive or not, the same runtime as before or a new one, a turn running or not,
  and a mark held for it or not.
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
    Process.put(:work, work)
    Process.put(:runtimes, %{})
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
      {DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one},
      HalC2.Settings,
      HalC2.Plugins,
      HalC2.Orchestration.IdleSessions
    ])

    _ = :sys.get_state(HalC2.Plugins, 60_000)

    {:ok, _} =
      HalC2.Settings.put(
        %{"providerInstances" => %{"codex-work" => %{"driver" => "codex", "enabled" => true}}},
        0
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
  # is to stop once that turn ends.

  def initial_state,
    do:
      Map.new(@threads, fn {tid, _} ->
        {tid, %{session: nil, gen: 0, busy: false, marked: false}}
      end)

  def command(state) do
    tid = oneof(Map.keys(@threads))
    busy = for {t, %{busy: true}} <- state, do: t

    frequency(
      [
        {3, {:call, __MODULE__, :send, [tid]}},
        {3,
         {:call, __MODULE__, :rotate, [oneof([["codex"], ["codex-work"], Map.values(@threads)])]}},
        {1, {:call, __MODULE__, :release, [tid]}}
      ] ++
        if(busy == [],
          do: [],
          else: [
            {3, {:call, __MODULE__, :finish, [oneof(busy)]}},
            {1, {:call, __MODULE__, :crash, [oneof(busy)]}}
          ]
        )
    )
  end

  def precondition(state, {:call, _, :send, [tid]}), do: not state[tid].busy
  def precondition(state, {:call, _, :finish, [tid]}), do: state[tid].busy
  def precondition(state, {:call, _, :crash, [tid]}), do: state[tid].busy
  def precondition(_state, _call), do: true

  # A message on an idle thread starts its turn, in its session or a new one.
  def next_state(state, _result, {:call, _, :send, [tid]}) do
    Map.update!(state, tid, fn
      %{session: nil, gen: gen} = t -> %{t | session: gen + 1, gen: gen + 1, busy: true}
      t -> %{t | busy: true}
    end)
  end

  # A turn that ends stops a marked session.
  def next_state(state, _result, {:call, _, :finish, [tid]}) do
    Map.update!(state, tid, fn
      %{marked: true} = t -> %{t | session: nil, busy: false, marked: false}
      t -> %{t | busy: false}
    end)
  end

  def next_state(state, _result, {:call, _, :crash, [tid]}),
    do: Map.update!(state, tid, &%{&1 | session: nil, busy: false, marked: false})

  def next_state(state, _result, {:call, _, :rotate, [instances]}) do
    Map.new(state, fn {tid, t} ->
      cond do
        @threads[tid] not in instances or t.session == nil -> {tid, t}
        t.busy -> {tid, %{t | marked: true}}
        true -> {tid, %{t | session: nil}}
      end
    end)
  end

  def next_state(state, _result, {:call, _, :release, [tid]}) do
    Map.update!(state, tid, fn
      %{busy: false} = t -> %{t | session: nil}
      t -> t
    end)
  end

  def postcondition(state, {:call, _, :rotate, [instances]} = call, {released, threads}) do
    expected =
      for {tid, t} <- state,
          @threads[tid] in instances,
          t.session != nil and not t.busy,
          do: tid

    Enum.sort(released) == Enum.sort(expected) and matches?(next_state(state, nil, call), threads)
  end

  def postcondition(state, {:call, _, :release, [tid]} = call, {result, threads}) do
    result == if(state[tid].busy, do: :busy, else: :ok) and
      matches?(next_state(state, nil, call), threads)
  end

  def postcondition(state, call, threads), do: matches?(next_state(state, nil, call), threads)

  defp matches?(model, threads) do
    Enum.all?(model, fn {tid, t} -> threads[tid] == {t.session, t.busy, t.marked} end)
  end

  # --- commands -------------------------------------------------------------------

  def send(tid) do
    n = Process.get(:sent) + 1
    Process.put(:sent, n)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => tid,
        "messageId" => "m#{n}",
        "text" => "wait m#{n}",
        "attachments" => [],
        "modelSelection" => %{"instanceId" => @threads[tid], "model" => "gpt-5.4"},
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    await(tid, &running?/1)
    observe()
  end

  # The user stops the turn; a marked session then stops too, which its runtime's exit
  # and its stopped session record show.
  def finish(tid) do
    stopping = stopping(tid)
    {:ok, _} = Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => tid})
    await(tid, &(not active?(&1)))
    if stopping, do: await_stop(tid, stopping)
    observe()
  end

  # The runtime driving the turn dies, as a crash in its adapter would.
  def crash(tid) do
    [{pid, _}] = Registry.lookup(HalC2.Codex.Registry, tid)
    gone = Process.monitor(pid)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^gone, :process, _, _} -> :ok
    after
      @wait_ms -> raise "the runtime of #{tid} did not die"
    end

    await(tid, &(not active?(&1)))
    observe()
  end

  def rotate(instances) do
    released = Orchestration.release_instances(instances, @reason)
    {released, observe()}
  end

  def release(tid), do: {Orchestration.release_session(tid), observe()}

  # --- the real side ----------------------------------------------------------------

  # Each thread as `{session, busy, marked}`: the generation of its live runtime (a pid
  # seen before keeps its generation, a new one takes the next), a turn running, and a
  # mark whose runtimes are still alive.
  defp observe do
    Map.new(@threads, fn {tid, _} ->
      {tid, {generation(tid), active?(current(tid)), marked?(tid)}}
    end)
  end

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

  defp marked?(tid) do
    case if(:ets.whereis(@marks) == :undefined, do: [], else: :ets.lookup(@marks, tid)) do
      [{_, _, pids, @reason}] -> Enum.any?(pids, &Process.alive?/1)
      [] -> false
    end
  end

  # The runtime a turn's end is to stop: the thread's, when it holds a live mark.
  defp stopping(tid) do
    if marked?(tid) do
      [{pid, _}] = Registry.lookup(HalC2.Codex.Registry, tid)
      pid
    end
  end

  defp await_stop(tid, pid) do
    await(tid, fn state ->
      Enum.all?(StreamState.list(state, "provider-session"), &(&1["status"] == "stopped"))
    end)

    gone = Process.monitor(pid)

    receive do
      {:DOWN, ^gone, :process, _, _} -> :ok
    after
      @wait_ms -> raise "the marked session of #{tid} did not stop"
    end
  end

  defp current(tid), do: HalC2.Streams.Server.state(HalC2.Streams.ensure(tid))

  defp active?(state), do: Enum.any?(StreamState.list(state, "run"), &(&1["status"] in @active))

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
