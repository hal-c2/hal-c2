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

  @doc "The same for each list of actions in a settings document that replaces `saved`."
  def one_on_settle_in_settings(settings, saved) do
    settings = in_entry(settings, saved)

    case settings["projectSettingsOverrides"] do
      %{} = projects ->
        before = saved["projectSettingsOverrides"]
        before = if is_map(before), do: before, else: %{}

        Map.put(
          settings,
          "projectSettingsOverrides",
          Map.new(projects, fn {id, entry} -> {id, in_entry(entry, before[id])} end)
        )

      _ ->
        settings
    end
  end

  defp in_entry(%{"defaultProjectScripts" => scripts} = entry, saved) do
    before = if is_map(saved), do: saved["defaultProjectScripts"]
    Map.put(entry, "defaultProjectScripts", one_on_settle(scripts, before))
  end

  defp in_entry(entry, _saved), do: entry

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
