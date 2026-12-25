defmodule HalC2.DeviceToolsPropTest do
  @moduledoc """
  The device hub's versions on disk, through `HalC2.Devices`' updates and prunes, against a
  model of which are complete, when each was installed, and which run. Commands plant what
  other installs left (complete versions, ones that stopped midway, are marked as another
  version or lack the tool, staging folders, a removal cut off, a symlink out of the
  folder), start and stop processes, hide the process list, and update or prune with an npm
  that works, fails, dies half way or forgets the tool's entry.

  After each command the folder holds exactly what the model says: a prune takes no version
  that is required, previous, running or incomplete, and none at all while the required one
  is missing or the processes are unknown.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Devices

  @moduletag timeout: :infinity
  @moduletag :capture_log

  @required "0.10.1"
  # Above and below the required one, and not in the order they are installed.
  @versions ~w(0.8.0 0.9.0 0.9.0-rc.1 0.11.0 1.0.0)
  @entry "node_modules/expo-device-hub/dist/server/cli.mjs"

  property "a prune takes only complete versions that nothing needs",
    numtests: HalC2.Prop.numtests(60),
    max_size: 25 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            env = setup()
            {history, state, result} = run_commands(__MODULE__, cmds)
            teardown(env)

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
    home = HalC2.Prop.scratch_home("device-tools")
    bin = Path.join(home, "bin")
    File.mkdir_p!(bin)
    File.mkdir_p!(root())

    script(Path.join(bin, "ps"), """
    #!/bin/sh
    echo "1 0 S /sbin/init"
    case "$(cat "#{home}/processes")" in
      fails) exit 1 ;;
      hidden) echo "5 1 S [node]" ;;
    esac
    cat "#{home}/running"
    """)

    script(Path.join(bin, "npm"), """
    #!/bin/sh
    mkdir -p "$3/node_modules/half"
    case "$(cat "#{home}/npm")" in
      fails) exit 1 ;;
      dies) kill -9 $$ ;;
      forgets) exit 0 ;;
    esac
    mkdir -p "$(dirname "$3/#{@entry}")"
    touch "$3/#{@entry}"
    """)

    File.write!(Path.join(home, "processes"), "known")
    File.write!(Path.join(home, "running"), "")
    path = System.get_env("PATH", "")
    System.put_env("PATH", bin <> ":" <> path)
    Application.put_env(:hal_c2, :os_type, {:unix, :linux})
    HalC2.Prop.start_services([HalC2.Settings, Devices])
    path
  end

  defp teardown(path) do
    HalC2.Prop.stop_services()
    System.put_env("PATH", path)
    Application.delete_env(:hal_c2, :os_type)
  end

  defp script(path, content) do
    File.write!(path, content)
    File.chmod!(path, 0o755)
  end

  defp home, do: Application.fetch_env!(:hal_c2, :home)
  defp root, do: Path.join([HalC2.Paths.cache_dir(), "tools", "expo-device-hub"])

  # --- model ------------------------------------------------------------------

  # complete: version => the day it was installed. kept: the other names in the folder, that
  # nothing may remove. cut_off: removals to finish. day: the next install's.
  def initial_state,
    do: %{
      complete: %{},
      kept: MapSet.new(),
      cut_off: MapSet.new(),
      running: MapSet.new(),
      processes: "known",
      day: 1
    }

  def command(state) do
    version = oneof(@versions)

    frequency([
      {8, {:call, __MODULE__, :installed, [oneof([@required | @versions]), state.day]}},
      {2, {:call, __MODULE__, :half_installed, half_installed()}},
      {1, {:call, __MODULE__, :staged, [range(1, 3)]}},
      {1, {:call, __MODULE__, :linked, [version]}},
      {1, {:call, __MODULE__, :cut_off, [version]}},
      {4, {:call, __MODULE__, :run, [version]}},
      {1, {:call, __MODULE__, :stop, []}},
      {2, {:call, __MODULE__, :processes, [oneof(~w(known known hidden fails))]}},
      {6, {:call, __MODULE__, :update, [oneof(~w(works works works fails dies forgets))]}},
      {4, {:call, __MODULE__, :prune, []}}
    ])
  end

  defp half_installed,
    do: [oneof([@required | @versions]), oneof([:unmarked, :marked_as_another, :no_entry])]

  # Planting replaces nothing.
  def precondition(state, {:call, _, command, [version | _]})
      when command in [:installed, :half_installed, :linked],
      do: version not in state.kept and not is_map_key(state.complete, version)

  def precondition(_state, _call), do: true

  def next_state(state, _, {:call, _, :installed, [version, day]}),
    do: %{state | complete: Map.put(state.complete, version, day), day: state.day + 1}

  def next_state(state, _, {:call, _, command, [version | _]})
      when command in [:half_installed, :linked],
      do: %{state | kept: MapSet.put(state.kept, version)}

  def next_state(state, _, {:call, _, :staged, [n]}),
    do: %{state | kept: MapSet.put(state.kept, ".staging-#{n}")}

  def next_state(state, _, {:call, _, :cut_off, [version]}),
    do: %{state | cut_off: MapSet.put(state.cut_off, ".removing-" <> version)}

  def next_state(state, _, {:call, _, :run, [version]}),
    do: %{state | running: MapSet.put(state.running, version)}

  def next_state(state, _, {:call, _, :stop, []}), do: %{state | running: MapSet.new()}
  def next_state(state, _, {:call, _, :processes, [mode]}), do: %{state | processes: mode}
  def next_state(state, _, {:call, _, :prune, []}), do: pruned(state)

  def next_state(state, _, {:call, _, :update, [npm]}) do
    cond do
      is_map_key(state.complete, @required) ->
        pruned(state)

      npm == "works" ->
        pruned(%{
          state
          | complete: Map.put(state.complete, @required, state.day),
            kept: MapSet.delete(state.kept, @required)
        })

      true ->
        state
    end
  end

  defp pruned(state) do
    if is_map_key(state.complete, @required) and state.processes == "known",
      do: %{state | complete: Map.drop(state.complete, unneeded(state)), cut_off: MapSet.new()},
      else: state
  end

  defp unneeded(state) do
    old = Map.delete(state.complete, @required)
    {previous, _} = Enum.max_by(old, &elem(&1, 1), fn -> {nil, 0} end)
    for {version, _} <- old, version != previous, version not in state.running, do: version
  end

  def postcondition(state, {:call, _, command, _} = call, {reply, names}) do
    after_it = next_state(state, nil, call)

    names == names(after_it) and
      case command do
        :update -> updated?(after_it, reply)
        :prune -> prune_said?(state, reply)
        _ -> true
      end
  end

  defp names(state) do
    [Map.keys(state.complete), state.kept, state.cut_off]
    |> Enum.flat_map(&Enum.to_list/1)
    |> Enum.sort()
  end

  # An update answers by what is installed, whatever became of the prune.
  defp updated?(state, {:ok, %{"hosts" => [host | _]}}),
    do: host["hubInstalled"] and is_map_key(state.complete, @required)

  defp updated?(state, {:error, %{"_tag" => "DeviceOperationError"}}),
    do: not is_map_key(state.complete, @required)

  defp prune_said?(state, {:ok, removed}),
    do:
      Enum.sort(removed) ==
        Enum.sort(Map.keys(state.complete) -- Map.keys(pruned(state).complete))

  defp prune_said?(state, {:error, _}), do: state.processes != "known"

  # --- commands ---------------------------------------------------------------

  def installed(version, day) do
    plant(root(), version, day)
    seen(:ok)
  end

  def half_installed(version, what) do
    dir = Path.join(root(), version)
    plant(root(), version, 28)

    case what do
      :unmarked -> File.rm!(Path.join(dir, ".install-complete"))
      :marked_as_another -> File.write!(Path.join(dir, ".install-complete"), "0.0.1\n")
      :no_entry -> File.rm!(Path.join(dir, @entry))
    end

    seen(:ok)
  end

  # A staging folder is left alone though it finished all but the last step.
  def staged(n) do
    plant(root(), ".staging-#{n}", 1)
    seen(:ok)
  end

  def linked(version) do
    outside = Path.join(home(), "outside")
    plant(outside, version, 28)
    File.ln_s!(Path.join(outside, version), Path.join(root(), version))
    seen(:ok)
  end

  def cut_off(version) do
    plant(root(), ".removing-" <> version, 1)
    seen(:ok)
  end

  def run(version) do
    line = "7 1 S node /elsewhere/expo-device-hub/#{version}/#{@entry} --port 1\n"
    File.write!(Path.join(home(), "running"), line, [:append])
    seen(:ok)
  end

  def stop do
    File.write!(Path.join(home(), "running"), "")
    seen(:ok)
  end

  def processes(mode) do
    File.write!(Path.join(home(), "processes"), mode)
    seen(:ok)
  end

  def update(npm) do
    File.write!(Path.join(home(), "npm"), npm)
    seen(Devices.list(%{"updateTool" => "hub"}))
  end

  def prune, do: seen(Devices.prune_tool("hub"))

  defp plant(root, name, day) do
    dir = Path.join(root, name)
    File.mkdir_p!(Path.dirname(Path.join(dir, @entry)))
    File.write!(Path.join(dir, @entry), "")
    mark = Path.join(dir, ".install-complete")
    File.write!(mark, Path.basename(name) <> "\n")
    File.touch!(mark, 1_760_000_000 + day * 60)
  end

  # The answer, and what the folder holds but for the lock's own files. A link's target
  # is still there.
  defp seen(reply) do
    names = root() |> File.ls!() |> Enum.reject(&String.starts_with?(&1, ".prune.lock"))
    for name <- names, do: true = File.dir?(Path.join(root(), name))
    {reply, Enum.sort(names)}
  end
end
