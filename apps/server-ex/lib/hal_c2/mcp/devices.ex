defmodule HalC2.Mcp.Devices do
  @moduledoc """
  The `device_*` MCP tools: an agent lists, opens, screenshots and closes this
  MC's simulators and emulators (`HalC2.Devices`).

  `device_open` shows the device in the user's Device panel and returns the
  agent-device command pinned to it, which is how the agent drives it; a screenshot
  comes back as image content (`{:ok, structured, content}`). Agents get the tools
  only where the user allowed it: `enableAgentDeviceAccess`, or the thread's
  project override of it.

  A `hostId` argument is a host's id, or its label as the user calls it; every tool
  takes it the same way (`with_host/2`).
  """

  @tools ~w(device_list device_open device_screenshot device_close)
  @local "local"
  # How much of the hosts and their labels an error repeats to an agent.
  @named_hosts 10
  @named_length 64

  def names, do: @tools

  def call(name, args, caller) do
    if allowed?(caller.thread_id) do
      case run(name, args || %{}, caller) do
        {:error, %{"_tag" => tag} = error} -> {:error, tag, error["message"] || tag}
        {:error, tag, message} -> {:error, tag, message}
        result -> result
      end
    else
      unavailable("Agent device access is turned off for this environment.")
    end
  end

  defp run("device_list", args, caller) do
    with {:ok, state} <- listed(),
         {:ok, args} <- with_host(args, state) do
      host = args["hostId"]
      mine = &(host == nil or &1 == host)

      {:ok,
       %{
         "hostStatuses" => Map.filter(state["hostStatuses"], fn {id, _} -> mine.(id) end),
         "hosts" => Enum.filter(hosts(state), &mine.(&1["id"])),
         "devices" => Enum.filter(state["devices"], &mine.(&1["hostId"])),
         "open" =>
           for(
             session <- state["sessions"],
             session["threadId"] == caller.thread_id,
             do: Map.take(session, ~w(hostId deviceId))
           )
       }}
    end
  end

  # Agent access is checked before anything boots or a session is recorded.
  defp run("device_open", args, caller) do
    with {:ok, state} <- listed(),
         {:ok, args} <- with_host(args, state),
         {:ok, target} <- pick(state, args, caller.thread_id),
         :ok <- drivable(caller.thread_id, target),
         {:ok, session} <-
           HalC2.Devices.open(%{
             "threadId" => caller.thread_id,
             "hostId" => target["hostId"],
             "deviceId" => target["id"],
             "platform" => target["platform"]
           }),
         # An Android virtual device changes id as it boots, and the agent's session goes
         # by the id the device is listed under in the thread.
         {:ok, agent_args, command} <-
           HalC2.Devices.agent_target(caller.thread_id, session["hostId"], session["deviceId"]) do
      device =
        Enum.find(
          HalC2.Devices.state()["devices"],
          &(&1["hostId"] == session["hostId"] and &1["id"] == session["deviceId"])
        ) || target

      target_args = target_args(device) ++ agent_args

      {:ok,
       %{
         "device" => device,
         "agentDevice" => %{"command" => command, "targetArgs" => target_args},
         "quickStart" => quick_start(device, target_args, command)
       }}
    end
  end

  defp run("device_screenshot", args, caller) do
    state = HalC2.Devices.state()

    with {:ok, args} <- with_host(args, state),
         {:ok, target} <- screenshot_target(args, state["sessions"], caller.thread_id),
         {:ok, device, png} <- screenshot(target) do
      {width, height} = png_size(png)
      metadata = %{"mimeType" => "image/png", "width" => width, "height" => height}
      structured = %{"device" => device, "screenshot" => metadata}

      {:ok, structured,
       [
         %{"type" => "text", "text" => JSON.encode!(structured)},
         %{"type" => "image", "data" => Base.encode64(png), "mimeType" => "image/png"}
       ]}
    end
  end

  defp run("device_close", args, caller) do
    with {:ok, args} <- with_host(args, HalC2.Devices.state()),
         {:ok, _} <-
           args
           |> Map.take(~w(hostId deviceId shutdown))
           |> Map.put("threadId", caller.thread_id)
           |> HalC2.Devices.close(),
         do: {:ok, %{}}
  end

  # A pool's device has no agent session until it is leased, which readies one.
  defp drivable(thread, %{"hostId" => @local, "id" => id}) do
    with {:ok, _args, _command} <- HalC2.Devices.agent_target(thread, @local, id), do: :ok
  end

  defp drivable(_thread, _target), do: :ok

  # The device named, or the one the thread opened last.
  defp screenshot_target(%{"deviceId" => id} = args, _sessions, _thread) when is_binary(id),
    do: {:ok, %{"hostId" => args["hostId"] || @local, "deviceId" => id}}

  defp screenshot_target(args, sessions, thread) do
    sessions
    |> Enum.filter(&(&1["threadId"] == thread and args["hostId"] in [nil, &1["hostId"]]))
    |> List.last()
    |> case do
      nil -> unavailable("No device is open in this thread. Call device_open first.")
      session -> {:ok, session}
    end
  end

  # A hub that refuses has most often lost the device: it powered off, or booted again
  # under another id.
  defp screenshot(target) do
    with {:error, %{"reason" => "hub_rejected", "cause" => cause} = error} <-
           HalC2.Devices.screenshot(target) do
      message =
        "Device screenshot failed: the device hub refused it. #{cause} " <>
          "Call device_list for current ids, or device_open to open the device again."

      {:error, %{error | "message" => message}}
    end
  end

  # `args` with its `hostId` as the id of one of the hosts `state` lists: that id, or the
  # one host labelled so, whatever the letter case.
  defp with_host(%{"hostId" => named} = args, state) when is_binary(named) do
    hosts = hosts(state)
    label = &(&1 |> String.trim() |> String.downcase())

    with nil <- Enum.find(hosts, &(&1["id"] == named)),
         [] <- Enum.filter(hosts, &(label.(&1["label"]) == label.(named))) do
      unavailable("No device host is called #{cut(named)}. The hosts are #{host_names(hosts)}.")
    else
      %{"id" => id} ->
        {:ok, %{args | "hostId" => id}}

      [%{"id" => id}] ->
        {:ok, %{args | "hostId" => id}}

      shared ->
        unavailable(
          "More than one device host is called #{cut(named)}: #{host_names(shared)}. " <>
            "Pass the id of the one you mean as hostId."
        )
    end
  end

  defp with_host(args, _state), do: {:ok, args}

  defp hosts(state), do: state["hosts"] ++ state["simlockHosts"]

  # Each host as `label (id)`.
  defp host_names(hosts) do
    names = Enum.map(hosts, &"#{cut(&1["label"])} (#{&1["id"]})")
    {named, more} = Enum.split(names, @named_hosts)
    Enum.join(if(more == [], do: named, else: named ++ ["#{length(more)} more"]), ", ")
  end

  defp cut(text), do: String.slice(text, 0, @named_length)

  defp listed do
    with {:ok, state} <- HalC2.Devices.list(%{}) do
      if state["hostStatus"] == "disabled",
        do:
          unavailable(
            "Device support is off. Ask the user to enable it in the Device panel before installing or starting device tools."
          ),
        else: {:ok, state}
    end
  end

  defp pick(state, args, thread) do
    with {:error, _, _} = error <- pick_listed(offered(state, args, thread), args) do
      # A pool that lists nothing says why: a token that cannot be read, for one.
      case state["hostStatuses"][args["hostId"]] do
        %{"status" => "failed", "detail" => reason} -> unavailable(reason)
        _ -> error
      end
    end
  end

  # A device another thread leased from a pool is offered by its id alone: this thread is to
  # lease one of its own.
  defp offered(state, %{"deviceId" => id}, _thread) when is_binary(id), do: state["devices"]

  defp offered(state, _args, thread) do
    own = for %{"threadId" => ^thread} = s <- state["sessions"], do: {s["hostId"], s["deviceId"]}

    Enum.reject(state["devices"], fn device ->
      device["hostId"] != @local and device["booted"] and
        {device["hostId"], device["id"]} not in own
    end)
  end

  defp pick_listed(devices, %{"deviceId" => id} = args) when is_binary(id) do
    host = args["hostId"] || @local

    case Enum.find(devices, &(&1["hostId"] == host and &1["id"] == id)) do
      nil -> unavailable("No device #{id} on host #{host}. Call device_list for current ids.")
      device -> {:ok, device}
    end
  end

  defp pick_listed(devices, args) do
    host = args["hostId"] || @local
    platform = args["platform"]

    candidates =
      Enum.filter(devices, &(&1["hostId"] == host and platform in [nil, &1["platform"]]))

    cond do
      candidates == [] and platform == nil ->
        unavailable("No simulators or emulators were found. Call device_list to see why.")

      candidates == [] ->
        unavailable(
          "No #{platform} devices were found on host #{host}. Call device_list to see why."
        )

      platform == nil and length(Enum.uniq_by(candidates, & &1["platform"])) > 1 ->
        unavailable("Both iOS and Android devices are available; pass platform or deviceId.")

      true ->
        {:ok, Enum.find(candidates, & &1["booted"]) || hd(candidates)}
    end
  end

  # The session of a pool's device is of that device alone.
  defp target_args(%{"hostId" => host}) when host != @local, do: []
  defp target_args(%{"platform" => "ios", "id" => id}), do: ["--platform", "ios", "--udid", id]
  defp target_args(%{"id" => id}), do: ["--platform", "android", "--serial", id]

  # The one place the agent learns how to drive the device, so threads that never
  # open one never pay for it.
  defp quick_start(device, target_args, command) do
    executable = shell_word(command)
    target = Enum.map_join(target_args, " ", &shell_word/1)

    shown =
      if device["hostId"] == @local,
        do: "The user is watching #{device["name"]} (#{device["version"]}) in the Device panel.",
        else:
          "#{device["name"]} (#{device["version"]}) is leased from a Simlock pool for this thread. " <>
            "HAL-C2 cannot show it to the user. Call device_close when done: it is then wiped and returned."

    notes =
      if device["platform"] == "ios",
        do:
          "First use builds an XCTest runner and can take a couple of minutes; later commands are fast.",
        else: "The Android snapshot helper installs itself on first use."

    Enum.join(
      [
        shown,
        "Drive it with #{executable}. Use this exact executable path; login shells may reset PATH. Always pass #{target}.",
        "Typical loop:",
        "  #{executable} open <bundle-or-package-id> #{target}     # or: open <app> <deep-link-url>",
        "  #{executable} snapshot -i #{target}                     # accessibility tree with @eN refs",
        "  #{executable} click @e3 #{target}",
        "  #{executable} fill @e5 \"text\" #{target}",
        "  #{executable} screenshot \"$TMPDIR/shot.png\" #{target}        # or call device_screenshot",
        "  #{executable} install <app> <path-to-.app-or-.apk> #{target}",
        "Prefer snapshot refs over coordinates. Run #{executable} help for workflow guides and #{executable} <command> --help for flags.",
        "Run every launch, tap, screenshot and recording through #{executable}, not simctl, adb, xcrun or serve-sim; those stay for builds, installs and logs, and for device actions only when the user asks.",
        "For remote hosts, arrange builds, app installation, and any Metro reverse forwarding yourself. HAL-C2 provides discovery, streaming, and control only.",
        "Keep the returned --config and --session flags on every command. Other hosts can be used concurrently; opening one does not switch these commands.",
        notes
      ],
      "\n"
    )
  end

  defp shell_word(word) do
    if word =~ ~r/^[a-zA-Z0-9_.\/:-]+$/,
      do: word,
      else: "'" <> String.replace(word, "'", ~S('"'"')) <> "'"
  end

  # Width and height from the IHDR chunk; anything else reports 0×0.
  defp png_size(<<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, _::32, "IHDR", w::32, h::32, _::binary>>),
    do: {w, h}

  defp png_size(_), do: {0, 0}

  # A project's own setting wins over the environment's, as in `resolveProjectSettings`:
  # the Devices plugin's `agentAccessEnabled`, with the project's
  # `enableAgentDeviceAccess` override over it, and never while the plugin is off.
  defp allowed?(thread_id) do
    project =
      case thread_row(thread_id) do
        {"thread", %{"projectId" => project}} -> project
        _ -> nil
      end

    HalC2.Devices.agent_access?(HalC2.Settings.for_project(project))
  end

  defp thread_row(thread_id) do
    HalC2.Shell.row(node(), thread_id)
  rescue
    ArgumentError -> nil
  end

  defp unavailable(reason), do: {:error, "DeviceToolUnavailableError", reason}
end
