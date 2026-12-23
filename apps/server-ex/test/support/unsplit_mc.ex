defmodule HalC2.Test.UnsplitMc do
  @moduledoc """
  Makes a peer that runs the whole MC (`HalC2.Test.Mc.start_peer/2`) check the calls it
  is routed as a release from before the scope split did: its `HalC2.Rpc` is replaced
  with that release's `handle_with_scopes/3`, which knows only the original scopes and
  reads `orchestration:operate` as all of what has been split from it since. The calls
  themselves are served for real, so a test sees what they changed.
  """

  # The scope rules as they stood in the last release before the split. Never updated
  # with `HalC2.Rpc`: this is what a member nobody has upgraded runs.
  @unsplit ~S"""
  defmodule HalC2.Rpc do
    @scoped_methods ~w(
      projects.writeFile hal-c2.writeSettings hal-c2.addProviderInstance plugins.saveSettings
      plugins.call
    )

    def handle_with_scopes("plugins." <> method, payload, scopes)
        when method in ~w(saveSettings call),
        do: HalC2.Plugins.handle(method, payload, scopes)

    def handle_with_scopes(method, payload, scopes) when method in @scoped_methods do
      missing =
        if scopes == :all,
          do: nil,
          else: Enum.find(required_scopes(method, payload), &(&1 not in scopes))

      if missing == nil do
        handle(method, payload)
      else
        {:error,
         %{
           "_tag" => "EnvironmentScopeRequiredError",
           "requiredScope" => missing,
           "message" => "#{missing} is required"
         }}
      end
    end

    defp handle("projects.writeFile", input), do: HalC2.Workspace.write_file(input)
    defp handle("hal-c2.addProviderInstance", input), do: HalC2.ProviderInstanceIds.add(input)

    defp handle("hal-c2.writeSettings", %{"settings" => settings, "version" => version}) do
      with :ok <- HalC2.Settings.validate(settings),
           {:ok, version} <- HalC2.Settings.put(settings, version) do
        {:ok, %{"version" => version}}
      else
        {:error, :stale} -> {:error, %{"_tag" => "StaleSettings", "message" => "settings changed"}}
        {:error, %{} = invalid} -> {:error, invalid}
      end
    end

    defp required_scopes("hal-c2.writeSettings", %{"settings" => %{} = settings}) do
      current = HalC2.Settings.settings()

      if exec_settings(HalC2.SecretProviders.restore(settings, current)) ==
           exec_settings(current),
         do: ["orchestration:operate"],
         else: ["orchestration:operate", "terminal:operate"]
    end

    defp required_scopes("hal-c2.addProviderInstance", _payload),
      do: ["orchestration:operate", "terminal:operate"]

    defp required_scopes("projects.writeFile", %{"relativePath" => path} = input) do
      if Path.type(path) == :absolute or not HalC2.Workspace.project_root?(input["cwd"]),
        do: ["terminal:operate"],
        else: ["orchestration:operate"]
    end

    @plain_provider_keys ~w(enabled customModels autoCompactWindow displayName accentColor)

    defp exec_settings(settings) do
      exec = fn
        %{} = entry -> Map.drop(entry, @plain_provider_keys)
        other -> other
      end

      instances =
        for {id, %{} = entry} <- settings["providerInstances"] || %{},
            entry = entry |> exec.() |> Map.update("config", nil, exec),
            entry = if(entry["config"] in [nil, %{}], do: Map.delete(entry, "config"), else: entry),
            entry != %{},
            into: %{},
            do: {id, entry}

      providers =
        for {driver, entry} <- settings["providers"] || %{},
            entry = exec.(entry),
            entry != %{},
            into: %{},
            do: {driver, entry}

      %{
        "providerInstances" => instances,
        "providers" => providers,
        "usageLimitSources" => settings["usageLimitSources"],
        "secretProviders" => settings["secretProviders"] || %{}
      }
    end
  end
  """

  # An older release still, whose settings writes were not checked on their own MC.
  @unscoped ~S"""
  defmodule HalC2.Rpc do
    def handle_with_scopes("projects.writeFile", _payload, _scopes), do: {:ok, %{}}
  end
  """

  @doc """
  Replaces the peer's `HalC2.Rpc` with the one of the last release before the split, or,
  with `:unscoped`, of one from before a settings write was checked on the MC it changes.
  """
  def install(node, release \\ :unsplit) do
    source = if release == :unsplit, do: @unsplit, else: @unscoped
    :ok = :erpc.call(node, Code, :put_compiler_option, [:ignore_module_conflict, true])
    [{HalC2.Rpc, _}] = :erpc.call(node, Code, :compile_string, [source])
    :ok
  end

  @doc "Puts the peer's own `HalC2.Rpc` back: a member that has been upgraded."
  def upgrade(node) do
    :erpc.call(node, :code, :purge, [HalC2.Rpc])
    {:module, HalC2.Rpc} = :erpc.call(node, :code, :load_file, [HalC2.Rpc])
    :ok
  end
end
