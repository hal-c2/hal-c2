defmodule HalC2.Steps.Settings.Integrations do
  import HalC2.Test.Shell, only: [sh: 1]

  @moduledoc """
  The device hub half of Settings → Integrations, driven over `device.configure`
  and `device.list` on an MC whose device tools are the `HalC2.DevicesTest` fakes.
  npm is a fake on `PATH` so tool updates never reach the registry.
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World
  alias HalC2.Test.OtherMc

  @required %{"expo-device-hub" => "0.10.1", "agent-device" => "0.21.12"}
  @entries %{
    "expo-device-hub" => "dist/server/cli.mjs",
    "agent-device" => "bin/agent-device.mjs"
  }
  @secret "hunter2-registry"

  step "the user has opened the Integrations settings", context do
    context = context |> World.fake_device_tools() |> fake_node()
    World.put_client(context, "default", World.client(context))
  end

  step "the user turns on the device hub for this MC", context do
    Mc.ensure(HalC2.Devices)
    {reply, context} = World.call(context, "device.configure", %{"enabled" => true})
    Map.put(context, :reply, reply)
  end

  # Stored means the Devices plugin's own settings now; the old top-level
  # keys are gone from the document.
  step "device support is stored as on", context do
    settings = HalC2.Settings.settings()
    assert get_in(settings, ["plugins", "devices", "settings", "enabled"]) == true
    refute Map.has_key?(settings, "enableDeviceSupport")
    context
  end

  step "device support is stored as off", context do
    settings = HalC2.Settings.settings()
    assert get_in(settings, ["plugins", "devices", "settings", "enabled"]) == false
    refute Map.has_key?(settings, "enableDeviceSupport")
    context
  end

  step "agent device access is stored as off", context do
    settings = HalC2.Settings.settings()
    assert get_in(settings, ["plugins", "devices", "settings", "agentAccessEnabled"]) == false
    refute Map.has_key?(settings, "enableAgentDeviceAccess")
    context
  end

  step "the MC lists the simulators and emulators on its machine", context do
    assert {:ok, %{"hostStatus" => "ready", "devices" => devices}} = context.reply

    assert Enum.any?(devices, &match?(%{"id" => "Pixel_9", "platform" => "android"}, &1)),
           "expected the fake SDK's emulators in #{inspect(devices)}"

    context
  end

  step "the device hub and agent device access are on", context do
    # An unmigrated document: configure carries these into the plugin's
    # settings and drops the keys, which the stored-as steps check.
    context =
      World.update_settings(context, %{
        "enableDeviceSupport" => true,
        "enableAgentDeviceAccess" => true
      })

    Mc.ensure(HalC2.Devices)
    context
  end

  step "a client turns off the device hub and agent device access together", context do
    {reply, context} =
      World.call(context, "device.configure", %{"enabled" => false, "agentAccessEnabled" => false})

    assert {:ok, %{"hostStatus" => "disabled"}} = reply
    Map.put(context, :reply, reply)
  end

  step "the user checks device tool versions on this MC", context do
    Mc.ensure(HalC2.Devices)
    context = Map.put(context, :tools_before, tool_tree(context))
    {reply, context} = World.call(context, "device.list", %{"inspectOnly" => true})
    Map.put(context, :reply, reply)
  end

  step "the installed and required versions are reported", context do
    %{"hub" => hub, "agent" => agent} = local_tools(context.reply)

    assert %{"requiredVersion" => "0.10.1", "installedVersions" => ["0.10.1"]} = hub
    assert %{"requiredVersion" => "0.21.12", "installedVersions" => ["0.21.12"]} = agent
    context
  end

  step "no tool is installed and no device is started", context do
    assert tool_tree(context) == context.tools_before
    assert {:ok, %{"hostStatus" => "disabled", "sessions" => [], "devices" => []}} = context.reply
    assert %{"hub" => %{"runningVersion" => nil}} = local_tools(context.reply)
    context
  end

  step "the device hub tool is older than the required version", context do
    File.rm_rf!(Path.join([context.mc.home, "tools", "expo-device-hub", "0.10.1"]))
    World.fake_device_tools(context, hub: "0.9.0")
    fake_npm(context, :online)
  end

  step "this MC has no network access", context do
    fake_npm(context, :offline)
  end

  step "the user updates the device hub tool", context do
    update(context, "hub")
  end

  step "the required version is installed", context do
    assert %{"hub" => %{"requiredVersion" => "0.10.1", "installedVersions" => versions}} =
             local_tools(context.reply)

    assert "0.10.1" in versions
    assert File.read!(npm_log(context)) =~ "install --prefix"
    context
  end

  step "the update fails with a device tool error", context do
    assert {:error, _, detail} = context.reply
    assert %{"_tag" => "DeviceOperationError", "operation" => "update device tool"} = detail
    assert inspect(detail) =~ "ENOTFOUND"
    context
  end

  # --- updating one tool ---------------------------------------------------------------

  step "device support and agent device access are off", context do
    for package <- Map.keys(@required), do: uninstall(context, package)
    context |> allow(false, false) |> fake_npm(:online)
  end

  step "the user updates the agent device tool", context do
    Mc.ensure(HalC2.Devices)
    context = Map.put(context, :state_before, HalC2.Devices.state())
    update(context, "agent")
  end

  step "only the agent tool is installed", context do
    assert %{
             "hub" => %{"installedVersions" => []},
             "agent" => %{"installedVersions" => ["0.21.12"]}
           } = local_tools(context.reply)

    assert versions(context, "agent-device") == ["0.21.12"]
    assert versions(context, "expo-device-hub") == []
    assert [install] = npm_log(context) |> File.read!() |> String.split("\n", trim: true)
    assert install =~ "agent-device@0.21.12"
    context
  end

  step "no helper is started and no device is listed", context do
    assert {:ok, %{"hostStatus" => "disabled", "devices" => [], "sessions" => []}} =
             context.reply

    %{"hub" => hub, "agent" => agent} = local_tools(context.reply)
    assert {hub["runningVersion"], agent["runningVersion"]} == {nil, nil}
    assert_started(context, false, false)
    context
  end

  step "device support and agent device access stay off", context do
    own = get_in(HalC2.Settings.settings(), ["plugins", "devices", "settings"])
    assert %{"enabled" => false, "agentAccessEnabled" => false} = own
    assert {:ok, %{"agentAccessEnabled" => false}} = context.reply
    context
  end

  step "the agent device tool update fails once", context do
    uninstall(context, "agent-device")
    fake_npm(context, :fails_once)
  end

  step "the device state is exactly as it was", context do
    assert HalC2.Devices.state() == context.state_before
    assert versions(context, "agent-device") == []
    context
  end

  step "the user updates it again", context do
    update(context, "agent")
  end

  step "the tool is installed", context do
    assert %{"agent" => %{"installedVersions" => ["0.21.12"]}} = local_tools(context.reply)
    assert versions(context, "agent-device") == ["0.21.12"]
    context
  end

  # --- retrying the hub ----------------------------------------------------------------

  step "device support is off", context do
    allow(context, false, false)
  end

  step "device support is on, agent access is off", context do
    allow(context, true, false)
  end

  step "device support and agent access are on", context do
    allow(context, true, true)
  end

  step "the user retries the device hub", context do
    Mc.ensure(HalC2.Devices)
    {reply, context} = World.call(context, "device.list", %{"retryHostId" => "local"})
    Map.put(context, :reply, reply)
  end

  step "nothing starts", context do
    assert {:ok, %{"hostStatus" => "disabled"}} = context.reply
    assert_started(context, false, false)
    context
  end

  step "the hub starts and agent tools do not", context do
    assert {:ok, %{"hostStatus" => "ready"}} = context.reply
    assert_started(context, true, false)
    context
  end

  step "the hub and the agent tools start", context do
    assert {:ok, %{"hostStatus" => "ready"}} = context.reply
    assert_started(context, true, true)
    context
  end

  # --- a failed version check ----------------------------------------------------------

  step "the device hub is off and its tools are installed", context do
    context = allow(context, false, false)
    Mc.ensure(HalC2.Devices)
    context
  end

  step "the MC cannot read the installed tool versions", context do
    for package <- Map.keys(@required) do
      File.chmod!(tool_folder(context, package), 0o000)
      ExUnit.Callbacks.on_exit(fn -> File.chmod!(tool_folder(context, package), 0o755) end)
    end

    context
  end

  step "the check reports that the versions could not be read", context do
    assert local_host(context.reply)["toolInspectionError"] =~
             "The installed tool versions could not be read"

    context
  end

  step "the device hub stays off", context do
    assert {:ok, %{"hostStatus" => "disabled"}} = context.reply
    assert_started(context, false, false)
    context
  end

  step "the installed tools are still listed as installed", context do
    assert %{"hubInstalled" => true, "agentDeviceInstalled" => true} = local_host(context.reply)

    assert %{
             "hub" => %{"installedVersions" => ["0.10.1"]},
             "agent" => %{"installedVersions" => ["0.21.12"]}
           } = local_tools(context.reply)

    context
  end

  # --- removing old versions -----------------------------------------------------------

  # Installed in this order: the one before the required version is not the highest number.
  step "older versions of the device hub tool are installed", context do
    uninstall(context, "expo-device-hub")

    for {version, day} <- Enum.with_index(~w(0.7.0 0.8.0 0.10.0 0.9.0), 1),
        do: plant(context, version, day)

    fake_npm(context, :online)
  end

  # A process of its own started from the version's folder, listed by the real `ps`.
  step "one of the older versions is running a hub", context do
    entry = entry_path(context, "expo-device-hub", "0.7.0")
    File.write!(entry, ~s|console.log("up"); process.stdin.on("end", process.exit).resume();|)

    port =
      Port.open({:spawn_executable, System.find_executable("node")}, [:binary, args: [entry]])

    assert_receive {^port, {:data, "up\n"}}, 30_000
    context
  end

  step "the previously installed version stays installed", context do
    assert "0.9.0" in local_tools(context.reply)["hub"]["installedVersions"]
    assert "0.9.0" in versions(context, "expo-device-hub")
    context
  end

  step "the older version still running stays installed", context do
    assert "0.7.0" in local_tools(context.reply)["hub"]["installedVersions"]
    assert "0.7.0" in versions(context, "expo-device-hub")
    context
  end

  step "the other older versions are removed", context do
    assert local_tools(context.reply)["hub"]["installedVersions"] == ~w(0.7.0 0.9.0 0.10.1)
    assert versions(context, "expo-device-hub") == ~w(0.10.1 0.7.0 0.9.0)
    context
  end

  step "only an older version of the device hub tool is completely installed", context do
    File.rm!(mark_path(context, "expo-device-hub", "0.10.1"))
    plant(context, "0.9.0", 1)
    context
  end

  step "the MC prunes old device tool versions", context do
    context
    |> Map.put(:versions_before, versions(context, "expo-device-hub"))
    |> Map.put(:pruned, HalC2.Devices.prune_tool("hub"))
  end

  step "the older version is not removed", context do
    assert {:ok, []} = context.pruned
    assert "0.9.0" in versions(context, "expo-device-hub")
    context
  end

  # The required version is there too: without it nothing is removed anyway.
  step "the MC cannot list the machine's processes", context do
    plant(context, "0.10.1", 5)
    fake_ps(context, "exit 1")
  end

  step "every installed version stays", context do
    assert {:error, "the running processes cannot be listed" <> _} = context.pruned
    assert length(context.versions_before) == 5
    assert versions(context, "expo-device-hub") == context.versions_before
    context
  end

  step "a device tool folder for a version that never wrote its completion mark", context do
    plant(context, "0.8.5", 1)
    File.rm!(mark_path(context, "expo-device-hub", "0.8.5"))
    context
  end

  step "a staging folder from an interrupted install", context do
    entry = entry_path(context, "expo-device-hub", ".staging-interrupted")
    File.mkdir_p!(Path.dirname(entry))
    File.write!(entry, "")
    context
  end

  step "neither is listed as installed", context do
    assert local_tools(context.reply)["hub"]["installedVersions"] == ["0.10.1"]
    context
  end

  # Beside versions that pruning does remove, so it is seen to have run.
  step "pruning leaves both alone", context do
    plant(context, "0.8.0", 2)
    plant(context, "0.9.0", 3)
    assert {:ok, ["0.8.0"]} = HalC2.Devices.prune_tool("hub")

    assert versions(context, "expo-device-hub") == ~w(.staging-interrupted 0.10.1 0.8.5 0.9.0)
    assert File.exists?(entry_path(context, "expo-device-hub", "0.8.5"))
    assert File.exists?(entry_path(context, "expo-device-hub", ".staging-interrupted"))
    context
  end

  # --- two MCs on one tool folder ------------------------------------------------------

  # Each prune lists the processes once, while it holds the lock: the fake `ps` notes when
  # it starts and ends. 0.7.0 runs all along, so the second prune has a reason to look too.
  step "two MC processes share a tool folder", context do
    for {version, day} <- Enum.with_index(~w(0.7.0 0.8.0 0.9.0), 1),
        do: plant(context, version, day)

    dir = Mc.tmp_dir(context.mc, "prunes")
    for fifo <- ~w(held gate go), do: {_, 0} = System.cmd("mkfifo", [Path.join(dir, fifo)])
    in_dir = &sh(Path.join(dir, &1))

    ExUnit.Callbacks.on_exit(fn ->
      # Lets a `ps` that outlived its MC go.
      gates = for fifo <- ~w(gate go), do: Path.join(dir, fifo)
      System.cmd("sh", ["-c", "for f; do : 3<>\"$f\"; done", "sh" | gates])
    end)

    fake_ps(context, """
    if [ -e #{in_dir.("die")} ]; then
      rm #{in_dir.("die")}; echo held > #{in_dir.("held")}; read _ < #{in_dir.("gate")}; exit 1
    fi
    echo start >> #{in_dir.("log")}
    if [ -e #{in_dir.("first")} ]; then
      rm #{in_dir.("first")}; echo held > #{in_dir.("held")}; read _ < #{in_dir.("go")}
    fi
    sleep 0.5
    echo end >> #{in_dir.("log")}
    echo "1 0 S /sbin/init"
    echo "9 1 S node #{sh(entry_path(context, "expo-device-hub", "0.7.0"))}"
    """)

    Map.merge(context, %{prunes: dir, other_mc: OtherMc.sharing(context.mc.home)})
  end

  step "a previous prune died holding the maintenance lock", context do
    File.write!(Path.join(context.prunes, "die"), "")
    mc = OtherMc.sharing(context.mc.home)
    {os_pid, _} = monitored = OtherMc.monitored(mc)

    held = prune_held(context)
    :peer.cast(mc, HalC2.Devices, :prune_tool, ["hub"])
    assert_receive {^held, {:data, "held\n"}}, 30_000
    assert {:error, :held} = HalC2.HomeLock.with_lock(prune_lock(context), fn -> :taken end)

    if File.exists?("/proc/locks"),
      do: assert(HalC2.HomeLock.holder(prune_lock(context)) == String.to_integer(os_pid))

    :ok = OtherMc.kill(monitored)
    context
  end

  # The other MC's prune goes on only once this one's was refused the lock, so they do meet.
  step "both prune at the same time", context do
    File.write!(Path.join(context.prunes, "first"), "")
    held = prune_held(context)

    other =
      Task.async(fn ->
        :peer.call(context.other_mc, HalC2.Devices, :prune_tool, ["hub"], 60_000)
      end)

    assert_receive {^held, {:data, "held\n"}}, 30_000

    %{pid: pid} =
      mine =
      Task.async(fn ->
        receive do: (:go -> HalC2.Devices.prune_tool("hub"))
      end)

    lock = {HalC2.HomeLock, :with_lock, 2}
    1 = :erlang.trace_pattern(lock, [{:_, [], [{:return_trace}]}])
    1 = :erlang.trace(pid, true, [:call])
    send(pid, :go)
    assert_receive {:trace, ^pid, :return_from, ^lock, {:error, :held}}, 30_000
    :erlang.trace_pattern(lock, false)

    {_, 0} = System.cmd("sh", ["-c", ": > \"$1\"", "sh", Path.join(context.prunes, "go")])
    Map.put(context, :prunes_done, Task.await_many([mine, other], 60_000))
  end

  step "the dead holder's lock is reclaimed", context do
    assert Enum.sort(context.prunes_done) == [{:ok, []}, {:ok, ["0.8.0"]}]
    assert versions(context, "expo-device-hub") == ~w(0.10.1 0.7.0 0.9.0)
    context
  end

  step "the prunes never overlap", context do
    log = context.prunes |> Path.join("log") |> File.read!() |> String.split()
    assert log == ~w(start end start end)
    context
  end

  # The lock is the operating system's: its file stays, held by nobody, so another MC has it
  # at once.
  step "no lock is left behind", context do
    assert HalC2.HomeLock.holder(prune_lock(context)) == nil

    # Taken in the other MC, which answers with its own process id.
    pid = :peer.call(context.other_mc, System, :pid, [])
    args = [prune_lock(context), &System.pid/0]
    assert :peer.call(context.other_mc, HalC2.HomeLock, :with_lock, args) == pid
    context
  end

  # --- a failed install ----------------------------------------------------------------

  step "the registry rejects the install with a message that contains an address with a password",
       context do
    uninstall(context, "expo-device-hub")
    fake_npm(context, :rejected)
  end

  step "the MC installs the device hub tool", context do
    update(context, "hub")
  end

  step "the error says the device hub install failed while running npm, with the exit code",
       context do
    assert {:error, message, %{"exitCode" => 7}} = context.reply
    assert message =~ "Installing expo-device-hub failed while running npm install (exit code 7"
    context
  end

  step "the error does not repeat the registry's message", context do
    assert File.read!(npm_log(context)) =~ "expo-device-hub@0.10.1"
    said = inspect(context.reply)
    for part <- [@secret, "registry.example", "Unable to authenticate"], do: refute(said =~ part)
    context
  end

  step "the staging folder is removed and the tool is not reported installed", context do
    assert versions(context, "expo-device-hub") == []
    {reply, context} = World.call(context, "device.list", %{"inspectOnly" => true})
    assert %{"hub" => %{"installedVersions" => []}} = local_tools(reply)
    assert local_host(reply)["hubInstalled"] == false
    context
  end

  step "updating a device tool runs a command that exits with code 1", context do
    uninstall(context, "expo-device-hub")
    fake_npm(context, :broken)
  end

  step "the user updates the device tool", context do
    update(context, "hub")
  end

  step "the user is told the update command failed with exit code 1", context do
    assert {:error, message, %{"exitCode" => 1}} = context.reply
    assert message =~ "not updated"
    assert message =~ "npm install (exit code 1)"
    context
  end

  step "they are not told to check their network", context do
    assert {:error, message, _} = context.reply
    refute message =~ ~r/network|connection/i
    context
  end

  # --- helpers -------------------------------------------------------------------------

  defp update(context, tool) do
    Mc.ensure(HalC2.Devices)
    {reply, context} = World.call(context, "device.list", %{"updateTool" => tool})
    Map.put(context, :reply, reply)
  end

  defp allow(context, enabled, agent) do
    own = %{"enabled" => enabled, "agentAccessEnabled" => agent}

    Mc.ensure(HalC2.Settings)
    {settings, version} = HalC2.Settings.get()
    plugins = Map.put(settings["plugins"] || %{}, "devices", %{"settings" => own})
    # As the host, the way `device.configure` writes them.
    {:ok, _} = HalC2.Settings.put(Map.put(settings, "plugins", plugins), version, :host)
    context
  end

  # The hub answers on its port, and agent-device leaves its daemon's address, once started.
  # One that was started and stopped again shows only in what `node` ran.
  defp assert_started(context, hub?, agent?) do
    ran = File.read!(node_log(context))
    assert {ran =~ "/expo-device-hub/", ran =~ "/agent-device/"} == {hub?, agent?}
    assert is_binary(HalC2.Devices.hub_origin()) == hub?
    daemon = Path.join(HalC2.Devices.agent_state_dir(), "daemon.json")
    assert File.exists?(daemon) == agent?
  end

  defp tool_folder(context, package), do: Path.join([context.mc.home, "tools", package])
  defp uninstall(context, package), do: File.rm_rf!(tool_folder(context, package))

  # A port that says "held" once a prune has the lock and lists the processes.
  defp prune_held(context) do
    held = Path.join(context.prunes, "held")
    Port.open({:spawn_executable, System.find_executable("cat")}, [:binary, args: [held]])
  end

  defp prune_lock(context), do: Path.join(tool_folder(context, "expo-device-hub"), ".prune.lock")

  defp entry_path(context, package, version),
    do:
      Path.join([
        tool_folder(context, package),
        version,
        "node_modules",
        package,
        @entries[package]
      ])

  defp mark_path(context, package, version),
    do: Path.join([tool_folder(context, package), version, ".install-complete"])

  # A complete version of the hub, installed on that day of 2026.
  defp plant(context, version, day) do
    entry = entry_path(context, "expo-device-hub", version)
    File.mkdir_p!(Path.dirname(entry))
    File.write!(entry, "")
    mark = mark_path(context, "expo-device-hub", version)
    File.write!(mark, version <> "\n")
    File.touch!(mark, {{2026, 1, day}, {0, 0, 0}})
  end

  # Everything in a tool's folder but the lock's own files, dot files included.
  defp versions(context, package) do
    case File.ls(tool_folder(context, package)) do
      {:ok, names} -> names |> Enum.reject(&String.starts_with?(&1, ".prune.lock")) |> Enum.sort()
      {:error, :enoent} -> []
    end
  end

  defp local_host({:ok, %{"hosts" => hosts}}), do: Enum.find(hosts, &(&1["id"] == "local"))
  defp local_host(reply), do: flunk("expected a device state, got #{inspect(reply)}")

  defp local_tools(reply), do: local_host(reply)["tools"]

  defp tool_tree(context) do
    root = Path.join(context.mc.home, "tools")
    Path.wildcard(Path.join(root, "**"), match_dot: true) |> Enum.sort()
  end

  defp npm_log(context), do: Path.join(context.mc.home, "npm.log")

  # An `npm` first on PATH: online it stages the fake tools where `npm install --prefix`
  # would, otherwise it fails as npm does without DNS, for a registry that refuses, or for
  # a reason of its own.
  defp fake_npm(context, mode) do
    support = Path.expand("../../support", __DIR__)

    stage = """
    prefix="$3"; package="${6%@*}"
    case "$package" in
      expo-device-hub) from=#{sh(Path.join(support, "fake_device_hub.mjs"))}; to=dist/server/cli.mjs ;;
      agent-device) from=#{sh(Path.join(support, "fake_agent_device.mjs"))}; to=bin/agent-device.mjs ;;
    esac
    mkdir -p "$(dirname "$prefix/node_modules/$package/$to")"
    cp "$from" "$prefix/node_modules/$package/$to"
    """

    body =
      case mode do
        :online ->
          stage

        :fails_once ->
          failed = Path.join(context.mc.home, "npm-failed")
          "[ -e #{sh(failed)} ] || { touch #{sh(failed)}; exit 1; }\n" <> stage

        :offline ->
          """
          echo "npm ERR! code ENOTFOUND" >&2
          echo "npm ERR! network request to https://registry.npmjs.org/${6%@*} failed" >&2
          exit 1
          """

        :rejected ->
          """
          mkdir -p "$3/node_modules/half"
          echo "npm error code E401" >&2
          echo #{sh("npm error Unable to authenticate at https://me:#{@secret}@registry.example/")} >&2
          exit 7
          """

        :broken ->
          """
          echo "npm error Cannot read properties of null" >&2
          exit 1
          """
      end

    fake_command(context, "npm", "echo \"$@\" >> #{sh(npm_log(context))}\n" <> body)
  end

  # The real `node`, which notes what it is asked to run.
  defp fake_node(context) do
    node = System.find_executable("node")
    File.write!(node_log(context), "")
    log = "echo \"$@\" >> #{sh(node_log(context))}\n"
    fake_command(context, "node", log <> "exec #{sh(node)} \"$@\"\n")
  end

  defp node_log(context), do: Path.join(context.mc.home, "node.log")

  defp fake_ps(context, body), do: fake_command(context, "ps", body)

  defp fake_command(context, name, body) do
    bin = Mc.tmp_dir(context.mc, "bin")
    path = Path.join(bin, name)
    File.write!(path, "#!/bin/sh\n" <> body)
    File.chmod!(path, 0o755)
    World.put_env("PATH", bin <> ":" <> System.get_env("PATH", ""))
    context
  end
end
