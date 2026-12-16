defmodule HalC2.PluginsBundledPropTest do
  @moduledoc """
  `HalC2.Plugins` with one bundled package, `clock`, and a package of the same id
  in the MC's plugins directory, against a model of which of the two runs
  (hal-c2/hal-c2#2158). The home copy replaces the bundled one only when its
  manifest's version is newer by semver; a copy that is older, equal, not semver
  or without a version is passed over, and the bundled one's listing says so
  (`passedOver`). The commands write the home copy at a version, remove it,
  update the MC to ship another version of the bundled one, rescan, start the
  host again, and turn the plugin on or off: the choice to run it outlasts every
  switch between the two copies. A copy equal to the bundled one is written byte
  for byte the same, so a switch between them takes the path that keeps code with
  an unchanged hash (#1980).

  The host sees the disk only when it scans (a rescan, or starting again), so the
  listing is checked against what the disk held at the last scan.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Plugins

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @shipped ["1.0.0", "2.0.0"]
  # :none writes a manifest without a version.
  @home ["0.9.0", "1.0.0", "1.5.0", "2.0.0", "3.0.0", "9", :none]

  property "a copy in the plugins directory replaces a bundled package only with a newer version",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start()
            {history, state, result} = run_commands(__MODULE__, cmds)
            problems = Process.get({__MODULE__, :problems})
            stop()

            (result == :ok)
            |> when_fail(
              IO.puts("""
              #{HalC2.Prop.report(cmds, history, state, result)}
              Mismatches:
              #{inspect(problems, pretty: true, limit: :infinity)}
              """)
            )
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  defp start do
    Process.delete({__MODULE__, :problems})
    home = HalC2.Prop.scratch_home("plugins-bundled")
    Process.put({__MODULE__, :home}, home)
    for version <- @shipped, do: write(Path.join([home, "shipped", version]), version)
    File.mkdir_p!(plugins_dir())
    HalC2.Prop.put_env(:settings_check_ms, nil)
    HalC2.Prop.put_env(:bundled_plugins, [])
    HalC2.Prop.put_env(:bundled_packages, ["clock"])
    ship_dir(hd(@shipped))
    HalC2.Prop.start_services([HalC2.Settings, Plugins])
    # The host scans after it starts; the case begins once it has.
    :sys.get_state(Plugins)
  end

  defp stop, do: HalC2.Prop.stop_services()

  # --- model ------------------------------------------------------------------

  # shipped: the bundled version the MC ships. home: the version of the copy in
  # the plugins directory (nil: none, :none: one without a version). seen: the
  # two as the host's last scan found them. enabled: the user's choice.
  def initial_state,
    do: %{shipped: hd(@shipped), home: nil, seen: {hd(@shipped), nil}, enabled: false}

  def command(_state) do
    frequency([
      {4, {:call, __MODULE__, :write_home, [oneof(@home)]}},
      {2, {:call, __MODULE__, :remove_home, []}},
      {2, {:call, __MODULE__, :ship, [oneof(@shipped)]}},
      {5, {:call, __MODULE__, :rescan, []}},
      {1, {:call, __MODULE__, :restart, []}},
      {2, {:call, __MODULE__, :enable, [boolean()]}}
    ])
  end

  def precondition(_state, _call), do: true

  def next_state(state, _result, call), do: act(state, call)

  def postcondition(state, call, observed) do
    expected = expected(act(state, call))

    case expected == observed do
      true ->
        true

      false ->
        Process.put({__MODULE__, :problems}, %{expected: expected, observed: observed})
        false
    end
  end

  defp act(s, {:call, _, :write_home, [version]}), do: %{s | home: version}
  defp act(s, {:call, _, :remove_home, []}), do: %{s | home: nil}
  defp act(s, {:call, _, :ship, [version]}), do: %{s | shipped: version}
  defp act(s, {:call, _, :rescan, []}), do: %{s | seen: {s.shipped, s.home}}
  defp act(s, {:call, _, :restart, []}), do: %{s | seen: {s.shipped, s.home}}
  defp act(s, {:call, _, :enable, [on]}), do: %{s | enabled: on}

  # What the listing says of `clock`.
  defp expected(%{seen: {shipped, home}, enabled: enabled}) do
    status = if enabled, do: "running", else: "disabled"

    cond do
      home == nil ->
        listed("bundled", shipped, nil, nil, status)

      newer?(home, shipped) ->
        listed("package", home, nil, shipped, status)

      true ->
        reason =
          if home == :none,
            do: "its plugin.json gives no version",
            else: "version #{home} is not newer than the bundled #{shipped}"

        version = if home == :none, do: nil, else: home
        listed("bundled", shipped, %{"version" => version, "reason" => reason}, nil, status)
    end
  end

  defp listed(source, version, passed_over, replaces, status),
    do: %{
      "source" => source,
      "version" => version,
      "passedOver" => passed_over,
      "replacesBundled" => replaces,
      "status" => status
    }

  # The model's own order of the versions it draws: semver ones by their parts,
  # and "9" (not semver) and :none are never newer.
  defp newer?(home, shipped) when home in ["9", :none] or shipped in ["9", :none], do: false

  defp newer?(home, shipped),
    do: parts(home) > parts(shipped)

  defp parts(version), do: version |> String.split(".") |> Enum.map(&String.to_integer/1)

  # --- commands ---------------------------------------------------------------

  def write_home(version) do
    dir = Path.join(plugins_dir(), "clock")
    File.rm_rf!(dir)
    write(dir, version)
    observe()
  end

  def remove_home do
    File.rm_rf!(Path.join(plugins_dir(), "clock"))
    observe()
  end

  def ship(version) do
    ship_dir(version)
    observe()
  end

  def rescan do
    {:ok, _} = Plugins.handle("rescan", %{})
    observe()
  end

  def restart do
    HalC2.Prop.restart_service(Plugins)
    :sys.get_state(Plugins)
    observe()
  end

  def enable(on) do
    {:ok, _} =
      Plugins.handle(if(on, do: "enable", else: "disable"), %{
        "id" => "clock",
        "acceptPermissions" => []
      })

    observe()
  end

  # --- helpers ----------------------------------------------------------------

  defp observe do
    {:ok, %{"plugins" => plugins}} = Plugins.handle("list", %{})
    entry = Enum.find(plugins, &(&1["id"] == "clock"))
    Map.take(entry || %{}, ["source", "version", "passedOver", "replacesBundled", "status"])
  end

  defp ship_dir(version) do
    root = Path.join([Process.get({__MODULE__, :home}), "shipped", version])
    HalC2.Prop.put_env(:bundled_packages_dir, root)
  end

  defp plugins_dir, do: Path.join(HalC2.Paths.data_dir(), "plugins")

  # The package's files depend on its version alone, so a copy at the bundled
  # version is the bundled package byte for byte.
  defp write(dir, version) do
    dir = Path.join(dir, if(Path.basename(dir) == "clock", do: "", else: "clock"))
    File.mkdir_p!(Path.join(dir, "ui"))
    File.write!(Path.join(dir, "ui/Clock.qml"), "import QtQuick\nItem {}\n")

    manifest =
      %{
        "id" => "clock",
        "name" => "Clock",
        "apiVersion" => 1,
        "description" => "The clock at #{version}.",
        "contributes" => %{
          "pages" => [%{"id" => "clock", "title" => "Clock", "qml" => "ui/Clock.qml"}]
        }
      }
      |> then(&if version == :none, do: &1, else: Map.put(&1, "version", version))

    File.write!(Path.join(dir, "plugin.json"), JSON.encode!(manifest))
  end
end
