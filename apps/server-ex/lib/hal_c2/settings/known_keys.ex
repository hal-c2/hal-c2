defmodule HalC2.Settings.KnownKeys do
  @moduledoc """
  Keeps what a client does not know when it writes the settings document back.

  A client saves the whole document it read. One that decodes it with a schema drops
  every key its schema lacks, so a missing key means either that the user reset it or
  that the client is older than the key (upstream #24472), and nothing a client sends
  says which it is. The document it reads therefore carries a probe: a reserved
  `projectSettingsOverrides` entry (`probe_id/0`) holding every key some project
  overrides, and one no schema has. What the client sends back of it says what it knows:

    * the key no schema has came back: the client edits the JSON as it is, and
      whatever it left out it removed;
    * the entry came back without it: the client knows the keys still in the entry. Any
      other key of a project's overrides stays as stored;
    * no entry: the document was not read with `client_view/1`, and is taken as sent.

  A schema writes every setting it knows whether or not the user changed it, so outside
  the overrides a key such a client left out is one it does not know. The exceptions are
  the optional keys listed here, which every client with a schema has always known. Do
  not list a newer optional key: a client from before it would then remove it.
  """

  @probe "hal-c2:known-keys"
  @unknown "hal-c2:unknown"

  # An override every client that has overrides knows, so that the entry never comes
  # back empty: clients drop an empty one.
  @anchor %{"newWorktreesStartFromOrigin" => true}

  # Older maps some clients fill in from every override entry, the probe included.
  @derived ~w(projectAgentBrowserAccessOverrides projectAutoPullOverrides projectScriptOverrides)

  # Optional keys, by where they are.
  @top ~w(defaultThreadEnvMode)
  @activity ~w(baseProfile)
  @activity_overrides ~w(automaticGitFetchInterval providerHealthRefreshInterval
                         hostPowerMonitorActiveInterval hostPowerMonitorIdleInterval
                         idleClientTtl pauseWhenHostLocked pauseWhenHostLowPower
                         pauseWhenClientLowPower pauseWhenOnBattery)
  @instance ~w(displayName accentColor environment enabled config)
  @connector ~w(enabled command args env url headers)

  @doc "The id of the reserved override entry, which no project has."
  def probe_id, do: @probe

  @doc "The settings as a client reads them: `settings` with the probe."
  def client_view(settings) do
    stored = for {_project, %{} = entry} <- map(settings["projectSettingsOverrides"]), do: entry
    probe = Enum.reduce(stored, @anchor, &Map.merge(&2, &1)) |> Map.put(@unknown, true)

    # The desktop lists every entry with a model as a project overriding the default one;
    # `null` is a value of the key in every client's schema, and no model.
    probe = Map.replace(probe, "defaultModelSelection", nil)

    Map.put(
      settings,
      "projectSettingsOverrides",
      Map.put(map(settings["projectSettingsOverrides"]), @probe, probe)
    )
  end

  @doc """
  The settings a client's `settings` ask for over `stored`, which it read: without the
  probe, and with what the client does not know as it is stored. The source control and
  device hosts have a rule of their own for every client
  (`HalC2.SourceControl.HostTokens.written/2`, `HalC2.Devices.HostTokens.written/2`).
  """
  def written(settings, stored) do
    settings =
      case map(settings["projectSettingsOverrides"])[@probe] do
        %{@unknown => _} -> without_probe(settings, stored)
        %{} = probe -> settings |> without_probe(stored) |> keep_unknown(stored, Map.keys(probe))
        _ -> settings
      end

    settings
    |> HalC2.SourceControl.HostTokens.written(stored)
    |> HalC2.Devices.HostTokens.written(stored)
  end

  defp without_probe(settings, stored) do
    for key <- ["projectSettingsOverrides" | @derived], reduce: settings do
      settings ->
        case settings do
          %{^key => %{@probe => _} = entries} when map_size(entries) == 1 ->
            # The probe may be all there was: an empty map only where one was stored.
            if Map.has_key?(stored, key),
              do: Map.put(settings, key, %{}),
              else: Map.delete(settings, key)

          %{^key => %{@probe => _} = entries} ->
            Map.put(settings, key, Map.delete(entries, @probe))

          _ ->
            settings
        end
    end
  end

  defp keep_unknown(settings, stored, known) do
    settings
    |> keep(stored, @top)
    |> within("projectSettingsOverrides", stored, &overrides(&1, &2, known))
    |> within("storageCleanup", stored, &keep(&1, &2, []))
    |> within("sourceControlWritingStyle", stored, &keep(&1, &2, []))
    |> within("backgroundActivity", stored, fn activity, was ->
      activity
      |> keep(was, @activity)
      |> within("overrides", was, &keep(&1, &2, @activity_overrides))
    end)
    |> within("providerInstances", stored, &each(&1, &2, @instance))
    |> connectors(stored)
  end

  # A project the client left no entry for may still have overrides it never saw.
  defp overrides(entries, stored, known) do
    for {project, %{} = was} <- stored, reduce: entries do
      entries ->
        entry =
          map(entries[project])
          |> keep(was, known)
          |> within("sourceControlWritingStyle", was, &keep(&1, &2, []))

        if entry == %{}, do: entries, else: Map.put(entries, project, entry)
    end
  end

  # Entries by id: one the client left out it removed.
  defp each(entries, stored, known) do
    Map.new(entries, fn
      {id, %{} = entry} -> {id, keep(entry, map(stored[id]), known)}
      pair -> pair
    end)
  end

  defp connectors(%{"mcpConnectors" => connectors} = settings, %{"mcpConnectors" => stored})
       when is_list(connectors) and is_list(stored) do
    was = for %{"id" => id} = connector <- stored, into: %{}, do: {id, connector}

    kept =
      Enum.map(connectors, fn
        %{"id" => id} = connector -> keep(connector, map(was[id]), @connector)
        other -> other
      end)

    Map.put(settings, "mcpConnectors", kept)
  end

  defp connectors(settings, _stored), do: settings

  defp keep(sent, stored, known), do: Map.merge(Map.drop(stored, known), sent)

  defp within(sent, key, stored, fun) do
    case {sent[key], stored[key]} do
      {%{} = now, %{} = was} -> Map.put(sent, key, fun.(now, was))
      _ -> sent
    end
  end

  defp map(%{} = map), do: map
  defp map(_other), do: %{}
end
