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

    HalC2.Test.Env.put_system("ANDROID_HOME", sdk)
    HalC2.Test.Env.put_system("SERVE_EMU_FFMPEG", Path.join(@support, "fake_ffmpeg.sh"))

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

  # Exile monitors the hub's process for the server, which hears of a normal end that way
  # as well: that is not a job that failed. The reader is held until the server has the exit
  # status, as a hub it still has to stop is no longer monitored.
  test "a hub that ends normally is not logged as a failed job" do
    {:ok, %{"hostStatus" => "ready"}} = HalC2.Devices.configure(%{"enabled" => true})
    %{proc: proc, reader: reader} = :sys.get_state(HalC2.Devices).hub_process
    %{exit_ref: exit_ref, monitor_ref: monitor} = proc
    server = Process.whereis(HalC2.Devices)
    :erlang.suspend_process(reader)

    exit =
      {String.to_charlist(HalC2.Devices.hub_origin() <> "/fake/exit"), [], ~c"text/plain", ""}

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        :erlang.trace(server, true, [:receive])
        {:ok, {{_, 200, _}, _, _}} = :httpc.request(:post, exit, [timeout: 5_000], [])
        assert_receive {:trace, ^server, :receive, {^exit_ref, {:ok, _}}}, 5_000
        _ = HalC2.Devices.state()
        :erlang.resume_process(reader)

        assert_receive {:trace, ^server, :receive, {:DOWN, ^monitor, :process, _, :normal}},
                       5_000

        :erlang.trace(server, false, [:receive])
        _ = HalC2.Devices.state()
      end)

    refute log =~ "device job failed"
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

  describe "a device tool update" do
    setup %{tmp_dir: dir} do
      path = System.get_env("PATH", "")
      System.put_env("PATH", Path.join(dir, "bin") <> ":" <> path)
      on_exit(fn -> System.put_env("PATH", path) end)
    end

    test "that fails repeats nothing npm printed, to the client or in the log", %{tmp_dir: dir} do
      File.rm_rf!(Path.join([dir, "tools", "expo-device-hub"]))

      script(Path.join([dir, "bin", "npm"]), """
      echo "npm error code E401" >&2
      echo "npm error https://me:hunter2@registry.example/ said token-abc" >&2
      exit 3
      """)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, error} = HalC2.Devices.list(%{"updateTool" => "hub"})
          assert %{"exitCode" => 3, "message" => message} = error
          assert message =~ "running npm install (exit code 3, E401)"
          refute inspect(error) =~ ~r/hunter2|registry|token-abc/

          # The hub's own start installs the same way.
          support(true)
          assert {:ok, state} = HalC2.Devices.list(%{})
          assert state["hostStatus"] == "failed"
          assert inspect(state) =~ "exit code 3, E401"
          refute inspect(state) =~ ~r/hunter2|registry|token-abc/
        end)

      assert log =~ "exit code 3, E401"
      refute log =~ ~r/hunter2|registry|token-abc/
      assert File.ls!(Path.join([dir, "tools", "expo-device-hub"])) == []
    end

    test "without npm says a package manager is needed", %{tmp_dir: dir} do
      node = System.find_executable("node")
      File.mkdir_p!(Path.join(dir, "only-node"))
      File.ln_s!(node, Path.join([dir, "only-node", "node"]))
      System.put_env("PATH", Path.join(dir, "only-node"))

      File.rm_rf!(Path.join(dir, "tools"))

      for tool <- ["hub", "agent"] do
        assert {:error, %{"message" => message}} = HalC2.Devices.list(%{"updateTool" => tool})
        assert message =~ "needs a package manager, and npm was not found on this machine"
      end
    end

    test "that installs no entry point says so and publishes nothing", %{tmp_dir: dir} do
      File.rm_rf!(Path.join([dir, "tools", "expo-device-hub"]))
      script(Path.join([dir, "bin", "npm"]), "exit 0")

      assert {:error, %{"message" => message} = error} =
               HalC2.Devices.list(%{"updateTool" => "hub"})

      assert message =~ "verifying the installed entry point"
      refute Map.has_key?(error, "exitCode")
      assert File.ls!(Path.join([dir, "tools", "expo-device-hub"])) == []
    end

    test "replaces an install that never finished", %{tmp_dir: dir} do
      root = Path.join([dir, "tools", "expo-device-hub", "0.10.1"])
      File.rm!(Path.join(root, ".install-complete"))
      File.write!(Path.join(root, "half"), "")

      script(Path.join([dir, "bin", "npm"]), """
      mkdir -p "$3/node_modules/expo-device-hub/dist/server"
      touch "$3/node_modules/expo-device-hub/dist/server/cli.mjs"
      """)

      assert {:ok, state} = HalC2.Devices.list(%{"updateTool" => "hub"})
      assert hd(state["hosts"])["hubInstalled"]
      refute File.exists?(Path.join(root, "half"))
    end

    test "stands when the old versions cannot be removed, which is logged", %{tmp_dir: dir} do
      for version <- ~w(0.8.0 0.9.0),
          do:
            install(
              dir,
              "expo-device-hub",
              version,
              ~w(dist server cli.mjs),
              "fake_device_hub.mjs"
            )

      script(Path.join([dir, "bin", "ps"]), "exit 1")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, state} = HalC2.Devices.list(%{"updateTool" => "hub"})

          assert get_in(hd(state["hosts"]), ["tools", "hub", "installedVersions"]) ==
                   ~w(0.8.0 0.9.0 0.10.1)
        end)

      assert log =~ "old expo-device-hub versions were not removed"
    end
  end

  test "a tool folder that cannot be read keeps what was known of that tool only", %{
    tmp_dir: dir
  } do
    assert {:ok, _} = HalC2.Devices.list(%{"inspectOnly" => true})
    root = Path.join([dir, "tools", "expo-device-hub"])
    File.rm_rf!(Path.join([dir, "tools", "agent-device"]))
    File.chmod!(root, 0o000)
    on_exit(fn -> File.chmod(root, 0o755) end)

    assert {:ok, %{"hosts" => [host | _]}} = HalC2.Devices.list(%{"inspectOnly" => true})
    assert host["toolInspectionError"] =~ "expo-device-hub: permission denied"
    refute host["toolInspectionError"] =~ "agent-device"
    assert %{"hubInstalled" => true, "agentDeviceInstalled" => false} = host

    File.chmod!(root, 0o755)
    assert {:ok, %{"hosts" => [host | _]}} = HalC2.Devices.list(%{"inspectOnly" => true})
    refute Map.has_key?(host, "toolInspectionError")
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

  describe "an Android emulator on a machine whose ffmpeg" do
    setup do
      {:ok, _} = HalC2.Devices.configure(%{"enabled" => true})
      :ok
    end

    for {what, body, says} <- [
          {"is missing", nil, "needs ffmpeg, which could not be run"},
          {"cannot run", "exit 127", "needs ffmpeg, which could not be run"},
          {"has only the RGB x264 encoder", "echo ' V....D libx264rgb  libx264 RGB'",
           "needs ffmpeg with libx264, "},
          {"names libx264 for another kind of codec", "echo ' A....D libx264  no video'",
           "needs ffmpeg with libx264, "}
        ] do
      @tag body: body
      test "#{what} is not booted, until one with libx264 is there", %{tmp_dir: dir} = context do
        ffmpeg = Path.join(dir, "ffmpeg")
        HalC2.Test.Env.put_system("SERVE_EMU_FFMPEG", ffmpeg)
        if context.body, do: script(ffmpeg, context.body)

        input = %{"threadId" => "t1", "deviceId" => "Pixel_9", "platform" => "android"}

        assert {:error, %{"_tag" => "DevicePlatformUnavailableError", "message" => message}} =
                 HalC2.Devices.open(input)

        assert message =~ unquote(says)
        assert %{"bootingDevices" => [], "sessions" => []} = state = HalC2.Devices.state()
        assert %{"booted" => false} = Enum.find(state["devices"], &(&1["id"] == "Pixel_9"))

        # Installed while the MC runs, it is found by the next try. The hub's own way to
        # name one is read as the hub reads it, spaces around it left out.
        HalC2.Test.Env.put_system(
          "SERVE_EMU_FFMPEG",
          " #{Path.join(@support, "fake_ffmpeg.sh")} "
        )

        assert {:ok, %{"deviceId" => "emulator-5554"}} = HalC2.Devices.open(input)
      end
    end
  end

  describe "the agent's hold on a device" do
    setup :two_emulators

    test "ends when its thread closes the device, which another thread can then use" do
      claim("t1", "emulator-1")
      assert {output, 1} = drive("t2", "emulator-1")
      assert output =~ "in use"

      assert {:ok, nil} = HalC2.Devices.close(%{"threadId" => "t1"})
      assert HalC2.Devices.state()["sessions"] == []
      assert {_, 0} = drive("t2", "emulator-1")
    end

    test "that cannot be released keeps only that device in the thread, to close again" do
      claim("t1", "emulator-1")
      claim("t1", "emulator-2")
      agent("/fake/config", %{"failRelease" => ["emulator-1"], "releaseError" => "stuck"})

      assert {:error, error} = HalC2.Devices.close(%{"threadId" => "t1", "shutdown" => true})

      assert %{
               "_tag" => "DeviceOperationError",
               "operation" => "close",
               "cause" => "stuck",
               "message" => "Device emulator-1 could not be released" <> _
             } = error

      assert [%{"deviceId" => "emulator-1"}] = HalC2.Devices.state()["sessions"]
      # The device still held is not powered off either; the one let go is.
      assert booted() == ["emulator-1"]

      agent("/fake/config", %{"failRelease" => []})
      assert {:ok, nil} = HalC2.Devices.close(%{"threadId" => "t1"})
      assert HalC2.Devices.state()["sessions"] == []
    end

    test "ends with its thread, whose other devices a stuck one does not keep" do
      claim("t1", "emulator-1")
      claim("t1", "emulator-2")
      claim("t2", "emulator-2", 1)
      agent("/fake/config", %{"failRelease" => ["emulator-1"]})

      assert {:error, %{"operation" => "close"}} = HalC2.Devices.release_thread("t1")

      assert [%{"threadId" => "t1", "deviceId" => "emulator-1"}, %{"threadId" => "t2"}] =
               Enum.sort_by(HalC2.Devices.state()["sessions"], & &1["threadId"])

      assert {_, 0} = drive("t2", "emulator-2")
      assert booted() == ["emulator-1", "emulator-2"]
    end

    test "ends when its thread is archived or deleted, though its terminals' clean-up fails" do
      start_threads()

      Application.put_env(
        :hal_c2,
        :effects_hook,
        {__MODULE__, :fail_effect, ["terminal.cleanup"]}
      )

      for {thread, id, change} <- [
            {"t1", "emulator-1", "archive"},
            {"t2", "emulator-2", "delete"}
          ] do
        {:ok, _} = thread_command("create", thread, %{"projectId" => "p", "title" => thread})
        claim(thread, id)
        {:ok, _} = thread_command(change, thread)
        :ok = HalC2.Orchestration.Effects.drain(thread)
        assert failed_effects(thread) == ["terminal.cleanup"]
      end

      assert HalC2.Devices.state()["sessions"] == []
      assert agent("/fake/sessions", nil) == %{}
      assert booted() == ["emulator-1", "emulator-2"]
    end

    test "that cannot end with its thread leaves the thread's other clean-up to run" do
      start_threads()
      {:ok, _} = thread_command("create", "t1", %{"projectId" => "p", "title" => "t1"})
      claim("t1", "emulator-1")
      agent("/fake/config", %{"failRelease" => ["emulator-1"]})
      {:ok, _} = thread_command("archive", "t1")
      :ok = HalC2.Orchestration.Effects.drain("t1")

      assert failed_effects("t1") == ["device.cleanup"]
      assert [%{"deviceId" => "emulator-1"}] = HalC2.Devices.state()["sessions"]
    end

    test "outlives an archive that was undone when the device was opened since" do
      claim("t1", "emulator-1")
      [%{"openedAt" => at}] = HalC2.Devices.state()["sessions"]

      before = at |> DateTime.from_iso8601() |> elem(1) |> DateTime.add(-1, :millisecond)
      assert {:ok, nil} = HalC2.Devices.release_thread("t1", DateTime.to_iso8601(before))
      assert [_] = HalC2.Devices.state()["sessions"]

      assert {:ok, nil} = HalC2.Devices.release_thread("t1", at)
      assert HalC2.Devices.state()["sessions"] == []
    end

    test "is gone with a daemon that exited, so the device closes" do
      claim("t1", "emulator-1")
      agent("/fake/exit", %{})

      assert {:ok, nil} = HalC2.Devices.close(%{"threadId" => "t1"})
      assert HalC2.Devices.state()["sessions"] == []
    end

    test "moves to a new daemon when the last one exited, and stays with a healthy one" do
      claim("t1", "emulator-1")
      exited = daemon()
      agent("/fake/exit", %{})

      claim("t1", "emulator-1")
      started = daemon()
      assert started != exited
      assert Map.values(agent("/fake/sessions", nil)) == ["emulator-1"]

      claim("t1", "emulator-1")
      assert daemon() == started
    end

    # A daemon on a busy computer: replacing it would end every thread's hold.
    test "stays with a daemon that is slow to say it is healthy" do
      claim("t1", "emulator-1")
      started = daemon()
      agent("/fake/config", %{"hangHealth" => true})

      claim("t2", "emulator-2")
      assert daemon() == started

      assert agent("/fake/sessions", nil) |> Map.values() |> Enum.sort() ==
               ["emulator-1", "emulator-2"]
    end

    test "is gone with a daemon that exits as it is asked to release" do
      claim("t1", "emulator-1")
      agent("/fake/config", %{"exitOnRelease" => true})

      assert {:ok, nil} = HalC2.Devices.close(%{"threadId" => "t1"})
      assert HalC2.Devices.state()["sessions"] == []
    end

    test "ends for every thread before the device powers off" do
      claim("t1", "emulator-1")

      assert {:ok, nil} =
               HalC2.Devices.shutdown(%{"deviceId" => "emulator-1", "platform" => "android"})

      assert HalC2.Devices.state()["sessions"] == []
      assert agent("/fake/sessions", nil) == %{}
    end

    # An MC that crashed leaves its daemon running, holding devices for sessions no
    # thread lists any more.
    test "left by an MC that crashed ends as the next one starts agent-device" do
      claim("t1", "emulator-1")
      killed = Process.monitor(HalC2.Devices)
      Process.exit(Process.whereis(HalC2.Devices), :kill)
      assert_receive {:DOWN, ^killed, :process, _, _}
      {:ok, _} = wait_for_devices()

      assert {:ok, %{"hostStatus" => "ready"}} = HalC2.Devices.list(%{})
      assert {_, 0} = drive("t2", "emulator-1")
    end
  end

  describe "an Android permission that stands for several" do
    setup :enabled

    test "is granted when one of them applies, and fails with the first error when none does",
         %{tmp_dir: dir} do
      log =
        adb(dir, """
          "shell pm grant shop android.permission.READ_EXTERNAL_STORAGE") exit 0 ;;
          "shell pm "*) echo "Unknown permission: $5" >&2; exit 255 ;;
        """)

      grant =
        &action(%{
          "type" => "setPermission",
          "decision" => "grant",
          "permission" => &1,
          "appId" => &2
        })

      assert {:ok, %{"settings" => _}} = grant.("photos", "shop")

      assert {:error, %{"operation" => "permission", "exitCode" => 255, "cause" => cause}} =
               grant.("photos", "missing")

      assert cause == "Unknown permission: android.permission.READ_MEDIA_IMAGES\n"

      # Every one of them is tried, whatever the ones before answered.
      assert for("shell pm grant " <> call <- log.(), do: call) == [
               "shop android.permission.READ_MEDIA_IMAGES",
               "shop android.permission.READ_EXTERNAL_STORAGE",
               "missing android.permission.READ_MEDIA_IMAGES",
               "missing android.permission.READ_EXTERNAL_STORAGE"
             ]
    end
  end

  describe "an Android device's orientation" do
    setup :enabled

    # What the device is asked for, by the orientation a client chose.
    @tall %{
      "portrait" => {"0:9.81:0", "0"},
      "landscape_left" => {"9.81:0:0", "1"},
      "portrait_upside_down" => {"0:-9.81:0", "2"},
      "landscape_right" => {"-9.81:0:0", "3"}
    }
    @wide %{
      "portrait" => {"-9.81:0:0", "3"},
      "landscape_left" => {"0:9.81:0", "0"},
      "portrait_upside_down" => {"9.81:0:0", "1"},
      "landscape_right" => {"0:-9.81:0", "2"}
    }

    for {screen, sizes, asked} <- [
          {"tall by nature", "Physical size: 1080x2400", @tall},
          {"wide by nature", "Physical size: 2560x1600", @wide},
          {"wide by nature with a tall override",
           "Physical size: 2560x1600\nOverride size: 1080x2400", @tall},
          {"whose size cannot be read", "", @tall}
        ] do
      test "on a screen #{screen}", %{tmp_dir: dir} do
        log = adb(dir, ~s|"shell wm size") printf '%s' '#{unquote(sizes)}' ;;|)

        for {value, {gravity, rotation}} <- unquote(Macro.escape(asked)) do
          for id <- ["emulator-5554", "R5CT"],
              do: assert({:ok, _} = action(%{"type" => "setOrientation", "value" => value}, id))

          assert "emu sensor set acceleration #{gravity}" in log.(), value
          assert "shell cmd window user-rotation lock #{rotation}" in log.(), value
          File.rm!(Path.join([dir, "sdk", "platform-tools", "adb.log"]))
        end
      end
    end
  end

  test "a simulator's text size smaller than the default reads as small", %{tmp_dir: dir} do
    bin = Path.join(dir, "bin")
    path = System.get_env("PATH")
    on_exit(fn -> System.put_env("PATH", path) end)
    System.put_env("PATH", bin <> ":" <> path)

    for {category, size} <- [
          {"extra-small", "small"},
          {"medium", "small"},
          {"large", "default"},
          {"extra-large", "large"},
          {"accessibility-extra-extra-large", "extra-large"}
        ] do
      script(Path.join(bin, "xcrun"), ~s|[ "$4" = content_size ] && echo #{category}|)

      assert %{"settings" => %{"textSize" => ^size}} =
               HalC2.Devices.Actions.read(%{}, "ios", "SIM")
    end
  end

  test "Android virtual devices that cannot be listed are a warning until they can", %{
    tmp_dir: dir
  } do
    emulator = Path.join([dir, "sdk", "emulator", "emulator"])
    script(emulator, "echo 'token=s3cret' >&2; exit 7")
    System.put_env("FAKE_HUB_EMULATORS", ~s([{"id":"R5CT","name":"Phone","booted":true}]))
    on_exit(fn -> System.delete_env("FAKE_HUB_EMULATORS") end)

    assert {:ok, %{"hostStatus" => "ready", "devices" => [%{"id" => "R5CT"}]} = state} =
             HalC2.Devices.configure(%{"enabled" => true})

    assert state["hostStatusDetail"] =~
             "Could not list the Android virtual devices (emulator -list-avds, exit code 7)."

    refute state["hostStatusDetail"] =~ "s3cret"

    tool(emulator, "fake_emulator.sh")
    assert {:ok, %{"devices" => [_, _, _]} = state} = HalC2.Devices.list(%{})
    refute Map.has_key?(state, "hostStatusDetail")
  end

  describe "a device listing that fails" do
    setup :enabled

    test "keeps the devices it does not name, says which may be missing, and clears" do
      known = ["emulator-5554", "R5CT", "Pixel_9", "Broken"]

      hub("/fake/config", %{
        "listErrors" => [
          %{
            "message" => "[android-utils] Failed to run adb",
            "error" => "Error: no\n    at x (y)"
          }
        ]
      })

      assert {:ok, state} = HalC2.Devices.list(%{})
      assert Enum.sort(ids(state)) == Enum.sort(known)
      assert state["hostStatus"] == "ready"
      assert state["hostStatusDetail"] == "[android-utils] Failed to run adb Error: no"

      assert %{"local" => %{"incompletePlatforms" => ["android"], "detail" => _}} =
               state["hostStatuses"]

      hub("/fake/config", %{"listErrors" => [], "list" => "fails"})
      assert {:ok, state} = HalC2.Devices.list(%{})
      assert Enum.sort(ids(state)) == Enum.sort(known)
      assert state["hostStatusDetail"] == "The device hub could not list the devices (HTTP 500)."

      hub("/fake/config", %{"list" => nil})
      assert {:ok, state} = HalC2.Devices.list(%{})
      assert state["hostStatuses"] == %{"local" => %{"status" => "ready"}}
    end

    test "is one that takes too long" do
      Application.put_env(:hal_c2, :device_list_timeout, 100)
      on_exit(fn -> Application.delete_env(:hal_c2, :device_list_timeout) end)
      hub("/fake/config", %{"list" => "hangs"})

      assert {:ok, state} = HalC2.Devices.list(%{})
      assert "R5CT" in ids(state)
      assert state["hostStatusDetail"] =~ "Listing the devices did not finish within"
    end

    test "forgets the devices it knew once device support is off" do
      {:ok, %{"devices" => []}} = HalC2.Devices.configure(%{"enabled" => false})
      System.put_env("FAKE_HUB_EMULATORS", "[]")
      {:ok, _} = HalC2.Devices.configure(%{"enabled" => true})
      hub("/fake/config", %{"list" => "fails"})
      assert {:ok, state} = HalC2.Devices.list(%{})
      refute "R5CT" in ids(state)
    end
  end

  describe "a screenshot" do
    setup :enabled

    test "is the picture without what adb printed around it" do
      hub("/fake/config", %{"screenshot" => "noisy"})
      assert {:ok, %{"id" => "R5CT"}, png} = screenshot("R5CT")
      assert HalC2.Devices.Png.extract(png) == {:ok, png}
      assert {200, ^png} = proxied("/vendor/serve-emu/api/screenshot?serial=R5CT")
    end

    test "without a whole picture fails, saying why" do
      for {printed, why} <- [
            {"warnings", "there was no picture in the output"},
            {"cut short", "the picture was incomplete"}
          ] do
        hub("/fake/config", %{"screenshot" => printed})
        assert {:error, %{"message" => message}} = screenshot("R5CT")
        assert message == "The screen of R5CT could not be captured: #{why}. Try again."
        assert {502, text} = proxied("/vendor/serve-emu/api/screenshot?serial=R5CT")
        assert text =~ why
      end
    end

    defp screenshot(id),
      do: HalC2.Devices.screenshot(%{"deviceId" => id, "platform" => "android"})

    defp proxied(path) do
      conn =
        HalC2.Web.Entry.call(
          conn(:get, HalC2.Devices.hub_base_path() <> path <> "&token=#{HalC2.Web.token()}"),
          []
        )

      {conn.status, conn.resp_body}
    end
  end

  describe "the agent tools" do
    setup :enabled

    test "that will not start say why, where their state is, and leave it alone" do
      lock = Path.join(HalC2.Devices.agent_state_dir(), "daemon.lock")
      File.mkdir_p!(Path.dirname(lock))
      File.write!(lock, "old")

      assert {:error, %{"_tag" => "DeviceHostUnavailableError", "reason" => reason}} =
               HalC2.Devices.configure(%{"agentAccessEnabled" => true})

      assert reason ==
               "Agent tools did not start: Failed to start daemon. daemon process 4242 exited " <>
                 "before readiness with code 1. daemon.lock was written by agent-device " <>
                 "0.9.0. #{lock} still exists without a daemon. Remove it once no daemon " <>
                 "runs. Their state is in #{HalC2.Devices.agent_state_dir()}."

      assert File.read!(lock) == "old"
    end

    test "that fail without saying why are named by their exit code", %{tmp_dir: dir} do
      entry = Path.join([dir, "tools", "agent-device", "0.21.12"] ++ agent_entry())
      File.write!(entry, "process.exit(7)")

      assert {:error, %{"reason" => reason}} =
               HalC2.Devices.configure(%{"agentAccessEnabled" => true})

      assert reason =~ "Agent tools did not start: it ended with exit code 7. Their state is in"

      File.write!(entry, "console.error('one\\nnode: bad option');process.exit(9)")

      assert {:error, %{"reason" => reason}} =
               HalC2.Devices.configure(%{"agentAccessEnabled" => true})

      assert reason =~ "Agent tools did not start: node: bad option. Their state is in"
    end

    defp agent_entry, do: ~w(node_modules agent-device bin agent-device.mjs)
  end

  describe "a daemon an earlier MC left" do
    setup [:two_emulators, :left_daemon]

    test "stops with the MC, which starts nothing for it", %{daemon: daemon, socket: socket} do
      stop_supervised!(HalC2.Devices)
      assert_receive {:tcp_closed, ^socket}, 5_000
      assert started_and_stopped() == ["devices --json", "daemon stop"]
      assert {:error, _} = http(:get, daemon <> "/health", nil)
    end

    test "runs on when its record is another home's", %{daemon: daemon} do
      edit_record(&Map.put(&1, "stateDir", "/another/home"))
      log = ExUnit.CaptureLog.capture_log(fn -> stop_supervised!(HalC2.Devices) end)
      assert log =~ "may run on"
      assert log =~ "its record is not of this folder"
      assert {:ok, 200, _} = http(:get, daemon <> "/health", nil)
      assert started_and_stopped() == ["devices --json"]
      assert {:ok, 200, _} = http(:post, daemon <> "/fake/exit", %{})
    end

    test "runs on when no agent-device that could stop it is installed",
         %{tmp_dir: dir, daemon: daemon} do
      File.rm!(Path.join([dir, "tools", "agent-device", "0.21.12", ".install-complete"]))
      edit_record(&Map.put(&1, "version", "../../elsewhere"))
      log = ExUnit.CaptureLog.capture_log(fn -> stop_supervised!(HalC2.Devices) end)
      assert log =~ "no installed agent-device can stop it"
      assert {:ok, 200, _} = http(:post, daemon <> "/fake/exit", %{})
    end

    # A server that crashed after it started a daemon, and the one that took its place.
    defp left_daemon(_context) do
      claim("t1", "emulator-1")
      daemon = daemon()
      %URI{port: port} = URI.parse(daemon)
      {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: true])
      killed = Process.monitor(HalC2.Devices)
      Process.exit(Process.whereis(HalC2.Devices), :kill)
      assert_receive {:DOWN, ^killed, :process, _, _}
      {:ok, _} = wait_for_devices()
      %{daemon: daemon, socket: socket}
    end

    defp started_and_stopped do
      [HalC2.Devices.agent_state_dir(), "calls.log"]
      |> Path.join()
      |> File.read!()
      |> String.split("\n", trim: true)
    end

    defp edit_record(change) do
      file = HalC2.Devices.LeftDaemon.file(HalC2.Devices.agent_state_dir())
      File.write!(file, file |> File.read!() |> JSON.decode!() |> change.() |> JSON.encode!())
    end
  end

  test "a failed boot carries what the emulator printed, cut and without its tokens", %{
    tmp_dir: dir
  } do
    script(Path.join([dir, "sdk", "emulator", "emulator"]), "echo Crash")
    {:ok, _} = HalC2.Devices.configure(%{"enabled" => true})

    assert {:error, %{"_tag" => "DeviceBootError", "reason" => "launch_failed"} = error} =
             HalC2.Devices.open(%{
               "threadId" => "t1",
               "deviceId" => "Crash",
               "platform" => "android"
             })

    assert String.starts_with?(error["cause"], "The emulator exited while booting.\n\n")
    assert error["cause"] =~ "Bearer [REDACTED]"
    assert error["cause"] =~ "PANIC: xxx"
    assert String.length(error["cause"]) == 2_000
    assert String.ends_with?(error["cause"], "…")
    assert String.ends_with?(error["message"], "\n\n" <> error["cause"])
  end

  # Device support is on, with a running emulator and a phone.
  defp enabled(_context) do
    devices =
      for id <- ["emulator-5554", "R5CT"],
          do: %{"id" => id, "name" => id, "platform" => "android", "booted" => true}

    System.put_env("FAKE_HUB_EMULATORS", JSON.encode!(devices))
    on_exit(fn -> System.delete_env("FAKE_HUB_EMULATORS") end)
    {:ok, _} = HalC2.Devices.configure(%{"enabled" => true})
    :ok
  end

  defp action(input, id \\ "emulator-5554"),
    do: HalC2.Devices.action(Map.put(input, "deviceId", id))

  # An adb whose answers are the shell `case` branches given, over a device's arguments.
  # Returns what reads the arguments of every call so far.
  defp adb(dir, branches) do
    tools = Path.join([dir, "sdk", "platform-tools"])
    log = Path.join(tools, "adb.log")

    script(Path.join(tools, "adb"), """
    shift 2
    echo "$*" >> "${0%/*}/adb.log"
    case "$*" in
    #{branches}
    esac
    """)

    fn -> log |> File.read!() |> String.split("\n", trim: true) end
  end

  defp script(path, body) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "#!/bin/sh\n" <> body <> "\n")
    File.chmod!(path, 0o755)
  end

  defp two_emulators(_context) do
    emulators =
      for n <- 1..2,
          do: %{
            "id" => "emulator-#{n}",
            "name" => "Phone #{n}",
            "platform" => "android",
            "booted" => true
          }

    System.put_env("FAKE_HUB_EMULATORS", JSON.encode!(emulators))
    on_exit(fn -> System.delete_env("FAKE_HUB_EMULATORS") end)
    start_supervised!(HalC2.WorkspaceLease)
    {:ok, _} = HalC2.Devices.configure(%{"enabled" => true, "agentAccessEnabled" => true})
    :ok
  end

  # Opens the device in the thread and has the thread's agent drive it; `code` is what
  # the agent's command ends with.
  defp claim(thread, id, code \\ 0) do
    {:ok, _} =
      HalC2.Devices.open(%{"threadId" => thread, "deviceId" => id, "platform" => "android"})

    assert {_, ^code} = drive(thread, id)
  end

  defp drive(thread, id) do
    {:ok, args, command} = HalC2.Devices.agent_target(thread, "local", id)
    System.cmd(command, ["snapshot", "--serial", id | args], stderr_to_stdout: true)
  end

  defp booted do
    {:ok, 200, body} = http(:get, HalC2.Devices.hub_origin() <> "/api/devices", nil)
    for %{"booted" => true, "id" => id} <- JSON.decode!(body)["emulators"], do: id
  end

  defp thread_command(name, thread, more \\ %{}) do
    HalC2.Orchestration.dispatch(
      Map.merge(more, %{"type" => "thread.#{name}", "threadId" => thread})
    )
  end

  # What ran to done is not on record.
  defp failed_effects(thread) do
    records = HalC2.Orchestration.Effects.effects(thread)
    assert Enum.all?(records, &(&1["status"] == "failed"))
    Enum.map(records, & &1["type"])
  end

  # The services a thread's commands need, with an effect's retries at once.
  defp start_threads do
    start_supervised!({HalC2.Store, path: Path.join(HalC2.Paths.data_dir(), "hal-c2.sqlite")})

    for service <- [HalC2.Streams, HalC2.Shell, HalC2.Orchestration.Effects],
        do: start_supervised!(service)

    Application.put_env(:hal_c2, :effect_retry_ms, 1)

    on_exit(fn ->
      for key <- [:effect_retry_ms, :effects_hook], do: Application.delete_env(:hal_c2, key)
    end)
  end

  def fail_effect(type, :execute, %{"type" => type}), do: raise("no luck")
  def fail_effect(_type, _stage, _record), do: :ok

  defp ids(state), do: Enum.map(state["devices"], & &1["id"])

  defp hub(path, body), do: {:ok, 200, _} = http(:post, HalC2.Devices.hub_origin() <> path, body)

  # Asks the fake agent-device daemon.
  defp agent(path, body) do
    method = if body, do: :post, else: :get
    {:ok, 200, answer} = http(method, daemon() <> path, body)
    if path != "/fake/exit", do: JSON.decode!(answer)
  end

  # Where the running daemon listens.
  defp daemon do
    file = Path.join([HalC2.Paths.data_dir(), "device", "agent-device", "daemon.json"])
    "http://127.0.0.1:#{file |> File.read!() |> JSON.decode!() |> Map.fetch!("httpPort")}"
  end

  defp http(method, url, body) do
    request =
      if method == :get,
        do: {String.to_charlist(url), []},
        else: {String.to_charlist(url), [], ~c"application/json", JSON.encode!(body)}

    case :httpc.request(method, request, [timeout: 5_000], body_format: :binary) do
      {:ok, {{_, status, _}, _, answer}} -> {:ok, status, answer}
      error -> error
    end
  end

  # The supervisor starts the killed server again.
  defp wait_for_devices do
    case GenServer.whereis(HalC2.Devices) do
      nil -> wait_for_devices()
      _pid -> HalC2.Devices.subscribe(self())
    end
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

  describe "a device host an agent names" do
    setup %{tmp_dir: dir} do
      # A credential is scoped by its thread, so the streams it is read from run.
      start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
      start_supervised!(HalC2.Streams)

      {settings, version} = HalC2.Settings.get()

      hosts =
        for {id, label} <- [{"mini", "Oliver's Mac"}, {"eas-1", "EAS"}, {"eas-2", "eas"}],
            do: %{"id" => id, "label" => label, "target" => "me@secret-#{id}"}

      {:ok, _} = HalC2.Settings.put(Map.put(settings, "deviceHosts", hosts), version)
      {:ok, _} = HalC2.Devices.configure(%{"enabled" => true, "agentAccessEnabled" => true})
      start_supervised!(HalC2.Mcp)
      %{authorization: auth} = HalC2.Mcp.server("thread-1", "codex")
      %{auth: auth}
    end

    test "is found by its id or its label, whatever the letter case", %{auth: auth} do
      by_id = tool(auth, "device_list", %{"hostId" => "mini"})["structuredContent"]
      assert %{"hosts" => [%{"id" => "mini"}], "devices" => []} = by_id

      assert tool(auth, "device_list", %{"hostId" => " oliver's MAC "})["structuredContent"] ==
               by_id

      assert %{"hosts" => [%{"id" => "local"}], "devices" => [_ | _]} =
               tool(auth, "device_list", %{"hostId" => "this machine"})["structuredContent"]
    end

    test "opens, captures and closes a device there", %{auth: auth} do
      device = %{"hostId" => "this machine", "deviceId" => "emulator-5554"}

      assert %{"structuredContent" => %{"device" => %{"id" => "emulator-5554"}}} =
               tool(auth, "device_open", %{"hostId" => "this machine", "platform" => "android"})

      assert %{"structuredContent" => %{"screenshot" => _}} =
               tool(auth, "device_screenshot", device)

      assert %{"structuredContent" => %{"screenshot" => _}} =
               tool(auth, "device_screenshot", %{"hostId" => "this machine"})

      refute tool(auth, "device_close", device)["isError"]
      assert HalC2.Devices.state()["sessions"] == []
    end

    test "that is not there is answered with the hosts there are", %{auth: auth} do
      for name <- ~w(device_list device_open device_screenshot device_close) do
        device = if name == "device_list", do: %{}, else: %{"deviceId" => "emulator-5554"}

        assert refusal(auth, name, Map.put(device, "hostId", "Studio")) ==
                 "No device host is called Studio. The hosts are This machine (local), " <>
                   "Oliver's Mac (mini), EAS (eas-1), eas (eas-2)."
      end
    end

    test "by a label two hosts share is answered with their ids", %{auth: auth} do
      assert refusal(auth, "device_screenshot", %{"hostId" => "Eas"}) ==
               "More than one device host is called Eas: EAS (eas-1), eas (eas-2). " <>
                 "Pass the id of the one you mean as hostId."

      assert %{"hosts" => [%{"id" => "eas-2"}]} =
               tool(auth, "device_list", %{"hostId" => "eas-2"})["structuredContent"]
    end
  end

  # A refused tool call's message, which its text and its structured result both carry.
  defp refusal(auth, name, arguments) do
    assert %{"isError" => true, "content" => [%{"text" => text}], "structuredContent" => failure} =
             tool(auth, name, arguments)

    assert JSON.decode!(text) == failure
    failure["message"]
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

  # State from before Simlock pools has no `pools` — and its view none of their
  # keys, which `with_pools/2` maps and updates — and the first pools handover
  # after a hot load crashed this server (and Simlock with it) on the missing keys.
  test "an upgrade gives state from before pools the empty pools and their view keys" do
    view = %{
      "devices" => [],
      "sessions" => [],
      "bootingDevices" => [],
      "hostStatuses" => %{},
      "revision" => 0
    }

    no_pools = %{
      "supports" => false,
      "hosts" => [],
      "statuses" => %{},
      "devices" => [],
      "sessions" => [],
      "booting" => []
    }

    before = %{view: view, settings: %{enabled: true}, watchers: %{}}

    assert {:ok, %{pools: ^no_pools, view: migrated} = state} =
             HalC2.Devices.code_change(nil, before, [])

    assert migrated["supportsSimlockHosts"] == false
    assert migrated["simlockHosts"] == []
    # Simlock is asked only once this server runs again, not while it is suspended.
    assert_received :publish_pools_after_code_change

    # The handover the upgrade used to crash on now runs on the migrated state.
    assert {:reply, :ok, %{view: view}} =
             HalC2.Devices.handle_call({:pools, no_pools}, {self(), make_ref()}, state)

    assert view["supportsSimlockHosts"] == false
    assert view["revision"] == 1

    after_pools = Map.put(before, :pools, %{"devices" => [%{}]})

    assert {:ok, %{pools: %{"devices" => [%{}]}}} =
             HalC2.Devices.code_change(nil, after_pools, [])

    refute_received :publish_pools_after_code_change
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
