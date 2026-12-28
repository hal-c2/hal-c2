defmodule HalC2.ProjectScripts do
  @moduledoc """
  What the MC keeps true of a project's saved actions, wherever they are saved: a project's
  own list (`HalC2.Projects`) and the lists in settings (`HalC2.Settings`).
  """

  @doc """
  `scripts` with at most one action that runs when a thread settles. Of several, the one
  `saved`, the list this replaces, did not have so keeps it: that is the one the user just
  chose. Otherwise the first one does.
  """
  def one_on_settle(scripts, saved) when is_list(scripts) do
    case Enum.filter(scripts, &on_settle?/1) do
      [_, _ | _] = several ->
        before = for script <- List.wrap(saved), on_settle?(script), do: script["id"]
        kept = Enum.find(several, hd(several), &(&1["id"] not in before))
        {scripts, _} = Enum.map_reduce(scripts, false, &keep_first(&1, &2, kept))
        scripts

      _ ->
        scripts
    end
  end

  def one_on_settle(scripts, _saved), do: scripts

  @doc """
  The actions `settings` give project `id`, whose row carries the actions `own`, as the
  clients resolve them (`resolveProjectScripts`): the project's list in settings, else the
  environment's defaults once the legacy fields are folded. Before that, the legacy
  `projectScriptOverrides` map an older version left (null there meant the defaults; what
  is not null is carried over as the MC starts, `HalC2.Settings.CarryOver`), else the ones
  its row carries, else the defaults. TS clients write that map back too, with
  `projectSettingsFolded`: it only repeats the overrides there, so a project they lack was
  reset.
  """
  def saved(settings, id, own \\ []) do
    defaults = settings["defaultProjectScripts"] || []
    legacy = map(settings["projectScriptOverrides"])
    scripts = map(map(settings["projectSettingsOverrides"])[id])["defaultProjectScripts"]

    cond do
      is_list(scripts) ->
        scripts

      settings["projectSettingsFolded"] == true ->
        defaults

      is_map_key(legacy, id) and not is_map_key(settings, "projectSettingsFolded") ->
        legacy[id] || defaults

      true ->
        if own == [], do: defaults, else: own
    end
  end

  defp map(value), do: if(is_map(value), do: value, else: %{})

  @doc """
  The same for each list of actions in a settings document that replaces `saved`. A
  project's first list of its own replaces the one it had from elsewhere (`saved/3`).
  """
  def one_on_settle_in_settings(settings, saved) do
    saved = map(saved)
    settings = in_entry(settings, saved["defaultProjectScripts"])

    case settings["projectSettingsOverrides"] do
      %{} = projects ->
        projects =
          Map.new(projects, fn {id, entry} -> {id, in_entry(entry, saved(saved, id))} end)

        Map.put(settings, "projectSettingsOverrides", projects)

      _ ->
        settings
    end
  end

  defp in_entry(%{"defaultProjectScripts" => scripts} = entry, before),
    do: Map.put(entry, "defaultProjectScripts", one_on_settle(scripts, before))

  defp in_entry(entry, _before), do: entry

  @doc "Whether an action opted in to run when a thread of its project settles."
  def on_settle?(script), do: is_map(script) and script["runOnSettle"] == true

  # The list can hold the same entry twice, so only its first copy keeps the flag.
  defp keep_first(script, kept?, kept) do
    cond do
      not on_settle?(script) -> {script, kept?}
      not kept? and script == kept -> {script, true}
      true -> {Map.put(script, "runOnSettle", false), kept?}
    end
  end
end
