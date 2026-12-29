defmodule HalC2.Steps.Connections.DeviceHub do
  import HalC2.Test.Shell, only: [sh: 1]

  @moduledoc """
  Steps for `features/connections/device-hub.feature` and the MC's scenarios in
  `features/preview/devices.feature`, whose first step readies the machine (`preview/1`).

  The MC's device tools are real processes run against fakes: `npm` installs
  the fake hub and agent-device from `test/support` on first use, the Android SDK
  is a directory of fake `adb` and `emulator` scripts under `ANDROID_HOME`, and a
  Mac is `config :hal_c2, :os_type` plus a fake `xcrun` on PATH. The fakes log every
  host command to `calls.log`, so a step can see what ran and in what order.
  `HalC2.Devices` starts on the first step that uses it, after the Given steps have
  shaped the machine.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.{FakeSimlock, Mc}
  alias HalC2.Test.Mc.World

  @support Path.expand("../../support", __DIR__)
  @simulator %{
    "id" => "SIM-1",
    "name" => "iPhone 16",
    "version" => "iOS 18.0",
    "platform" => "ios",
    "physical" => false
  }
  @agent_thread "agent-thread"

  # --- the machine --------------------------------------------------------------------

  step "an MC with device support enabled", context do
    context |> machine() |> write_settings(%{"enableDeviceSupport" => true})
  end

  step "an MC with device support disabled", context do
    write_settings(context, %{"enableDeviceSupport" => false})
  end

  step "the MC runs on Linux", context do
    Application.put_env(:hal_c2, :os_type, {:unix, :linux})
    context
  end

  step "a Mac without Xcode command line tools", context do
    Application.put_env(:hal_c2, :os_type, {:unix, :darwin})
    assert System.find_executable("xcrun") == nil, "this machine has xcrun on PATH"
    context
  end

  # An empty home and PATH, so the lookup finds neither the developer's SDK in ~/Android
  # nor an `adb` on PATH (the `on_path` candidate in `HalC2.Devices.android_sdk/0`). Both
  # last the rest of the scenario, which only probes with `System.find_executable/1`.
  step "no Android SDK is installed", context do
    context
    |> put_env("HOME", Mc.tmp_dir(context.mc, "home"))
    |> put_env("PATH", Mc.tmp_dir(context.mc, "path"))
    |> put_env("ANDROID_HOME", nil)
    |> put_env("ANDROID_SDK_ROOT", nil)

    assert HalC2.Devices.platform_reason("android") =~ "Android SDK was not found"
    context
  end

  step "the SDK lacks platform tools", context do
    File.rm_rf!(Path.join(context.devices.sdk, "platform-tools"))
    context
  end

  step "the SDK lacks the emulator", context do
    File.rm_rf!(Path.join(context.devices.sdk, "emulator"))
    context
  end

  step "a shut-down simulator", context do
    mac(context, [Map.put(@simulator, "booted", false)])
  end

  # --- listing ------------------------------------------------------------------------

  step "a client lists devices", context do
    rpc(context, "device.list", %{})
  end

  step "a client lists devices for the first time", context do
    refute File.exists?(Path.join(context.mc.home, "tools"))
    rpc(context, "device.list", %{})
  end

  step "the MC installs and starts no device tools", context do
    assert {:ok, %{"hostStatus" => "disabled", "devices" => []}} = context.reply
    refute File.exists?(Path.join(context.mc.home, "tools"))
    assert HalC2.Devices.hub_origin() == nil
    refute File.exists?(context.devices.log)
    context
  end

  step "the MC installs the device hub under its home's tools folder", context do
    assert {:ok, %{"hostStatus" => "ready", "hosts" => [local | _]}} = context.reply

    assert %{"hubInstalled" => true, "tools" => %{"hub" => %{"installedVersions" => [version]}}} =
             local

    dir = Path.join([context.mc.home, "tools", "expo-device-hub", version])
    assert File.read!(Path.join(dir, ".install-complete")) == version <> "\n"

    assert File.exists?(
             Path.join([dir, "node_modules", "expo-device-hub", "dist", "server", "cli.mjs"])
           )

    context
  end

  step "runs it on a loopback port", context do
    assert "http://127.0.0.1:" <> port = HalC2.Devices.hub_origin()
    assert {:ok, 200, "ok"} = hub_get("/readyz")
    assert String.to_integer(port) != context.mc.port
    context
  end

  step ~r/^(?<platform>iOS|Android) devices are unavailable because "(?<reason>[^"]+)"$/,
       %{args: [platform, reason]} = context do
    assert {:ok, %{"hosts" => hosts}} = context.reply
    %{"platforms" => platforms} = Enum.find(hosts, &(&1["id"] == "local"))
    id = String.downcase(platform)

    assert %{"available" => false, "reason" => actual} =
             Enum.find(platforms, &(&1["platform"] == id))

    assert actual =~ reason, "#{platform}: #{actual}"
    context
  end

  # --- opening and closing ------------------------------------------------------------

  step "a client opens it in a thread", context do
    {id, platform} = context[:target] || {"SIM-1", "ios"}
    rpc(context, "device.open", %{"threadId" => "t1", "deviceId" => id, "platform" => platform})
  end

  step "the MC boots the simulator", context do
    assert {:ok, %{"deviceId" => "SIM-1", "threadId" => "t1"}} = context.reply
    assert %{"booted" => true} = hub_simulator("SIM-1")
    assert %{"booted" => true} = device("SIM-1")
    context
  end

  step "the thread lists the device as open for the Device panel and for agents", context do
    {:ok, panel} = rpc(context, "device.list", %{}).reply
    assert [%{"threadId" => "t1", "deviceId" => "SIM-1", "platform" => "ios"}] = panel["sessions"]

    context = write_settings(context, %{"enableAgentDeviceAccess" => true})
    {result, context} = tool(context, "device_list", %{}, "t1")

    assert %{"structuredContent" => %{"open" => [%{"deviceId" => "SIM-1", "hostId" => "local"}]}} =
             result

    context
  end

  step "a client opens a shut-down simulator in a thread without booting", context do
    context
    |> mac([Map.put(@simulator, "booted", false)])
    |> rpc("device.open", %{
      "threadId" => "t1",
      "deviceId" => "SIM-1",
      "platform" => "ios",
      "boot" => false
    })
  end

  step "the device is recorded as open", context do
    assert {:ok, %{"deviceId" => "SIM-1"}} = context.reply
    assert [%{"threadId" => "t1", "deviceId" => "SIM-1"}] = HalC2.Devices.state()["sessions"]
    context
  end

  step "stays shut down", context do
    assert %{"booted" => false} = hub_simulator("SIM-1")
    refute calls(context) =~ "simctl"
    context
  end

  step "a client opens a device id the hub does not list", context do
    rpc(context, "device.open", %{
      "threadId" => "t1",
      "deviceId" => "nope",
      "platform" => "android"
    })
  end

  step "the MC answers that the device was not found", context do
    assert {:error, message, %{"_tag" => "DeviceNotFoundError", "deviceId" => "nope"}} =
             context.reply

    assert message =~ "Device nope was not found"
    assert HalC2.Devices.state()["sessions"] == []
    context
  end

  step "a thread with an open simulator", context do
    context
    |> mac([Map.put(@simulator, "booted", false)])
    |> open("t1", "SIM-1", "ios")
  end

  step "a thread with two open devices", context do
    second = %{@simulator | "id" => "SIM-2", "name" => "iPad Air"}

    context
    |> mac([Map.put(@simulator, "booted", true), Map.put(second, "booted", true)])
    |> open("t1", "SIM-1", "ios")
    |> open("t1", "SIM-2", "ios")
  end

  step "a simulator open in two threads", context do
    context
    |> mac([Map.put(@simulator, "booted", true)])
    |> open("t1", "SIM-1", "ios")
    |> open("t2", "SIM-1", "ios")
  end

  step "a client closes that device in the thread", context do
    rpc(context, "device.close", %{"threadId" => "t1", "deviceId" => "SIM-1"})
  end

  step "a client closes all devices in the thread", context do
    assert length(sessions("t1")) == 2
    rpc(context, "device.close", %{"threadId" => "t1"})
  end

  step "a client closes it and asks to power it off", context do
    rpc(context, "device.close", %{"threadId" => "t1", "deviceId" => "SIM-1", "shutdown" => true})
  end

  step "a client shuts the simulator down", context do
    rpc(context, "device.shutdown", %{"deviceId" => "SIM-1", "platform" => "ios"})
  end

  step "the thread no longer lists it", context do
    assert {:ok, nil} = context.reply
    assert sessions("t1") == []
    context
  end

  step "the thread lists no devices", context do
    assert {:ok, nil} = context.reply
    assert sessions("t1") == []
    context
  end

  step "the simulator keeps running", context do
    assert %{"booted" => true} = hub_simulator("SIM-1")
    refute calls(context) =~ "shutdown"
    context
  end

  step "the simulator shuts down", context do
    assert {:ok, nil} = context.reply
    assert %{"booted" => false} = hub_simulator("SIM-1")
    assert %{"booted" => false} = device("SIM-1")
    assert sessions("t1") == []
    context
  end

  step "neither thread lists it", context do
    assert {:ok, nil} = context.reply
    assert sessions("t1") == [] and sessions("t2") == []
    assert %{"booted" => false} = hub_simulator("SIM-1")
    context
  end

  # --- watching -------------------------------------------------------------------------

  step "a client subscribed to devices", context do
    devices()
    client = Mc.connect(context.mc)
    client = Mc.sub(client, 1, %{"type" => "devices", "mc" => Atom.to_string(node())})
    {%{"state" => %{"sessions" => []}}, client} = Mc.await(client, &(&1["t"] == "devices"))
    World.put_client(context, "watcher", client)
  end

  step "another client opens a device", context do
    rpc(context, "device.open", %{
      "threadId" => "t1",
      "deviceId" => "Pixel_9",
      "platform" => "android"
    })
  end

  step "the subscribed client receives the new device state", context do
    assert {:ok, %{"deviceId" => "emulator-5554"}} = context.reply

    {%{"state" => state}, client} =
      Mc.await(
        World.client(context, "watcher"),
        &(&1["t"] == "devices" and &1["state"]["sessions"] != []),
        5_000
      )

    assert [%{"threadId" => "t1", "deviceId" => "emulator-5554"}] = state["sessions"]
    assert Enum.any?(state["devices"], &match?(%{"id" => "emulator-5554", "booted" => true}, &1))
    World.put_client(context, "watcher", client)
  end

  # --- detail and actions -----------------------------------------------------------------

  step "a client asks for a booted device's detail", context do
    context
    |> booted("Android")
    |> rpc("device.detail", %{"deviceId" => "emulator-5580"})
  end

  step "the MC answers with its settings and foreground app", context do
    assert {:ok, detail} = context.reply

    assert %{
             "deviceId" => "emulator-5580",
             "settings" => %{
               "appearance" => "light",
               "textSize" => "large",
               "networkEnabled" => true
             },
             "foregroundApp" => %{"id" => "com.android.launcher"},
             "readAt" => _
           } = detail

    context
  end

  step ~r/^a client runs "(?<action>\w+)" on a booted (?<platform>iOS|Android) device$/,
       %{args: [action, platform]} = context do
    context = booted(context, platform)
    id = if platform == "iOS", do: "SIM-1", else: "emulator-5580"

    input =
      Map.merge(
        %{"deviceId" => id, "type" => action},
        case action do
          "setAppearance" -> %{"value" => "dark"}
          "openUrl" -> %{"url" => "https://example.com/welcome"}
          "sendPush" -> %{"appId" => "com.example.app", "payload" => "Hello"}
          "setOrientation" -> %{"value" => "landscape_left"}
          "launchApp" -> %{"appId" => "com.example.app"}
          "setLiquidGlass" -> %{"value" => "clear"}
        end
      )

    context
    |> Map.merge(%{action: input, platform: String.downcase(platform)})
    |> rpc("device.action", input)
  end

  step "a client opens {string} on a booted Android device, on this machine or over SSH",
       %{args: [url]} = context do
    context = booted(context, "Android")

    context
    |> Map.put(:opened_url, url)
    |> rpc("device.action", %{
      "deviceId" => "emulator-5580",
      "type" => "openUrl",
      "url" => url
    })
  end

  step "the device is asked to open exactly {string}", %{args: [url]} = context do
    assert {:ok, _} = context.reply
    calls = context |> calls() |> String.split("\n", trim: true)
    prefix = "adb shell am start -a android.intent.action.VIEW -d "
    assert line = Enum.find(calls, &String.starts_with?(&1, prefix)), inspect(calls)

    # adb sends the joined line to the device's shell, which splits it into words again:
    # a POSIX shell printing the words it reads stands in for it.
    words = String.replace_prefix(line, prefix, "")
    assert {^url, 0} = System.cmd("sh", ["-c", "printf '%s' " <> words])
    context
  end

  step "the MC answers with the device's detail after the action", context do
    assert {:ok, %{"deviceId" => id, "settings" => settings} = detail} = context.reply
    assert id == context.action["deviceId"]
    calls = context |> calls() |> String.split("\n", trim: true)

    {command, read, fresh} =
      case context.action do
        %{"type" => "setAppearance"} ->
          {"xcrun simctl ui SIM-1 appearance dark", "xcrun simctl ui SIM-1 appearance",
           settings["appearance"] == "dark"}

        %{"type" => "openUrl"} ->
          {"xcrun simctl openurl SIM-1 https://example.com/welcome",
           "xcrun simctl ui SIM-1 appearance", true}

        %{"type" => "sendPush"} ->
          {"xcrun simctl push SIM-1 com.example.app -", "xcrun simctl ui SIM-1 appearance",
           File.read!(Path.join(context.devices.bin, "push.json")) ==
             ~s({"aps":{"alert":"Hello"}})}

        %{"type" => "setOrientation"} ->
          {"adb emu sensor set acceleration 9.81:0:0", "adb shell cmd uimode night", true}

        %{"type" => "launchApp"} ->
          {"adb shell monkey -p com.example.app -c android.intent.category.LAUNCHER 1",
           "adb shell dumpsys window", detail["foregroundApp"] == %{"id" => "com.example.app"}}

        %{"type" => "terminateApp", "deviceId" => "SIM-1"} ->
          {"xcrun simctl terminate SIM-1 com.example.shop", "xcrun simctl ui SIM-1 appearance",
           true}

        %{"type" => "terminateApp"} ->
          {"adb shell am force-stop com.example.shop", "adb shell dumpsys window",
           detail["foregroundApp"] == %{"id" => "com.android.launcher"}}
      end

    ran = Enum.find_index(calls, &(&1 == command))
    assert ran, "#{command} never ran: #{inspect(calls)}"
    assert Enum.any?(Enum.drop(calls, ran + 1), &(&1 == read)), "no read after #{command}"
    assert fresh, "the detail does not reflect #{inspect(context.action)}: #{inspect(detail)}"
    context
  end

  step "the MC answers that the action is unavailable on that platform", context do
    platform = context.platform

    assert {:error, _,
            %{
              "_tag" => "DeviceActionUnavailableError",
              "platform" => ^platform,
              "reason" => "unsupported"
            }} = context.reply

    # Refused before any host command ran.
    assert calls(context) == ""
    context
  end

  # --- the proxy ------------------------------------------------------------------------

  step "a client with read access opens a device's stream through the MC", context do
    ticket = ticket(["orchestration:read"])
    devices()
    {:ok, _} = HalC2.Devices.list(%{})

    response =
      http(
        context,
        "GET",
        base() <> "/vendor/serve-sim/helper/SIM-1/stream.mjpeg?wsTicket=#{ticket}",
        until: &(frames(&1) >= 3)
      )

    Map.put(context, :response, response)
  end

  step "the stream is relayed from the hub for as long as the client reads it", context do
    assert %{status: 200, headers: headers, closed: true} = context.response
    assert {"content-type", "multipart/x-mixed-replace; boundary=frame"} in headers
    assert {"cache-control", "no-store, no-transform"} in headers
    assert frames(context.response) >= 3
    # The client hung up; the hub's end of the stream closes with it.
    assert {:ok, 200, "closed"} = hub_get("/fake/streams-closed")
    context
  end

  step "a session without the operate scope", context do
    Map.put(context, :ticket, ticket(["orchestration:read"]))
  end

  step "it sends a control request through the device proxy", context do
    response =
      http(
        context,
        "POST",
        base() <> "/vendor/serve-emu/api/stream-mode?wsTicket=#{context.ticket}",
        body: ~s({"mode":"mjpeg"}),
        headers: [{"content-type", "application/json"}]
      )

    Map.put(context, :response, response)
  end

  step "the MC refuses it as needing the operate scope", context do
    assert %{status: 403, body: body} = context.response

    assert %{
             "_tag" => "EnvironmentScopeRequiredError",
             "code" => "insufficient_scope",
             "requiredScope" => "orchestration:operate"
           } = JSON.decode!(body)

    context
  end

  step "a request reaches the device proxy with an invalid credential", context do
    devices()
    response = http(context, "GET", base() <> "/api/devices?wsTicket=not-a-ticket")
    Map.put(context, :response, response)
  end

  step "the MC answers that the credential is invalid", context do
    assert %{status: 401, body: body} = context.response

    assert %{"_tag" => "EnvironmentAuthInvalidError", "reason" => "invalid_credential"} =
             JSON.decode!(body)

    context
  end

  step "a client asks the device proxy for the hub's shell route", context do
    devices()
    response = http(context, "GET", base() <> "/vendor/serve-sim/exec?token=#{HalC2.Web.token()}")
    Map.put(context, :response, response)
  end

  step "a client posts to a read-only device route", context do
    devices()

    response =
      http(context, "POST", base() <> "/api/devices?token=#{HalC2.Web.token()}", body: "{}")

    Map.put(context, :response, response)
  end

  step "the MC answers the method is not allowed", context do
    assert %{status: 405} = context.response
    context
  end

  step "a client that cannot set headers on an image stream", context do
    devices()
    {:ok, _} = HalC2.Devices.list(%{})
    {:ok, ticket, _} = HalC2.Auth.issue_ticket(context.access_token)
    Map.put(context, :ticket, ticket)
  end

  step "it opens the stream with a WebSocket ticket in the query", context do
    path = base() <> "/vendor/serve-sim/helper/SIM-1/stream.mjpeg?wsTicket=#{context.ticket}"
    # An `<img>` reconnects with the same address; the ticket is not used up.
    responses = for _ <- 1..2, do: http(context, "GET", path, until: &(frames(&1) >= 1))
    Map.merge(context, %{responses: responses, stream_path: path})
  end

  step "the MC accepts the ticket while it lasts", context do
    assert [%{status: 200}, %{status: 200}] = context.responses
    refute Enum.any?(context.responses, &(&1.body =~ "wsTicket"))

    # Once its five minutes are up, the same address is refused.
    true =
      :ets.update_element(
        HalC2.Auth.Tickets,
        context.ticket,
        {2, System.os_time(:millisecond) - 1}
      )

    assert %{status: 401} = http(context, "GET", context.stream_path)
    context
  end

  step "the device hub is not running", context do
    devices()
    assert HalC2.Devices.hub_origin() == nil
    context
  end

  step "the hub does not answer", context do
    devices()
    {:ok, _} = HalC2.Devices.list(%{})
    Map.put(context, :hub_query, "&fake=drop")
  end

  step "the hub does not answer in time", context do
    devices()
    {:ok, _} = HalC2.Devices.list(%{})
    Application.put_env(:hal_c2, :device_hub_answer_timeout, 200)
    Map.put(context, :hub_query, "&fake=hang")
  end

  step "the owning cluster member is offline", context do
    devices()
    peer = :"laptop@offline.example"
    # What a peer's shell pushes on connect; it stays listed after the peer goes down.
    send(HalC2.Shell, {:nodeup, peer})
    GenServer.cast(HalC2.Shell, {:peer_environment, peer, %{"environmentId" => "env-laptop"}})
    send(HalC2.Shell, {:nodedown, peer})
    # A call after the cast: the shell has handled it once this answers.
    refute peer in HalC2.Shell.online_mcs()
    assert Enum.any?(HalC2.Shell.environments(), &(elem(&1, 0) == peer))

    Map.put(
      context,
      :hub_base,
      "/api/device-hub/mcs/" <> URI.encode_www_form(Atom.to_string(peer))
    )
  end

  step "a client asks for a device route through the proxy", context do
    path =
      (context[:hub_base] || base()) <>
        "/api/devices?token=#{HalC2.Web.token()}" <> (context[:hub_query] || "")

    Map.put(context, :response, http(context, "GET", path))
  end

  # --- agents ---------------------------------------------------------------------------

  step "agents have not been granted device access", context do
    # The project lets its agents call the device tools, so the call reaches the
    # device service, which finds the environment has not granted agents access.
    context = World.create_project(context, "app")
    context = World.create_thread(context, "work", "app")
    project = World.project(context, "app").id

    context
    |> write_settings(%{
      "enableAgentDeviceAccess" => false,
      "projectSettingsOverrides" => %{project => %{"enableAgentDeviceAccess" => true}}
    })
    |> Map.put(:agent_thread, World.thread_id(context, "work"))
  end

  step "agents have been granted device access", context do
    write_settings(context, %{"enableAgentDeviceAccess" => true})
  end

  step "agents have device access on the environment", context do
    write_settings(context, %{"enableAgentDeviceAccess" => true})
  end

  step "the thread's project turns agent device access off", context do
    context = World.create_project(context, "app")
    context = World.create_thread(context, "work", "app")
    project = World.project(context, "app").id

    context
    |> write_settings(%{
      "projectSettingsOverrides" => %{project => %{"enableAgentDeviceAccess" => false}}
    })
    |> Map.put(:agent_thread, World.thread_id(context, "work"))
  end

  step "an agent asks for a device", context do
    agent_call(context, "device_open", %{})
  end

  step "an agent in that thread asks for a device", context do
    agent_call(context, "device_open", %{})
  end

  step "it is told device access requires device support, agent access and an available platform",
       context do
    assert agent_error(context) =~
             "Agent device access requires enabled device support, agent access, and an available simulator platform"

    assert sessions(context[:agent_thread]) == []
    context
  end

  step "the agent is told agent device access is turned off", context do
    assert agent_error(context) == "Agent device access is turned off for this environment."
    context
  end

  step "an agent lists devices", context do
    agent_call(context, "device_list", %{})
  end

  step "it sees every host's devices and why a host has none", context do
    assert %{"structuredContent" => listed} = context.agent_result

    assert %{"hosts" => [%{"id" => "local", "platforms" => platforms}], "devices" => devices} =
             listed

    assert %{"available" => false, "reason" => "iOS Simulators need macOS with Xcode."} =
             Enum.find(platforms, &(&1["platform"] == "ios"))

    assert %{"available" => true} = Enum.find(platforms, &(&1["platform"] == "android"))
    assert Enum.map(devices, & &1["id"]) == ["Pixel_9", "Broken"]
    assert %{"local" => %{"status" => "ready"}} = listed["hostStatuses"]
    context
  end

  step "which of them are open in its own thread", context do
    assert context.agent_result["structuredContent"]["open"] == []

    context =
      context
      |> rpc("device.open", %{
        "threadId" => @agent_thread,
        "deviceId" => "Pixel_9",
        "platform" => "android",
        "boot" => false
      })
      |> rpc("device.open", %{
        "threadId" => "someone-else",
        "deviceId" => "Broken",
        "platform" => "android",
        "boot" => false
      })

    context = agent_call(context, "device_list", %{})

    assert [%{"hostId" => "local", "deviceId" => "Pixel_9"}] =
             context.agent_result["structuredContent"]["open"]

    context
  end

  step "an agent opens an iOS Simulator", context do
    context
    |> mac([Map.put(@simulator, "booted", false)])
    |> agent_call("device_open", %{"platform" => "ios"})
  end

  step "the device agent the MC started for an earlier open has exited", context do
    context =
      context
      |> mac([Map.put(@simulator, "booted", false)])
      |> agent_call("device_open", %{"platform" => "ios"})

    assert {"ok\n", 0} = drive(context)
    origin = agent_origin()
    agent = hold_open(origin)
    agent_post("/fake/exit", %{})
    assert_receive {:tcp_closed, ^agent}, 5_000
    Map.merge(context, %{exited_agent: origin, installs: installs(context)})
  end

  step "the MC starts the device agent again and hands out its new address", context do
    # The command the agent got reaches the new daemon, which holds the device for it.
    assert agent_origin() != context.exited_agent
    assert {"ok\n", 0} = drive(context)
    assert Map.values(agent_json("/fake/sessions")) == ["SIM-1"]
    assert ["--config", config | _] = agent_config(context)
    assert %{"daemonBaseUrl" => address} = config |> File.read!() |> JSON.decode!()
    assert address == agent_origin()
    context
  end

  step "a device agent that is still healthy is reused without installing its tools again",
       context do
    origin = agent_origin()
    context = agent_call(context, "device_open", %{"platform" => "ios"})
    assert {"ok\n", 0} = drive(context)
    assert agent_origin() == origin
    assert installs(context) == context.installs
    context
  end

  step "the device opens in the thread for the user to watch", context do
    assert %{"structuredContent" => %{"device" => device}} = context.agent_result
    assert %{"id" => "SIM-1", "platform" => "ios", "booted" => true} = device
    assert [%{"deviceId" => "SIM-1", "platform" => "ios"}] = sessions(@agent_thread)
    assert %{"booted" => true} = hub_simulator("SIM-1")
    context
  end

  step "the agent is told the device command and arguments pinned to that device", context do
    assert %{
             "agentDevice" => %{"command" => command, "targetArgs" => args},
             "quickStart" => quick
           } =
             context.agent_result["structuredContent"]

    assert [
             "--platform",
             "ios",
             "--udid",
             "SIM-1",
             "--config",
             config,
             "--session",
             "hal-c2-" <> _
           ] =
             args

    assert File.exists?(command)
    assert %{"daemonAuthToken" => "fake-token"} = config |> File.read!() |> JSON.decode!()
    assert quick =~ "The user is watching iPhone 16 (iOS 18.0) in the Device panel."
    assert quick =~ "Drive it with #{command}."
    assert quick =~ Enum.join(args, " ")
    context
  end

  step "one of two Android Emulators is running", context do
    # The hub lists both; only Pixel_9 is running, and it is listed second.
    emulators = [
      %{"id" => "Broken", "name" => "Broken", "platform" => "android", "booted" => false},
      %{"id" => "emulator-5580", "name" => "Pixel_9", "platform" => "android", "booted" => true}
    ]

    put_env(context, "FAKE_HUB_EMULATORS", JSON.encode!(emulators))
  end

  step "an agent opens an Android device without naming one", context do
    agent_call(context, "device_open", %{"platform" => "android"})
  end

  step "the running emulator is opened", context do
    assert %{"structuredContent" => %{"device" => %{"id" => "emulator-5580", "booted" => true}}} =
             context.agent_result

    assert [%{"deviceId" => "emulator-5580"}] = sessions(@agent_thread)
    context
  end

  step "device support is turned off", context do
    write_settings(context, %{"enableDeviceSupport" => false})
  end

  step "the named device does not exist", context do
    Map.put(context, :agent_args, %{"deviceId" => "iPhone-99"})
  end

  step "no simulators or emulators exist", context do
    emulator = Path.join([context.devices.sdk, "emulator", "emulator"])
    File.write!(emulator, "#!/bin/sh\nexit 0\n")
    context
  end

  step "both iOS and Android devices exist and none is named", context do
    mac(context, [Map.put(@simulator, "booted", false)])
  end

  step "an agent opens a device", context do
    agent_call(context, "device_open", context[:agent_args] || %{})
  end

  step ~r/^the agent is told (?<advice>to ask the user to turn device support on|to list the devices for current ids|to list the devices to see why|to choose a platform or a device)$/,
       %{args: [advice]} = context do
    expected =
      case advice do
        "to ask the user to turn device support on" ->
          "Device support is off. Ask the user to enable it in the Device panel before installing or starting device tools."

        "to list the devices for current ids" ->
          "No device iPhone-99 on host local. Call device_list for current ids."

        "to list the devices to see why" ->
          "No simulators or emulators were found. Call device_list to see why."

        "to choose a platform or a device" ->
          "Both iOS and Android devices are available; pass platform or deviceId."
      end

    assert agent_error(context) == expected
    assert sessions(@agent_thread) == []
    context
  end

  step "an agent has opened a device in its thread", context do
    context = write_settings(context, %{"enableAgentDeviceAccess" => true})
    context = agent_call(context, "device_open", %{"deviceId" => "Pixel_9"})

    assert %{"structuredContent" => %{"device" => %{"id" => "emulator-5554"}}} =
             context.agent_result

    context
  end

  step "no device is open in the agent's thread", context do
    context = write_settings(context, %{"enableAgentDeviceAccess" => true})
    devices()
    assert sessions(@agent_thread) == []
    context
  end

  step "the agent asks for a device screenshot", context do
    agent_call(context, "device_screenshot", %{})
  end

  step "it receives the screen as an image with its width and height", context do
    assert %{"structuredContent" => shot, "content" => [_text, image]} = context.agent_result

    assert %{
             "device" => %{"id" => "emulator-5554"},
             "screenshot" => %{"mimeType" => "image/png", "width" => 390, "height" => 844}
           } = shot

    assert %{"type" => "image", "mimeType" => "image/png", "data" => data} = image
    assert <<0x89, "PNG", _::binary>> = Base.decode64!(data)
    context
  end

  step "the device hub answers the screenshot with an HTTP error", context do
    hub_post("/fake/config", %{"rejectScreenshot" => 404})
    context
  end

  step "the agent is told the hub refused the screenshot, with advice to list devices or reopen the device",
       context do
    assert agent_error(context) ==
             "Device screenshot failed: the device hub refused it. The device hub answered HTTP 404. " <>
               "Call device_list for current ids, or device_open to open the device again."

    context
  end

  step "both the text and the structured result carry that message", context do
    assert %{"structuredContent" => %{"message" => message}} = context.agent_result
    assert message == agent_error(context)
    context
  end

  step "an agent asks for a screenshot on a host that does not exist", context do
    context
    |> device_hosts([{"mini", "Oliver's Mac"}])
    |> agent_call("device_screenshot", %{"hostId" => "studio", "deviceId" => "emulator-5554"})
  end

  step "the agent is told which hosts there are instead of only that the screenshot failed",
       context do
    assert agent_error(context) ==
             "No device host is called studio. The hosts are This machine (local), Oliver's Mac (mini)."

    context
  end

  # A host's devices are served by its own MC, so an SSH host answers with why it has none.
  step ~r/^the hosts are (?<hosts>.+)$/, %{args: [hosts]} = context do
    case hosts do
      ~s("Oliver's Mac" and "Build box") ->
        device_hosts(context, [{"mini", "Oliver's Mac"}, {"build", "Build box"}])

      ~s(two hosts both labelled "EAS Simulator") ->
        device_hosts(context, [{"eas-1", "EAS Simulator"}, {"eas-2", "EAS Simulator"}])
    end
  end

  step "an agent lists the devices on the host {string}", %{args: [host]} = context do
    agent_call(context, "device_list", %{"hostId" => host})
  end

  step ~s(it sees the devices of "Oliver's Mac"), context do
    assert %{"structuredContent" => listed} = context.agent_result
    assert %{"hosts" => [%{"id" => "mini"}], "devices" => []} = listed
    # The same answer its id gives, and not this machine's devices.
    by_id = agent_call(context, "device_list", %{"hostId" => "mini"})
    assert by_id.agent_result["structuredContent"] == listed
    assert [_ | _] = HalC2.Devices.state()["devices"]
    context
  end

  step "it is told no host is called that, with each host's label and id", context do
    assert agent_error(context) ==
             "No device host is called Studio. The hosts are This machine (local), " <>
               "Oliver's Mac (mini), Build box (build)."

    context
  end

  step "it is told the label is shared, with those hosts' ids to choose", context do
    assert agent_error(context) ==
             "More than one device host is called EAS Simulator: EAS Simulator (eas-1), " <>
               "EAS Simulator (eas-2). Pass the id of the one you mean as hostId."

    context
  end

  # Both MCs' hubs list the same devices, so only the picture's width tells whose it is.
  step "an iOS or Android device is hosted on a remote device host", context do
    context =
      context
      |> booted("Android")
      |> put_env("FAKE_HUB_SIMULATORS", JSON.encode!([Map.put(@simulator, "booted", true)]))
      |> rpc("device.configure", %{"enabled" => true})

    assert {:ok, %{"hostStatus" => "ready", "hubBasePath" => own}} = context.reply

    owner = Mc.start_peer(context.mc)
    :ok = :erpc.call(owner, System, :put_env, ["FAKE_HUB_SCREEN_WIDTH", "1080"])
    {:ok, state} = :erpc.call(owner, HalC2.Devices, :configure, [%{"enabled" => true}])
    assert %{"hostStatus" => "ready", "hubBasePath" => hub} = state
    assert hub != own
    Mc.peer_environment(owner)
    Map.merge(context, %{owner: owner, owner_hub: hub})
  end

  step "the user requests a screenshot from the device panel", context do
    shots =
      for {vendor, id} <- [{"serve-sim", @simulator["id"]}, {"serve-emu", "emulator-5580"}] do
        path = "/vendor/#{vendor}/api/screenshot?device=#{id}"
        # The credential goes no further than the MC the panel is connected to.
        {path, http(context, "POST", "#{context.owner_hub}#{path}&token=#{HalC2.Web.token()}")}
      end

    Map.put(context, :shots, shots)
  end

  step "the MC captures the screenshot through that device's selected host", context do
    origin = :erpc.call(context.owner, HalC2.Devices, :hub_origin, [])
    {:ok, 200, body} = hub_get(origin, "/fake/requests")
    seen = body |> JSON.decode!() |> Enum.map(& &1["url"])

    for {path, response} <- context.shots do
      assert %{status: 200, body: png} = response
      assert <<0x89, "PNG", _::binary-size(12), 1080::32, _::binary>> = png
      assert path in seen
    end

    refute Enum.any?(hub_requests(), &(&1["url"] =~ "screenshot"))
    context
  end

  step "the agent is told to open a device first", context do
    assert agent_error(context) == "No device is open in this thread. Call device_open first."
    context
  end

  step "the agent closes the device asking to shut it down", context do
    agent_call(context, "device_close", %{"shutdown" => true})
  end

  step "the device leaves the thread and powers off", context do
    assert %{"structuredContent" => %{}} = context.agent_result
    refute context.agent_result["isError"]
    assert sessions(@agent_thread) == []
    {:ok, 200, body} = hub_get("/api/devices")
    assert JSON.decode!(body)["emulators"] == []
    refute Enum.any?(HalC2.Devices.state()["devices"], & &1["booted"])
    context
  end

  # --- letting go of a device --------------------------------------------------------------

  step "an agent in thread {string} has opened the iOS Simulator {string}",
       %{args: [thread, name]} = context do
    simulator = Map.merge(@simulator, %{"id" => "SIM-17", "name" => name, "booted" => false})

    context
    |> write_settings(%{"enableAgentDeviceAccess" => true})
    |> mac([simulator])
    |> Map.put(:agent_thread, thread)
    |> agent_opens(name)
    |> tap(&assert drive(&1) == {"ok\n", 0})
  end

  step "the agent closes the device", context do
    agent_call(context, "device_close", %{})
  end

  step "thread {string} no longer holds the device", %{args: [thread]} = context do
    refute context.agent_result["isError"]
    assert sessions(thread) == []
    assert agent_json("/fake/sessions") == %{}
    context
  end

  step "an agent in thread {string} can open {string}", %{args: [thread, name]} = context do
    context = context |> Map.put(:agent_thread, thread) |> agent_opens(name)
    assert [%{"deviceId" => "SIM-17"}] = sessions(thread)
    assert drive(context) == {"ok\n", 0}
    context
  end

  step "the device stays booted", context do
    assert %{"booted" => true} = hub_simulator("SIM-17")
    assert %{"booted" => true} = device("SIM-17")
    refute Enum.any?(hub_requests(), &(&1["url"] =~ "shutdown"))
    context
  end

  step "the device's host cannot release the agent's session", context do
    assert drive(context) == {"ok\n", 0}
    agent_post("/fake/config", %{"failRelease" => ["emulator-5554"]})
    context
  end

  step "the close fails", context do
    assert agent_error(context) =~ "Device emulator-5554 could not be released"
    refute JSON.encode!(context.agent_result) =~ "fake-token"
    context
  end

  step "the device is still listed in the thread", context do
    context = agent_call(context, "device_list", %{})

    assert [%{"hostId" => "local", "deviceId" => "emulator-5554"}] =
             context.agent_result["structuredContent"]["open"]

    context
  end

  # --- the Android SDK and Node.js ---------------------------------------------------------

  step ~r/^an Android SDK with platform tools and the emulator, (?<tools>and no command-line tools|and only the old command-line tools under tools\/bin|and both the old and the latest command-line tools)$/,
       %{args: [tools]} = context do
    sdk = context.devices.sdk
    legacy = Path.join([sdk, "tools", "bin", "avdmanager"])

    if tools != "and both the old and the latest command-line tools",
      do: File.rm_rf!(Path.join(sdk, "cmdline-tools"))

    if tools != "and no command-line tools", do: script(legacy, "#!/bin/sh\nexit 0\n")
    context
  end

  step "Android devices are unavailable because the tools are an older, unsupported version, naming the SDK folder and what to install",
       context do
    assert %{"available" => false, "reason" => reason} = android_platform(context)
    assert reason =~ "appear to be an older, unsupported version"
    assert reason =~ context.devices.sdk
    assert reason =~ "Install Android SDK Command-line Tools (latest)"
    context
  end

  step "Android devices are available", context do
    assert %{"available" => true} = android_platform(context)
    context
  end

  step "no ANDROID_HOME is set", context do
    context
    |> put_env("ANDROID_HOME", nil)
    |> put_env("ANDROID_SDK_ROOT", nil)
    |> put_env("HOME", Mc.tmp_dir(context.mc, "home"))
  end

  step ~r"^the SDK is in the user's home under Library/Android/sdk with every tool installed$",
       context do
    sdk = Path.join([System.get_env("HOME"), "Library", "Android", "sdk"])
    File.mkdir_p!(Path.dirname(sdk))
    File.rename!(context.devices.sdk, sdk)
    put_in(context.devices.sdk, sdk)
  end

  step "the device tools run with the SDK's platform-tools and emulator folders ahead of PATH",
       context do
    sdk = context.devices.sdk
    # The AVDs came from the SDK's own emulator.
    assert {:ok, %{"devices" => devices}} = context.reply
    assert Enum.any?(devices, &(&1["id"] == "Pixel_9"))

    # The MC puts the SDK's folders ahead of its own PATH; a Node launcher (vite-plus's
    # on CI) may put its runtime ahead of both when it starts the hub.
    {:ok, 200, body} = hub_get("/fake/env")
    prefix = Path.join(sdk, "platform-tools") <> ":" <> Path.join(sdk, "emulator") <> ":"
    assert [_, rest] = String.split(JSON.decode!(body)["PATH"], prefix, parts: 2)
    assert String.starts_with?(rest, System.get_env("PATH"))
    context
  end

  step "the MC's machine has no node on its PATH", context do
    # Only the fakes' folder: npm and xcrun, but no node.
    context = put_env(context, "PATH", context.devices.bin)
    assert System.find_executable("node") == nil
    context
  end

  step "a client opens a device for the first time", context do
    refute File.exists?(Path.join(context.mc.home, "tools"))

    rpc(context, "device.open", %{
      "threadId" => "t1",
      "deviceId" => "Pixel_9",
      "platform" => "android"
    })
  end

  step "it fails saying device support requires Node.js and to put node on PATH, then retry",
       context do
    assert {:error, _, %{"_tag" => "DeviceHostUnavailableError", "reason" => reason}} =
             context.reply

    assert reason ==
             "Local device support requires Node.js. Install Node.js and make sure node is on PATH, then retry."

    context
  end

  step "no tool is installed", context do
    refute File.exists?(Path.join(context.mc.home, "tools"))
    assert HalC2.Devices.hub_origin() == nil
    assert sessions("t1") == []
    context
  end

  # --- a thread's end ----------------------------------------------------------------------

  # "t1" drives an emulator of this machine and has a device of a pool whose gateway then
  # stops. Its terminals' clean-up fails. "t2", for the last step, is the other way around:
  # its terminal can close and its emulator cannot be released.
  step ~s(thread "t1" has claimed devices on two hosts and one of those hosts is unreachable),
       context do
    emulators =
      for n <- 1..2,
          do: %{
            "id" => "emulator-#{n}",
            "name" => "Phone #{n}",
            "platform" => "android",
            "booted" => true
          }

    context =
      context
      |> put_env("FAKE_HUB_EMULATORS", JSON.encode!(emulators))
      |> put_env("AGENT_DEVICE_DAEMON_BASE_URL", nil)
      |> put_env("AGENT_DEVICE_DAEMON_AUTH_TOKEN", nil)
      |> write_settings(%{"enableAgentDeviceAccess" => true})

    pool = FakeSimlock.start(tokens: %{"pool-token" => %{"name" => "lab", "role" => "agent"}})
    devices()
    Mc.ensure(HalC2.Devices.Simlock)
    # It keeps what failed; without it an effect runs once and is gone.
    Mc.ensure(HalC2.Orchestration.Effects)

    :ok =
      World.merge_settings(%{
        "simlockDeviceHostsEnabled" => true,
        "simlockDeviceHosts" => %{
          "pool" => %{
            "label" => "Lab pool",
            "gatewayUrl" => pool.url <> "/v1/agent-device",
            "agentToken" => %{"value" => "pool-token"}
          }
        }
      })

    :sys.get_state(HalC2.Devices.Simlock)

    context =
      for {title, project, emulator} <- [
            {"t1", "api", "emulator-1"},
            {"t2", "web", "emulator-2"}
          ],
          reduce: context do
        context ->
          context =
            context |> World.create_project(project) |> World.create_thread(title, project)

          context =
            context
            |> Map.put(:agent_thread, World.thread_id(context, title))
            |> agent_call("device_open", %{"deviceId" => emulator})

          assert {_, 0} = drive(context)
          context
      end

    t1 = World.thread_id(context, "t1")

    {:ok, _} =
      HalC2.Devices.open(%{
        "threadId" => t1,
        "hostId" => "pool",
        "deviceId" => "simlock:ios:iPhone 17",
        "platform" => "ios"
      })

    assert ["local", "pool"] = t1 |> sessions() |> Enum.map(& &1["hostId"]) |> Enum.sort()
    FakeSimlock.unreachable(pool)

    agent_post("/fake/config", %{"failRelease" => ["emulator-2"]})
    t2 = World.thread_id(context, "t2")
    shell = World.open_terminal(t2, World.project(context, "web").root)
    World.put_app_env(:effect_retry_ms, 1)
    World.put_app_env(:effects_hook, {__MODULE__, :fail_terminal_clean_up, [t1]})
    Map.put(context, :shell, shell)
  end

  step ~s(the user archives "t1"), context do
    context |> Map.put(:end_thread, &archive/2) |> archive("t1")
  end

  step "the user deletes its project", context do
    context |> Map.put(:end_thread, &delete_project/2) |> delete_project("t1")
  end

  step "the reachable host's device session is released even though the other host is unreachable",
       context do
    t1 = World.thread_id(context, "t1")
    :ok = HalC2.Orchestration.Effects.drain(t1)
    assert sessions(t1) == []
    # Agent-device holds the emulator for nobody: only "t2" still has one.
    assert Map.values(agent_json("/fake/sessions")) == ["emulator-2"]
    context
  end

  step "terminal cleanup and device cleanup each run even if the other fails", context do
    assert failed_effects(context, "t1") == ["terminal.cleanup"]

    # The user deletes "t2" too, unless the scenario ends its thread in another way.
    context = Map.get(context, :end_thread, &delete_thread/2).(context, "t2")
    assert failed_effects(context, "t2") == ["device.cleanup"]
    assert [%{"deviceId" => "emulator-2"}] = context |> World.thread_id("t2") |> sessions()
    HalC2.Test.Mc.Terminal.await_exit(context.shell)
    context
  end

  # The fake effect hook: the terminals of `thread` cannot be cleaned up.
  def fail_terminal_clean_up(thread, :execute, %{
        "threadId" => thread,
        "type" => "terminal.cleanup"
      }),
      do: raise("no luck")

  def fail_terminal_clean_up(_thread, _stage, _record), do: :ok

  defp archive(context, title), do: end_thread(context, title, "archive", "archivedAt")
  defp delete_thread(context, title), do: end_thread(context, title, "delete", "deletedAt")

  defp end_thread(context, title, command, field) do
    id = World.thread_id(context, title)
    {reply, context} = World.dispatch(context, %{"type" => "thread.#{command}", "threadId" => id})
    assert {:ok, _} = reply
    World.await_row(id, & &1[field])
    context
  end

  defp delete_project(context, title) do
    project = %{"t1" => "api", "t2" => "web"}[title]
    id = World.project(context, project).id
    change = %{"type" => "project.delete", "projectId" => id, "force" => true}
    {reply, context} = World.call(context, "projects.mutate", change)
    assert {:ok, _} = reply
    context |> World.thread_id(title) |> World.await_row(& &1["deletedAt"])
    context
  end

  # What is left of the thread's clean-up once all of it was tried.
  defp failed_effects(context, title) do
    id = World.thread_id(context, title)
    :ok = HalC2.Orchestration.Effects.drain(id)
    records = HalC2.Orchestration.Effects.effects(id)
    assert Enum.all?(records, &(&1["status"] == "failed"))
    Enum.map(records, & &1["type"])
  end

  # --- booting and shutting down -----------------------------------------------------------

  step ~r/^an Android virtual device "(?<name>[^"]+)" that is not running$/,
       %{args: [name]} = context do
    script(Path.join([context.devices.sdk, "emulator", "emulator"]), """
    #!/bin/sh
    [ "$1" = "-list-avds" ] && echo #{sh(name)}
    exit 0
    """)

    Map.put(context, :avd, name)
  end

  # Every command the fakes need but `ffmpeg`, which this machine may have.
  step "the device host has no ffmpeg", context do
    path = Mc.tmp_dir(context.mc, "no-ffmpeg")

    for command <- ~w(node sh mkdir cp dirname touch cat),
        do: script(Path.join(path, command), ~s(#!/bin/sh\nexec #{sh(found(command))} "$@"\n))

    context
    |> put_env("PATH", context.devices.bin <> ":" <> path)
    |> put_env("SERVE_EMU_FFMPEG", nil)
  end

  # Fedora's own build has the RGB one alone in some versions, whose name starts the same.
  step "the device host has an ffmpeg without the x264 encoder", context do
    script(Path.join(context.devices.bin, "ffmpeg"), """
    #!/bin/sh
    echo " V....D libx264rgb           libx264 H.264 / AVC / MPEG-4 AVC RGB (codec h264)"
    echo " V....D libvpx-vp9           libvpx VP9 (codec vp9)"
    """)

    put_env(context, "SERVE_EMU_FFMPEG", nil)
  end

  step "a client opens an Android emulator in a thread", context do
    avds(context, ["Pixel_9"])

    context
    |> connected_phone()
    |> rpc("device.open", %{
      "threadId" => "t1",
      "deviceId" => "Pixel_9",
      "platform" => "android"
    })
  end

  step ~r/^it fails saying (?<missing>ffmpeg|ffmpeg with libx264) is needed to stream the emulator$/,
       %{args: [missing]} = context do
    assert {:error, message, %{"_tag" => "DevicePlatformUnavailableError"}} = context.reply
    assert message =~ "Showing an emulator's screen needs #{missing}, "
    assert sessions("t1") == []
    context
  end

  step "the emulator is not booted", context do
    refute Enum.any?(hub_requests(), &(&1["url"] =~ "boot"))
    assert HalC2.Devices.state()["bootingDevices"] == []
    context
  end

  step "physical Android devices still open", context do
    context = open(context, "t1", "R5CT20ABCDE", "android")
    assert [%{"deviceId" => "R5CT20ABCDE"}] = sessions("t1")
    context
  end

  step "a client has asked the MC to set up device support", context do
    rpc(context, "device.list", %{})
  end

  step "the device is listed by its name as not booted", context do
    assert {:ok, %{"devices" => devices}} = context.reply
    avd = context.avd

    assert [%{"id" => ^avd, "name" => ^avd, "platform" => "android", "booted" => false}] =
             devices

    context
  end

  step ~r/^a client opens "(?<name>[^"]+)" in a thread$/, %{args: [name]} = context do
    client = Mc.connect(context.mc)
    client = Mc.sub(client, 1, %{"type" => "devices", "mc" => Atom.to_string(node())})
    {_, client} = Mc.await(client, &(&1["t"] == "devices"))

    context
    |> World.put_client("watcher", client)
    |> rpc("device.open", %{"threadId" => "t1", "deviceId" => name, "platform" => "android"})
  end

  step ~r/^clients see "(?<name>[^"]+)" as booting until the boot finishes$/,
       %{args: [name]} = context do
    booting = &Enum.any?(&1["state"]["bootingDevices"], fn device -> device["id"] == name end)
    watcher = World.client(context, "watcher")
    {frame, watcher} = Mc.await(watcher, &(&1["t"] == "devices" and booting.(&1)), 5_000)
    assert [%{"threadId" => "t1", "name" => ^name}] = frame["state"]["bootingDevices"]

    {_, watcher} =
      Mc.await(watcher, &(&1["t"] == "devices" and &1["state"]["bootingDevices"] == []), 5_000)

    World.put_client(context, "watcher", watcher)
  end

  step "the thread's session names the emulator's serial", context do
    assert {:ok, %{"deviceId" => "emulator-5554", "threadId" => "t1"}} = context.reply
    assert [%{"deviceId" => "emulator-5554"}] = sessions("t1")
    context
  end

  step "the device is listed once, under that serial", context do
    avd = context.avd
    android = Enum.filter(HalC2.Devices.state()["devices"], &(&1["platform"] == "android"))
    assert [%{"id" => "emulator-5554", "name" => ^avd, "booted" => true}] = android
    context
  end

  step "a thread with an open iOS simulator that is being streamed", context do
    context =
      context
      |> mac([Map.put(@simulator, "booted", false)])
      |> open("t1", "SIM-1", "ios")

    assert %{"SIM-1" => capture} = hub_json("/fake/captures")
    stream = stream_open(context, "/vendor/serve-sim/helper/SIM-1/stream.mjpeg")
    Map.merge(context, %{capture: capture, stream: stream})
  end

  step "the simulator's stream capture is released", context do
    assert {:ok, nil} = context.reply
    # The hub ended the stream; the client sees its end instead of hanging on.
    assert %{status: 200, closed: false} = stream_finish(context.stream)
    refute Map.has_key?(hub_json("/fake/captures"), "SIM-1")
    context
  end

  step "opening it again starts a new capture", context do
    context = open(context, "t1", "SIM-1", "ios")
    assert %{"SIM-1" => capture} = hub_json("/fake/captures")
    assert capture > context.capture

    response =
      http(
        context,
        "GET",
        base() <> "/vendor/serve-sim/helper/SIM-1/stream.mjpeg?token=#{HalC2.Web.token()}",
        until: &(frames(&1) >= 1)
      )

    assert %{status: 200, closed: true} = response
    context
  end

  step "a booted iOS simulator in the MC's device list", context do
    context = context |> mac([Map.put(@simulator, "booted", true)]) |> rpc("device.list", %{})
    assert %{"booted" => true} = device("SIM-1")
    context
  end

  step "the hub rejects the shutdown request", context do
    Map.put(context, :reject_shutdown, true)
  end

  step ~r/^the hub then reports the simulator (?<state>off|booted|missing from a partial list)$/,
       %{args: [state]} = context do
    assert context.reject_shutdown
    reported = %{"off" => "off", "booted" => "booted", "missing from a partial list" => "missing"}
    hub_post("/fake/config", %{"rejectShutdown" => reported[state]})
    context
  end

  step ~r/^the shutdown (?<outcome>succeeds|fails)$/, %{args: [outcome]} = context do
    case outcome do
      "succeeds" ->
        assert {:ok, nil} = context.reply

      "fails" ->
        assert {:error, _, %{"_tag" => "DeviceOperationError", "reason" => "hub_rejected"}} =
                 context.reply
    end

    context
  end

  step ~r/^the simulator is listed as (?<listed>not booted|booted)$/,
       %{args: [listed]} = context do
    assert %{"booted" => booted} = device("SIM-1")
    assert booted == (listed == "booted")
    context
  end

  step "a thread with an open emulator", context do
    context =
      rpc(context, "device.open", %{
        "threadId" => "t1",
        "deviceId" => "Pixel_9",
        "platform" => "android"
      })

    assert {:ok, %{"deviceId" => "emulator-5554"}} = context.reply
    Map.put(context, :emulator, "emulator-5554")
  end

  step "the hub cannot list devices once the emulator is off", context do
    hub_post("/fake/config", %{"listFailsAfterShutdown" => true})
    context
  end

  step "a client closes the device and asks to power it off", context do
    rpc(context, "device.close", %{
      "threadId" => "t1",
      "deviceId" => context.emulator,
      "shutdown" => true
    })
  end

  step "the request succeeds", context do
    assert {:ok, nil} = context.reply

    # The list really could not be read afterwards (the device scenarios only).
    if Map.has_key?(context, :emulator), do: assert({:ok, 500, _} = hub_get("/api/devices"))
    context
  end

  step "the emulator is listed as not booted", context do
    assert %{"booted" => false} = device(context.emulator)
    context
  end

  # --- accessibility and orientation ------------------------------------------------------

  step ~r/^a client turns (?<toggle>VoiceOver|network access) on for a booted (?<platform>iOS|Android) device$/,
       %{args: [toggle, platform]} = context do
    {setting, change} =
      if toggle == "VoiceOver",
        do: {"voiceOver", {ax("set voiceover on"), ax("status")}},
        else: {"networkEnabled", {~r"^adb shell svc data enable$", adb_get("global wifi_on")}}

    context
    |> Map.put(
      :change,
      Tuple.insert_at(change, tuple_size(change), &(&1["settings"][setting] == true))
    )
    |> action(platform, %{"type" => "setToggle", "setting" => setting, "value" => true})
  end

  step ~r/^a client sets (?<setting>text size|reduce motion|increase contrast|Liquid Glass) on a booted (?<platform>iOS|Android) device to (?<value>.+)$/,
       %{args: [setting, platform, value]} = context do
    {input, command, read, fresh} =
      case {setting, platform, value} do
        {"text size", "iOS", "extra large"} ->
          {%{"type" => "setTextSize", "value" => "extra-large"},
           ~r"^xcrun simctl ui SIM-1 content_size accessibility-large$",
           ~r"^xcrun simctl ui SIM-1 content_size$", {"textSize", "extra-large"}}

        {"text size", "Android", "1.3"} ->
          {%{"type" => "setTextSize", "value" => "extra-large"},
           ~r"^adb shell settings put system font_scale 1.3$", adb_get("system font_scale"),
           {"textSize", "extra-large"}}

        {"reduce motion", "iOS", "on"} ->
          {%{"type" => "setToggle", "setting" => "reduceMotion", "value" => true},
           ax("set reduce-motion on"), ax("status"), {"reduceMotion", true}}

        {"reduce motion", "Android", "on"} ->
          {%{"type" => "setToggle", "setting" => "reduceMotion", "value" => true},
           ~r"^adb shell settings put global window_animation_scale 0$",
           adb_get("global animator_duration_scale"), {"reduceMotion", true}}

        {"increase contrast", "iOS", "on"} ->
          {%{"type" => "setToggle", "setting" => "increaseContrast", "value" => true},
           ~r"^xcrun simctl ui SIM-1 increase_contrast enabled$",
           ~r"^xcrun simctl ui SIM-1 increase_contrast$", {"increaseContrast", true}}

        {"Liquid Glass", "iOS", "tinted"} ->
          {%{"type" => "setLiquidGlass", "value" => "tinted"}, ax("set liquid-glass tinted"),
           ax("status"), {"liquidGlass", "tinted"}}
      end

    {key, expected} = fresh

    context
    |> Map.put(:change, {command, read, &(&1["settings"][key] == expected)})
    |> action(platform, input)
  end

  step ~r/^a client sets the (?<permission>camera|notifications|location) permission to (?<state>granted|revoked) on a booted (?<platform>iOS|Android) device$/,
       %{args: [permission, state, platform]} = context do
    decision = if state == "granted", do: "grant", else: "revoke"

    command =
      case {platform, permission} do
        {"iOS", _} ->
          ~r"^xcrun simctl privacy SIM-1 #{decision} #{permission} com.example.shop$"

        {"Android", "notifications"} ->
          ~r"^adb shell pm #{decision} com.example.shop android.permission.POST_NOTIFICATIONS$"

        {"Android", "location"} ->
          ~r"^adb shell pm #{decision} com.example.shop android.permission.ACCESS_COARSE_LOCATION$"
      end

    # A permission is not part of the detail; what counts is that it was read afterwards.
    read =
      if platform == "iOS",
        do: ~r"^xcrun simctl ui SIM-1 appearance$",
        else: ~r"^adb shell cmd uimode night$"

    context
    |> Map.put(:change, {command, read, fn _ -> true end})
    |> action(platform, %{
      "type" => "setPermission",
      "appId" => "com.example.shop",
      "permission" => permission,
      "decision" => decision
    })
  end

  step "the MC answers with the device's detail after the change", context do
    assert {:ok, %{"deviceId" => id} = detail} = context.reply
    assert id == context.action["deviceId"]
    {command, read, fresh} = context.change
    assert_read_after(context, command, read)

    assert fresh.(detail),
           "the detail does not reflect #{inspect(context.action)}: #{inspect(detail)}"

    context
  end

  step ~r/^a client sets the location of a booted (?<platform>iOS|Android) device to "Reykjavik"$/,
       %{args: [platform]} = context do
    context =
      action(context, platform, %{
        "type" => "setLocation",
        "latitude" => 64.1466,
        "longitude" => -21.9426
      })

    Map.put(context, :replies, [context.reply])
  end

  step "a client clears the location of that device", context do
    context =
      rpc(context, "device.action", %{
        "deviceId" => context.action["deviceId"],
        "type" => "clearLocation"
      })

    Map.update!(context, :replies, &(&1 ++ [context.reply]))
  end

  step "the MC answers with the device's detail after each change", context do
    id = context.action["deviceId"]
    assert [{:ok, %{"deviceId" => ^id}}, {:ok, %{"deviceId" => ^id}}] = context.replies

    case context.platform do
      "ios" ->
        read = ~r"^xcrun simctl ui SIM-1 appearance$"
        assert_read_after(context, ~r"^xcrun simctl location SIM-1 set 64.1466,-21.9426$", read)
        assert_read_after(context, ~r"^xcrun simctl location SIM-1 clear$", read)

      "android" ->
        # The emulator cannot clear a fix, so clearing only reads the device again.
        read = ~r"^adb shell cmd uimode night$"
        assert_read_after(context, ~r"^adb emu geo fix -21.9426 64.1466$", read)
        calls = context |> calls() |> String.split("\n", trim: true)
        assert Enum.count(calls, &(&1 =~ read)) == 2
    end

    context
  end

  step ~r/^a client stops "the shop app" on a booted (?<platform>iOS|Android) device$/,
       %{args: [platform]} = context do
    context = action(context, platform, %{"type" => "launchApp", "appId" => "com.example.shop"})
    assert {:ok, _} = context.reply
    action(context, platform, %{"type" => "terminateApp", "appId" => "com.example.shop"})
  end

  step ~r/^a client sends the push "Hello" to an app on a booted iOS simulator$/, context do
    action(context, "iOS", %{
      "type" => "sendPush",
      "appId" => "com.example.app",
      "payload" => "Hello"
    })
  end

  step ~r/^the simulator receives a notification whose alert is "Hello"$/, context do
    assert {:ok, _} = context.reply

    assert_read_after(
      context,
      ~r"^xcrun simctl push SIM-1 com.example.app -$",
      ~r"^xcrun simctl ui SIM-1 appearance$"
    )

    assert pushed(context) == %{"aps" => %{"alert" => "Hello"}}
    context
  end

  step "a client that sends a full payload has that payload delivered as written", context do
    payload = %{
      "aps" => %{"alert" => %{"title" => "Sale", "body" => "Today only"}, "badge" => 3},
      "orderId" => "42"
    }

    context =
      rpc(context, "device.action", %{
        "deviceId" => "SIM-1",
        "type" => "sendPush",
        "appId" => "com.example.app",
        "payload" => payload
      })

    assert {:ok, _} = context.reply
    assert pushed(context) == payload
    context
  end

  step "a booted iOS device whose appearance command exits with an error and a message",
       context do
    context = booted(context, "iOS")
    File.write!(Path.join(context.devices.bin, "fail-appearance"), "")
    context
  end

  step "a client sets its appearance to dark", context do
    action(context, "iOS", %{"type" => "setAppearance", "value" => "dark"})
  end

  step "the MC answers that the appearance change failed with the exit code", context do
    assert {:error, message,
            %{
              "_tag" => "DeviceOperationError",
              "operation" => "appearance",
              "reason" => "command_failed",
              "exitCode" => 3
            }} = context.reply

    assert message == "Device appearance failed: The device command failed (exit code 3)."
    context
  end

  step "the answer does not repeat the command's own message", context do
    {:error, message, _} = context.reply
    refute message =~ "refused"
    context
  end

  step "a booted device whose settings commands all fail", context do
    context = booted(context, "Android")
    File.write!(Path.join(context.devices.bin, "adb-fails"), "")
    context
  end

  step "a client asks for its detail", context do
    rpc(context, "device.detail", %{"deviceId" => "emulator-5580"})
  end

  step "the detail is returned with no settings and no foreground app", context do
    assert {:ok, %{"deviceId" => "emulator-5580", "settings" => settings} = detail} =
             context.reply

    assert settings == %{}
    assert detail["foregroundApp"] == nil
    # Every read was tried and failed.
    assert calls(context) =~ "adb shell dumpsys window\n"
    context
  end

  step "no command runs on the device when it is unavailable", context do
    with {:error, _, _} <- context.reply, do: assert(calls(context) == "")
    context
  end

  step ~r/^a client sets the orientation of (?<device>an Android emulator|a physical Android phone) to landscape$/,
       %{args: [device]} = context do
    serial = if device == "an Android emulator", do: "emulator-5580", else: "R5CT20ABCDE"

    phone = %{
      "id" => serial,
      "name" => "Pixel 9",
      "version" => "Android 15.0",
      "platform" => "android",
      "booted" => true,
      "physical" => serial != "emulator-5580"
    }

    context
    |> put_env("FAKE_HUB_EMULATORS", JSON.encode!([phone]))
    |> rpc("device.action", %{
      "deviceId" => serial,
      "type" => "setOrientation",
      "value" => "landscape_left"
    })
  end

  step "the MC tilts the emulator's accelerometer to that side", context do
    assert {:ok, %{"deviceId" => "emulator-5580"}} = context.reply
    assert calls(context) =~ "adb emu sensor set acceleration 9.81:0:0\n"
    refute calls(context) =~ "user-rotation lock"
    context
  end

  step "the MC locks the phone's rotation to that side", context do
    assert {:ok, %{"deviceId" => "R5CT20ABCDE"}} = context.reply
    assert calls(context) =~ "adb shell cmd window user-rotation lock 1\n"
    refute calls(context) =~ "emu sensor"
    context
  end

  step "the hub install has no accessibility helper", context do
    put_env(context, "FAKE_NPM_NO_AX_HELPER", "1")
  end

  step "a client sets a colour filter on a booted iOS device", context do
    action(context, "iOS", %{"type" => "setColorFilter", "value" => "grayscale"})
  end

  step "the MC answers that the action requires a helper and to set up device support again",
       context do
    assert {:error, message,
            %{"_tag" => "DeviceActionUnavailableError", "reason" => "helper_missing"}} =
             context.reply

    assert message =~ "requires a helper missing from this install. Set up device support again."
    refute calls(context) =~ "spawn"
    context
  end

  step ~r/^the permission "(?<permission>\w+)" stands for several Android permissions$/,
       %{args: [permission]} = context do
    names = %{
      "contacts" => ~w(READ_CONTACTS WRITE_CONTACTS),
      "photos" => ~w(READ_MEDIA_IMAGES READ_EXTERNAL_STORAGE)
    }

    Map.put(context, :permission, {permission, names[permission]})
  end

  step ~r/^a client sets it to granted for "(?<app>[^"]+)" on a booted Android device$/,
       %{args: [app]} = context do
    {permission, names} = context.permission

    context =
      action(context, "Android", %{
        "type" => "setPermission",
        "appId" => app,
        "permission" => permission,
        "decision" => "grant"
      })

    # Each of them was asked for, a refused one not stopping the rest.
    granted =
      Regex.scan(~r/^adb shell pm grant #{app} android\.permission\.(\w+)$/m, calls(context))

    assert Enum.map(granted, &List.last/1) == names
    context
  end

  step "the MC answers with the device's error for the first that failed", context do
    {_, [first | _]} = context.permission

    assert {:error, message,
            %{
              "_tag" => "DeviceOperationError",
              "operation" => "permission",
              "exitCode" => 255,
              "cause" => cause
            }} = context.reply

    assert message == "Device permission failed: The device command failed (exit code 255)."
    assert cause == "Unknown permission for com.example.missing: android.permission.#{first}\n"
    context
  end

  step "the MC answers with the device's detail, as one of them applied", context do
    assert {:ok, %{"deviceId" => "emulator-5580", "settings" => %{"appearance" => "light"}}} =
             context.reply

    context
  end

  # An emulator, which is tilted, and a physical tablet, whose rotation is locked.
  step "an Android tablet whose natural screen is wider than it is tall", context do
    File.write!(
      Path.join(context.devices.bin, "wm-size"),
      "Physical size: 1600x2560\nOverride size: 2560x1600\n"
    )

    tablets =
      for id <- ["emulator-5580", "R5CT20ABCDE"],
          do: %{
            "id" => id,
            "name" => "Tablet #{id}",
            "version" => "Android 15.0",
            "platform" => "android",
            "booted" => true,
            "physical" => id == "R5CT20ABCDE"
          }

    put_env(context, "FAKE_HUB_EMULATORS", JSON.encode!(tablets))
  end

  step "a client sets its orientation to portrait", context do
    orient(context, "portrait")
  end

  step "the screen is taller than it is wide", context do
    for {width, height} <- tablet_screens(context), do: assert(height > width)
    context
  end

  step "landscape makes it wider than it is tall", context do
    for side <- ["landscape_left", "landscape_right"] do
      context = orient(context, side)
      for {width, height} <- tablet_screens(context), do: assert(width > height, side)
    end

    context
  end

  # --- the proxy, in more detail ----------------------------------------------------------

  step "a session with the read scope and without the operate scope", context do
    devices()
    {:ok, _} = HalC2.Devices.list(%{})
    Map.put(context, :ticket, ticket(["orchestration:read"]))
  end

  step ~r/^it opens the WebSocket "(?<socket>[^"]+)" through the device proxy$/,
       %{args: [socket]} = context do
    ws = ws_open(context, base() <> socket <> "?wsTicket=#{context.ticket}")
    Map.merge(context, %{response: ws, socket: socket})
  end

  step "the MC answers by relaying the socket", context do
    assert %{status: 101, frames: [hello | _]} = context.response
    assert %{"hello" => context.socket} == hello
    ws_close(context.response)
    context
  end

  step "the MC answers that the operate scope is needed", context do
    assert %{status: 403, body: body} = context.response

    assert %{"code" => "insufficient_scope", "requiredScope" => "orchestration:operate"} =
             JSON.decode!(body)

    context
  end

  step "the hub receives the socket", context do
    assert Enum.any?(hub_requests(), &(&1["url"] == context.socket))
    context
  end

  step "the hub receives no request", context do
    path = context[:socket] || context.path
    refute Enum.any?(hub_requests(), &String.starts_with?(&1["url"], path))
    context
  end

  step ~r/^it (?<method>reads|posts) "(?<path>[^"]+)" through the device proxy$/,
       %{args: [method, path]} = context do
    url = base() <> path <> "?wsTicket=#{context.ticket}"

    response =
      if method == "reads",
        do: http(context, "GET", url),
        else:
          http(context, "POST", url,
            body: ~s({"fps":15}),
            headers: [{"content-type", "application/json"}]
          )

    Map.merge(context, %{response: response, path: path, method: method})
  end

  step ~r/^the MC answers with the stream (?<what>mode|settings)$/, %{args: [what]} = context do
    assert %{status: 200, body: body} = context.response

    case what do
      "mode" -> assert %{"mode" => "mjpeg"} = JSON.decode!(body)
      "settings" -> assert %{"fps" => 30} = JSON.decode!(body)
    end

    context
  end

  step "a client that authorises with a WebSocket ticket in the query, a cookie and a bearer header",
       context do
    devices()
    {:ok, _} = HalC2.Devices.list(%{})
    {:ok, ticket, _} = HalC2.Auth.issue_ticket(context.access_token)
    Map.put(context, :ticket, ticket)
  end

  step "it requests a device route through the proxy", context do
    path =
      base() <> "/api/devices?wsTicket=#{context.ticket}&hostId=local&token=leak&probe=1"

    headers = [
      {"cookie", "hal_c2_session=secret"},
      {"authorization", "Bearer #{context.access_token}"}
    ]

    Map.put(context, :response, http(context, "GET", path, headers: headers))
  end

  step "the request the hub receives has none of the ticket, the cookie or the bearer header",
       context do
    assert %{status: 200} = context.response
    assert [%{"url" => url, "headers" => headers}] = hub_requests("/api/devices?")
    refute url =~ "wsTicket"
    refute url =~ "token"
    refute Map.has_key?(headers, "cookie")
    refute Map.has_key?(headers, "authorization")
    Map.put(context, :hub_url, url)
  end

  step "it has no host id parameter, which belongs to the MC", context do
    assert context.hub_url == "/api/devices?probe=1"
    context
  end

  step "the Android hub refuses a change whose origin is not its own", context do
    devices()
    {:ok, _} = HalC2.Devices.list(%{})

    {:ok, {{_, status, _}, _, _}} =
      :httpc.request(
        :post,
        {String.to_charlist(
           HalC2.Devices.hub_origin() <> "/vendor/serve-emu/api/stream-settings"
         ), [{~c"origin", ~c"http://elsewhere.example"}], ~c"application/json", ~s({"fps":15})},
        [timeout: 5_000],
        body_format: :binary
      )

    assert status == 403
    context
  end

  step "a client with the operate scope posts a stream setting through the device proxy",
       context do
    ticket = ticket(["orchestration:read", "orchestration:operate"])

    response =
      http(context, "POST", base() <> "/vendor/serve-emu/api/stream-settings?wsTicket=#{ticket}",
        body: ~s({"fps":15}),
        headers: [
          {"content-type", "application/json"},
          {"origin", "http://127.0.0.1:#{context.mc.port}"}
        ]
      )

    Map.put(context, :response, response)
  end

  step "the hub accepts the change", context do
    assert %{status: 200} = context.response
    assert %{"fps" => 15} = hub_json("/vendor/serve-emu/api/stream-settings")

    # The proxied post reached the hub with the hub's own origin, not none: a proxy that
    # dropped the header would pass the check. (The first post is the refused probe.)
    origin = HalC2.Devices.hub_origin()

    assert [%{"headers" => %{"origin" => "http://elsewhere.example"}}, proxied] =
             hub_requests("/vendor/serve-emu/api/stream-settings")
             |> Enum.filter(&(&1["method"] == "POST"))

    assert proxied["headers"]["origin"] == origin
    context
  end

  step "a client has a device socket open through the proxy", context do
    devices()
    {:ok, _} = HalC2.Devices.list(%{})
    ws = ws_open(context, base() <> "/vendor/serve-emu/ws?token=#{HalC2.Web.token()}")
    assert %{status: 101, frames: [%{"hello" => "/vendor/serve-emu/ws"}]} = ws
    Map.put(context, :ws, ws)
  end

  step "the hub closes the socket", context do
    ws = ws_send(context.ws, {:text, ~s({"fake":"close"})})
    Map.merge(context, %{ws: ws, ending: :hub})
  end

  step "the client closes the socket", context do
    ws = ws_send(context.ws, :close)
    Map.merge(context, %{ws: ws, ending: :client})
  end

  # Another client socket, whose relay to the hub never gets its upgrade answered;
  # the ten seconds are shortened for the test.
  step "the hub fails to answer the upgrade within ten seconds", context do
    Application.put_env(:hal_c2, :device_hub_upgrade_timeout, 200)
    ws_close(context.ws)
    path = base() <> "/vendor/serve-emu/ws?token=#{HalC2.Web.token()}&fake=hang"
    ws = ws_open(context, path, greeting: false)
    assert %{status: 101} = ws
    Map.merge(context, %{ws: ws, ending: :upgrade})
  end

  step "the other end of the socket is closed too", context do
    case context.ending do
      :client -> assert {:ok, 200, "closed"} = hub_get("/fake/sockets-closed")
      _ -> assert ws_closed?(context.ws)
    end

    context
  end

  step "a client opens a device's MJPEG stream through the proxy", context do
    devices()
    {:ok, _} = HalC2.Devices.list(%{})
    path = base() <> "/vendor/serve-sim/helper/SIM-1/stream.mjpeg?token=#{HalC2.Web.token()}"
    Map.put(context, :response, http(context, "GET", path, until: &(frames(&1) >= 3)))
  end

  step "the response says it must not be stored or transformed", context do
    assert %{status: 200, headers: headers} = context.response
    assert {"cache-control", "no-store, no-transform"} in headers
    refute List.keymember?(headers, "content-encoding", 0)
    context
  end

  step "frames reach the client as the hub sends them", context do
    # The stream never ends, so the frames arrived while the hub was still sending,
    # each one as the hub wrote it.
    assert %{closed: true, body: body, chunks: chunks} = context.response
    assert chunks >= 2

    for frame <- body |> String.split("--frame", trim: true) |> Enum.drop(-1),
        do: assert(frame == "\r\ncontent-type: image/jpeg\r\ncontent-length: 4\r\n\r\njpeg\r\n")

    context
  end

  # --- agents, in more detail ---------------------------------------------------------------

  step "device support is on and no client has listed devices since the MC started", context do
    context =
      context |> write_settings(%{"enableAgentDeviceAccess" => true}) |> booted("Android")

    devices()
    assert HalC2.Devices.state()["devices"] == []
    assert HalC2.Devices.hub_origin() == nil
    context
  end

  step "a screenshot of a device is asked for by its id", context do
    agent_call(context, "device_screenshot", %{"deviceId" => "emulator-5580"})
  end

  step "the MC finds the device itself", context do
    assert %{"structuredContent" => %{"device" => %{"id" => "emulator-5580"}}} =
             context.agent_result

    assert %{"booted" => true} = device("emulator-5580")
    context
  end

  step "answers with its screen image", context do
    assert %{"content" => [_text, %{"type" => "image", "data" => data}]} = context.agent_result
    assert <<0x89, "PNG", _::binary>> = Base.decode64!(data)
    context
  end

  step "an agent has not opened a device in its thread", context do
    # Another thread's agent opened one, so the device command is installed.
    context = write_settings(context, %{"enableAgentDeviceAccess" => true})
    {result, context} = tool(context, "device_open", %{"deviceId" => "Pixel_9"}, "other-thread")
    assert %{"structuredContent" => %{"agentDevice" => %{"command" => command}}} = result
    assert sessions(@agent_thread) == []
    Map.put(context, :command, command)
  end

  step "the agent runs a device command without the device's config and session", context do
    {output, code} = System.cmd(context.command, ["snapshot", "-i"], stderr_to_stdout: true)
    Map.put(context, :command_result, {code, output})
  end

  step "the command fails telling the agent to open a device first", context do
    assert {1, output} = context.command_result
    assert output =~ "Call device_open first and include its --config and --session flags."
    context
  end

  # --- boots that fail -----------------------------------------------------------------

  step ~r/^a shut-down (?<platform>iOS|Android) device and (?<situation>the disk is full|the boot takes longer than three minutes|its stream takes longer than three minutes to start|the simulator fails to launch)$/,
       %{args: [platform, situation]} = context do
    # The MC's three minutes are shortened; the hub never answers the boot.
    if situation =~ "three minutes",
      do: Application.put_env(:hal_c2, :device_boot_timeout, 200)

    case platform do
      "iOS" ->
        failure =
          case situation do
            "the disk is full" ->
              %{"bootError" => "Unable to boot device: Not enough disk space available"}

            "the boot takes longer than three minutes" ->
              %{"bootError" => "hang"}

            # The boot answers; serve-sim's stream helper never does.
            "its stream takes longer than three minutes to start" ->
              %{"startError" => "hang"}

            "the simulator fails to launch" ->
              %{"bootError" => "Unable to boot device: launchd failed to respond"}
          end

        context
        |> mac([Map.merge(@simulator, Map.put(failure, "booted", false))])
        |> Map.put(:target, {"SIM-1", "ios"})

      "Android" ->
        avd = if situation == "the disk is full", do: "Broken", else: "Hang"
        avds(context, [avd])
        Map.put(context, :target, {avd, "android"})
    end
  end

  step "the device does not open in the thread", context do
    {id, _} = context.target
    assert {:error, _, %{"_tag" => "DeviceBootError", "deviceId" => ^id}} = context.reply
    assert sessions("t1") == []
    assert HalC2.Devices.state()["bootingDevices"] == []
    context
  end

  step ~r/^the user is told (?<reason>the device ran out of disk space|the boot timed out|the device failed to launch)$/,
       %{args: [told]} = context do
    {reason, says} =
      case told do
        "the device ran out of disk space" -> {"disk_space", "not enough free disk space"}
        "the boot timed out" -> {"timeout", "did not become ready in time"}
        "the device failed to launch" -> {"launch_failed", "could not start"}
      end

    {id, _} = context.target
    assert {:error, message, %{"reason" => ^reason}} = context.reply
    assert message =~ "Device #{id} failed to boot: "
    assert message =~ says
    context
  end

  step "a shut-down Android device whose emulator exits while booting", context do
    avds(context, ["Crash"])
    Map.put(context, :target, {"Crash", "android"})
  end

  step "the open fails with the emulator's own output, cut to 2,000 characters", context do
    assert {:error, message, %{"_tag" => "DeviceBootError", "cause" => output}} = context.reply

    assert output =~ "The emulator exited while booting.\n\nemulator -avd Crash"
    assert output =~ ~r/PANIC: x+…$/
    assert String.length(output) == 2_000
    refute output =~ "s3cret"

    assert message ==
             "Device Crash failed to boot: The simulator or emulator could not start. " <>
               "Check its configuration on the environment server.\n\n" <> output

    Map.put(context, :told, message)
  end

  step "an agent that opened it is told the same", context do
    context = write_settings(context, %{"enableAgentDeviceAccess" => true})
    context = agent_call(context, "device_open", %{"deviceId" => "Crash"})
    assert agent_error(context) == context.told
    context
  end

  step "the device hub found a connected Android phone", context do
    connected_phone(context)
  end

  step "listing the Android virtual devices fails", context do
    script(Path.join([context.devices.sdk, "emulator", "emulator"]), """
    #!/bin/sh
    echo "PANIC: Cannot find AVD system path" >&2
    exit 1
    """)

    rpc(context, "device.list", %{})
  end

  step "the phone is still listed and can be opened", context do
    assert {:ok, %{"hostStatus" => "ready", "devices" => [%{"id" => "R5CT20ABCDE"}]} = listed} =
             context.reply

    context = open(context, "t1", "R5CT20ABCDE", "android")
    assert [%{"deviceId" => "R5CT20ABCDE"}] = sessions("t1")
    Map.put(context, :listed, listed)
  end

  step "the device list warns that virtual devices could not be listed", context do
    assert %{"hostStatusDetail" => warning, "hostStatuses" => statuses} = context.listed
    assert %{"local" => %{"status" => "ready", "detail" => ^warning}} = statuses
    assert warning =~ "Could not list the Android virtual devices"
    refute warning =~ "PANIC"
    context
  end

  step "a later listing succeeds", context do
    avds(context, ["Pixel_9"])
    rpc(context, "device.list", %{})
  end

  step "the warning is gone", context do
    assert {:ok, %{"hostStatus" => "ready", "devices" => devices} = listed} = context.reply
    assert ["Pixel_9", "R5CT20ABCDE"] = devices |> Enum.map(& &1["id"]) |> Enum.sort()
    refute Map.has_key?(listed, "hostStatusDetail")
    assert listed["hostStatuses"]["local"] == %{"status" => "ready"}
    context
  end

  step "a device is booting for a thread", context do
    avds(context, ["Hang"])
    devices()
    client = Mc.connect(context.mc)
    client = Mc.sub(client, 1, %{"type" => "devices", "mc" => Atom.to_string(node())})
    {_, client} = Mc.await(client, &(&1["t"] == "devices"))
    id = System.unique_integer([:positive])
    input = %{"threadId" => "t1", "deviceId" => "Hang", "platform" => "android"}

    paired =
      Mc.rpc(World.client(context, "paired"), context.mc.environment, id, "device.open", input)

    booting = &Enum.any?(&1["state"]["bootingDevices"], fn device -> device["id"] == "Hang" end)
    {_, client} = Mc.await(client, &(&1["t"] == "devices" and booting.(&1)), 10_000)

    context
    |> World.put_client("watcher", client)
    |> World.put_client("paired", paired)
    |> Map.put(:open_id, id)
  end

  step "the user turns device support off", context do
    write_settings(context, %{"enableDeviceSupport" => false})
  end

  step "the open fails saying device support was turned off while the device was opening",
       context do
    {frame, _} = Mc.await(World.client(context, "paired"), Mc.reply?(context.open_id), 15_000)

    assert %{
             "t" => "rpc.error",
             "detail" => %{
               "_tag" => "DeviceHostUnavailableError",
               "reason" => "Device support was turned off while the device was opening."
             }
           } = frame

    assert sessions("t1") == []
    context
  end

  # --- hub restarts -------------------------------------------------------------------------

  # A hub that takes the seconds the MC gives it to stop, and is killed after them.
  step "the device hub and the detached agent-device daemon are both running", context do
    context =
      context
      |> put_env("FAKE_HUB_IGNORES_TERM", "1")
      |> write_settings(%{"enableAgentDeviceAccess" => true})
      |> agent_call("device_open", %{"deviceId" => "Pixel_9"})

    assert {"ok\n", 0} = drive(context)
    assert {:ok, 200, _} = hub_get("/readyz")
    context
  end

  step "the MC shuts down while the device hub takes several seconds to stop", context do
    hub = hold_open(HalC2.Devices.hub_origin())
    agent = hold_open(agent_origin())
    Mc.stop(context.mc)
    Map.merge(context, %{held_hub: hub, held_agent: agent})
  end

  step "the MC stops the agent-device daemon concurrently without waiting for the device hub to exit first",
       context do
    # A process that ends closes its connections: the daemon's closed before the hub's.
    closed =
      for _ <- 1..2 do
        assert_receive {:tcp_closed, socket}, 5_000
        socket
      end

    assert closed == [context.held_agent, context.held_hub]
    context
  end

  step "the device hub is running", context do
    context = rpc(context, "device.list", %{})
    assert {:ok, %{"hostStatus" => "ready"}} = context.reply
    client = Mc.connect(context.mc)
    client = Mc.sub(client, 1, %{"type" => "devices", "mc" => Atom.to_string(node())})
    {_, client} = Mc.await(client, &(&1["t"] == "devices"))
    World.put_client(context, "watcher", client)
  end

  step "the hub exits", context do
    Map.put(context, :exit, hub_exit())
  end

  step "the MC restarts it after one second", context do
    assert_restart(context, context.exit, 1_000, "1 second")
  end

  step "each further exit within a minute of starting doubles the wait, up to 30 seconds",
       context do
    context = assert_restart(context, hub_exit(), 2_000, "2 seconds")

    # The rest of the waits, on a clock that never lets the hub run for a minute.
    delays =
      Enum.map_reduce(1..7, HalC2.Devices.HubRestarts.new(), fn n, restarts ->
        HalC2.Devices.HubRestarts.exited(
          HalC2.Devices.HubRestarts.started(restarts, n),
          n + 59_999
        )
      end)
      |> elem(0)

    assert delays == [1_000, 2_000, 4_000, 8_000, 16_000, 30_000, 30_000]
    context
  end

  step "a hub that ran for a minute restarts after the short wait again", context do
    restarts = HalC2.Devices.HubRestarts.new()
    {_, restarts} = HalC2.Devices.HubRestarts.exited(restarts, 0)

    {_, restarts} =
      HalC2.Devices.HubRestarts.exited(HalC2.Devices.HubRestarts.started(restarts, 0), 10)

    restarts = HalC2.Devices.HubRestarts.started(restarts, 1_000)
    assert {1_000, _} = HalC2.Devices.HubRestarts.exited(restarts, 61_000)
    context
  end

  # --- the runtime directory ---------------------------------------------------------------

  step "an MC on Linux started without XDG_RUNTIME_DIR", context do
    Application.put_env(:hal_c2, :os_type, {:unix, :linux})
    root = Mc.tmp_dir(context.mc, "run-user")
    Application.put_env(:hal_c2, :runtime_dir_root, root)

    context
    |> put_env("XDG_RUNTIME_DIR", nil)
    |> Map.put(:runtime_root, root)
  end

  step ~r{^"/run/user/<uid>" exists and is owned by that user$}, context do
    {uid, 0} = System.cmd("id", ["-u"])
    dir = Path.join(context.runtime_root, String.trim(uid))
    File.mkdir_p!(dir)
    Map.put(context, :runtime_dir, dir)
  end

  step "the hub looks for the emulator's token", context do
    rpc(context, "device.list", %{})
  end

  step "it uses that directory", context do
    assert {:ok, %{"hostStatus" => "ready"}} = context.reply
    assert hub_json("/fake/env")["XDG_RUNTIME_DIR"] == context.runtime_dir
    context
  end

  step "an explicit value is kept", context do
    explicit = Mc.tmp_dir(context.mc, "runtime")

    # A hub started again, now with the variable set.
    context =
      context
      |> put_env("XDG_RUNTIME_DIR", explicit)
      |> write_settings(%{"enableDeviceSupport" => false})
      |> write_settings(%{"enableDeviceSupport" => true})
      |> rpc("device.list", %{})

    assert {:ok, %{"hostStatus" => "ready"}} = context.reply
    assert hub_json("/fake/env")["XDG_RUNTIME_DIR"] == explicit
    context
  end

  # --- features/preview/devices.feature -----------------------------------------------------

  # A PATH with node alone: neither npm nor pnpm is on it.
  step "neither npm nor pnpm is installed on the device host", context do
    context = preview(context)
    bin = Mc.tmp_dir(context.mc, "only-node")
    File.ln_s!(System.find_executable("node"), Path.join(bin, "node"))
    context = put_env(context, "PATH", bin)
    for name <- ~w(npm pnpm), do: assert(System.find_executable(name) == nil)
    context
  end

  step "the user updates the device hub or agent tools", context do
    {replies, context} =
      Enum.map_reduce(["hub", "agent"], context, fn tool, context ->
        context = rpc(context, "device.list", %{"updateTool" => tool})
        {context.reply, context}
      end)

    Map.put(context, :replies, replies)
  end

  step "the failure explains that a package manager is required", context do
    for reply <- context.replies do
      assert {:error, message, %{"_tag" => "DeviceOperationError"}} = reply
      assert message =~ "Device support needs a package manager, and npm was not found"
      assert message =~ "Install Node.js with npm"
    end

    context
  end

  # What Apple's tools answer through the hub while CoreSimulator hangs (upstream #25248).
  @core_simulator %{
    "message" => "[apple-utils] Failed to run `xcrun simctl list devices --json`:",
    "error" => """
    Error: Command failed: xcrun simctl list devices --json
    An error was encountered processing the command (domain=NSPOSIXErrorDomain, code=60):
    Unable to connect to CoreSimulatorService
        at genericNodeError (node:internal/errors:985:15)
        at async listSimulators (file:///opt/expo-device-hub/dist/server/index.mjs:41:7)
    """
  }

  step "the machine's iOS Simulator service stops answering", context do
    context = context |> preview() |> mac([@simulator]) |> rpc("device.list", %{})
    assert {:ok, %{"hostStatus" => "ready"} = listed} = context.reply
    refute Map.has_key?(listed, "hostStatusDetail")
    hub_post("/fake/config", %{"listErrors" => [@core_simulator]})
    context
  end

  step "the user or an agent lists the machine's devices", context do
    context =
      context
      |> write_settings(%{"enableAgentDeviceAccess" => true})
      |> rpc("device.list", %{})
      |> agent_call("device_list", %{})

    assert {:ok, listed} = context.reply
    assert %{"structuredContent" => agent} = context.agent_result

    # What the user reads, and what each of them is told of the machine.
    Map.put(context, :warnings, [
      listed["hostStatusDetail"],
      listed["hostStatuses"]["local"]["detail"],
      agent["hostStatuses"]["local"]["detail"]
    ])
  end

  step "the warning names the cause, {string}", %{args: [cause]} = context do
    for warning <- context.warnings, do: assert(warning =~ cause)
    context
  end

  step "it is one line without the tools' stack trace", context do
    for warning <- context.warnings do
      assert String.starts_with?(warning, "[apple-utils] Failed to run `xcrun simctl list")
      refute warning =~ ~r/\n|    at |index\.mjs|node:internal/
    end

    context
  end

  step "the machine {string} listed the iOS Simulator {string}",
       %{args: [_machine, name]} = context do
    context =
      context
      |> preview()
      |> mac([%{@simulator | "name" => name}])
      |> rpc("device.list", %{})

    assert name in listed(context)
    Map.put(context, :known, name)
  end

  step "its next simulator listing fails", context do
    hub_post("/fake/config", %{"listErrors" => [@core_simulator]})
    context |> rpc("device.list", %{}) |> Map.put(:why, "Unable to connect to CoreSimulator")
  end

  # The wait is shortened to what a test can sit through, once it is known to be 40 seconds.
  step "its next simulator listing does not answer within 40 seconds", context do
    assert HalC2.Devices.list_timeout() == 40_000
    Application.put_env(:hal_c2, :device_list_timeout, 300)
    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:hal_c2, :device_list_timeout) end)
    hub_post("/fake/config", %{"list" => "hangs"})
    context = rpc(context, "device.list", %{})
    Application.delete_env(:hal_c2, :device_list_timeout)
    Map.put(context, :why, "Listing the devices did not finish within 300 ms.")
  end

  step "{string} is still listed", %{args: [name]} = context do
    assert name in listed(context)
    context
  end

  step "the list says the iOS Simulators of {string} may be incomplete, and why", context do
    assert {:ok, %{"hostStatus" => "ready", "hostStatuses" => %{"local" => local}} = view} =
             context.reply

    assert "ios" in local["incompletePlatforms"]
    assert local["detail"] =~ context.why
    assert view["hostStatusDetail"] == local["detail"]
    context
  end

  # A client advises a runtime for a platform that is available and lists no device.
  step "setup does not advise installing an iOS runtime", context do
    assert {:ok, %{"hosts" => hosts, "devices" => devices, "hostStatuses" => statuses}} =
             context.reply

    platforms = Enum.find(hosts, &(&1["id"] == "local"))["platforms"]
    assert %{"platform" => "ios", "available" => true} in platforms
    assert Enum.any?(devices, &(&1["platform"] == "ios"))
    refute statuses["local"]["detail"] =~ ~r/install/i
    context
  end

  step "the warning clears once a listing succeeds again", context do
    hub_post("/fake/config", %{"listErrors" => [], "list" => nil})
    context = rpc(context, "device.list", %{})
    assert {:ok, view} = context.reply
    refute Map.has_key?(view, "hostStatusDetail")
    assert view["hostStatuses"]["local"] == %{"status" => "ready"}
    assert context.known in listed(context)
    context
  end

  step "the Android listing of {string} may be incomplete", context do
    context = context |> preview() |> tap(&avds(&1, ["Pixel 9"])) |> rpc("device.list", %{})

    hub_post("/fake/config", %{
      "listErrors" => [%{"message" => "[android-utils] Failed to run `adb devices`"}]
    })

    context = rpc(context, "device.list", %{})
    assert {:ok, %{"hostStatuses" => %{"local" => local}}} = context.reply
    assert local["incompletePlatforms"] == ["android"]
    context
  end

  step "the user starts the emulator {string} and opens it", %{args: [name]} = context do
    rpc(context, "device.open", %{"threadId" => "t1", "deviceId" => name, "platform" => "android"})
  end

  step "opening it is refused until a listing names the running emulator", context do
    assert {:error, message, %{"reason" => "hub_rejected"}} = context.reply
    assert message =~ "the list of devices may be incomplete and does not show it running yet"
    assert sessions("t1") == []

    # It did start, and opens under the serial the next whole listing gives it.
    hub_post("/fake/config", %{"listErrors" => []})
    context = rpc(context, "device.list", %{})
    assert {:ok, %{"devices" => devices}} = context.reply
    assert [%{"id" => "emulator-" <> _ = id}] = Enum.filter(devices, & &1["booted"])
    context = open(context, "t1", id, "android")
    assert [%{"deviceId" => ^id}] = sessions("t1")
    context
  end

  # The last chunk of every PNG, with its checksum.
  @png_end <<0::32, "IEND", 0xAE, 0x42, 0x60, 0x82>>

  step "an Android device's screencap output includes warning lines around the PNG payload",
       context do
    context =
      context
      |> preview()
      |> booted("Android")
      |> write_settings(%{"enableAgentDeviceAccess" => true})
      |> rpc("device.list", %{})

    hub_post("/fake/config", %{"screenshot" => "noisy"})
    # The hub itself hands on what adb printed: text, the picture, more text.
    {:ok, 200, printed} = hub_get("/vendor/serve-emu/api/screenshot?device=emulator-5580")
    refute String.starts_with?(printed, <<0x89, "PNG">>)
    refute String.ends_with?(printed, @png_end)
    context
  end

  step "a user or agent captures a screenshot of that Android device", context do
    capture(context)
  end

  step "HAL-C2 extracts the valid PNG image and returns it cleanly", context do
    assert %{status: 200, body: png, headers: headers} = context.user_shot
    assert {"content-type", "image/png"} in headers
    assert <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, _::binary>> = png
    assert String.ends_with?(png, @png_end)

    assert %{"structuredContent" => shot, "content" => [_text, image]} = context.agent_result
    assert %{"screenshot" => %{"width" => 390, "height" => 844}} = shot
    assert %{"type" => "image", "mimeType" => "image/png", "data" => data} = image
    assert Base.decode64!(data) == png
    context
  end

  step "if no complete PNG is present in the output, the capture fails with a clear error instead of returning an empty image",
       context do
    for {printed, why} <- [
          {"warnings", "there was no picture in the output"},
          {"cut short", "the picture was incomplete"}
        ],
        reduce: context do
      context ->
        hub_post("/fake/config", %{"screenshot" => printed})
        context = capture(context)

        assert %{status: 502, body: body} = context.user_shot
        assert body == "The device's screen could not be captured: #{why}."
        assert agent_error(context) =~ "could not be captured: #{why}"
        context
    end
  end

  step "the agent tools refuse to start because of a lock left by an older version", context do
    context = context |> preview() |> rpc("device.list", %{})
    assert {:ok, %{"hostStatus" => "ready"}} = context.reply
    lock = Path.join(HalC2.Devices.agent_state_dir(), "daemon.lock")
    File.mkdir_p!(Path.dirname(lock))
    File.write!(lock, "old")
    Map.put(context, :lock, lock)
  end

  step ~s(the user turns on "Allow agents to control devices"), context do
    asked = System.monotonic_time(:millisecond)
    context = rpc(context, "device.configure", %{"agentAccessEnabled" => true})
    Map.put(context, :answered_ms, System.monotonic_time(:millisecond) - asked)
  end

  step "the device status says why the agent tools did not start and where their state is",
       context do
    assert {:error, _, %{"_tag" => "DeviceHostUnavailableError", "reason" => reason}} =
             context.reply

    assert reason =~ "Agent tools did not start: "
    assert reason =~ "daemon.lock was written by agent-device 0.9.0."
    assert reason =~ "Their state is in #{HalC2.Devices.agent_state_dir()}."
    assert %{"hostStatusDetail" => ^reason} = HalC2.Devices.state()
    context
  end

  step "it says so without waiting 30 seconds for them to come up", context do
    assert context.answered_ms < 15_000
    context
  end

  step "the old lock is left in place for the user to repair", context do
    assert File.read!(context.lock) == "old"
    context
  end

  # The server crashed, as its MC would: the one in its place never started the daemon.
  step "a device daemon from an earlier MC is still running", context do
    context = preview(context)
    starts = Path.join(context.devices.bin, "hub-starts.log")

    context =
      context
      |> put_env("FAKE_HUB_STARTS", starts)
      |> write_settings(%{"enableAgentDeviceAccess" => true})
      |> agent_call("device_open", %{"deviceId" => "Pixel_9"})

    assert {"ok\n", 0} = drive(context)
    assert File.read!(starts) == "started\n"
    ended = Process.monitor(HalC2.Devices)
    Process.exit(Process.whereis(HalC2.Devices), :kill)
    assert_receive {:DOWN, ^ended, :process, _, _}, 5_000
    await_devices()

    Map.merge(context, %{
      held_agent: hold_open(agent_origin()),
      hub_starts: starts,
      installed: installs(context),
      agent_calls: agent_calls()
    })
  end

  step "that daemon is stopped", context do
    held = context.held_agent
    assert_receive {:tcp_closed, ^held}, 5_000
    refute File.exists?(HalC2.Devices.LeftDaemon.file(HalC2.Devices.agent_state_dir()))
    context
  end

  step "nothing is installed or started to stop it", context do
    assert installs(context) == context.installed
    assert File.read!(context.hub_starts) == "started\n"
    assert agent_calls() -- context.agent_calls == ["daemon stop"]
    context
  end

  # --- helpers ----------------------------------------------------------------------------

  # What `features/connections/device-hub.feature` has as its Background.
  defp preview(context) do
    context
    |> machine()
    |> write_settings(%{"enableDeviceSupport" => true})
    |> World.put_client("paired", Mc.connect_as(context.mc, Mc.pair()))
  end

  # The names of the devices the last listing answered with.
  defp listed(context) do
    assert {:ok, %{"devices" => devices}} = context.reply
    Enum.map(devices, & &1["name"])
  end

  # The booted Android device's screen, as the Device tab and as an agent ask for it.
  defp capture(context) do
    path = "#{base()}/vendor/serve-emu/api/screenshot?device=emulator-5580"

    context
    |> Map.put(:user_shot, http(context, "POST", "#{path}&token=#{HalC2.Web.token()}"))
    |> agent_call("device_screenshot", %{"deviceId" => "emulator-5580"})
  end

  # The supervisor's new device server answers.
  defp await_devices do
    if Process.whereis(HalC2.Devices), do: HalC2.Devices.state(), else: await_devices()
  end

  # The commands that started or stopped an agent-device daemon of this MC's home.
  defp agent_calls do
    [HalC2.Devices.agent_state_dir(), "calls.log"]
    |> Path.join()
    |> File.read!()
    |> String.split("\n", trim: true)
  end

  # Fake npm and the fake Android SDK; every variable is restored after the scenario.
  defp machine(context) do
    bin = Mc.tmp_dir(context.mc, "bin")
    sdk = Mc.tmp_dir(context.mc, "sdk")
    log = Path.join(bin, "calls.log")

    script(Path.join(bin, "npm"), """
    #!/bin/sh
    # npm install --prefix DIR ... NAME@VERSION: installs the fake of NAME.
    while [ $# -gt 0 ]; do
      case "$1" in
        --prefix) prefix=$2; shift ;;
        *@*) spec=$1 ;;
      esac
      shift
    done
    case "$spec" in
      expo-device-hub@*) entry=expo-device-hub/dist/server/cli.mjs; fake=fake_device_hub.mjs ;;
      agent-device@*) entry=agent-device/bin/agent-device.mjs; fake=fake_agent_device.mjs ;;
      *) echo "404 Not Found - $spec" >&2; exit 1 ;;
    esac
    echo "$spec" >> #{sh(bin)}/installs.log
    mkdir -p "$(dirname "$prefix/node_modules/$entry")"
    cp #{sh(@support)}"/$fake" "$prefix/node_modules/$entry"
    # The accessibility helper serve-sim bundles, unless the scenario's install lacks it.
    if [ "$fake" = fake_device_hub.mjs ] && [ -z "$FAKE_NPM_NO_AX_HELPER" ]; then
      ax="$prefix/node_modules/expo-device-hub/vendor/serve-sim/dist/simax"
      mkdir -p "$ax" && touch "$ax/serve-sim-ax-settings"
    fi
    """)

    script(Path.join([sdk, "platform-tools", "adb"]), """
    #!/bin/sh
    # adb -s SERIAL ...: light mode at font scale 1.15 with wifi on; keeps the
    # settings put since and the launched app. A file `adb-fails` fails every command.
    shift 2
    echo "adb $*" >> #{sh(log)}
    [ -f #{sh(bin)}/adb-fails ] && { echo "error: device offline" >&2; exit 1; }
    case "$*" in
      "shell cmd uimode night") echo "Night mode: no" ;;
      "shell wm size") cat #{sh(bin)}/wm-size 2>/dev/null ;;
      # No permission of an app that is not installed; the shop declares the older one of Photos.
      "shell pm "*" com.example.missing "* | "shell pm "*" com.example.shop "*READ_MEDIA_IMAGES)
        echo "Unknown permission for $4: $5" >&2; exit 255 ;;
      "shell settings put "*) echo "$6" > #{sh(bin)}/"adb-$4-$5" ;;
      "shell settings get "*)
        if [ -f #{sh(bin)}/"adb-$4-$5" ]; then cat #{sh(bin)}/"adb-$4-$5"
        else
          case "$5" in
            font_scale) echo 1.15 ;;
            animator_duration_scale) echo 1.0 ;;
            wifi_on) echo 1 ;;
            *) echo null ;;
          esac
        fi ;;
      "shell svc wifi enable") echo 1 > #{sh(bin)}/adb-global-wifi_on ;;
      "shell svc wifi disable") echo 0 > #{sh(bin)}/adb-global-wifi_on ;;
      "shell monkey -p "*) echo "$4" > #{sh(bin)}/foreground ;;
      "shell am force-stop "*)
        [ "$(cat #{sh(bin)}/foreground 2>/dev/null)" = "$4" ] && rm #{sh(bin)}/foreground ;;
      "shell dumpsys window")
        app=$(cat #{sh(bin)}/foreground 2>/dev/null || echo com.android.launcher)
        echo "  mCurrentFocus=Window{1a2b u0 $app/.MainActivity}" ;;
    esac
    exit 0
    """)

    File.mkdir_p!(Path.join(sdk, "emulator"))
    File.cp!(Path.join(@support, "fake_emulator.sh"), Path.join([sdk, "emulator", "emulator"]))
    avdmanager = Path.join([sdk, "cmdline-tools", "latest", "bin", "avdmanager"])
    File.mkdir_p!(Path.dirname(avdmanager))
    File.cp!(Path.join(@support, "fake_emulator.sh"), avdmanager)

    context
    |> Map.put(:devices, %{bin: bin, sdk: sdk, log: log})
    |> put_env("PATH", bin <> ":" <> System.get_env("PATH", ""))
    |> put_env("ANDROID_HOME", sdk)
    |> put_env("ANDROID_SDK_ROOT", nil)
    |> put_env("SERVE_EMU_FFMPEG", Path.join(@support, "fake_ffmpeg.sh"))
    |> put_env("FAKE_HUB_SIMULATORS", nil)
    |> put_env("FAKE_HUB_EMULATORS", nil)
    |> tap(fn _ ->
      ExUnit.Callbacks.on_exit(fn ->
        Application.delete_env(:hal_c2, :os_type)
        Application.delete_env(:hal_c2, :device_hub_answer_timeout)
        Application.delete_env(:hal_c2, :device_hub_upgrade_timeout)
        Application.delete_env(:hal_c2, :device_boot_timeout)
        Application.delete_env(:hal_c2, :runtime_dir_root)
      end)
    end)
  end

  # A Mac with Xcode: `xcrun simctl` keeps each simulator's ui settings in files.
  defp mac(context, simulators) do
    %{bin: bin, log: log} = context.devices
    Application.put_env(:hal_c2, :os_type, {:unix, :darwin})

    script(Path.join(bin, "xcrun"), """
    #!/bin/sh
    echo "xcrun $*" >> #{sh(log)}
    [ "$1" = simctl ] || exit 0
    # A file `fail-appearance` makes setting the appearance fail, saying why.
    if [ "$2 $4" = "ui appearance" ] && [ -n "$5" ] && [ -f #{sh(bin)}/fail-appearance ]; then
      echo "simctl: the simulator refused the appearance change" >&2
      exit 3
    fi
    case "$2" in
      ui)
        file=#{sh(bin)}/"$3-$4"
        if [ -n "$5" ]; then echo "$5" > "$file"
        elif [ -f "$file" ]; then cat "$file"
        else
          case "$4" in
            appearance) echo light ;;
            content_size) echo large ;;
            increase_contrast) echo disabled ;;
          esac
        fi ;;
      push) cat > #{sh(bin)}/push.json ;;
      # spawn UDID HELPER set KEY VALUE | status: the accessibility helper's settings.
      spawn)
        case "$5" in
          set) echo "$7" > #{sh(bin)}/"$3-ax-$6" ;;
          status)
            sep=
            printf '{'
            for file in #{sh(bin)}/"$3-ax-"*; do
              [ -f "$file" ] || continue
              printf '%s"%s":"%s"' "$sep" "${file##*-ax-}" "$(cat "$file")"
              sep=,
            done
            printf '}\n' ;;
        esac ;;
    esac
    exit 0
    """)

    put_env(context, "FAKE_HUB_SIMULATORS", JSON.encode!(simulators))
  end

  # A booted device of `platform`, as the hub lists it.
  defp booted(context, "iOS"), do: mac(context, [Map.put(@simulator, "booted", true)])

  defp booted(context, "Android") do
    emulator = %{
      "id" => "emulator-5580",
      "name" => "Pixel_9",
      "version" => "Android 15.0",
      "platform" => "android",
      "booted" => true
    }

    put_env(context, "FAKE_HUB_EMULATORS", JSON.encode!([emulator]))
  end

  # A phone on a cable beside the emulators, "R5CT20ABCDE".
  defp connected_phone(context) do
    phone = %{
      "id" => "R5CT20ABCDE",
      "name" => "Pixel 9",
      "version" => "Android 15.0",
      "platform" => "android",
      "booted" => true,
      "physical" => true
    }

    put_env(context, "FAKE_HUB_EMULATORS", JSON.encode!([phone]))
  end

  defp found(command), do: System.find_executable(command) || flunk("no #{command} on PATH")

  defp script(path, content) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
    File.chmod!(path, 0o755)
  end

  defp put_env(context, name, value) do
    previous = System.get_env(name)
    ExUnit.Callbacks.on_exit(fn -> restore_env(name, previous) end)
    restore_env(name, value)
    context
  end

  defp restore_env(name, nil), do: System.delete_env(name)
  defp restore_env(name, value), do: System.put_env(name, value)

  # The device switches are the Devices plugin's settings now: a change the
  # steps name by its old top-level key lands under
  # `plugins.devices.settings` (written as the host, as `device.configure`
  # writes them), and the old key leaves the document. A project's override
  # keeps its `enableAgentDeviceAccess` key.
  defp write_settings(context, changes) do
    Mc.ensure(HalC2.Settings)
    {settings, version} = HalC2.Settings.get()

    own =
      %{
        "enabled" => changes["enableDeviceSupport"],
        "agentAccessEnabled" => changes["enableAgentDeviceAccess"]
      }
      |> Map.reject(fn {_, value} -> not is_boolean(value) end)

    settings =
      settings
      |> Map.merge(Map.drop(changes, ["enableDeviceSupport", "enableAgentDeviceAccess"]), fn
        "projectSettingsOverrides", old, new -> Map.merge(old || %{}, new)
        _, _, new -> new
      end)
      |> Map.drop(["enableDeviceSupport", "enableAgentDeviceAccess"])

    settings =
      if own == %{} do
        settings
      else
        plugin = get_in(settings, ["plugins", "devices"]) || %{}

        Map.put(
          settings,
          "plugins",
          Map.put(
            settings["plugins"] || %{},
            "devices",
            Map.put(plugin, "settings", Map.merge(plugin["settings"] || %{}, own))
          )
        )
      end

    {:ok, _} = HalC2.Settings.put(settings, version, :host)
    context
  end

  # The SSH hosts in the settings, as `{id, label}`.
  defp device_hosts(context, hosts) do
    hosts =
      for {id, label} <- hosts, do: %{"id" => id, "label" => label, "target" => "me@#{id}"}

    write_settings(context, %{"deviceHosts" => hosts})
  end

  defp devices do
    Mc.ensure(HalC2.Settings)
    Mc.ensure(HalC2.Devices)
  end

  # An RPC on the paired client; installing and booting take longer than most calls.
  defp rpc(context, method, payload) do
    devices()
    id = System.unique_integer([:positive])

    client =
      Mc.rpc(World.client(context, "paired"), context.mc.environment, id, method, payload)

    {frame, client} = Mc.await(client, Mc.reply?(id), 15_000)

    reply =
      case frame do
        %{"t" => "rpc.result", "result" => result} -> {:ok, result}
        %{"t" => "rpc.error", "error" => error} -> {:error, error, frame["detail"]}
      end

    context |> World.put_client("paired", client) |> Map.put(:reply, reply)
  end

  defp open(context, thread, id, platform) do
    context =
      rpc(context, "device.open", %{
        "threadId" => thread,
        "deviceId" => id,
        "platform" => platform
      })

    assert {:ok, %{"deviceId" => ^id}} = context.reply
    context
  end

  # The host commands the fakes ran, one per line.
  defp calls(context) do
    case File.read(context.devices.log) do
      {:ok, text} -> text
      {:error, :enoent} -> ""
    end
  end

  defp sessions(thread),
    do: Enum.filter(HalC2.Devices.state()["sessions"], &(&1["threadId"] == thread))

  defp device(id), do: Enum.find(HalC2.Devices.state()["devices"], &(&1["id"] == id))

  defp hub_simulator(id) do
    {:ok, 200, body} = hub_get("/api/devices")
    Enum.find(JSON.decode!(body)["simulators"], &(&1["id"] == id))
  end

  defp hub_get(origin \\ HalC2.Devices.hub_origin(), path) do
    request = {String.to_charlist(origin <> path), []}

    case :httpc.request(:get, request, [timeout: 5_000], body_format: :binary) do
      {:ok, {{_, status, _}, _, body}} -> {:ok, status, body}
      error -> error
    end
  end

  defp base, do: HalC2.Devices.hub_base_path()

  # A session with only `scopes`, and a WebSocket ticket for it.
  defp ticket(scopes) do
    {:ok, %{"credential" => credential}} =
      HalC2.Auth.create_pairing_link(%{"label" => "Viewer", "scopes" => scopes})

    {:ok, access, _, ^scopes} = HalC2.Auth.exchange(credential, %{"label" => "Viewer"})
    {:ok, ticket, _} = HalC2.Auth.issue_ticket(access)
    ticket
  end

  # One request to the MC's HTTP port. A response that never ends is read until
  # `until` holds, then the client hangs up (`closed: true`).
  defp http(context, method, path, opts \\ []) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", context.mc.port, mode: :passive)
    {:ok, conn, ref} = Mint.HTTP.request(conn, method, path, opts[:headers] || [], opts[:body])
    response = %{status: nil, headers: [], body: "", chunks: 0, closed: false}
    read(conn, ref, response, opts[:until])
  end

  defp read(conn, ref, response, until) do
    {:ok, conn, parts} = Mint.HTTP.recv(conn, 0, 10_000)

    {response, done} =
      Enum.reduce(parts, {response, false}, fn
        {:status, ^ref, status}, {r, d} -> {%{r | status: status}, d}
        {:headers, ^ref, headers}, {r, d} -> {%{r | headers: headers}, d}
        {:data, ^ref, data}, {r, d} -> {%{r | body: r.body <> data, chunks: r.chunks + 1}, d}
        {:done, ^ref}, {r, _} -> {r, true}
        _, acc -> acc
      end)

    cond do
      done ->
        Mint.HTTP.close(conn)
        response

      until && response.status == 200 && until.(response) ->
        Mint.HTTP.close(conn)
        %{response | closed: true}

      true ->
        read(conn, ref, response, until)
    end
  end

  defp frames(%{body: body}), do: length(String.split(body, "--frame")) - 1

  defp agent_call(context, name, args) do
    thread = context[:agent_thread] || @agent_thread
    {result, context} = tool(context, name, args, thread)
    Map.put(context, :agent_result, result)
  end

  defp tool(context, name, arguments, thread) do
    devices()
    Mc.ensure(HalC2.Mcp)
    %{authorization: auth} = HalC2.Mcp.server(thread, "codex")

    body =
      JSON.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{"name" => name, "arguments" => arguments}
      })

    {200, %{"result" => result}} = HalC2.Mcp.handle(auth, body)
    {result, context}
  end

  defp agent_opens(context, name) do
    context = agent_call(context, "device_list", %{})
    listed = context.agent_result["structuredContent"]["devices"]
    assert %{"id" => id} = Enum.find(listed, &(&1["name"] == name))
    context = agent_call(context, "device_open", %{"deviceId" => id})
    assert %{"structuredContent" => %{"agentDevice" => _}} = context.agent_result
    context
  end

  # Runs the command `device_open` gave the agent, which holds the device for its session.
  defp drive(context) do
    %{"command" => command, "targetArgs" => args} =
      context.agent_result["structuredContent"]["agentDevice"]

    System.cmd(command, ["snapshot" | args], stderr_to_stdout: true)
  end

  # The arguments of that command from `--config` on.
  defp agent_config(context) do
    args = context.agent_result["structuredContent"]["agentDevice"]["targetArgs"]
    Enum.drop_while(args, &(&1 != "--config"))
  end

  # The packages the MC installed, one per line.
  defp installs(context), do: File.read!(Path.join(context.devices.bin, "installs.log"))

  # A connection to a fake, which tells this process with `:tcp_closed` that the fake ended.
  defp hold_open(origin) do
    %URI{port: port} = URI.parse(origin)
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: true])
    socket
  end

  # Where the fake agent-device daemon listens.
  defp agent_origin do
    file = Path.join([HalC2.Paths.data_dir(), "device", "agent-device", "daemon.json"])
    "http://127.0.0.1:#{file |> File.read!() |> JSON.decode!() |> Map.fetch!("httpPort")}"
  end

  defp agent_json(path) do
    {:ok, {{_, 200, _}, _, body}} =
      :httpc.request(:get, {String.to_charlist(agent_origin() <> path), []}, [timeout: 5_000],
        body_format: :binary
      )

    JSON.decode!(body)
  end

  defp agent_post(path, value) do
    request =
      {String.to_charlist(agent_origin() <> path), [], ~c"application/json", JSON.encode!(value)}

    {:ok, {{_, 200, _}, _, _}} = :httpc.request(:post, request, [timeout: 5_000], [])
  end

  defp agent_error(context) do
    assert %{"isError" => true, "content" => [%{"text" => text}]} = context.agent_result
    %{"message" => message} = JSON.decode!(text)
    message
  end

  # The Android SDK's emulator lists `names` as its AVDs.
  defp avds(context, names) do
    script(Path.join([context.devices.sdk, "emulator", "emulator"]), """
    #!/bin/sh
    [ "$1" = "-list-avds" ] && printf '%s\\n' #{Enum.map_join(names, " ", &sh/1)}
    exit 0
    """)
  end

  defp android_platform(context) do
    assert {:ok, %{"hosts" => hosts}} = context.reply
    %{"platforms" => platforms} = Enum.find(hosts, &(&1["id"] == "local"))
    Enum.find(platforms, &(&1["platform"] == "android"))
  end

  # A device.action on a booted device of `platform`.
  defp action(context, platform, input) do
    context = booted(context, platform)
    id = if platform == "iOS", do: "SIM-1", else: "emulator-5580"
    input = Map.put(input, "deviceId", id)

    context
    |> Map.merge(%{action: input, platform: String.downcase(platform)})
    |> rpc("device.action", input)
  end

  # Turns both tablets.
  defp orient(context, orientation) do
    for id <- ["emulator-5580", "R5CT20ABCDE"], reduce: context do
      context ->
        input = %{"deviceId" => id, "type" => "setOrientation", "value" => orientation}
        context = rpc(context, "device.action", input)
        assert {:ok, %{"deviceId" => ^id}} = context.reply
        context
    end
  end

  # Each tablet's screen after its last turn. Android counts quarter turns from the natural
  # 2560x1600, and an odd number of them swaps the sides.
  defp tablet_screens(context) do
    calls = calls(context)
    quarters = %{"0:9.81:0" => 0, "9.81:0:0" => 1, "0:-9.81:0" => 2, "-9.81:0:0" => 3}
    [_, gravity] = List.last(Regex.scan(~r/^adb emu sensor set acceleration (\S+)$/m, calls))

    [_, locked] =
      List.last(Regex.scan(~r/^adb shell cmd window user-rotation lock (\d)$/m, calls))

    for turns <- [quarters[gravity], String.to_integer(locked)],
        do: if(rem(turns, 2) == 1, do: {1600, 2560}, else: {2560, 1600})
  end

  # The accessibility helper serve-sim bundles, run on SIM-1.
  defp ax(args), do: ~r"^xcrun simctl spawn SIM-1 \S+/serve-sim-ax-settings #{args}$"

  defp adb_get(key), do: ~r"^adb shell settings get #{key}$"

  # `command` ran, then a read of the device after it.
  defp assert_read_after(context, command, read) do
    calls = context |> calls() |> String.split("\n", trim: true)
    ran = Enum.find_index(calls, &(&1 =~ command))
    assert ran, "#{inspect(command)} never ran: #{inspect(calls)}"

    assert Enum.any?(Enum.drop(calls, ran + 1), &(&1 =~ read)),
           "no read after #{inspect(command)}"
  end

  defp pushed(context),
    do: context.devices.bin |> Path.join("push.json") |> File.read!() |> JSON.decode!()

  defp hub_json(path) do
    {:ok, 200, body} = hub_get(path)
    JSON.decode!(body)
  end

  # Makes the running hub exit; answers when it went and the origin it had.
  defp hub_exit do
    origin = HalC2.Devices.hub_origin()

    {:ok, {{_, 200, _}, _, _}} =
      :httpc.request(
        :post,
        {String.to_charlist(origin <> "/fake/exit"), [], ~c"text/plain", ""},
        [timeout: 5_000],
        []
      )

    {System.monotonic_time(:millisecond), origin}
  end

  # Clients see the hub stopped, saying when it restarts, and then a new hub ready no sooner.
  defp assert_restart(context, {exited, origin}, wait, says) do
    stopped = "The device hub stopped. Restarting it in #{says}."
    watcher = World.client(context, "watcher")

    {_, watcher} =
      Mc.await(watcher, &(&1["t"] == "devices" and &1["state"]["hostStatusDetail"] == stopped))

    {_, watcher} =
      Mc.await(
        watcher,
        &(&1["t"] == "devices" and &1["state"]["hostStatus"] == "ready"),
        wait + 15_000
      )

    assert System.monotonic_time(:millisecond) - exited >= wait
    assert HalC2.Devices.hub_origin() not in [nil, origin]
    World.put_client(context, "watcher", watcher)
  end

  defp hub_post(path, value) do
    request =
      {String.to_charlist(HalC2.Devices.hub_origin() <> path), [], ~c"application/json",
       JSON.encode!(value)}

    {:ok, {{_, 200, _}, _, _}} =
      :httpc.request(:post, request, [timeout: 5_000], body_format: :binary)
  end

  # What reached the hub, optionally only the requests whose URL starts with `prefix`.
  defp hub_requests(prefix \\ "") do
    "/fake/requests" |> hub_json() |> Enum.filter(&String.starts_with?(&1["url"], prefix))
  end

  # A stream through the MC that stays open: read until the first frame, then hand
  # back the connection so a later step can read it to its end.
  defp stream_open(context, path) do
    url = base() <> path <> "?token=#{HalC2.Web.token()}"
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", context.mc.port, mode: :passive)
    {:ok, conn, ref} = Mint.HTTP.request(conn, "GET", url, [], nil)
    stream_read(%{conn: conn, ref: ref, status: nil, body: "", done: false}, &(frames(&1) >= 1))
  end

  defp stream_finish(stream) do
    stream = stream_read(stream, fn _ -> false end)
    Mint.HTTP.close(stream.conn)
    %{status: stream.status, closed: not stream.done}
  end

  defp stream_read(%{done: true} = stream, _), do: stream

  defp stream_read(stream, until) do
    if stream.status == 200 and until.(stream) do
      stream
    else
      {:ok, conn, parts} = Mint.HTTP.recv(stream.conn, 0, 10_000)
      ref = stream.ref

      stream =
        Enum.reduce(parts, %{stream | conn: conn}, fn
          {:status, ^ref, status}, s -> %{s | status: status}
          {:data, ^ref, data}, s -> %{s | body: s.body <> data}
          {:done, ^ref}, s -> %{s | done: true}
          _, s -> s
        end)

      stream_read(stream, until)
    end
  end

  # A WebSocket through the MC: its status, and the body of a refusal or the hub's
  # greeting. `greeting: false` returns as soon as the MC upgrades, for a socket the
  # hub never answers.
  defp ws_open(context, path, opts \\ []) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", context.mc.port, mode: :passive)
    {:ok, conn, ref} = Mint.WebSocket.upgrade(:ws, conn, path, [])
    ws = %{conn: conn, ref: ref, status: nil, headers: [], body: "", frames: [], closed: false}
    ws = ws_upgrade(ws)

    if ws.status == 101 and Keyword.get(opts, :greeting, true),
      do: ws_greeting(ws),
      else: ws
  end

  defp ws_upgrade(ws) do
    {:ok, conn, parts} = Mint.HTTP.recv(ws.conn, 0, 10_000)
    ref = ws.ref

    {ws, done} =
      Enum.reduce(parts, {%{ws | conn: conn}, false}, fn
        {:status, ^ref, status}, {w, d} -> {%{w | status: status}, d}
        {:headers, ^ref, headers}, {w, d} -> {%{w | headers: headers}, d}
        {:data, ^ref, data}, {w, d} -> {%{w | body: w.body <> data}, d}
        {:done, ^ref}, {w, _} -> {w, true}
        _, acc -> acc
      end)

    cond do
      not done and not (ws.status == 101 and ws.headers != []) -> ws_upgrade(ws)
      ws.status != 101 -> ws
      true -> ws_new(ws)
    end
  end

  # The hub's first frame can arrive in the same packet as the upgrade response.
  defp ws_new(ws) do
    {:ok, conn, websocket} = Mint.WebSocket.new(ws.conn, ws.ref, ws.status, ws.headers)
    {:ok, websocket, frames} = Mint.WebSocket.decode(websocket, ws.body)
    %{ws | conn: conn, body: ""} |> Map.put(:websocket, websocket) |> ws_frames(frames)
  end

  defp ws_greeting(%{frames: [_ | _]} = ws), do: ws

  defp ws_greeting(ws) do
    {:frames, _, ws} = ws_recv(ws, 10_000)
    ws_greeting(ws)
  end

  defp ws_frames(ws, frames) do
    closed = Enum.any?(frames, &match?({:close, _, _}, &1))
    texts = for {:text, text} <- frames, do: JSON.decode!(text)
    %{ws | frames: ws.frames ++ texts, closed: ws.closed or closed}
  end

  defp ws_recv(ws, timeout) do
    case Mint.WebSocket.recv(ws.conn, 0, timeout) do
      {:ok, conn, parts} ->
        {websocket, frames} =
          Enum.reduce(parts, {ws.websocket, []}, fn
            {:data, _, data}, {websocket, acc} ->
              {:ok, websocket, frames} = Mint.WebSocket.decode(websocket, data)
              {websocket, acc ++ frames}

            _, acc ->
              acc
          end)

        {:frames, frames, ws_frames(%{ws | conn: conn, websocket: websocket}, frames)}

      {:error, conn, %Mint.TransportError{reason: :timeout}, _} ->
        {:timeout, %{ws | conn: conn}}

      {:error, conn, _, _} ->
        {:frames, [], %{ws | conn: conn, closed: true}}
    end
  end

  defp ws_send(ws, frame) do
    {:ok, websocket, data} = Mint.WebSocket.encode(ws.websocket, frame)
    {:ok, conn} = Mint.WebSocket.stream_request_body(ws.conn, ws.ref, data)
    %{ws | conn: conn, websocket: websocket}
  end

  defp ws_close(ws), do: Mint.HTTP.close(ws.conn)

  # Whether the MC ended the socket: a close frame, or the connection gone.
  defp ws_closed?(%{closed: true}), do: true

  defp ws_closed?(ws) do
    case ws_recv(ws, 5_000) do
      {:timeout, _} -> false
      {:frames, _, ws} -> ws_closed?(ws)
    end
  end
end
