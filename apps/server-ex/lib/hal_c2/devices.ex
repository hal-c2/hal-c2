defmodule HalC2.Devices do
  @moduledoc """
  iOS Simulators and Android Emulators on this MC's machine (`device.*` RPCs and
  the `devices` shape).

  Discovery, boot and streaming go through expo-device-hub, which the MC installs
  on first use under `<home>/tools` and runs with the system Node on a loopback
  port; clients reach it through `HalC2.Devices.Proxy`. Agents drive devices with the
  agent-device CLI (`HalC2.Mcp.Devices`), whose daemon starts once the user grants
  agents access. Nothing is installed or started until device support is enabled.

  The MC keeps which thread has which device open, so the Device panel and the
  agent tools agree. Watchers get `{:hal_c2_devices, mc, DeviceServiceState}` on every
  change. Every machine is its own host: SSH device hosts in settings
  are reported unavailable, since in a cluster a remote machine runs its own MC.
  The devices of the user's Simlock pools are `HalC2.Devices.Simlock`'s, which hands this
  server what to list; everything here about a device is about one of this machine unless
  its host is a pool.
  Long work (installs, boots, hub requests) runs in the caller; the server only
  keeps the state and starts the helper processes.

  An agent that drives a device holds it in an agent-device session, and agent-device
  refuses the device to every other session until that one ends. Closing a device, or
  ending its thread (`release_thread/2`), ends the session first: only then does the
  device leave the thread, so a device that could not be released can be closed again.
  """

  # Long enough to stop agent-device, whose command may take ten seconds.
  use GenServer, shutdown: 15_000

  require Logger

  alias HalC2.Devices.Actions
  alias HalC2.Devices.HubRestarts
  alias HalC2.Devices.LeftDaemon
  alias HalC2.Devices.Listing
  alias HalC2.Devices.Png
  alias HalC2.Devices.Simlock
  alias HalC2.Devices.ToolVersions
  alias HalC2.OneLine

  @local "local"
  @tools %{
    "hub" => %{name: "expo-device-hub", version: "0.10.1", entry: ~w(dist server cli.mjs)},
    "agent" => %{name: "agent-device", version: "0.21.12", entry: ~w(bin agent-device.mjs)}
  }
  @hub_ready_timeout 30_000
  @off_while_starting "Device support was turned off while it was starting."
  @daemon_ready_timeout 30_000
  @daemon_stop_timeout 10_000
  @release_timeout 15_000
  # How much of a failed boot's output is passed on, in characters.
  @boot_output 2_000
  @screenshot_timeout 20_000
  @install_timeout 600_000
  @no_pools %{
    "supports" => false,
    "hosts" => [],
    "statuses" => %{},
    "devices" => [],
    "sessions" => [],
    "booting" => []
  }
  @pool_unseen "HAL-C2 cannot show or control a Simlock pool's device yet. The agent of the thread it is open in can drive it."
  @agent_unavailable "Agent device access requires enabled device support, agent access, and an available simulator platform on this host."

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Adds a watcher; returns the current `DeviceServiceState`."
  def subscribe(pid, ref \\ nil), do: GenServer.call(__MODULE__, {:subscribe, pid, ref})
  def unsubscribe(pid, ref \\ nil), do: GenServer.cast(__MODULE__, {:unsubscribe, pid, ref})
  def state, do: GenServer.call(__MODULE__, :state)

  @doc "The running hub's loopback origin, or nil. Never starts it."
  def hub_origin, do: GenServer.call(__MODULE__, :hub_origin)

  @doc "The path clients prefix to hub routes: the proxy on any MC forwards it here."
  def hub_base_path,
    do: "/api/device-hub/mcs/" <> URI.encode_www_form(Atom.to_string(node()))

  # --- RPCs ------------------------------------------------------------------------

  @doc """
  `device.list`: refreshes devices once support is enabled. `updateTool` installs
  the pinned tool, `inspectOnly` only rereads what is installed, and `retryHostId`
  starts one host again, agent tools included when agents have access.
  """
  def list(%{"updateTool" => tool}) when is_map_key(@tools, tool) do
    case ensure_tool(tool, fn _, _ -> :ok end) do
      {:ok, _} -> inspect_hosts()
      {:error, failure} -> {:error, update_error(failure)}
    end
  end

  def list(%{"inspectOnly" => true}), do: inspect_hosts()

  # An SSH host stays unavailable however often it is retried.
  def list(%{"retryHostId" => host}) when is_binary(host) do
    if Simlock.pool?(host) do
      Simlock.refresh(host, :fresh)
      {:ok, state()}
    else
      retry(host)
    end
  end

  def list(_input), do: refresh_all()

  defp retry(host) do
    case local_host(host) do
      :ok ->
        agent_if_supported()
        refresh_all()

      {:error, %{"reason" => "Unknown host."}} = error ->
        error

      {:error, _} ->
        {:ok, state()}
    end
  end

  @doc """
  `device.configure`: stores the device settings in the Devices plugin's
  (`plugins.devices.settings`), then lists. The old top-level keys leave the
  document, as the bundled plugin's upgrade migration also moves them.
  """
  def configure(input) do
    changes =
      %{
        "enabled" => input["enabled"],
        "agentAccessEnabled" => input["agentAccessEnabled"],
        "onboardingCompleted" => input["onboardingCompleted"]
      }
      |> Map.reject(fn {_, value} -> not is_boolean(value) end)

    with {:ok, settings} <- update_settings(changes) do
      GenServer.call(__MODULE__, {:settings, settings}, 30_000)

      case if(input["agentAccessEnabled"] == true, do: agent_if_supported()) do
        {:error, _} = error -> error
        _ -> list(%{})
      end
    end
  end

  @doc "`device.testHost`: SSH hosts are not served by MCs."
  def test_host(%{"id" => id} = config),
    do: host_unavailable(id, ssh_reason(config))

  @doc "`device.open`: boots the device if asked and records it as open in the thread."
  def open(%{"hostId" => host} = input) when host not in [nil, @local] do
    if Simlock.pool?(host), do: Simlock.open(input), else: local_host(host)
  end

  def open(%{"threadId" => thread, "deviceId" => id, "platform" => platform} = input) do
    with :ok <- local_host(input["hostId"]),
         :ok <- platform_available(platform),
         {:ok, hub} <- ready(),
         {:ok, view} <- refresh(hub),
         {:ok, device} <- find(view, id),
         :ok <- streamable(device),
         {:ok, device} <- hub |> bring_up(device, thread, input["boot"] != false) |> opening() do
      session = %{
        "threadId" => thread,
        "hostId" => @local,
        "deviceId" => device["id"],
        "platform" => device["platform"],
        "openedAt" => now()
      }

      HalC2.WorkspaceLease.with_lease(session_lease(session), fn ->
        GenServer.call(__MODULE__, {:open, session})
      end)
    end
  end

  # Turning device support off stops the hub under a boot, which then fails for
  # want of a hub; the user is told why instead.
  defp opening({:error, _} = error) do
    if state()["hostStatus"] == "disabled",
      do: host_unavailable(@local, "Device support was turned off while the device was opening."),
      else: error
  end

  defp opening(result), do: result

  @doc """
  `device.close`: closes the thread's sessions (one device, or all), optionally powering
  off. A device whose agent session could not be released stays open in the thread and the
  close fails; the others close.
  """
  def close(%{"threadId" => thread} = input) do
    sessions =
      for session <- state()["sessions"],
          session["threadId"] == thread,
          input["hostId"] in [nil, session["hostId"]],
          input["deviceId"] in [nil, session["deviceId"]],
          do: session

    results = close_sessions(sessions)

    shutdowns =
      if input["shutdown"] == true,
        do:
          for(
            {%{"hostId" => @local} = session, :ok} <- results,
            do: shutdown_device(session["deviceId"], session["platform"])
          ),
        else: []

    first_error(Enum.map(results, &elem(&1, 1)) ++ shutdowns)
  end

  @doc """
  Closes the devices of a thread that ended, leaving them booted. With `opened_by` (an
  ISO 8601 time) only those opened no later, so the clean-up of an archive that was undone
  leaves what the thread opened since. One that fails does not keep the others.
  """
  def release_thread(thread, opened_by \\ nil) do
    # Sessions live in the server: without it there are none.
    if GenServer.whereis(__MODULE__) do
      state()["sessions"]
      |> Enum.filter(
        &(&1["threadId"] == thread and (opened_by == nil or &1["openedAt"] <= opened_by))
      )
      |> close_sessions()
      |> Enum.map(&elem(&1, 1))
      |> first_error()
    else
      {:ok, nil}
    end
  end

  defp close_sessions(sessions),
    do: each_session(sessions, &GenServer.call(__MODULE__, {:closed, &1}))

  # Releases each session's hold on its device at once, so one that hangs keeps no other,
  # and calls `released` for those that let go: `[{session, :ok | {:error, error}}]`.
  defp each_session(sessions, released) do
    sessions
    |> Task.async_stream(&release(&1, released),
      timeout: :infinity,
      max_concurrency: max(length(sessions), 1)
    )
    |> Enum.zip_with(sessions, fn {:ok, result}, session -> {session, result} end)
  end

  # Opening the device again waits for this, so an old close never ends the session of a
  # device its thread has opened since.
  defp release(%{"hostId" => host} = session, _released) when host != @local,
    do: Simlock.close(session)

  defp release(session, released) do
    HalC2.WorkspaceLease.with_lease(session_lease(session), fn ->
      case GenServer.call(__MODULE__, {:holder, session}) do
        :gone -> :ok
        {:ok, agent} -> with :ok <- end_agent_session(agent, session), do: released.(session)
      end
    end)
  end

  defp session_lease(session),
    do: {:device, session["threadId"], session["hostId"], session["deviceId"]}

  # With no daemon there is no agent session: it keeps them in memory, so one that no
  # longer listens has none either. A thread whose agent never drove the device has none.
  # A connection that closes unanswered is most often the daemon exiting, so it is asked
  # once more a moment later, on a connection of its own: ending a session twice is
  # ending it.
  defp end_agent_session(agent, session, tries \\ 2)
  defp end_agent_session(nil, _session, _tries), do: :ok

  defp end_agent_session(agent, session, tries) do
    name = session_name(session["threadId"], session["hostId"], session["deviceId"])

    body =
      JSON.encode!(%{
        "jsonrpc" => "2.0",
        "id" => name,
        "method" => "agent_device.command",
        "params" => %{
          "command" => "close",
          "session" => name,
          "positionals" => [],
          "flags" => %{}
        }
      })

    headers = [
      {~c"authorization", String.to_charlist("Bearer " <> agent["token"])},
      {~c"connection", ~c"close"}
    ]

    case http(:post, agent["baseUrl"] <> "/rpc", body, @release_timeout, headers) do
      {:ok, status, text} ->
        case JSON.decode(text) do
          {:ok, %{"result" => %{"ok" => true}}} when status == 200 -> :ok
          {:ok, %{"error" => %{"data" => %{"code" => "SESSION_NOT_FOUND"}}}} -> :ok
          {:ok, %{"error" => %{"message" => message}}} -> not_released(session, message)
          _ -> not_released(session, "agent-device answered HTTP #{status}.")
        end

      {:error, {:failed_connect, details}} ->
        if List.keyfind(details, :inet, 0) in [{:inet, [:inet], :econnrefused}],
          do: :ok,
          else: not_released(session, "agent-device could not be reached.")

      {:error, :timeout} ->
        not_released(session, "agent-device did not answer in time.")

      {:error, _} when tries > 1 ->
        Process.sleep(100)
        end_agent_session(agent, session, tries - 1)

      {:error, _} ->
        not_released(session, "agent-device closed the connection.")
    end
  end

  defp not_released(session, cause) do
    error = operation_error("close", "request_failed", String.slice(cause, 0, 2000))

    {:error,
     %{
       error
       | "message" =>
           "Device #{session["deviceId"]} could not be released, so it is still open in the thread. " <>
             "Close it again; if that keeps failing, turn agent device access off and on."
     }}
  end

  defp first_error(results), do: Enum.find(results, {:ok, nil}, &match?({:error, _}, &1))

  @doc "`device.shutdown`: powers a device off, closing it in every thread."
  def shutdown(%{"deviceId" => id, "platform" => platform} = input) do
    with :ok <- local_host(input["hostId"]),
         :ok <- shutdown_device(id, platform),
         do: {:ok, nil}
  end

  @doc "`device.detail`: a device's settings and foreground app."
  def detail(input) do
    with {:ok, hub, device} <- resolve(input), do: {:ok, read_detail(hub, device)}
  end

  @doc "`device.action`: runs one action, then reads the device again."
  def action(input) do
    with {:ok, hub, device} <- resolve(input),
         :ok <- Actions.run(hub, device["platform"], Map.put(input, "deviceId", device["id"])),
         do: {:ok, read_detail(hub, device)}
  end

  @doc "A PNG of a device's screen: `{:ok, DeviceSummary, png}`."
  def screenshot(input) do
    with {:ok, hub, device} <- resolve(input) do
      path =
        "#{vendor(device["platform"])}/api/screenshot?device=#{URI.encode_www_form(device["id"])}"

      case http(:post, hub["origin"] <> path, nil, @screenshot_timeout) do
        {:ok, 200, output} ->
          picture(device, output)

        {:ok, status, _body} ->
          {:error,
           operation_error(
             "screenshot",
             "hub_rejected",
             "The device hub answered HTTP #{status}."
           )}

        {:error, reason} ->
          {:error, operation_error("screenshot", "request_failed", reason)}
      end
    end
  end

  defp picture(device, output) do
    case Png.extract(output) do
      {:ok, png} ->
        {:ok, device, png}

      {:error, why} ->
        message = "The screen of #{device["name"]} could not be captured: #{why}. Try again."
        error = operation_error("screenshot", "command_failed", why)
        {:error, %{error | "message" => message}}
    end
  end

  @doc """
  Readies agent-device for a thread's device: `{:ok, target_args, command}`, where
  `command` is the launcher that runs the pinned CLI and `target_args` pin every
  command to the thread's daemon session.
  """
  def agent_target(_thread, host, device_id) when host not in [nil, @local] do
    with {:pool, true} <- {:pool, Simlock.pool?(host)},
         {:ok, args} <- Simlock.agent_args(host, device_id),
         {:ok, cli} <- agent_cli(),
         {:ok, command} <- write_shim(cli) do
      {:ok, args, command}
    else
      {:pool, false} -> local_host(host)
      error -> error
    end
  end

  def agent_target(thread, host, device_id) do
    with :ok <- local_host(host),
         {:ok, agent} <- agent_if_supported(),
         {:ok, config} <- write_agent_config(agent),
         {:ok, command} <- write_shim(agent) do
      {:ok, ["--config", config, "--session", session_name(thread, host || @local, device_id)],
       command}
    else
      :unsupported -> host_unavailable(@local, @agent_unavailable)
      error -> error
    end
  end

  # --- discovery and lifecycle ---------------------------------------------------------

  # A gateway that does not answer keeps no local device waiting to be listed.
  defp refresh_all do
    pools = Task.async(&Simlock.refresh/0)
    refresh_local()
    Task.await(pools, :infinity)
    {:ok, state()}
  end

  defp refresh_local do
    if settings().enabled and supported?() do
      with {:ok, hub} <- ready(), {:ok, _} <- refresh(hub) do
        :ok
      else
        {:error, error} -> GenServer.cast(__MODULE__, {:status, "failed", reason(error)})
      end
    end
  end

  defp inspect_hosts, do: {:ok, GenServer.call(__MODULE__, :refresh_hosts)}

  defp refresh(hub) do
    with {:ok, view, _listed, _incomplete} <- list_devices(hub), do: {:ok, view}
  end

  # The hub normalizes both platforms; AVDs that are not running come from the SDK. A
  # listing that fails is a warning beside the devices known, unless the hub is gone.
  # `listed` is what this listing named, `incomplete` the platforms it may have left out.
  defp list_devices(hub) do
    with {:ok, list} <- hub_devices(hub) do
      platforms = Enum.filter(~w(ios android), &(platform_reason(&1) == nil))
      {devices, missing} = Listing.read(list, avds(), platforms)
      devices = Enum.map(devices, &summary/1)
      view = GenServer.call(__MODULE__, {:devices, devices, missing})
      {:ok, view, devices, Listing.incomplete(missing)}
    end
  end

  # A hub that answers a listing with an error, or not in time, still serves the devices.
  defp hub_devices(hub) do
    timeout = list_timeout()

    case http(:get, hub["origin"] <> "/api/devices", nil, timeout) do
      {:ok, 200, body} ->
        case JSON.decode(body) do
          {:ok, %{} = list} -> {:ok, list}
          _ -> {:ok, {:failed, "The device hub's list of devices could not be read."}}
        end

      {:ok, status, _body} ->
        {:ok, {:failed, "The device hub could not list the devices (HTTP #{status})."}}

      {:error, :timeout} ->
        {:ok, {:failed, "Listing the devices did not finish within #{seconds(timeout)}."}}

      {:error, reason} ->
        {:error, operation_error("list", "request_failed", reason)}
    end
  end

  defp summary(device),
    do: %{
      "hostId" => @local,
      "id" => device["id"],
      "platform" => device["platform"],
      "name" => device["name"],
      "version" => device["version"] || "Android",
      "booted" => device["booted"] == true,
      "physical" => device["physical"] == true
    }

  # The names of the SDK's virtual devices, or why they could not be listed.
  defp avds do
    if platform_reason("android") do
      []
    else
      case run("emulator", ["-list-avds"]) do
        %{code: 0, stdout: out} ->
          out |> String.split(~r/\r?\n/) |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

        %{code: code} ->
          {:failed,
           "Could not list the Android virtual devices (emulator -list-avds, exit code #{code}). " <>
             "The other devices can still be opened; check the Android emulator install, then refresh."}
      end
    end
  end

  # Android AVDs change id when they boot (name to emulator serial), so the id the
  # hub answers with is the one to look for afterwards.
  defp bring_up(hub, %{"booted" => false} = device, thread, true) do
    GenServer.cast(__MODULE__, {:booting, Map.put(device, "threadId", thread)})
    result = boot(hub, device)
    GenServer.cast(__MODULE__, {:booted, device})

    with {:ok, id} <- result, {:ok, view, listed, incomplete} <- list_devices(hub) do
      if device["platform"] in incomplete do
        booted(listed, id)
      else
        with {:error, _} <- find(view, id), do: find(view, device["id"])
      end
    end
  end

  # A simulator booted outside HAL-C2 has no stream helper attached yet.
  defp bring_up(hub, %{"booted" => true, "platform" => "ios"} = device, _thread, _boot) do
    with :ok <- attach_ios(hub, device["id"], "attach stream"), do: {:ok, device}
  end

  defp bring_up(_hub, device, _thread, _boot), do: {:ok, device}

  # What a listing that may be incomplete still names is from before the boot, when the id
  # could be another device's: the device is opened once a listing names it running.
  defp booted(listed, id) do
    case Enum.find(listed, &(&1["id"] == id and &1["booted"])) do
      nil ->
        error = operation_error("open", "hub_rejected", "#{id} was not in the list of devices.")

        {:error,
         %{
           error
           | "message" =>
               "The device started, but the list of devices may be incomplete and does not " <>
                 "show it running yet. Refresh the devices, then open it."
         }}

      device ->
        {:ok, device}
    end
  end

  defp boot(hub, device) do
    body = JSON.encode!(Map.take(device, ~w(platform id name)))

    case http(:post, hub["origin"] <> "/api/devices/boot", body, boot_timeout()) do
      {:error, :timeout} ->
        {:error, boot_error(device["id"], %{"error" => "Boot timed out."})}

      response ->
        boot_result(hub, device, decode_hub(response, "boot"))
    end
  end

  defp boot_result(hub, device, result) do
    case result do
      {:ok, %{"ok" => true} = result} ->
        id = result["serial"] || result["id"] || device["id"]

        if device["platform"] == "ios",
          do: with(:ok <- attach_ios(hub, device["id"], "attach stream"), do: {:ok, id}),
          else: {:ok, id}

      {:ok, result} ->
        {:error, boot_error(device["id"], result)}

      error ->
        error
    end
  end

  # The grid start boots serve-sim's helper for the simulator; it is idempotent. It waits
  # as long as a boot does, and running out of that is a boot that timed out.
  defp attach_ios(hub, udid, operation) do
    response =
      http(
        :post,
        hub["origin"] <> "/vendor/serve-sim/grid/api/start",
        JSON.encode!(%{"udid" => udid}),
        boot_timeout()
      )

    case response do
      {:error, :timeout} -> {:error, boot_error(udid, %{"error" => "Boot timed out."})}
      response -> with {:ok, _} <- decode_hub(response, operation), do: :ok
    end
  end

  # Every thread's agent lets go of the device while it still runs: nothing could release
  # it once it is off and its sessions are gone.
  defp shutdown_device(id, platform) do
    sessions =
      Enum.filter(state()["sessions"], &(&1["hostId"] == @local and &1["deviceId"] == id))

    with {:ok, hub} <- ready(),
         {:ok, nil} <-
           sessions |> each_session(fn _ -> :ok end) |> Enum.map(&elem(&1, 1)) |> first_error(),
         :ok <- post_shutdown(hub, id, platform) do
      GenServer.call(__MODULE__, {:powered_off, id})
      # Discovery can stall while an emulator saves its snapshot; the shutdown stands.
      refresh(hub)
      :ok
    end
  end

  # serve-sim's own shutdown also closes its capture session, but fails for a
  # simulator that is already off; that failure counts only for a running one.
  defp post_shutdown(hub, udid, "ios") do
    with {:error, _} = error <-
           shutdown_request(hub, "/vendor/serve-sim/grid/api/shutdown", %{"udid" => udid}) do
      case hub_json(hub, :get, "/api/devices", nil, "list") do
        {:ok, list} ->
          off = Enum.find(list["simulators"] || [], &(&1["id"] == udid))
          if off && off["booted"] == false, do: :ok, else: error

        _ ->
          error
      end
    end
  end

  defp post_shutdown(hub, id, platform),
    do: shutdown_request(hub, "/api/devices/shutdown", %{"platform" => platform, "id" => id})

  defp shutdown_request(hub, path, body) do
    case hub_json(hub, :post, path, body, "shutdown") do
      {:ok, %{"ok" => true}} -> :ok
      {:ok, result} -> {:error, operation_error("shutdown", "hub_rejected", result)}
      error -> error
    end
  end

  defp resolve(input) do
    with :ok <- local_host(input["hostId"]),
         {:ok, hub} <- ready(),
         {:ok, device} <-
           with(
             {:error, _} <- find(state(), input["deviceId"]),
             do: with({:ok, view} <- refresh(hub), do: find(view, input["deviceId"]))
           ),
         do: {:ok, hub, device}
  end

  defp find(view, id) do
    case Enum.find(view["devices"], &(&1["hostId"] == @local and &1["id"] == id)) do
      nil ->
        {:error,
         %{
           "_tag" => "DeviceNotFoundError",
           "hostId" => @local,
           "deviceId" => id,
           "message" => "Device #{id} was not found on host #{@local}."
         }}

      device ->
        {:ok, device}
    end
  end

  defp read_detail(hub, device) do
    read = Actions.read(hub, device["platform"], device["id"])

    Map.merge(read, %{"hostId" => @local, "deviceId" => device["id"], "readAt" => now()})
  end

  defp ready, do: GenServer.call(__MODULE__, :ensure_hub, :infinity)

  defp agent_ready do
    with {:ok, _hub} <- ready(), do: GenServer.call(__MODULE__, :ensure_agent, :infinity)
  end

  # Agent tools start only where some simulator platform could run.
  defp agent_if_supported do
    settings = settings()

    if settings.enabled and settings.agent and supported?(),
      do: with({:ok, agent} <- agent_ready(), do: {:ok, agent}),
      else: :unsupported
  end

  defp local_host(nil), do: :ok
  defp local_host(@local), do: :ok

  defp local_host(host) do
    case Enum.find(settings().ssh, &(&1["id"] == host)) do
      nil ->
        host_unavailable(host, if(Simlock.pool?(host), do: @pool_unseen, else: "Unknown host."))

      config ->
        host_unavailable(host, ssh_reason(config))
    end
  end

  defp ssh_reason(config) do
    "SSH device hosts are not served by HAL-C2 MCs. Run HAL-C2 on #{config["target"] || "that machine"} " <>
      "and add it to this cluster as an MC; its simulators and emulators then appear under its own environment."
  end

  defp platform_available(platform) do
    case platform_reason(platform) do
      nil -> :ok
      reason -> platform_unavailable(platform, reason)
    end
  end

  defp platform_unavailable(platform, reason) do
    {:error,
     %{
       "_tag" => "DevicePlatformUnavailableError",
       "hostId" => @local,
       "platform" => platform,
       "reason" => reason,
       "message" => "#{platform} devices are unavailable on host #{@local}: #{reason}"
     }}
  end

  # The hub encodes an emulator's screen with ffmpeg's libx264 and shows nothing without it.
  # A physical device encodes its own.
  defp streamable(%{"platform" => "android", "physical" => true}), do: :ok

  defp streamable(%{"platform" => "android"}) do
    ffmpeg =
      case String.trim(System.get_env("SERVE_EMU_FFMPEG", "")) do
        "" -> "ffmpeg"
        path -> path
      end

    result = run(ffmpeg, ["-hide_banner", "-encoders"], timeout: 10_000)

    cond do
      result.code != 0 ->
        platform_unavailable(
          "android",
          "Showing an emulator's screen needs ffmpeg, which could not be run on this machine. " <>
            "Install ffmpeg with the libx264 encoder on the PATH of the environment server, or " <>
            "name its file in SERVE_EMU_FFMPEG, then open the emulator again."
        )

      not (result.stdout =~ ~r/^\s*V\S*[ \t]+libx264(?:\s|$)/m) ->
        platform_unavailable(
          "android",
          "Showing an emulator's screen needs ffmpeg with libx264, an encoder this machine's " <>
            "ffmpeg does not have. Install a build of ffmpeg that includes it, then open the " <>
            "emulator again."
        )

      true ->
        :ok
    end
  end

  defp streamable(_device), do: :ok

  defp supported?, do: platform_reason("ios") == nil or platform_reason("android") == nil

  @doc false
  def platform_reason("ios") do
    cond do
      os_type() != {:unix, :darwin} -> "iOS Simulators need macOS with Xcode."
      HalC2.Executable.find("xcrun") == nil -> "Xcode command line tools were not found."
      true -> nil
    end
  end

  def platform_reason("android") do
    case android_sdk() do
      %{root: nil} ->
        "Android SDK was not found. Install it with Android Studio or set ANDROID_HOME to your SDK directory."

      %{root: root, adb: false} ->
        "Android SDK Platform-Tools are missing from #{root}. Install them in Android Studio's SDK Manager."

      %{root: root, emulator: false} ->
        "Android Emulator is missing from #{root}. Install it in Android Studio's SDK Manager."

      %{root: root, avdmanager: false, legacy_avdmanager: true} ->
        "The Android SDK command-line tools in #{root} appear to be an older, unsupported version. " <>
          "Install Android SDK Command-line Tools (latest) in Android Studio's SDK Manager under SDK Tools."

      %{root: root, avdmanager: false} ->
        "Android SDK Command-line Tools (latest) are missing from #{root}. Install them in Android Studio's SDK Manager."

      _ ->
        nil
    end
  end

  # simctl and adb can each take most of this on a busy machine; tests shorten it.
  @doc false
  def list_timeout, do: Application.get_env(:hal_c2, :device_list_timeout, 40_000)

  # Three minutes; tests shorten it with `config :hal_c2, :device_boot_timeout`.
  defp boot_timeout, do: Application.get_env(:hal_c2, :device_boot_timeout, 180_000)

  # Tests stand in for a Mac with `config :hal_c2, :os_type`.
  defp os_type, do: Application.get_env(:hal_c2, :os_type) || :os.type()

  defp android_sdk do
    # Not HalC2.Paths.user_home/0: that raises when no home can be determined
    # (e.g. a system service), and platform_reason/1's contract is to return
    # a reason string. With `HOME` unset the OS account's home below stands
    # in and does contribute candidates; only an empty `HOME` (truthy, so no
    # fallback) or an undeterminable OS home contributes none — an empty home
    # used as a candidate would make the paths cwd-relative.
    home_candidates =
      case System.get_env("HOME") || System.user_home() do
        home when is_binary(home) ->
          # A whitespace-only home joined as a path is cwd-relative.
          if String.trim(home) == "",
            do: [],
            else: [
              Path.join([home, "Library", "Android", "sdk"]),
              Path.join([home, "Android", "Sdk"])
            ]

        _ ->
          []
      end

    explicit =
      Enum.find_value(["ANDROID_HOME", "ANDROID_SDK_ROOT"], fn name ->
        # Trim first: a whitespace-only value trimmed to "" would otherwise
        # become a cwd-relative candidate like an empty home would.
        case System.get_env(name) do
          value when is_binary(value) ->
            case String.trim(value) do
              "" -> nil
              trimmed -> trimmed
            end

          _ ->
            nil
        end
      end)

    on_path =
      case HalC2.Executable.find("adb") do
        nil -> []
        adb -> [adb |> resolve_link() |> Path.dirname() |> Path.dirname()]
      end

    candidates = if explicit, do: [explicit], else: home_candidates ++ on_path

    Enum.find_value(candidates, %{root: nil}, fn root ->
      adb = File.exists?(Path.join([root, "platform-tools", "adb"]))
      emulator = File.exists?(Path.join([root, "emulator", "emulator"]))

      if explicit || adb || emulator do
        avdmanager =
          File.exists?(Path.join([root, "cmdline-tools", "latest", "bin", "avdmanager"]))

        # The SDK Tools package before cmdline-tools; its avdmanager needs Java 8.
        legacy = not avdmanager and File.exists?(Path.join([root, "tools", "bin", "avdmanager"]))

        %{
          root: root,
          adb: adb,
          emulator: emulator,
          avdmanager: avdmanager,
          legacy_avdmanager: legacy
        }
      end
    end)
  end

  defp resolve_link(path) do
    case File.read_link(path) do
      {:ok, target} -> resolve_link(Path.expand(target, Path.dirname(path)))
      _ -> path
    end
  end

  # --- host commands -----------------------------------------------------------------

  @doc """
  Runs a host command (`xcrun`, `adb`, `emulator`, or a helper) with the Android SDK
  on its PATH: `%{code, stdout, stderr}`, code 127 when it cannot start. Options:
  `:input` (stdin), `:env` (added to its environment) and `:timeout` (ms, default 20 s).
  """
  def run(command, args, opts \\ []) do
    case executable(command) do
      nil ->
        %{code: 127, stdout: "", stderr: "#{command} was not found"}

      path ->
        # No chunk for empty input: Exile raises on an empty write.
        exile_opts =
          [env: host_env() ++ (opts[:env] || []), stderr: :consume, ignore_epipe: true] ++
            if(input = opts[:input],
              do: [input: Enum.reject([input], &(IO.iodata_length(&1) == 0))],
              else: []
            )

        task =
          Task.async(fn ->
            try do
              Exile.stream([path | args], exile_opts)
              |> Enum.reduce(%{code: 1, stdout: [], stderr: []}, fn
                {:stdout, data}, acc -> %{acc | stdout: [acc.stdout, data]}
                {:stderr, data}, acc -> %{acc | stderr: [acc.stderr, data]}
                {:exit, {:status, code}}, acc -> %{acc | code: code}
                _, acc -> acc
              end)
              |> then(
                &%{
                  &1
                  | stdout: IO.iodata_to_binary(&1.stdout),
                    stderr: IO.iodata_to_binary(&1.stderr)
                }
              )
            rescue
              error -> %{code: 127, stdout: "", stderr: Exception.message(error)}
            end
          end)

        case Task.yield(task, opts[:timeout] || 20_000) || Task.shutdown(task, :brutal_kill) do
          {:ok, result} -> result
          _ -> %{code: 124, stdout: "", stderr: "#{command} timed out"}
        end
    end
  end

  defp executable(command) do
    sdk = android_sdk().root

    cond do
      Path.type(command) == :absolute -> command
      sdk && command == "adb" -> Path.join([sdk, "platform-tools", "adb"])
      sdk && command == "emulator" -> Path.join([sdk, "emulator", "emulator"])
      true -> HalC2.Executable.find(command)
    end
  end

  defp host_env do
    case android_sdk().root do
      nil ->
        []

      root ->
        path = [
          Path.join(root, "platform-tools"),
          Path.join(root, "emulator"),
          System.get_env("PATH", "")
        ]

        [{"ANDROID_HOME", root}, {"PATH", Enum.join(path, ":")}]
    end
  end

  # The emulator keeps its gRPC token under XDG_RUNTIME_DIR, which a service manager
  # can start the MC without.
  defp runtime_env,
    do: if(os_type() == {:unix, :linux}, do: HalC2.Service.runtime_env(), else: [])

  # --- hub HTTP ------------------------------------------------------------------------

  defp hub_json(hub, method, path, body, operation, timeout \\ 15_000),
    do:
      decode_hub(
        http(method, hub["origin"] <> path, body && JSON.encode!(body), timeout),
        operation
      )

  defp decode_hub(response, operation) do
    with {:ok, 200, body} <- response, {:ok, decoded} <- JSON.decode(body) do
      {:ok, decoded}
    else
      other -> {:error, operation_error(operation, "request_failed", other)}
    end
  end

  defp http(method, url, body, timeout, headers \\ []) do
    request =
      if method == :get,
        do: {String.to_charlist(url), headers},
        else: {String.to_charlist(url), headers, ~c"application/json", body || ""}

    case :httpc.request(method, request, [timeout: timeout, connect_timeout: 5_000],
           body_format: :binary
         ) do
      {:ok, {{_, status, _}, _headers, response}} -> {:ok, status, response}
      {:error, reason} -> {:error, reason}
    end
  end

  defp vendor("ios"), do: "/vendor/serve-sim"
  defp vendor(_), do: "/vendor/serve-emu"

  # --- tools -------------------------------------------------------------------------

  defp tool_root(tool),
    do: Path.join([HalC2.Paths.cache_dir(), "tools", @tools[tool].name])

  # The tool's entry, inside a version's folder.
  defp tool_entry(tool), do: Path.join(["node_modules", @tools[tool].name | @tools[tool].entry])

  defp tool_paths(tool) do
    dir = Path.join(tool_root(tool), @tools[tool].version)
    %{dir: dir, entry: Path.join(dir, tool_entry(tool))}
  end

  defp installed?(tool),
    do: ToolVersions.complete?(tool_root(tool), tool_entry(tool), @tools[tool].version)

  # Installs the pinned version when it is missing, then removes the ones it replaced. That
  # removal failing is only logged: the tool is installed all the same.
  defp ensure_tool(tool, on_phase) do
    with {:ok, paths} <- install_tool(tool, on_phase) do
      with {:error, reason} <- prune_tool(tool),
           do: Logger.warning("old #{@tools[tool].name} versions were not removed: #{reason}")

      {:ok, paths}
    end
  end

  @doc false
  # Removes the versions of `tool` ("hub" or "agent") that nothing uses any more.
  def prune_tool(tool),
    do: ToolVersions.prune(tool_root(tool), tool_entry(tool), @tools[tool].version)

  @no_package_manager "Device support needs a package manager, and npm was not found on " <>
                        "this machine. Install Node.js with npm, make sure npm is on the " <>
                        "PATH of the MC, then try again."

  # npm writes files before it finishes, so the install is staged and published by
  # rename only after npm exits 0; the mark says the tree is complete. A failure is
  # `{:error, %{detail: text}}`, with npm's `:code` when it was npm that failed.
  # A folder of the MC's own cache, named by the pinned tool.
  # sobelow_skip ["Traversal.FileModule"]
  defp install_tool(tool, on_phase) do
    paths = tool_paths(tool)

    if installed?(tool) do
      {:ok, paths}
    else
      on_phase.("installing", install_message(tool))
      random = Base.url_encode64(:crypto.strong_rand_bytes(6))
      staging = Path.join(tool_root(tool), ".staging-" <> random)

      try do
        with :ok <- install_step(tool, "preparing the install folder", File.mkdir_p(staging)),
             :ok <- npm_install(tool, staging),
             :ok <- verify_entry(tool, staging),
             :ok <-
               install_step(
                 tool,
                 "recording the completed install",
                 ToolVersions.mark_complete(staging, @tools[tool].version)
               ),
             :ok <- publish_install(tool, staging, paths.dir),
             do: {:ok, paths}
      after
        File.rm_rf(staging)
      end
    end
  end

  defp npm_install(tool, staging) do
    spec = @tools[tool]
    package = "#{spec.name}@#{spec.version}"
    args = ["install", "--prefix", staging, "--no-fund", "--no-audit", package]

    case HalC2.Executable.find("npm") do
      nil ->
        {:error, %{detail: @no_package_manager}}

      npm ->
        case run(npm, args, timeout: @install_timeout) do
          %{code: 0} -> :ok
          %{code: 124} -> install_failed(tool, "running npm install", "timed out")
          result -> npm_failed(tool, result)
        end
    end
  end

  # What npm printed stays out of the error and the log: it can repeat a registry address
  # with its password. npm's own code for the failure (ENOTFOUND, EACCES, E401) is safe.
  defp npm_failed(tool, %{code: code, stderr: stderr}) do
    why =
      case Regex.run(~r/^npm (?:ERR!|error) code (E[A-Z0-9_]{2,20})\s*$/m, stderr) do
        [_, npm_code] -> "exit code #{code}, #{npm_code}"
        nil -> "exit code #{code}"
      end

    {:error, failure} = install_failed(tool, "running npm install", why)
    {:error, Map.put(failure, :code, code)}
  end

  defp verify_entry(tool, staging) do
    if File.exists?(Path.join(staging, tool_entry(tool))),
      do: :ok,
      else: install_failed(tool, "verifying the installed entry point", "it is missing")
  end

  # A complete install published meanwhile stands; what one cut off left is replaced.
  # Folders of the MC's own cache, named by the pinned tool and version.
  # sobelow_skip ["Traversal.FileModule"]
  defp publish_install(tool, staging, dir) do
    with {:error, _} <- File.rename(staging, dir),
         false <- installed?(tool),
         {:ok, _} <- File.rm_rf(dir) do
      install_step(tool, "publishing the install", File.rename(staging, dir))
    else
      {:error, _, _} = error -> install_step(tool, "removing an incomplete install", error)
      _ -> :ok
    end
  end

  defp install_step(tool, step, {:error, reason, _file}),
    do: install_step(tool, step, {:error, reason})

  defp install_step(tool, step, {:error, reason}),
    do: install_failed(tool, step, to_string(:file.format_error(reason)))

  defp install_step(_tool, _step, done), do: done

  defp install_failed(tool, step, why),
    do: {:error, %{detail: "Installing #{@tools[tool].name} failed while #{step} (#{why})."}}

  defp update_error(%{detail: detail} = failure) do
    error = operation_error("update device tool", "command_failed", detail, failure[:code])
    %{error | "message" => "The device tool was not updated. #{detail}"}
  end

  defp install_message(tool) do
    required = @tools[tool].version
    name = if tool == "hub", do: "device hub", else: "agent tools"

    case ToolVersions.list(tool_root(tool), tool_entry(tool)) do
      {:ok, [_ | _] = installed} ->
        "Updating #{name} from #{List.last(installed)} to #{required}…"

      _ ->
        "Installing #{name} #{required}…"
    end
  end

  defp node_executable do
    case HalC2.Executable.find("node") do
      nil ->
        host_unavailable(
          @local,
          "Local device support requires Node.js. Install Node.js and make sure node is on PATH, then retry."
        )

      path ->
        {:ok, path}
    end
  end

  # --- jobs (run in tasks the server starts) --------------------------------------------

  defp hub_job do
    phase = fn status, detail -> GenServer.cast(__MODULE__, {:status, status, detail}) end

    with {:ok, node} <- node_executable(),
         {:ok, tool} <- tool_result(ensure_tool("hub", phase)) do
      phase.("starting", nil)

      with {:ok, origin} <- GenServer.call(__MODULE__, {:spawn_hub, node, tool.entry}),
           :ok <- await_hub(origin, System.monotonic_time(:millisecond) + @hub_ready_timeout) do
        serve_sim =
          Path.join([tool.dir, "node_modules", "expo-device-hub", "vendor", "serve-sim", "dist"])

        helper = fn path -> if File.exists?(path), do: path end

        {:ok,
         %{
           "origin" => origin,
           "node" => node,
           "helpers" => %{
             "serveSimAxSettings" =>
               helper.(Path.join([serve_sim, "simax", "serve-sim-ax-settings"])),
             "serveSimCli" => helper.(Path.join(serve_sim, "serve-sim.js"))
           }
         }}
      else
        # The server restarts a hub that exited; one that never answered stays down.
        :exited ->
          {:error, :exited}

        _ ->
          host_unavailable(@local, "Device support failed while starting the device hub.")
      end
    end
  end

  # Only this job starts a hub, so a hub process gone while it waits is the one it started.
  defp await_hub(origin, deadline) do
    case http(:get, origin <> "/readyz", nil, 1_000) do
      {:ok, 200, _} ->
        :ok

      _ ->
        cond do
          not GenServer.call(__MODULE__, :hub_running?) ->
            :exited

          System.monotonic_time(:millisecond) > deadline ->
            :timeout

          true ->
            Process.sleep(100)
            await_hub(origin, deadline)
        end
    end
  end

  # A running daemon is handed out again, also one too busy to answer in time: starting
  # another would end the hold of every thread's agent. One that exited is started anew, once
  # the stop of the one before it (`stopping`) is over: both go by the same state directory.
  defp agent_job(node, running, stopping) do
    if running && health(running["baseUrl"]) in [:ok, :busy] do
      {:ok, running}
    else
      await_stop(stopping, :infinity)
      start_agent(node)
    end
  end

  defp start_agent(node) do
    phase = fn status, detail -> GenServer.cast(__MODULE__, {:status, status, detail}) end

    with {:ok, tool} <- tool_result(ensure_tool("agent", phase)) do
      phase.("starting", nil)

      case start_daemon(node, tool.entry) do
        {:ok, endpoint} ->
          {:ok, Map.merge(endpoint, %{"entry" => tool.entry, "node" => node})}

        :timeout ->
          host_unavailable(
            @local,
            "Agent tools did not start within #{@daemon_ready_timeout} ms."
          )

        {:refused, why} ->
          Logger.warning("agent-device did not start: #{why}")

          host_unavailable(
            @local,
            "Agent tools did not start: #{why} Their state is in #{agent_state_dir()}."
          )
      end
    end
  end

  @doc "The pinned agent-device CLI, installed if need be: `{:ok, %{\"node\", \"entry\"}}`."
  def agent_cli do
    with {:ok, node} <- node_executable(),
         {:ok, %{entry: entry}} <- tool_result(ensure_tool("agent", fn _, _ -> :ok end)),
         do: {:ok, %{"node" => node, "entry" => entry}}
  end

  defp tool_result({:ok, tool}), do: {:ok, tool}

  defp tool_result({:error, %{detail: detail}}) do
    Logger.warning("device tools: #{detail}")
    host_unavailable(@local, detail)
  end

  # agent-device has no `daemon start`: the first command in a state directory
  # starts the daemon, whose endpoint lands in daemon.json. A daemon this server did not
  # start, left by an MC that crashed, is stopped first: it holds devices for sessions
  # no thread lists any more, which nothing could release. A command that fails and leaves
  # no daemon.json could not start one: `{:refused, why}`.
  defp start_daemon(node, entry) do
    file = LeftDaemon.file(agent_state_dir())
    File.mkdir_p!(agent_state_dir())
    stop_left_daemon()
    File.rm(file)

    result = run(node, [entry, "devices", "--json"], env: daemon_env(), timeout: :infinity)

    if result.code != 0 and not File.exists?(file),
      do: {:refused, refusal(result)},
      else: await_daemon(file, System.monotonic_time(:millisecond) + @daemon_ready_timeout)
  rescue
    _ -> :timeout
  end

  # Why agent-device could not start its daemon: its error, the last line the daemon logged,
  # and what it advises, as one sentence or more on one line.
  defp refusal(%{code: code, stdout: stdout, stderr: stderr}) do
    said =
      case JSON.decode(stdout) do
        {:ok, %{"error" => %{"message" => message} = error}} when is_binary(message) ->
          details = if is_map(error["details"]), do: error["details"], else: %{}
          hint = error["hint"] || details["hint"]
          [message, details["startError"], last_line(details["daemonLogTail"]), hint]

        _ ->
          [last_line(stderr)]
      end

    said =
      for text <- said,
          is_binary(text),
          line = text |> HalC2.Redact.text() |> OneLine.text(400),
          line != "",
          do: String.trim_trailing(line, ".") <> "."

    if said == [], do: "it ended with exit code #{code}.", else: Enum.join(said, " ")
  end

  defp last_line(text) when is_binary(text),
    do:
      text
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> List.last()

  defp last_line(_), do: nil

  defp health(base) do
    case http(:get, base <> "/health", nil, 2_000) do
      {:ok, 200, _} -> :ok
      {:error, :timeout} -> :busy
      _ -> :gone
    end
  end

  defp await_daemon(file, deadline) do
    with {:ok, text} <- File.read(file),
         {:ok, %{"httpPort" => port, "token" => token}} <- JSON.decode(text),
         base = "http://127.0.0.1:#{port}",
         :ok <- health(base) do
      {:ok, %{"baseUrl" => base, "token" => token}}
    else
      _ ->
        if System.monotonic_time(:millisecond) > deadline do
          :timeout
        else
          Process.sleep(100)
          await_daemon(file, deadline)
        end
    end
  end

  defp daemon_env do
    host_env() ++
      [
        {"AGENT_DEVICE_STATE_DIR", agent_state_dir()},
        {"AGENT_DEVICE_DAEMON_SERVER_MODE", "http"},
        # The MC owns the daemon's lifetime and stops it explicitly.
        {"AGENT_DEVICE_DAEMON_IDLE_TIMEOUT_MS", "0"},
        {"AGENT_DEVICE_NO_UPDATE_NOTIFIER", "1"},
        {"FORCE_COLOR", "0"},
        {"NO_COLOR", "1"}
      ]
  end

  # Stops the daemon an earlier MC of this home left, and only that one: anything else runs
  # on (`HalC2.Devices.LeftDaemon`). It goes by the CLI of the daemon's own version when that
  # is still installed, else the pinned one; it installs nothing.
  defp stop_left_daemon do
    with {:running, version} <- LeftDaemon.find(agent_state_dir()),
         {:ok, node, entry} <- installed_agent_cli(version),
         %{code: 0} <- run_daemon_stop(node, entry) do
      :ok
    else
      :none ->
        :ok

      {:unsure, why} ->
        Logger.warning("an agent-device daemon may run on in #{agent_state_dir()}: #{why}")

      %{code: code} ->
        Logger.warning(
          "the agent-device daemon in #{agent_state_dir()} was not stopped (exit code #{code})"
        )
    end
  end

  defp installed_agent_cli(version) do
    root = tool_root("agent")
    entry = tool_entry("agent")
    installed? = &(ToolVersions.version?(&1) and ToolVersions.complete?(root, entry, &1))
    version = Enum.find([version, @tools["agent"].version], installed?)

    case version && HalC2.Executable.find("node") do
      nil -> {:unsure, "no installed agent-device can stop it"}
      node -> {:ok, node, Path.join([root, version, entry])}
    end
  end

  # Stops the daemon in a process of its own, which `await_stop/2` waits for.
  defp stop_daemon(%{"node" => node, "entry" => entry}) do
    {:ok, pid} = Task.start(fn -> run_daemon_stop(node, entry) end)
    pid
  end

  defp run_daemon_stop(node, entry),
    do:
      run(node, [entry, "daemon", "stop", "--state-dir", agent_state_dir()],
        timeout: @daemon_stop_timeout
      )

  defp await_stop(nil, _timeout), do: :ok

  defp await_stop(pid, timeout) do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, _pid, _reason} -> :ok
    after
      timeout -> :ok
    end
  end

  @doc false
  def agent_state_dir, do: Path.join([HalC2.Paths.data_dir(), "device", "agent-device"])

  # One endpoint file per host, so a restarted daemon never retargets other commands.
  defp write_agent_config(agent) do
    file = Path.join([HalC2.Paths.data_dir(), "device", "hosts", key(@local) <> ".json"])

    content =
      JSON.encode!(%{"daemonBaseUrl" => agent["baseUrl"], "daemonAuthToken" => agent["token"]})

    if File.read(file) != {:ok, content} do
      File.mkdir_p!(Path.dirname(file))
      tmp = file <> ".tmp"
      File.write!(tmp, "")
      File.chmod!(tmp, 0o600)
      File.write!(tmp, content)
      File.rename!(tmp, file)
    end

    {:ok, file}
  end

  defp session_name(thread, host, device),
    do: "hal-c2-" <> key(JSON.encode!([thread, host, device]))

  defp key(value),
    do: :crypto.hash(:sha256, value) |> Base.encode16(case: :lower) |> binary_part(0, 24)

  # A launcher for the pinned CLI that refuses commands not pinned to a device_open
  # session, so an agent never drives the user's other devices by accident.
  defp write_shim(%{"node" => node, "entry" => entry}) do
    dir = Path.join([HalC2.Paths.data_dir(), "device", "bin"])
    File.mkdir_p!(dir)
    launcher = Path.join(dir, "agent-device-launcher.mjs")

    File.write!(launcher, """
    import { spawn } from "node:child_process";
    const args = process.argv.slice(2);
    const informational = args.length === 1 && ["help", "--help", "-h", "--version", "version"].includes(args[0]);
    const hasValue = flag => { const index = args.indexOf(flag); return index >= 0 && !!args[index + 1] && !args[index + 1].startsWith("--"); };
    if (!informational && !(hasValue("--config") && hasValue("--session"))) {
      console.error("Call device_open first and include its --config and --session flags.");
      process.exit(1);
    }
    const env = { ...process.env };
    delete env.AGENT_DEVICE_DAEMON_BASE_URL;
    delete env.AGENT_DEVICE_DAEMON_AUTH_TOKEN;
    delete env.AGENT_DEVICE_CONFIG;
    const child = spawn(#{JSON.encode!(node)}, [#{JSON.encode!(entry)}, ...args], { stdio: "inherit", env });
    child.on("error", error => { console.error(error.message); process.exitCode = 1; });
    child.on("exit", code => { process.exitCode = code ?? 1; });
    """)

    shim = Path.join(dir, "agent-device")
    quote = fn value -> "'" <> String.replace(value, "'", ~S('"'"')) <> "'" end
    File.write!(shim, "#!/bin/sh\nexec #{quote.(node)} #{quote.(launcher)} \"$@\"\n")
    File.chmod!(shim, 0o755)
    {:ok, shim}
  end

  # --- settings --------------------------------------------------------------------------

  defp settings, do: read_settings(HalC2.Settings.settings())

  # The device settings are the Devices plugin's (`plugins.devices.settings`:
  # `enabled`, `agentAccessEnabled`, `onboardingCompleted`, `deviceHosts`).
  # A document the upgrade migration has not run on yet still holds the old
  # top-level keys, which stand until the plugin's own say otherwise. A
  # plugin the user turned off (`plugins.devices.enabled` false, where the
  # plugin host has recorded it) holds the hub off whatever its settings say.
  defp read_settings(settings) do
    plugin = get_in(settings, ["plugins", "devices"]) || %{}
    own = plugin["settings"] || %{}
    flag = fn key, old -> if is_boolean(own[key]), do: own[key], else: settings[old] == true end
    on = plugin["enabled"] != false

    %{
      enabled: on and flag.("enabled", "enableDeviceSupport"),
      agent: on and flag.("agentAccessEnabled", "enableAgentDeviceAccess"),
      onboarding: flag.("onboardingCompleted", "deviceOnboardingCompleted"),
      ssh: Enum.filter(own["deviceHosts"] || settings["deviceHosts"] || [], &is_map/1)
    }
  end

  @doc "Whether device support is on in `settings`."
  def enabled?(settings), do: read_settings(settings).enabled

  @doc false
  # Whether agents may drive devices in `settings` (a document
  # `HalC2.Settings.for_project/1` resolved, so a project's
  # `enableAgentDeviceAccess` override already stands in it): the plugin's
  # setting, the old top-level key until the migration moves it, and never
  # while the plugin is recorded off.
  def agent_access?(settings) do
    plugin = get_in(settings, ["plugins", "devices"]) || %{}
    own = plugin["settings"] || %{}

    plugin["enabled"] != false and
      (settings["enableAgentDeviceAccess"] == true or
         (not is_boolean(settings["enableAgentDeviceAccess"]) and
            own["agentAccessEnabled"] == true))
  end

  @legacy ~w(enableDeviceSupport enableAgentDeviceAccess deviceOnboardingCompleted deviceHosts)

  defp update_settings(changes) do
    {settings, version} = HalC2.Settings.get()
    plugin = get_in(settings, ["plugins", "devices"]) || %{}

    # What an unmigrated document still holds at the top level moves under
    # the plugin's own settings instead of being dropped with its keys.
    moved =
      %{
        "enabled" => settings["enableDeviceSupport"],
        "agentAccessEnabled" => settings["enableAgentDeviceAccess"],
        "onboardingCompleted" => settings["deviceOnboardingCompleted"],
        "deviceHosts" => settings["deviceHosts"]
      }
      |> Map.reject(fn {_, value} -> value == nil end)

    own = moved |> Map.merge(plugin["settings"] || %{}) |> Map.merge(changes)

    next =
      settings
      |> Map.drop(@legacy)
      |> Map.put(
        "plugins",
        Map.put(settings["plugins"] || %{}, "devices", Map.put(plugin, "settings", own))
      )

    # `device.configure` is the Devices plugin's own settings entry point, so
    # it writes its plugin's settings as the host does (`HalC2.Plugins`'
    # `update_config`), not as a client editing the document.
    case HalC2.Settings.put(next, version, :host) do
      {:ok, _} -> {:ok, next}
      {:error, :stale} -> update_settings(changes)
      # A settings.json the MC cannot read refuses the save (`ServerSettingsError`).
      {:error, _} = error -> error
    end
  end

  # --- errors ----------------------------------------------------------------------------

  defp host_unavailable(host, reason),
    do:
      {:error,
       %{
         "_tag" => "DeviceHostUnavailableError",
         "hostId" => host,
         "reason" => reason,
         "message" => "Device host #{host} is unavailable: #{reason}"
       }}

  @doc false
  def operation_error(operation, reason, cause, exit_code \\ nil) do
    explanation =
      case reason do
        "command_failed" ->
          "The device command failed#{if exit_code, do: " (exit code #{exit_code})"}."

        "request_failed" ->
          "Could not communicate with device support. Try refreshing devices."

        "invalid_payload" ->
          "The device request could not be encoded."

        "settings_failed" ->
          "Could not read or save device settings."

        "hub_rejected" ->
          "The device hub could not complete the request."
      end

    %{
      "_tag" => "DeviceOperationError",
      "operation" => operation,
      "reason" => reason,
      "cause" => cause_text(cause),
      "message" => "Device #{operation} failed: #{explanation}"
    }
    |> then(&if(exit_code, do: Map.put(&1, "exitCode", exit_code), else: &1))
  end

  defp cause_text(%{stderr: stderr}), do: String.slice(stderr, 0, 2000)
  defp cause_text(%{} = map), do: map
  defp cause_text(text) when is_binary(text), do: text
  defp cause_text(other), do: inspect(other)

  # What the hub and the emulator said goes to whoever opened the device, to act on.
  defp boot_error(id, result) do
    nested = for error <- result["errors"] || [], key <- ["message", "error"], do: error[key]

    error =
      [result["error"] | nested]
      |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
      |> Enum.join("\n\n")

    output = error |> HalC2.Redact.text() |> cut(@boot_output)

    reason =
      cond do
        error =~ ~r/insufficient.*(?:disk|space)|not enough.*(?:disk|space)|no space left/i ->
          "disk_space"

        error =~ ~r/timed? out|timeout/i ->
          "timeout"

        true ->
          "launch_failed"
      end

    explanation =
      %{
        "disk_space" => "There is not enough free disk space on the environment server.",
        "timeout" => "The device did not become ready in time.",
        "launch_failed" =>
          "The simulator or emulator could not start. Check its configuration on the environment server."
      }[reason]

    %{
      "_tag" => "DeviceBootError",
      "hostId" => @local,
      "deviceId" => id,
      "reason" => reason,
      "cause" => output,
      "message" =>
        "Device #{id} failed to boot: #{explanation}" <>
          if(output == "", do: "", else: "\n\n" <> output)
    }
  end

  defp cut(text, limit) do
    if String.length(text) > limit, do: String.slice(text, 0, limit - 1) <> "…", else: text
  end

  defp reason(%{"reason" => reason, "_tag" => "DeviceHostUnavailableError"}), do: reason
  defp reason(%{"message" => message}), do: message

  @doc "The time a session opened now has."
  def now, do: DateTime.utc_now() |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()

  # --- server ------------------------------------------------------------------------------

  @impl true
  def init(nil) do
    # The hub is linked through Exile; its exit arrives as a message, not a crash.
    Process.flag(:trap_exit, true)
    HalC2.Settings.watch(self())
    settings = settings()

    view =
      %{
        "supportsHostRetry" => true,
        "supportsToolUpdate" => true,
        "supportsToolInspection" => true,
        "supportsSimlockHosts" => false,
        "simlockHosts" => [],
        "hosts" => [],
        "hostStatus" => if(settings.enabled, do: "idle", else: "disabled"),
        "hostStatuses" => %{},
        "devices" => [],
        "sessions" => [],
        "bootingDevices" => [],
        "onboardingCompleted" => settings.onboarding,
        "agentAccessEnabled" => settings.agent,
        "hubBasePath" => hub_base_path(),
        "revision" => 0
      }

    state = %{
      view: view,
      settings: settings,
      pools: @no_pools,
      watchers: %{},
      hub: nil,
      hub_process: nil,
      restarts: HubRestarts.new(Application.get_env(:hal_c2, :device_hub_restart_base, 1_000)),
      restart_timer: nil,
      agent: nil,
      jobs: %{}
    }

    # A server that starts again has its pools' devices listed again.
    GenServer.cast(Simlock, :publish)
    {:ok, %{state | view: with_hosts(view, state)}}
  end

  # Before Simlock pools the state had none — and its view none of their keys,
  # which `with_pools/2` maps and updates — and the first handover after a hot
  # load crashed this server on the missing keys. A state that gains pools here
  # asks for them again once it runs, as a started server does: Simlock answers
  # with a call back into this server, which is suspended until then.
  @impl true
  def code_change(_old, state, _extra) do
    view =
      state.view
      |> Map.put_new("supportsSimlockHosts", false)
      |> Map.put_new("simlockHosts", [])

    state = %{state | view: view}

    if is_map_key(state, :pools) do
      {:ok, state}
    else
      send(self(), :publish_pools_after_code_change)
      {:ok, Map.put(state, :pools, @no_pools)}
    end
  end

  @impl true
  def handle_call({:subscribe, pid, ref}, _from, state) do
    watchers = HalC2.Watchers.add(state.watchers, pid, ref)
    {:reply, {:ok, state.view}, %{state | watchers: watchers}}
  end

  def handle_call(:state, _from, state), do: {:reply, state.view, state}

  def handle_call(:hub_origin, _from, state),
    do: {:reply, state.hub && state.hub["origin"], state}

  def handle_call(:refresh_hosts, _from, state) do
    state = publish(state, &with_hosts(&1, state))
    {:reply, state.view, state}
  end

  def handle_call({:pools, pools}, _from, state),
    do: {:reply, :ok, publish(%{state | pools: pools}, & &1)}

  def handle_call({:settings, settings}, _from, state) do
    state = apply_settings(state, read_settings(settings))
    {:reply, :ok, state}
  end

  def handle_call(:ensure_hub, from, state) do
    cond do
      not state.settings.enabled ->
        {:reply,
         host_unavailable(
           @local,
           "Device support is off. Enable it in the Device panel before installing or starting device tools."
         ), state}

      state.hub ->
        {:reply, {:ok, state.hub}, state}

      true ->
        {:noreply, await_job(state, :hub, from, &hub_job/0)}
    end
  end

  def handle_call(:ensure_agent, from, state) do
    if state.hub do
      %{hub: %{"node" => node}, agent: agent} = state
      stopping = state[:agent_stop]
      {:noreply, await_job(state, :agent, from, fn -> agent_job(node, agent, stopping) end)}
    else
      {:reply, host_unavailable(@local, "The device hub is not running."), state}
    end
  end

  def handle_call(:hub_running?, _from, state), do: {:reply, state.hub_process != nil, state}

  def handle_call({:spawn_hub, node, entry}, _from, state) do
    port = free_port()

    cmd = [
      node,
      entry,
      "--port",
      "#{port}",
      "--host",
      "127.0.0.1",
      "--hide-sidebar",
      "--hide-boot-device"
    ]

    case HalC2.Subprocess.start(cmd,
           env: host_env() ++ runtime_env() ++ [{"FORCE_COLOR", "0"}, {"NO_COLOR", "1"}],
           scope: false
         ) do
      {:ok, sub} ->
        stop_hub(state)
        restarts = HubRestarts.started(state.restarts, monotonic())

        {:reply, {:ok, "http://127.0.0.1:#{port}"},
         %{state | hub_process: sub, restarts: restarts}}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  # `missing` is what the listing could not say (`HalC2.Devices.Listing`). It stands until
  # the next listing.
  def handle_call({:devices, devices, missing}, _from, state) do
    if state.settings.enabled do
      state =
        state
        |> Map.put(:missing, missing)
        |> publish(fn view ->
          known = Enum.filter(view["devices"], &(&1["hostId"] == @local))

          view
          |> with_hosts(state)
          |> Map.put("devices", Listing.keep_known(devices, known, missing))
          |> put_status("ready", nil)
        end)

      {:reply, state.view, state}
    else
      {:reply, state.view, state}
    end
  end

  def handle_call({:open, session}, _from, state) do
    if state.settings.enabled do
      state =
        publish(state, fn view ->
          sessions =
            Enum.reject(
              view["sessions"],
              &(Map.take(&1, ~w(threadId hostId deviceId)) ==
                  Map.take(session, ~w(threadId hostId deviceId)))
            )

          %{view | "sessions" => sessions ++ [session]}
        end)

      {:reply, {:ok, session}, state}
    else
      {:reply,
       host_unavailable(@local, "Device support was turned off while the device was opening."),
       state}
    end
  end

  # The daemon a session still open is held in; a session closed or opened again since it
  # was read is no longer that one.
  def handle_call({:holder, session}, _from, state) do
    reply = if session in state.view["sessions"], do: {:ok, state.agent}, else: :gone
    {:reply, reply, state}
  end

  def handle_call({:closed, session}, _from, state) do
    state = publish(state, &%{&1 | "sessions" => List.delete(&1["sessions"], session)})
    {:reply, :ok, state}
  end

  # Sessions on a powered-off device are stale in every thread.
  def handle_call({:powered_off, id}, _from, state) do
    state =
      publish(state, fn view ->
        %{
          view
          | "devices" =>
              Enum.map(
                view["devices"],
                &if(&1["hostId"] == @local and &1["id"] == id,
                  do: %{&1 | "booted" => false},
                  else: &1
                )
              ),
            "sessions" =>
              Enum.reject(view["sessions"], &(&1["hostId"] == @local and &1["deviceId"] == id))
        }
      end)

    {:reply, :ok, state}
  end

  @impl true
  def handle_cast({:unsubscribe, pid, ref}, state) do
    watchers = HalC2.Watchers.remove(state.watchers, pid, ref)
    {:noreply, %{state | watchers: watchers}}
  end

  def handle_cast({:status, status, detail}, state) do
    if state.settings.enabled,
      do: {:noreply, publish(state, &put_status(&1, status, detail))},
      else: {:noreply, state}
  end

  def handle_cast({:booting, device}, state) do
    {:noreply,
     publish(state, &%{&1 | "bootingDevices" => [device | without(&1["bootingDevices"], device)]})}
  end

  def handle_cast({:booted, device}, state),
    do:
      {:noreply,
       publish(state, &%{&1 | "bootingDevices" => without(&1["bootingDevices"], device)})}

  @impl true
  def handle_info({:hal_c2_settings, _mc, settings}, state),
    do: {:noreply, apply_settings(state, read_settings(settings))}

  # Asked in `code_change/3`, run only once this server is resumed.
  def handle_info(:publish_pools_after_code_change, state) do
    GenServer.cast(Simlock, :publish)
    {:noreply, state}
  end

  def handle_info({:subprocess_lines, _reader, _lines}, %{hub_process: sub} = state)
      when sub != nil do
    HalC2.Subprocess.ack(sub)
    {:noreply, state}
  end

  # A hub that exits on its own is restarted after a wait that grows while it keeps exiting
  # soon after starting (`HalC2.Devices.HubRestarts`); a refresh in the meantime starts it
  # at once. A hub still starting is the hub job's to report, which it does once it sees
  # the hub gone.
  def handle_info({:subprocess_eof, reader}, %{hub_process: %{reader: reader}} = state) do
    stop_hub(state)
    state = %{state | hub: nil, hub_process: nil}
    {:noreply, if(state.jobs[:hub], do: state, else: elem(restart_later(state), 0))}
  end

  def handle_info(:restart_hub, state) do
    state = %{state | restart_timer: nil}

    if state.settings.enabled and state.hub == nil and state.jobs[:hub] == nil do
      %Task{ref: ref} = Task.async(&hub_job/0)
      {:noreply, put_in(state.jobs[:hub], {ref, []})}
    else
      {:noreply, state}
    end
  end

  # The hub's exit status can come before its output ends. Taking it ends what the hub
  # left (`HalC2.Subprocess.exit_status/2`), and `stop_hub/1` returns at once on a hub
  # whose status was taken.
  def handle_info({ref, result} = message, state) when is_reference(ref) do
    if state.hub_process && HalC2.Subprocess.exit_status(state.hub_process, message) != :error do
      {:noreply, state}
    else
      Process.demonitor(ref, [:flush])
      {:noreply, finish_job(state, ref, result)}
    end
  end

  # Exile monitors the hub's process for this server, so a hub that ends normally says so
  # here too, under a ref no job has: that is no failure.
  def handle_info({:DOWN, ref, :process, pid, reason}, state) do
    job? = Enum.any?(state.jobs, fn {_, {job, _}} -> job == ref end)

    cond do
      Map.has_key?(state.watchers, pid) ->
        {:noreply, %{state | watchers: Map.delete(state.watchers, pid)}}

      job? or reason != :normal ->
        Logger.warning("device job failed: #{inspect(reason)}")

        {:noreply,
         finish_job(state, ref, host_unavailable(@local, "Device support failed unexpectedly."))}

      true ->
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  # The daemon stops while the hub does: a hub slow to stop must not leave the daemon, a
  # process of its own, running after the MC.
  def terminate(_reason, state) do
    state = state |> stop_agent() |> stop_left()
    stop_hub(state)
    await_stop(state[:agent_stop], @daemon_stop_timeout + 1_000)
  end

  defp await_job(state, kind, from, fun) do
    case state.jobs[kind] do
      {ref, waiters} ->
        put_in(state.jobs[kind], {ref, [from | waiters]})

      nil ->
        %Task{ref: ref} = Task.async(fun)
        put_in(state.jobs[kind], {ref, [from]})
    end
  end

  defp finish_job(state, ref, result) do
    case Enum.find(state.jobs, fn {_, {job, _}} -> job == ref end) do
      nil ->
        state

      {kind, {_, waiters}} ->
        state = %{state | jobs: Map.delete(state.jobs, kind)}

        {state, result} =
          case {kind, result, state.settings.enabled} do
            {_, {:ok, _}, false} ->
              {shut_down(state), host_unavailable(@local, @off_while_starting)}

            # Turning support off stops the hub the job waits for.
            {:hub, {:error, :exited}, false} ->
              {state, host_unavailable(@local, @off_while_starting)}

            # The hub can exit after it answered and before its job's result is handled.
            {:hub, {:ok, _}, _} when state.hub_process == nil ->
              hub_exited(state)

            {:hub, {:error, :exited}, _} ->
              hub_exited(state)

            {:hub, {:ok, hub}, _} ->
              state = %{state | hub: hub}
              {publish(state, &put_status(&1, "ready", nil)), result}

            {:agent, {:ok, agent}, _} when agent == state.agent ->
              {state, result}

            {:agent, {:ok, agent}, _} ->
              state = %{state | agent: agent}
              {publish(state, &(&1 |> with_hosts(state) |> put_status("ready", nil))), result}

            {:hub, {:error, error}, _} ->
              stop_hub(state)
              state = %{state | hub_process: nil}
              {publish(state, &put_status(&1, "failed", reason(error))), result}

            {:agent, {:error, error}, _} ->
              state = %{state | agent: nil}
              {publish(state, &put_status(&1, "failed", reason(error))), result}
          end

        for waiter <- waiters, do: GenServer.reply(waiter, result)
        state
    end
  end

  defp apply_settings(state, settings) when settings == state.settings, do: state

  defp apply_settings(state, settings) do
    previous = state.settings

    state =
      cond do
        not settings.enabled -> shut_down(state)
        previous.agent and not settings.agent -> stop_agent(state)
        true -> state
      end

    state = %{state | settings: settings}
    state = if settings.enabled, do: state, else: Map.delete(state, :missing)

    publish(state, fn view ->
      view =
        if settings.enabled == previous.enabled do
          view
        else
          view
          |> Map.merge(%{
            "hostStatus" => if(settings.enabled, do: "idle", else: "disabled"),
            "hostStatuses" => %{},
            "devices" => if(settings.enabled, do: view["devices"], else: []),
            "sessions" => if(settings.enabled, do: view["sessions"], else: []),
            "bootingDevices" => if(settings.enabled, do: view["bootingDevices"], else: [])
          })
          |> Map.delete("hostStatusDetail")
        end

      view
      |> Map.merge(%{
        "agentAccessEnabled" => settings.agent,
        "onboardingCompleted" => settings.onboarding
      })
      |> with_hosts(state)
    end)
  end

  defp shut_down(state) do
    state = stop_agent(state)
    stop_hub(state)
    if state.restart_timer, do: Process.cancel_timer(state.restart_timer)
    %{state | hub: nil, hub_process: nil, restart_timer: nil}
  end

  # A hub that exited while its job ran: the job's waiters hear when it restarts.
  defp hub_exited(state) do
    {state, detail} = restart_later(state)
    {state, host_unavailable(@local, detail)}
  end

  # Schedules the restart of a hub that exited, with what clients are told; nothing while
  # device support is off. It replaces any restart still waiting, so each exit's wait counts.
  defp restart_later(%{settings: %{enabled: false}} = state), do: {state, nil}

  defp restart_later(state) do
    if state.restart_timer, do: Process.cancel_timer(state.restart_timer)
    {delay, restarts} = HubRestarts.exited(state.restarts, monotonic())
    timer = Process.send_after(self(), :restart_hub, delay)
    detail = "The device hub stopped. Restarting it in #{seconds(delay)}."
    state = %{state | restarts: restarts, restart_timer: timer}
    {publish(state, &put_status(&1, "failed", detail)), detail}
  end

  defp monotonic, do: System.monotonic_time(:millisecond)

  defp seconds(ms) when ms < 1_000, do: "#{ms} ms"
  defp seconds(1_000), do: "1 second"
  defp seconds(ms), do: "#{div(ms, 1_000)} seconds"

  defp stop_agent(%{agent: nil} = state), do: state
  # `agent_stop` is the process that stops the last daemon.
  defp stop_agent(state),
    do: state |> Map.put(:agent_stop, stop_daemon(state.agent)) |> Map.put(:agent, nil)

  # With no daemon of its own to stop, the MC stops the one an earlier MC left, unless the
  # daemon it had is still being stopped.
  defp stop_left(state) do
    if is_pid(state[:agent_stop]) and Process.alive?(state.agent_stop) do
      state
    else
      {:ok, pid} = Task.start(&stop_left_daemon/0)
      Map.put(state, :agent_stop, pid)
    end
  end

  defp stop_hub(%{hub_process: nil}), do: :ok
  defp stop_hub(%{hub_process: sub}), do: HalC2.Subprocess.stop(sub)

  # This machine, then each configured SSH host, reported unavailable.
  defp with_hosts(view, state) do
    unavailable = fn config ->
      reason = ssh_reason(config)

      %{
        "id" => config["id"],
        "kind" => "ssh",
        "label" => config["label"] || config["id"],
        "platforms" =>
          for(
            platform <- ~w(ios android),
            do: %{"platform" => platform, "available" => false, "reason" => reason}
          ),
        "hubInstalled" => false,
        "agentDeviceInstalled" => false
      }
    end

    local =
      %{
        "id" => @local,
        "kind" => "local",
        "label" => "This machine",
        "platforms" =>
          for platform <- ~w(ios android) do
            case platform_reason(platform) do
              nil -> %{"platform" => platform, "available" => true}
              reason -> %{"platform" => platform, "available" => false, "reason" => reason}
            end
          end
      }
      |> Map.merge(local_tools(view, state))

    ssh_statuses =
      if state.settings.enabled,
        do:
          for(
            config <- state.settings.ssh,
            into: %{},
            do: {config["id"], %{"status" => "failed", "detail" => ssh_reason(config)}}
          ),
        else: %{}

    %{
      view
      | "hosts" => [local | Enum.map(state.settings.ssh, unavailable)],
        "hostStatuses" =>
          view["hostStatuses"]
          |> Map.take([@local])
          |> Map.merge(ssh_statuses)
    }
  end

  # The tool versions on this machine. Those that cannot be read stay as last known, and the
  # host says so.
  defp local_tools(view, state) do
    known = Enum.find(view["hosts"], %{}, &(&1["id"] == @local))["tools"]
    running = %{"hub" => state.hub != nil, "agent" => state.agent != nil}

    {tools, errors} =
      Enum.reduce(@tools, {known || %{}, []}, fn {tool, spec}, {tools, errors} ->
        case ToolVersions.list(tool_root(tool), tool_entry(tool)) do
          {:ok, installed} ->
            version = %{
              "requiredVersion" => spec.version,
              "installedVersions" => installed,
              "runningVersion" => if(running[tool], do: spec.version)
            }

            {Map.put(tools, tool, version), errors}

          {:error, reason} ->
            {tools, ["#{spec.name}: #{reason}" | errors]}
        end
      end)

    has? = &(@tools[&1].version in (get_in(tools, [&1, "installedVersions"]) || []))
    host = %{"hubInstalled" => has?.("hub"), "agentDeviceInstalled" => has?.("agent")}
    # Clients take the versions of both tools or none.
    host = if map_size(tools) == map_size(@tools), do: Map.put(host, "tools", tools), else: host

    if errors == [],
      do: host,
      else:
        Map.put(
          host,
          "toolInspectionError",
          "The installed tool versions could not be read (#{Enum.join(errors, "; ")}). " <>
            "Installed tools have not been changed."
        )
  end

  defp put_status(view, status, detail) do
    entry = if detail, do: %{"status" => status, "detail" => detail}, else: %{"status" => status}

    view = %{
      view
      | "hostStatus" => status,
        "hostStatuses" => Map.put(view["hostStatuses"], @local, entry)
    }

    if detail,
      do: Map.put(view, "hostStatusDetail", detail),
      else: Map.delete(view, "hostStatusDetail")
  end

  defp without(devices, device), do: Enum.reject(devices, &(&1["id"] == device["id"]))

  defp publish(state, fun) do
    view =
      state.view
      |> fun.()
      |> with_missing(state[:missing])
      |> with_pools(state)
      |> Map.put("revision", state.view["revision"] + 1)

    HalC2.Watchers.notify(state.watchers, {:hal_c2_devices, node(), view})
    %{state | view: view}
  end

  # What the last listing may have left out, which a host that is ready again after its hub or
  # agent tools started still says. A failure's own detail goes first.
  defp with_missing(%{"hostStatuses" => %{@local => local}} = view, %{} = missing) do
    view =
      if local["status"] == "ready" and local["detail"] == nil,
        do: put_status(view, "ready", missing.detail),
        else: view

    put_in(view, ["hostStatuses", @local, "incompletePlatforms"], missing.platforms)
  end

  defp with_missing(view, _missing), do: view

  # This machine's devices, then the pools' as they were last handed over.
  defp with_pools(view, %{pools: pools, settings: settings}) do
    pools = if settings.enabled, do: pools, else: %{@no_pools | "supports" => pools["supports"]}
    local = fn key -> Enum.filter(view[key], &(&1["hostId"] == @local)) end
    before = Enum.map(view["simlockHosts"], & &1["id"])

    %{
      view
      | "supportsSimlockHosts" => pools["supports"],
        "simlockHosts" => pools["hosts"],
        "hostStatuses" =>
          view["hostStatuses"] |> Map.drop(before) |> Map.merge(pools["statuses"]),
        "devices" => local.("devices") ++ pools["devices"],
        "sessions" => Enum.sort_by(local.("sessions") ++ pools["sessions"], & &1["openedAt"]),
        "bootingDevices" => local.("bootingDevices") ++ pools["booting"]
    }
  end

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end
end
