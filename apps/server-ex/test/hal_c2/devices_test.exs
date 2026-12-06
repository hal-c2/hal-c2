defmodule HalC2.DevicesTest do
  use ExUnit.Case, async: false

  import Plug.Test

  @moduletag :tmp_dir
  @support Path.expand("../support", __DIR__)

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)

    # The pinned tools, already installed: the hub and agent-device fakes run
    # with the system Node exactly as the real ones would.
    install(dir, "expo-device-hub", "0.10.1", ~w(dist server cli.mjs), "fake_device_hub.mjs")
    install(dir, "agent-device", "0.21.12", ~w(bin agent-device.mjs), "fake_agent_device.mjs")

    sdk = Path.join(dir, "sdk")
    tool(Path.join([sdk, "platform-tools", "adb"]), "fake_adb.sh")
    tool(Path.join([sdk, "emulator", "emulator"]), "fake_emulator.sh")
    tool(Path.join([sdk, "cmdline-tools", "latest", "bin", "avdmanager"]), "fake_emulator.sh")

    previous = System.get_env("ANDROID_HOME")
    System.put_env("ANDROID_HOME", sdk)

    on_exit(fn ->
      if previous,
        do: System.put_env("ANDROID_HOME", previous),
        else: System.delete_env("ANDROID_HOME")
    end)

    start_supervised!(HalC2.Settings)
    start_supervised!(HalC2.Devices)
    {:ok, _} = HalC2.Devices.subscribe(self())
    :ok
  end

  test "the Android platform reason is returned, not raised, when no home is set", %{
    tmp_dir: dir
  } do
    # A HOME-less process (e.g. a system service): no explicit SDK, no home
    # candidates, no adb on PATH. HalC2.Paths.user_home/0 would raise here.
    saved =
      for name <- ["ANDROID_HOME", "ANDROID_SDK_ROOT", "HOME", "PATH"],
          do: {name, System.get_env(name)}

    on_exit(fn ->
      for {name, value} <- saved do
        if value, do: System.put_env(name, value), else: System.delete_env(name)
      end
    end)

    System.delete_env("ANDROID_HOME")
    System.delete_env("ANDROID_SDK_ROOT")
    System.put_env("PATH", dir)

    # An empty HOME is no home: it must not make the candidates
    # cwd-relative and find an SDK under the working directory. (Deleting
    # HOME would not do: the lookup falls back to the OS home, which is
    # this host's answer, not a deterministic one.)
    trap = Path.join([dir, "Android", "Sdk"])
    tool(Path.join([trap, "platform-tools", "adb"]), "fake_adb.sh")
    tool(Path.join([trap, "emulator", "emulator"]), "fake_emulator.sh")
    tool(Path.join([trap, "cmdline-tools", "latest", "bin", "avdmanager"]), "fake_emulator.sh")
    System.put_env("HOME", "")

    File.cd!(dir, fn ->
      assert HalC2.Devices.platform_reason("android") =~ "Android SDK was not found"

      # A whitespace-only explicit SDK home is no home either, not a
      # cwd-relative candidate that finds the trap.
      System.put_env("ANDROID_HOME", "   ")
      assert HalC2.Devices.platform_reason("android") =~ "Android SDK was not found"
      System.delete_env("ANDROID_HOME")

      # A whitespace-only HOME is no home either: "   " joined as a path
      # is cwd-relative and would find an SDK planted under it.
      ws_trap = Path.join([dir, "   ", "Android", "Sdk"])
      tool(Path.join([ws_trap, "platform-tools", "adb"]), "fake_adb.sh")
      tool(Path.join([ws_trap, "emulator", "emulator"]), "fake_emulator.sh")

      tool(
        Path.join([ws_trap, "cmdline-tools", "latest", "bin", "avdmanager"]),
        "fake_emulator.sh"
      )

      System.put_env("HOME", "   ")
      assert HalC2.Devices.platform_reason("android") =~ "Android SDK was not found"
    end)
  end

  test "turning devices on while settings.json cannot be read says why and changes nothing" do
    File.write!(Path.join(HalC2.Paths.config_dir(), "settings.json"), "{ not json")

    assert {:error, %{"_tag" => "ServerSettingsError", "message" => "Could not read" <> _}} =
             HalC2.Devices.configure(%{"enabled" => true})

    assert {:ok, %{"hostStatus" => "disabled"}} = HalC2.Devices.list(%{})
  end

  test "devices list once enabled, and a thread opens and closes one" do
    assert {:ok, %{"hostStatus" => "disabled", "devices" => []}} = HalC2.Devices.list(%{})

    {:ok, state} = HalC2.Devices.configure(%{"enabled" => true})
    assert %{"hostStatus" => "ready", "hubBasePath" => "/api/device-hub/mcs/" <> _} = state

    assert [%{"id" => "Pixel_9", "booted" => false}, %{"id" => "Broken"}] =
             Enum.filter(state["devices"], &(&1["platform"] == "android"))

    assert {:ok, %{"deviceId" => "emulator-5554", "threadId" => "t1"}} =
             HalC2.Devices.open(%{
               "threadId" => "t1",
               "deviceId" => "Pixel_9",
               "platform" => "android"
             })

    # The AVD boots under the thread, then shows up by its serial as open there.
    next_state(&match?([%{"id" => "Pixel_9", "threadId" => "t1"}], &1["bootingDevices"]))
    opened = next_state(&(&1["sessions"] != []))

    assert [%{"threadId" => "t1", "deviceId" => "emulator-5554", "platform" => "android"}] =
             opened["sessions"]

    assert Enum.any?(opened["devices"], &match?(%{"id" => "emulator-5554", "booted" => true}, &1))

    assert {:ok, nil} = HalC2.Devices.close(%{"threadId" => "t1"})
    assert %{"sessions" => []} = next_state(&(&1["sessions"] == []))

    # A boot that fails for disk space says so.
    assert {:error, %{"_tag" => "DeviceBootError", "reason" => "disk_space"}} =
             HalC2.Devices.open(%{
               "threadId" => "t1",
               "deviceId" => "Broken",
               "platform" => "android"
             })

    assert {:error, %{"_tag" => "DeviceNotFoundError"}} =
             HalC2.Devices.open(%{
               "threadId" => "t1",
               "deviceId" => "nope",
               "platform" => "android"
             })
  end

  # Exile can mail the hub's exit status before its output ends; here the reader is held
  # until the server has the status. It must not be lost to the job results, or stopping
  # the hub at the end of its output crashes the server.
  test "a hub whose exit status comes before its output ends is restarted" do
    {:ok, %{"hostStatus" => "ready"}} = HalC2.Devices.configure(%{"enabled" => true})
    %{proc: %{exit_ref: exit_ref}, reader: reader} = :sys.get_state(HalC2.Devices).hub_process
    server = Process.whereis(HalC2.Devices)
    down = Process.monitor(server)
    :erlang.suspend_process(reader)
    :erlang.trace(server, true, [:receive])

    exit =
      {String.to_charlist(HalC2.Devices.hub_origin() <> "/fake/exit"), [], ~c"text/plain", ""}

    {:ok, {{_, 200, _}, _, _}} = :httpc.request(:post, exit, [timeout: 5_000], [])
    assert_receive {:trace, ^server, :receive, {^exit_ref, {:ok, _}}}, 5_000
    :erlang.trace(server, false, [:receive])
    _ = HalC2.Devices.state()
    :erlang.resume_process(reader)

    next_state(&(&1["hostStatus"] == "failed"))
    next_state(&(&1["hostStatus"] == "ready"))
    refute_received {:DOWN, ^down, :process, _, _}
  end

  # A hub can answer /readyz and exit before the server handles its job's result. The job
  # here is stood in for, its ready hub handed back once the hub's output has ended.
  test "a hub that exits before its job's result is handled is restarted, not ready" do
    {:ok, %{"hostStatus" => "ready"}} = HalC2.Devices.configure(%{"enabled" => true})
    %{hub: hub, hub_process: %{reader: reader}} = :sys.get_state(HalC2.Devices)
    server = Process.whereis(HalC2.Devices)
    ref = make_ref()

    :sys.replace_state(
      HalC2.Devices,
      &%{&1 | hub: nil, jobs: Map.put(&1.jobs, :hub, {ref, []})}
    )

    :erlang.trace(server, true, [:receive])
    exit = {String.to_charlist(hub["origin"] <> "/fake/exit"), [], ~c"text/plain", ""}
    {:ok, {{_, 200, _}, _, _}} = :httpc.request(:post, exit, [timeout: 5_000], [])
    assert_receive {:trace, ^server, :receive, {:subprocess_eof, ^reader}}, 5_000
    :erlang.trace(server, false, [:receive])
    flush_states()

    send(server, {ref, {:ok, hub}})
    failed = next_state(&(&1["hostStatus"] in ["failed", "ready"]))
    assert failed["hostStatusDetail"] == "The device hub stopped. Restarting it in 1 second."
    next_state(&(&1["hostStatus"] == "ready"))
    assert HalC2.Devices.hub_origin() not in [nil, hub["origin"]]
  end

  # The hub job waits on a hub that never answers; turning support off stops that hub.
  test "turning support off while the hub starts says so and restarts nothing" do
    System.put_env("FAKE_HUB_NEVER_READY", "1")
    on_exit(fn -> System.delete_env("FAKE_HUB_NEVER_READY") end)
    server = Process.whereis(HalC2.Devices)
    support(true)
    :erlang.trace(server, true, [:receive])

    # An open waits for the hub job, and hears what ended it.
    opening =
      Task.async(fn ->
        HalC2.Devices.open(%{
          "threadId" => "t1",
          "deviceId" => "Pixel_9",
          "platform" => "android"
        })
      end)

    assert_receive {:trace, ^server, :receive, {:"$gen_call", _, {:spawn_hub, _, _}}}, 30_000
    :erlang.trace(server, false, [:receive])
    _ = HalC2.Devices.state()
    support(false)

    assert {:error, %{"reason" => "Device support was turned off while it was starting."}} =
             Task.await(opening, 30_000)

    assert %{restart_timer: nil, hub_process: nil} = :sys.get_state(HalC2.Devices)
  end

  # A hub that exits before it is ready is restarted too, each wait longer than the last,
  # and the first that comes up is the hub.
  test "a hub that keeps exiting while it starts is restarted with longer waits" do
    Application.put_env(:hal_c2, :device_hub_restart_base, 20)
    System.put_env("FAKE_HUB_EXIT_AT_START", "listen")

    on_exit(fn ->
      Application.delete_env(:hal_c2, :device_hub_restart_base)
      System.delete_env("FAKE_HUB_EXIT_AT_START")
    end)

    stop_supervised!(HalC2.Devices)
    start_supervised!(HalC2.Devices)
    {:ok, _} = HalC2.Devices.subscribe(self())

    assert {:ok, %{"hostStatus" => "failed", "hostStatusDetail" => detail}} =
             HalC2.Devices.configure(%{"enabled" => true})

    assert detail == "The device hub stopped. Restarting it in 20 ms."
    detail = &get_in(&1, ["hostStatuses", "local", "detail"])
    # The broadcasts so far end with the state the reply showed; the restart starts a hub
    # that exits too.
    next_state(&(detail.(&1) == "The device hub stopped. Restarting it in 20 ms."))
    next_state(&(&1["hostStatus"] == "starting"))
    second = next_state(&(&1["hostStatus"] == "failed"))
    assert detail.(second) == "The device hub stopped. Restarting it in 40 ms."

    System.delete_env("FAKE_HUB_EXIT_AT_START")
    next_state(&(&1["hostStatus"] == "ready"))
    assert HalC2.Devices.hub_origin()
  end

  test "configure stores the plugin's settings and drops the old top-level keys" do
    {settings, version} = HalC2.Settings.get()
    {:ok, _} = HalC2.Settings.put(Map.put(settings, "enableDeviceSupport", false), version)

    assert {:ok, %{"agentAccessEnabled" => true}} =
             HalC2.Devices.configure(%{"enabled" => true, "agentAccessEnabled" => true})

    stored = HalC2.Settings.settings()
    refute Map.has_key?(stored, "enableDeviceSupport")
    refute Map.has_key?(stored, "enableAgentDeviceAccess")

    assert stored
           |> get_in(["plugins", "devices", "settings"])
           |> Map.take(~w(enabled agentAccessEnabled)) ==
             %{"enabled" => true, "agentAccessEnabled" => true}

    assert HalC2.Devices.agent_access?(stored)
  end

  test "a plugin recorded off reports agent access off, whatever its settings say" do
    {:ok, _} = HalC2.Devices.configure(%{"enabled" => true, "agentAccessEnabled" => true})

    {settings, version} = HalC2.Settings.get()
    off = put_in(settings, ["plugins", "devices", "enabled"], false)
    {:ok, _} = HalC2.Settings.put(off, version, :host)

    assert {:ok, %{"hostStatus" => "disabled", "agentAccessEnabled" => false}} =
             HalC2.Devices.configure(%{})
  end

  test "agent access follows the plugin's settings and its on/off switch" do
    on = %{"plugins" => %{"devices" => %{"settings" => %{"agentAccessEnabled" => true}}}}
    assert HalC2.Devices.agent_access?(on)

    off = put_in(on, ["plugins", "devices", "enabled"], false)
    refute HalC2.Devices.agent_access?(off)

    # A project's override, resolved into the document, wins either way.
    refute HalC2.Devices.agent_access?(Map.put(on, "enableAgentDeviceAccess", false))

    assert HalC2.Devices.agent_access?(%{
             "enableAgentDeviceAccess" => true,
             "plugins" => %{"devices" => %{"settings" => %{"agentAccessEnabled" => false}}}
           })
  end

  test "SSH hosts are unavailable, with the reason" do
    {settings, version} = HalC2.Settings.get()

    hosts = [%{"id" => "mini", "label" => "Mac mini", "target" => "me@mini"}]
    {:ok, _} = HalC2.Settings.put(Map.put(settings, "deviceHosts", hosts), version)
    {:ok, state} = HalC2.Devices.configure(%{"enabled" => true})

    assert %{"kind" => "ssh", "platforms" => [%{"available" => false, "reason" => reason} | _]} =
             Enum.find(state["hosts"], &(&1["id"] == "mini"))

    assert reason =~ "Run HAL-C2 on me@mini"
    assert %{"mini" => %{"status" => "failed"}} = state["hostStatuses"]

    assert {:error, %{"_tag" => "DeviceHostUnavailableError", "hostId" => "mini"}} =
             HalC2.Devices.test_host(%{
               "id" => "mini",
               "label" => "Mac mini",
               "target" => "me@mini"
             })

    assert {:error, %{"_tag" => "DeviceHostUnavailableError", "reason" => ^reason}} =
             HalC2.Devices.open(%{
               "threadId" => "t1",
               "hostId" => "mini",
               "deviceId" => "x",
               "platform" => "android"
             })
  end

  test "actions run adb and map its failures" do
    {:ok, _} = HalC2.Devices.configure(%{"enabled" => true})

    assert {:ok, %{"settings" => %{"appearance" => "light", "textSize" => "large"}}} =
             HalC2.Devices.action(%{
               "deviceId" => "Pixel_9",
               "type" => "setTextSize",
               "value" => "large"
             })

    assert {:error,
            %{
              "_tag" => "DeviceOperationError",
              "operation" => "appearance",
              "reason" => "command_failed",
              "exitCode" => 3,
              "cause" => "adb: device offline\n"
            }} =
             HalC2.Devices.action(%{
               "deviceId" => "Pixel_9",
               "type" => "setAppearance",
               "value" => "dark"
             })

    assert {:error,
            %{
              "_tag" => "DeviceActionUnavailableError",
              "platform" => "android",
              "reason" => "unsupported"
            }} =
             HalC2.Devices.action(%{"deviceId" => "Pixel_9", "type" => "shake"})
  end

  test "the hub proxy forwards a request to the MC that owns the hub" do
    {:ok, _} = HalC2.Devices.configure(%{"enabled" => true})
    base = HalC2.Devices.hub_base_path()

    conn =
      conn(:get, "#{base}/api/devices?hostId=local&token=#{HalC2.Web.token()}")
      |> HalC2.Web.Entry.call([])

    assert conn.status == 200
    # Credentials and the host stay on this side.
    assert Plug.Conn.get_resp_header(conn, "x-fake-hub-url") == ["/api/devices"]
    assert %{"simulators" => [], "emulators" => []} = JSON.decode!(conn.resp_body)

    assert (conn(:get, "#{base}/api/devices") |> HalC2.Web.Entry.call([])).status == 401

    assert (conn(:get, "#{base}/vendor/serve-sim/exec?token=#{HalC2.Web.token()}")
            |> HalC2.Web.Entry.call([])).status == 404
  end

  # Served from inside the router, an open stream kept `HalC2.Web.Router`'s frames, and
  # a second hot reload of the router was refused while a client watched a device.
  test "an open device stream runs none of the router's code" do
    Application.put_env(:hal_c2, :port, 0)
    {:ok, {_ip, port}} = ThousandIsland.listener_info(start_supervised!(HalC2.Web))
    {:ok, _} = HalC2.Devices.configure(%{"enabled" => true})

    path =
      "#{HalC2.Devices.hub_base_path()}/vendor/serve-sim/helper/SIM-1/stream.mjpeg?token=#{HalC2.Web.token()}"

    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
    :ok = :gen_tcp.send(socket, "GET #{path} HTTP/1.1\r\nhost: localhost\r\n\r\n")
    assert read_until(socket, "--frame", "") =~ "multipart/x-mixed-replace"

    [stack] =
      for pid <- Process.list(),
          {:current_stacktrace, stack} <- [Process.info(pid, :current_stacktrace)],
          Enum.any?(stack, &match?({HalC2.Devices.Proxy, :stream, _, _}, &1)),
          do: stack

    refute Enum.any?(stack, &match?({HalC2.Web.Router, _, _, _}, &1))
    :gen_tcp.close(socket)
  end

  test "a stream's WebSocket is relayed to the hub frame by frame" do
    Application.put_env(:hal_c2, :port, 0)
    {:ok, {_ip, port}} = ThousandIsland.listener_info(start_supervised!(HalC2.Web))
    {:ok, _} = HalC2.Devices.configure(%{"enabled" => true})

    # The WebSocket client reads every message this process gets.
    HalC2.Devices.unsubscribe(self())
    HalC2.Devices.state()
    flush_states()

    path =
      "#{HalC2.Devices.hub_base_path()}/vendor/serve-emu/ws?device=emulator-5554&token=#{HalC2.Web.token()}"

    {:ok, client} = HalC2.Test.WsClient.connect(port, path)

    assert {%{"hello" => "/vendor/serve-emu/ws?device=emulator-5554"}, client} =
             HalC2.Test.WsClient.recv(client, 5_000)

    client = HalC2.Test.WsClient.send_json(client, %{"tap" => [10, 20]})
    assert {%{"echo" => %{"tap" => [10, 20]}}, _} = HalC2.Test.WsClient.recv(client, 5_000)
  end

  test "an agent opens a device and sees its screen through the MCP server", %{tmp_dir: dir} do
    # A credential is scoped by its thread, so the streams it is read from run.
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Mcp)
    %{authorization: auth} = HalC2.Mcp.server("thread-1", "codex")

    assert %{"isError" => true, "content" => [%{"text" => text}]} =
             tool(auth, "device_list", %{})

    assert text =~ "Agent device access is turned off"

    {:ok, _} = HalC2.Devices.configure(%{"enabled" => true, "agentAccessEnabled" => true})

    assert %{"structuredContent" => opened} =
             tool(auth, "device_open", %{"platform" => "android"})

    assert %{
             "device" => %{"id" => "emulator-5554", "booted" => true},
             "agentDevice" => %{"command" => command, "targetArgs" => args}
           } = opened

    assert [
             "--platform",
             "android",
             "--serial",
             "emulator-5554",
             "--config",
             config,
             "--session",
             "hal-c2-" <> _
           ] =
             args

    assert File.exists?(command)
    assert %{"daemonAuthToken" => "fake-token"} = config |> File.read!() |> JSON.decode!()

    assert %{"structuredContent" => shot, "content" => [_, image]} =
             tool(auth, "device_screenshot", %{})

    assert %{"screenshot" => %{"mimeType" => "image/png", "width" => 390, "height" => 844}} = shot
    assert %{"type" => "image", "mimeType" => "image/png", "data" => data} = image
    assert <<0x89, "PNG", _::binary>> = Base.decode64!(data)

    assert %{"structuredContent" => %{"open" => [%{"deviceId" => "emulator-5554"}]}} =
             tool(auth, "device_list", %{})

    assert %{"structuredContent" => %{}} = tool(auth, "device_close", %{})
    assert %{"structuredContent" => %{"open" => []}} = tool(auth, "device_list", %{})
  end

  defp tool(auth, name, arguments) do
    body =
      JSON.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{"name" => name, "arguments" => arguments}
      })

    {200, %{"result" => result}} = HalC2.Mcp.handle(auth, body)
    result
  end

  defp support(enabled) do
    {settings, version} = HalC2.Settings.get()
    {:ok, _} = HalC2.Settings.put(Map.put(settings, "enableDeviceSupport", enabled), version)
    # The settings reach the server as a message; a call after it orders the two.
    _ = HalC2.Devices.state()
  end

  # Receives device states until one matches.
  defp next_state(fun) do
    receive do
      {:hal_c2_devices, _, state} -> if fun.(state), do: state, else: next_state(fun)
    after
      5_000 -> flunk("no matching device state")
    end
  end

  defp flush_states do
    receive do
      {:hal_c2_devices, _, _} -> flush_states()
    after
      0 -> :ok
    end
  end

  defp install(dir, name, version, entry, fake) do
    root = Path.join([dir, "tools", name, version])
    tool(Path.join([root, "node_modules", name | entry]), fake)
    File.write!(Path.join(root, ".install-complete"), version <> "\n")
  end

  defp tool(path, fake) do
    File.mkdir_p!(Path.dirname(path))
    File.cp!(Path.join(@support, fake), path)
    File.chmod!(path, 0o755)
  end

  defp read_until(socket, marker, acc) do
    if acc =~ marker do
      acc
    else
      {:ok, data} = :gen_tcp.recv(socket, 0, 5_000)
      read_until(socket, marker, acc <> data)
    end
  end
end
