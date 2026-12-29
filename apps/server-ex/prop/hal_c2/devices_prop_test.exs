defmodule HalC2.DevicesPropTest do
  @moduledoc """
  `HalC2.Devices`, the device hub's lifecycle, against a model of whether support is on,
  whether a hub runs, and how long the last restart waited. Commands turn support on and
  off, refresh devices (which starts the hub) with parts of the listing failing, make the hub exit as a crash would, make it
  keep exiting as it starts (before or just after it answers that it is ready) for a while, refresh while a restart waits, and turn
  support off under an open whose boot never answers. The
  hub is `test/support/fake_device_hub.mjs` behind a fake npm, with an Android SDK whose
  only AVD's boot hangs.

  An exit is followed by a restart that clients see: the hub stopped, saying when it comes
  back, then a new hub ready. Real time decides whether the hub ran long enough to start
  over at the short wait, so the model allows that or the doubled wait, and the plain
  property below pins `HalC2.Devices.HubRestarts` itself.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Devices
  alias HalC2.Devices.HubRestarts

  @moduletag timeout: :infinity

  @support Path.expand("../../test/support", __DIR__)
  # Restarts wait 5 ms at first and at most 150 ms; a hub that ran 300 ms starts over.
  @base 5
  @off "Device support was turned off while the device was opening."

  property "the hub restarts after it exits and stops with device support",
    numtests: HalC2.Prop.numtests(25),
    max_size: 12 do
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

  # Each exit's wait, given when the hub started and exited: the short wait first and
  # after a run of a minute, otherwise double the last one, never past 30 times it.
  property "restart waits double while the hub keeps exiting and start over after a minute",
    numtests: HalC2.Prop.numtests(300) do
    forall {base, uptimes} <- {range(1, 2_000), list(range(0, 130_000))} do
      window = div(60_000 * base, 1_000)

      {_, _, _, ok} =
        Enum.reduce(uptimes, {HubRestarts.new(base), nil, 0, true}, fn uptime,
                                                                       {restarts, last, now, ok} ->
          restarts = HubRestarts.started(restarts, now)
          {delay, restarts} = HubRestarts.exited(restarts, now + uptime)

          expected =
            if last == nil or uptime >= window, do: base, else: min(last * 2, base * 30)

          {restarts, delay, now + uptime + delay, ok and delay == expected}
        end)

      ok
    end
  end

  defp setup do
    home = HalC2.Prop.scratch_home("devices")
    bin = Path.join(home, "bin")
    sdk = Path.join(home, "sdk")

    script(Path.join(bin, "npm"), """
    #!/bin/sh
    while [ $# -gt 0 ]; do
      case "$1" in
        --prefix) prefix=$2; shift ;;
        expo-device-hub@*) entry=expo-device-hub/dist/server/cli.mjs ;;
      esac
      shift
    done
    [ -n "$entry" ] || exit 1
    mkdir -p "$(dirname "$prefix/node_modules/$entry")"
    cp "#{@support}/fake_device_hub.mjs" "$prefix/node_modules/$entry"
    """)

    script(Path.join([sdk, "platform-tools", "adb"]), "#!/bin/sh\nexit 0\n")

    script(
      Path.join([sdk, "cmdline-tools", "latest", "bin", "avdmanager"]),
      "#!/bin/sh\nexit 0\n"
    )

    script(Path.join([sdk, "emulator", "emulator"]), """
    #!/bin/sh
    [ "$1" = "-list-avds" ] || exit 0
    [ -z "$FAKE_AVDS_FAIL" ] || exit 1
    echo Hang
    """)

    env =
      for {name, value} <- [
            {"PATH", bin <> ":" <> System.get_env("PATH", "")},
            {"ANDROID_HOME", sdk},
            {"ANDROID_SDK_ROOT", nil},
            {"SERVE_EMU_FFMPEG", Path.join(@support, "fake_ffmpeg.sh")},
            {"FAKE_HUB_SIMULATORS", nil},
            {"FAKE_HUB_EMULATORS", nil},
            {"FAKE_HUB_EXIT_AT_START", nil},
            {"FAKE_AVDS_FAIL", nil}
          ] do
        previous = System.get_env(name)
        put_env(name, value)
        {name, previous}
      end

    Application.put_env(:hal_c2, :os_type, {:unix, :linux})
    Application.put_env(:hal_c2, :device_hub_restart_base, @base)
    HalC2.Prop.start_services([HalC2.Settings, Devices])
    {:ok, _} = Devices.subscribe(self())
    env
  end

  defp teardown(env) do
    HalC2.Prop.stop_services()
    for {name, value} <- env, do: put_env(name, value)
    Application.delete_env(:hal_c2, :os_type)
    Application.delete_env(:hal_c2, :device_hub_restart_base)
    flush()
  end

  defp script(path, content) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
    File.chmod!(path, 0o755)
  end

  defp put_env(name, nil), do: System.delete_env(name)
  defp put_env(name, value), do: System.put_env(name, value)

  defp flush do
    receive do
      {:hal_c2_devices, _, _} -> flush()
    after
      0 -> :ok
    end
  end

  # --- model ------------------------------------------------------------------

  # enabled: device support is on. hub: the origin of the hub the model knows runs, or
  # nil. delay: the last restart's wait, nil before any. known: a listing named the virtual
  # device since support was last turned on.
  def initial_state, do: %{enabled: false, hub: nil, delay: nil, known: false}

  # A listing that fails after one that named the device is what keeps it, so that comes often.
  def command(state) do
    frequency(
      [
        {2, {:call, __MODULE__, :enable, []}},
        {1, {:call, __MODULE__, :disable, []}},
        {3, {:call, __MODULE__, :refresh, [boolean()]}}
      ] ++
        if(state.known, do: [{12, {:call, __MODULE__, :refresh, [false]}}], else: []) ++
        if state.hub do
          [
            {8, {:call, __MODULE__, :crash, []}},
            {3, {:call, __MODULE__, :crash_while_starting, [oneof(["listen", "ready"])]}},
            {4, {:call, __MODULE__, :crash_then_refresh, []}},
            {2, {:call, __MODULE__, :disable_while_opening, []}},
            {2, {:call, __MODULE__, :refresh_without_hub, []}}
          ]
        else
          []
        end
    )
  end

  def precondition(state, {:call, _, command, _})
      when command in [
             :crash,
             :crash_while_starting,
             :crash_then_refresh,
             :disable_while_opening,
             :refresh_without_hub
           ],
      do: state.hub != nil

  def precondition(_state, _call), do: true

  # A wait is the short one or double the last; the model takes whichever it was.
  def next_state(state, result, {:call, _, :crash, _}),
    do: %{
      state
      | hub: {:call, __MODULE__, :origin, [result]},
        delay: {:call, __MODULE__, :wait_of, [result]}
    }

  def next_state(state, result, {:call, _, :crash_while_starting, _}),
    do: %{
      state
      | hub: {:call, __MODULE__, :origin, [result]},
        delay: {:call, __MODULE__, :last_wait, [result]}
    }

  def next_state(state, result, {:call, _, :crash_then_refresh, _}),
    do: %{
      state
      | hub: {:call, __MODULE__, :origin, [result]},
        delay: {:call, __MODULE__, :wait_of, [result]},
        known: true
    }

  def next_state(state, _result, {:call, _, :refresh_without_hub, _}), do: %{state | known: true}

  def next_state(state, _result, {:call, _, :enable, _}), do: %{state | enabled: true}

  def next_state(state, _result, {:call, _, command, _})
      when command in [:disable, :disable_while_opening],
      do: %{state | enabled: false, hub: nil, known: false}

  def next_state(%{enabled: true} = state, result, {:call, _, :refresh, [avds?]}),
    do: %{
      state
      | hub: {:call, __MODULE__, :origin, [result]},
        known: state.known or avds?
    }

  def next_state(state, _result, _call), do: state

  # A failed listing of the virtual devices is a warning for as long as it fails, and the
  # ones listed before stay listed.
  def postcondition(state, {:call, _, :refresh, [avds?]}, {reply, origin}) do
    if state.enabled,
      do:
        match?({:ok, %{"hostStatus" => "ready"}}, reply) and origin != nil and
          state.hub in [nil, origin] and
          listed?(elem(reply, 1)) == (avds? or state.known) and
          warned?(elem(reply, 1), "Android virtual devices") != avds? and
          incomplete(elem(reply, 1)) == if(avds?, do: nil, else: ["android"]),
      else: match?({:ok, %{"hostStatus" => "disabled", "devices" => []}}, reply) and origin == nil
  end

  def postcondition(state, {:call, _, :crash, _}, {delay, origin}),
    do: allowed?(state, delay) and origin not in [nil, state.hub]

  # Every exit, the ones before the hub was ready too, is followed by a restart whose wait
  # follows from the one before.
  def postcondition(state, {:call, _, :crash_while_starting, _}, {waits, origin}) do
    {ok, _} =
      Enum.reduce(waits, {true, state}, fn wait, {ok, state} ->
        {ok and allowed?(state, wait), %{state | delay: wait}}
      end)

    ok and length(waits) >= 2 and origin not in [nil, state.hub]
  end

  def postcondition(state, {:call, _, :crash_then_refresh, _}, {delay, reply, origin}),
    do:
      allowed?(state, delay) and origin not in [nil, state.hub] and
        match?({:ok, %{"hostStatus" => "ready"}}, reply)

  # The hub's part fails and the SDK's answers, so the device is listed either way.
  def postcondition(state, {:call, _, :refresh_without_hub, _}, {{:ok, view}, origin}),
    do:
      view["hostStatus"] == "ready" and origin == state.hub and listed?(view) and
        warned?(view, "HTTP 500") and incomplete(view) == ["android"]

  def postcondition(_state, {:call, _, :disable_while_opening, _}, {reply, origin}),
    do:
      match?({:error, %{"_tag" => "DeviceHostUnavailableError", "reason" => @off}}, reply) and
        origin == nil

  def postcondition(_state, {:call, _, :disable, _}, origin), do: origin == nil
  def postcondition(_state, {:call, _, :enable, _}, _), do: true

  defp allowed?(state, delay),
    do: delay == @base or (state.delay != nil and delay == min(state.delay * 2, @base * 30))

  # --- commands ---------------------------------------------------------------

  # The hub origin a command's result ends with, and the wait a crash's begins with.
  def origin(result), do: elem(result, tuple_size(result) - 1)
  def wait_of(result), do: elem(result, 0)
  def last_wait({waits, _origin}), do: List.last(waits)

  def enable, do: write(true)

  def disable do
    write(false)
    Devices.hub_origin()
  end

  # `avds?` is whether the Android virtual devices can be listed this time.
  def refresh(avds?) do
    put_env("FAKE_AVDS_FAIL", if(avds?, do: nil, else: "1"))
    reply = Devices.list(%{})
    {reply, Devices.hub_origin()}
  after
    put_env("FAKE_AVDS_FAIL", nil)
  end

  defp listed?(view), do: Enum.any?(view["devices"], &(&1["name"] == "Hang"))
  defp warned?(view, cause), do: (view["hostStatusDetail"] || "") =~ cause
  defp incomplete(view), do: view["hostStatuses"]["local"]["incompletePlatforms"]

  # The hub answers its list with an error this time.
  def refresh_without_hub do
    configure_hub(%{"list" => "fails"})
    reply = Devices.list(%{})
    configure_hub(%{"list" => nil})
    {reply, Devices.hub_origin()}
  end

  # The hub exits; clients see it stopped with the wait, then a new hub ready.
  def crash do
    delay = exit_hub()
    await(&(&1["hostStatus"] == "ready"))
    {delay, Devices.hub_origin()}
  end

  # The hub exits, and its restarts exit as they start (before they listen, or once they
  # answered /readyz) until one does not; then the hub comes back.
  def crash_while_starting(moment) do
    System.put_env("FAKE_HUB_EXIT_AT_START", moment)
    first = exit_hub()
    second = next_wait()
    System.delete_env("FAKE_HUB_EXIT_AT_START")
    waits = [first, second | waits_until_ready()]
    {waits, Devices.hub_origin()}
  end

  # A refresh while the restart waits starts the hub at once; the restart then finds it
  # running and leaves it.
  def crash_then_refresh do
    delay = exit_hub()
    reply = Devices.list(%{})
    {delay, reply, Devices.hub_origin()}
  end

  def disable_while_opening do
    flush()

    task =
      Task.async(fn ->
        Devices.open(%{"threadId" => "t1", "deviceId" => "Hang", "platform" => "android"})
      end)

    await(&Enum.any?(&1["bootingDevices"], fn device -> device["id"] == "Hang" end))
    write(false)
    reply = Task.await(task, 30_000)
    {reply, Devices.hub_origin()}
  end

  defp exit_hub do
    flush()
    post_hub("/fake/exit", "")
    next_wait()
  end

  defp configure_hub(config), do: post_hub("/fake/config", JSON.encode!(config))

  defp post_hub(path, body) do
    request = {String.to_charlist(Devices.hub_origin() <> path), [], ~c"application/json", body}
    {:ok, {{_, 200, _}, _, _}} = :httpc.request(:post, request, [timeout: 5_000], [])
  end

  defp next_wait do
    view = await(&(&1["hostStatus"] == "failed"))
    wait(view) || raise "the hub failed without a restart: #{inspect(view["hostStatuses"])}"
  end

  # The waits of restarts that still exited, until a hub is ready that stays up: one that
  # answered /readyz before exiting is ready for a moment.
  defp waits_until_ready do
    view = await(&(&1["hostStatus"] in ["failed", "ready"]))

    cond do
      view["hostStatus"] == "failed" -> [wait(view) | waits_until_ready()]
      stays_up?(Devices.hub_origin()) -> []
      true -> waits_until_ready()
    end
  end

  defp stays_up?(nil), do: false

  defp stays_up?(origin) do
    request = {String.to_charlist(origin <> "/fake/env"), []}

    case :httpc.request(:get, request, [timeout: 5_000], body_format: :binary) do
      {:ok, {{_, 200, _}, _, body}} -> JSON.decode!(body)["FAKE_HUB_EXIT_AT_START"] == nil
      _ -> false
    end
  end

  defp wait(view) do
    case Regex.run(~r/Restarting it in (\d+) ms\.$/, view["hostStatuses"]["local"]["detail"]) do
      [_, ms] -> String.to_integer(ms)
      nil -> nil
    end
  end

  defp write(enabled) do
    {settings, version} = HalC2.Settings.get()
    {:ok, _} = HalC2.Settings.put(Map.put(settings, "enableDeviceSupport", enabled), version)
    # The settings reach the hub's server as a message; a call after it orders the two.
    _ = Devices.state()
    :ok
  end

  defp await(match) do
    receive do
      {:hal_c2_devices, _, view} -> if match.(view), do: view, else: await(match)
    after
      30_000 -> raise "no devices state matched"
    end
  end

  # Agent access (`HalC2.Devices.agent_access?/1`) over a resolved settings
  # document: a plugin recorded off refuses whatever else the document says;
  # a boolean top-level value (a project's resolved override, or the old key
  # before the migration) decides; otherwise the plugin's own setting does,
  # and anything that is not exactly true is off.
  property "agent access is the override's, else the plugin setting's, and never the plugin off's",
    numtests: HalC2.Prop.numtests(300) do
    forall {plugin_on, top, own} <-
             {oneof([true, false, nil]), oneof([true, false, nil, "yes"]),
              oneof([true, false, nil, 1])} do
      plugin =
        %{"settings" => if(own == nil, do: %{}, else: %{"agentAccessEnabled" => own})}
        |> then(fn p -> if plugin_on == nil, do: p, else: Map.put(p, "enabled", plugin_on) end)

      settings =
        %{"plugins" => %{"devices" => plugin}}
        |> then(fn s ->
          if top == nil, do: s, else: Map.put(s, "enableAgentDeviceAccess", top)
        end)

      expected =
        cond do
          plugin_on == false -> false
          is_boolean(top) -> top
          true -> own == true
        end

      Devices.agent_access?(settings) == expected
    end
  end
end
