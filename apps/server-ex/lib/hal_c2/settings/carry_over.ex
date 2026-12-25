defmodule HalC2.Settings.CarryOver do
  @moduledoc """
  What an older version left for this one to put in the settings, carried over once as
  the MC starts (or takes this version in place), before any provider does.

  The built-in agents are off until turned on (`HalC2.Acp.enabled?/1`). One that threads
  here already ran on, with no choice about it in settings.json, is turned on, so those
  threads can go on. The threads are read once: when what they say is saved, the store
  is marked, and a later start reads only the mark. Until then (a store that cannot be
  read, a settings.json that cannot be read or written, an MC killed on the way) the
  next start does it again, and finds any choice already recorded.

  Settings older versions kept in a map of their own per project
  (`projectAutoPullOverrides` and the like) become overrides of the project, and leave
  their map in the same write, so they are carried over once. A settings.json with a
  `projectSettingsFolded` was written by a version that has the overrides: those maps
  only repeat them there, and what an override lacks was reset.
  """

  require Logger

  alias HalC2.{Settings, Store}

  @providers "settings:used-providers-kept"
  @folded "projectSettingsFolded"
  @legacy %{
    "projectAgentBrowserAccessOverrides" => "enableAgentBrowserAccess",
    "projectAutoPullOverrides" => "defaultAutoPull",
    "projectScriptOverrides" => "defaultProjectScripts"
  }

  @doc false
  def start_link do
    run()
    :ignore
  end

  @doc "Carries over what is still to be."
  @spec run() :: :ok
  def run do
    carry(&fold_projects/0)
    carry(&keep_used_providers/0)
  end

  defp carry(step) do
    with {:error, reason} <- step.(), do: later(inspect(reason))
  rescue
    exception -> later(Exception.message(exception))
  catch
    :exit, reason -> later(Exception.format_exit(reason))
  end

  defp later(reason) do
    Logger.warning("older settings are carried over at the next start: #{reason}")
    :ok
  end

  defp fold_projects, do: save(&fold/1)

  defp keep_used_providers do
    path = Store.path()

    if Store.meta(path, @providers) == nil do
      {used, complete?} = Store.used_providers(path)

      with :ok <- save(&turn_on(&1, used)),
           do: if(complete?, do: Store.put_meta(@providers, "1"), else: :ok)
    else
      :ok
    end
  end

  # Settings nothing changes in are not written: a fresh install gets no settings.json.
  defp save(change) do
    settings = Settings.settings()

    if change.(settings) == settings do
      :ok
    else
      case Settings.update(change) do
        {:error, reason} -> {:error, reason}
        _saved -> :ok
      end
    end
  end

  @doc """
  `settings` with the maps older versions kept per project moved into the projects'
  overrides, where an override already there wins. A `null` for a project's scripts
  stays where it is: it meant the defaults rather than the project's own scripts, which
  no override says.
  """
  @spec fold(map) :: map
  def fold(settings) when is_map_key(settings, @folded), do: settings

  def fold(settings) do
    for {map, key} <- @legacy, is_map(settings[map]), reduce: settings do
      settings ->
        {left, carried} = Map.split_with(settings[map], fn {_project, value} -> value == nil end)

        if carried == %{},
          do: settings,
          else:
            settings
            |> Map.put("projectSettingsOverrides", override(settings, key, carried))
            |> put_or_drop(map, left)
    end
  end

  defp override(settings, key, values) do
    for {project, value} <- values, reduce: settings["projectSettingsOverrides"] || %{} do
      overrides -> Map.update(overrides, project, %{key => value}, &Map.put_new(&1, key, value))
    end
  end

  defp put_or_drop(settings, map, left) when left == %{}, do: Map.delete(settings, map)
  defp put_or_drop(settings, map, left), do: Map.put(settings, map, left)

  @doc """
  `settings` with the built-in agents `used` names turned on where nothing says whether
  they are: not the instance's own switch, its driver's off switch, or a project's.
  """
  @spec turn_on(map, [String.t()]) :: map
  def turn_on(settings, used) do
    for id <- used, driver = optional_driver(settings, id), undecided?(settings, id, driver) do
      if id == driver, do: ["providers", driver], else: ["providerInstances", id]
    end
    |> Enum.reduce(settings, fn [kind, id], settings ->
      entry = get_in(settings, [kind, id]) || %{}
      Map.put(settings, kind, Map.put(settings[kind] || %{}, id, Map.put(entry, "enabled", true)))
    end)
  end

  defp optional_driver(settings, id) do
    driver = get_in(settings, ["providerInstances", id, "driver"]) || id
    if HalC2.Acp.built_in?(driver), do: driver
  end

  defp undecided?(settings, id, driver) do
    instance = get_in(settings, ["providerInstances", id]) || %{}
    driver_switch = get_in(settings, ["providers", driver, "enabled"])

    projects =
      for {_project, %{"providerInstances" => %{^id => %{"enabled" => on}}}} <-
            settings["projectSettingsOverrides"] || %{},
          do: on

    switches = [instance["enabled"], get_in(instance, ["config", "enabled"]) | projects]

    not Enum.any?(switches, &is_boolean/1) and driver_switch != false and
      not (id == driver and driver_switch == true)
  end
end
