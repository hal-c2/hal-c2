defmodule HalC2.AgentMicroVMRunDirsPropTest do
  @moduledoc """
  The microVM run folders (`HalC2.AgentSandbox.MicroVM.RunDirs`) against a model of the
  launches they belong to. Launches are made, started by a launcher that locks its folder
  or by an earlier release's that is only named in its arguments, end by themselves and are
  killed, while time passes, the service sweeps and the MC restarts. After every command
  the folders there are exactly the model's: a running launcher's always, one made or
  changed a moment ago too, and any other until the first sweep, or start, that finds it
  untouched for a while. The launchers are other OS processes that boot no guest
  (`HalC2.Test.FakeMicroVM`) and, as durable ones do, outlive the MC's restarts.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.AgentSandbox.MicroVM
  alias HalC2.AgentSandbox.MicroVM.RunDirs
  alias HalC2.Test.FakeMicroVM

  @moduletag timeout: :infinity

  @slots [:a, :b, :c]

  property "a folder is there while its launch is, and gone with the next sweep after",
    numtests: HalC2.Prop.numtests(60),
    max_size: 24 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start_case()
            {history, state, result} = run_commands(__MODULE__, cmds)
            end_case()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  defp start_case do
    dir = HalC2.Prop.scratch_home("microvm-run-dirs")
    # Short, since a run folder holds sockets.
    root =
      Path.join(System.tmp_dir!(), "p#{System.pid()}-#{System.unique_integer([:positive])}")

    HalC2.Prop.put_env(:system_architecture, "x86_64-pc-linux-gnu")

    Process.put(
      :images,
      Map.new([:locking, :earlier], &{&1, [run_dir: root] ++ FakeMicroVM.image(dir, &1)})
    )

    HalC2.Prop.put_env(:agent_microvm, Process.get(:images).locking)
    Process.put(:root, root)
    Process.put(:launches, %{})
    HalC2.Prop.start_services([RunDirs])
  end

  defp end_case do
    for {_, %{port: port}} <- Process.get(:launches), do: FakeMicroVM.stop(port, :kill)
    HalC2.Prop.stop_services()
    File.rm_rf!(Process.get(:root))
  end

  # --- model ------------------------------------------------------------------

  # The launches whose folder is there: slot => its `phase`, the `kind` of its launcher and
  # whether nothing in the folder changed for a while (`old`).
  def initial_state, do: %{}

  def command(state) do
    free = @slots -- Map.keys(state)
    made = for {slot, %{phase: :made}} <- state, do: slot
    running = for {slot, %{phase: :running}} <- state, do: slot

    frequency(
      [
        {3, {:call, __MODULE__, :later, []}},
        {3, {:call, __MODULE__, :sweep, []}},
        {2, {:call, __MODULE__, :mc_restarts, []}}
      ] ++
        for(
          {weight, [_ | _] = slots, name, args} <- [
            {5, free, :make, [oneof([:locking, :earlier])]},
            {6, made, :start, []},
            {3, running, :stop, [oneof([:end, :kill])]}
          ],
          do: {weight, {:call, __MODULE__, name, [oneof(slots) | args]}}
        )
    )
  end

  def precondition(state, {:call, _, :make, [slot, _kind]}), do: not Map.has_key?(state, slot)

  def precondition(state, {:call, _, :start, [slot]}),
    do: match?(%{^slot => %{phase: :made}}, state)

  def precondition(state, {:call, _, :stop, [slot, _how]}),
    do: match?(%{^slot => %{phase: :running}}, state)

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :make, [slot, kind]}),
    do: Map.put(state, slot, %{phase: :made, kind: kind, old: false})

  # A launcher that locks also removes the request, which changes the folder.
  def next_state(state, _result, {:call, _, :start, [slot]}) do
    Map.update!(state, slot, fn launch ->
      %{launch | phase: :running, old: launch.old and launch.kind == :earlier}
    end)
  end

  def next_state(state, _result, {:call, _, :stop, [slot, :end]}), do: Map.delete(state, slot)

  def next_state(state, _result, {:call, _, :stop, [slot, :kill]}),
    do: put_in(state[slot].phase, :killed)

  def next_state(state, _result, {:call, _, :later, []}),
    do: Map.new(state, fn {slot, launch} -> {slot, %{launch | old: true}} end)

  def next_state(state, _result, {:call, _, cmd, []}) when cmd in [:sweep, :mc_restarts],
    do: Map.filter(state, fn {_, launch} -> launch.phase == :running or not launch.old end)

  def postcondition(state, call, result),
    do: result == state |> next_state(result, call) |> Map.keys() |> Enum.sort()

  # --- commands, each answering the slots whose folder is there -----------------

  def make(slot, kind) do
    Application.put_env(:hal_c2, :agent_microvm, Process.get(:images)[kind])
    argv = MicroVM.wrap(["agent"], [], spec())
    put(slot, %{argv: argv, folder: argv |> List.last() |> Path.dirname() |> Path.basename()})
    folders()
  end

  def start(slot) do
    launch = Process.get(:launches)[slot]
    put(slot, Map.put(launch, :port, FakeMicroVM.start(launch.argv)))
    folders()
  end

  def stop(slot, how) do
    {port, launch} = Map.pop!(Process.get(:launches)[slot], :port)
    put(slot, launch)
    FakeMicroVM.stop(port, how)
    folders()
  end

  def later do
    if File.dir?(Process.get(:root)), do: FakeMicroVM.age(Process.get(:root))
    folders()
  end

  def sweep do
    send(RunDirs, :sweep)
    :sys.get_state(RunDirs)
    folders()
  end

  # The sweep of the start is over once the service answers.
  def mc_restarts do
    HalC2.Prop.restart_service(RunDirs)
    :sys.get_state(RunDirs)
    folders()
  end

  defp put(slot, launch),
    do: Process.put(:launches, Map.put(Process.get(:launches), slot, launch))

  # A folder of no launch shows as its own name.
  defp folders do
    slots = Map.new(Process.get(:launches), fn {slot, launch} -> {launch.folder, slot} end)

    case File.ls(Process.get(:root)) do
      {:ok, names} -> names |> Enum.map(&Map.get(slots, &1, &1)) |> Enum.sort()
      {:error, :enoent} -> []
    end
  end

  defp spec do
    %{
      driver: MicroVM,
      tier: "microvm",
      provider: "unknown",
      workspace: HalC2.Paths.data_dir(),
      writable: [],
      readable: [],
      protected: [],
      no_delete: [],
      hosts: [],
      endpoint: %{socket: "/run/egress/s"},
      mc_port: 3780,
      key: "key"
    }
  end
end
