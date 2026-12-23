defmodule HalC2.KeepAwakePropTest do
  @moduledoc """
  The one hold on idle sleep (`HalC2.KeepAwake`) while threads of this MC start runs,
  wait for the user, resume and finish, the setting flips, the program holding sleep off
  dies, the system refuses one kind of hold or both, somebody logs in to a desktop, the
  service restarts and time passes, in any order.

  With the setting on, sleep is held off from the moment a run works, by one program
  that stays the same until a minute after the last run ended or began waiting; the
  setting off lets go at once. A program that died or was refused is started again
  after 5 seconds, twice as long each time up to 10 minutes, while a run works or the
  minute lasts. Nothing else runs one: the program the service had has ended whenever
  the service holds nothing or holds another.

  The hold is on `sleep`. Where that is refused, the same try holds `idle`, unless
  somebody is logged in to a desktop, and tries `sleep` again after 10 minutes.

  Time is the case's: the service hands its timers to a clock that `pass/1` moves.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{KeepAwake, Settings, Shell}
  alias HalC2.Test.FakeKeepAwake

  @moduletag timeout: :infinity

  @threads ~w(t1 t2)
  @grace 60_000

  setup_all do
    HalC2.Prop.trap_real_clis()
  end

  property "one program holds sleep off while runs work and a minute longer",
    numtests: HalC2.Prop.numtests(100),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("keep_awake")
            fake = FakeKeepAwake.new(Path.join(home, "fake"))
            HalC2.Prop.put_env(:keep_awake, fake.commands)
            Process.put(:fake, fake)
            Process.put(:clock, {0, []})
            Process.put(:program, nil)

            HalC2.Prop.start_services([
              {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
              Settings,
              Shell,
              {KeepAwake, schedule: FakeKeepAwake.schedule()}
            ])

            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()
            Port.close(fake.reader)

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model ------------------------------------------------------------------

  # threads: each one's `:idle`, `:working` or `:waiting`; hold: the number of the
  # program that runs and the kind of hold it asked for, or nil; `programs` counts them.
  # `let_go` and `retry` are when the minute and the wait for the next try end, or nil.
  def initial_state do
    %{
      now: 0,
      on: true,
      refused: [],
      desktop: false,
      threads: Map.new(@threads, &{&1, :idle}),
      hold: nil,
      programs: 0,
      let_go: nil,
      retry: nil,
      failures: 0
    }
  end

  # Mostly runs and time: the rest each start the service's timers over, and would seldom
  # leave a minute that new work cut short to run out.
  def command(_state) do
    frequency([
      {10, {:call, __MODULE__, :thread, [oneof(@threads), oneof([:idle, :working, :waiting])]}},
      {5, {:call, __MODULE__, :pass, [oneof([5_000, 20_000, 59_999, 60_000, 700_000])]}},
      {1, {:call, __MODULE__, :setting, [boolean()]}},
      {2, {:call, __MODULE__, :die, []}},
      {2, {:call, __MODULE__, :refuse, [oneof([[], ~w(sleep), ~w(sleep idle)])]}},
      {1, {:call, __MODULE__, :desktop, [boolean()]}},
      {1, {:call, __MODULE__, :restart, []}}
    ])
  end

  def precondition(state, {:call, _, :die, []}), do: state.hold != nil
  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :thread, [id, does]}),
    do: settle(put_in(state.threads[id], does))

  def next_state(state, _result, {:call, _, :setting, [on]}), do: settle(%{state | on: on})
  def next_state(state, _result, {:call, _, :refuse, [kinds]}), do: %{state | refused: kinds}
  def next_state(state, _result, {:call, _, :desktop, [open]}), do: %{state | desktop: open}
  def next_state(state, _result, {:call, _, :die, []}), do: fail(%{state | hold: nil})

  # A new service knows only the runs at work now.
  def next_state(state, _result, {:call, _, :restart, []}),
    do: settle(%{state | hold: nil, let_go: nil, retry: nil, failures: 0})

  def next_state(state, _result, {:call, _, :pass, [ms]}), do: pass_to(state, state.now + ms)

  defp settle(%{on: false} = state), do: free(state)

  defp settle(state) do
    cond do
      working?(state) -> start(%{state | let_go: nil})
      state.let_go || (state.hold == nil and state.retry == nil) -> state
      true -> %{state | let_go: state.now + @grace}
    end
  end

  defp working?(state), do: :working in Map.values(state.threads)

  defp free(state), do: %{state | hold: nil, let_go: nil, retry: nil, failures: 0}

  defp start(%{hold: nil, retry: nil} = state) do
    cond do
      "sleep" not in state.refused -> run(state, "sleep")
      "idle" in state.refused or state.desktop -> fail(state)
      true -> %{run(state, "idle") | retry: state.now + 600_000}
    end
  end

  defp start(state), do: state

  defp run(state, kind),
    do: %{state | hold: {state.programs + 1, kind}, programs: state.programs + 1}

  defp fail(state) do
    wait = min(5_000 * Integer.pow(2, state.failures), 600_000)
    %{state | retry: state.now + wait, failures: state.failures + 1}
  end

  # The minute's end and the next try, in the order they come. Due at the same moment,
  # letting go or trying first ends the same: nothing is held.
  defp pass_to(state, to) do
    case Enum.min([state.let_go, state.retry, to]) do
      at when at == state.let_go -> pass_to(free(%{state | now: at}), to)
      at when at == state.retry -> pass_to(start(%{state | now: at, hold: nil, retry: nil}), to)
      _ -> %{state | now: to}
    end
  end

  def postcondition(state, call, {before, held}) do
    model = next_state(state, nil, call)

    case model.hold do
      nil -> held == nil
      {_, kind} -> kind(held) == kind and held == before == (model.hold == state.hold)
    end
  end

  defp kind(nil), do: nil
  defp kind(program), do: FakeKeepAwake.kind(Process.get(:fake), program)

  # --- commands ---------------------------------------------------------------

  # Each returns the os pids of the program that held sleep off before and does after.

  def thread(id, does) do
    row = %{
      "id" => id,
      "activeRunId" => if(does != :idle, do: "run"),
      "pendingRuntimeRequest" => if(does == :waiting, do: %{"kind" => "user_input"})
    }

    Shell.put_row(id, {"thread", row})
    observe()
  end

  def setting(on) do
    {settings, version} = Settings.get()
    {:ok, _} = Settings.put(Map.put(settings, "keepAwakeWhileAgentsWork", on), version)
    observe()
  end

  def refuse(kinds) do
    FakeKeepAwake.refuse(Process.get(:fake), kinds)
    observe()
  end

  def desktop(true) do
    session = "Class=user\nState=active\nType=wayland\nSeat=seat0\n"
    FakeKeepAwake.log_in(Process.get(:fake), "desktop", session)
    observe()
  end

  def desktop(false) do
    FakeKeepAwake.log_out(Process.get(:fake), "desktop")
    observe()
  end

  # The program is killed, by the pid the service started it with.
  def die do
    program = Process.get(:program)
    {_, 0} = System.cmd("kill", ["-KILL", to_string(program)])
    await_timer(:retry)
    Process.put(:program, nil)
    {_, held} = observe()
    {program, held}
  end

  def restart do
    :ok = HalC2.Prop.restart_service(KeepAwake)
    observe()
  end

  def pass(ms) do
    before = Process.get(:program)
    {now, _} = Process.get(:clock)
    run_timers(now + ms)
    {_, timers} = Process.get(:clock)
    Process.put(:clock, {now + ms, timers})
    {before, Process.get(:program)}
  end

  defp run_timers(to) do
    {_, timers} = Process.get(:clock)

    case Enum.sort_by(timers, &elem(&1, 0)) do
      [{at, message} | rest] when at <= to ->
        Process.put(:clock, {at, rest})
        send(KeepAwake, message)
        observe()
        run_timers(to)

      _ ->
        :ok
    end
  end

  # What the service runs once it has taken in what came before, after the programs it
  # started and stopped said so.
  defp observe do
    fake = Process.get(:fake)
    before = Process.get(:program)
    KeepAwake.holding?()
    now = settled(before)
    take_timers()

    if now != before do
      if before, do: ^before = FakeKeepAwake.await(fake, :end)
      if now, do: ^now = FakeKeepAwake.await(fake, :start)
    end

    if FakeKeepAwake.event?(fake), do: raise("a program ran that the service does not hold")
    Process.put(:program, now)
    {before, now}
  end

  # The program that stays, once each refused one is through. Those say so to the service
  # alone, whose timer for the next try is the receipt.
  defp settled(before) do
    service = :sys.get_state(KeepAwake)
    program = FakeKeepAwake.running()

    cond do
      service.port == nil ->
        nil

      (program == nil or program != before) and refused?(service.rest) ->
        await_timer(:retry)
        settled(before)

      true ->
        program
    end
  end

  # Whether the machine refuses the command that has `rest` after it.
  defp refused?([_idle]), do: FakeKeepAwake.refuses?(Process.get(:fake), "sleep")

  defp refused?([]) do
    fake = Process.get(:fake)
    FakeKeepAwake.refuses?(fake, "idle") or FakeKeepAwake.logged_in?(fake, "desktop")
  end

  defp await_timer(name) do
    receive do
      {:timer, {^name, _} = message, ms} -> add_timer(message, ms)
    after
      10_000 -> raise "the service never set its #{name} timer"
    end
  end

  defp take_timers do
    receive do
      {:timer, message, ms} ->
        add_timer(message, ms)
        take_timers()
    after
      0 -> :ok
    end
  end

  defp add_timer(message, ms) do
    {now, timers} = Process.get(:clock)
    Process.put(:clock, {now, [{now + ms, message} | timers]})
  end
end
