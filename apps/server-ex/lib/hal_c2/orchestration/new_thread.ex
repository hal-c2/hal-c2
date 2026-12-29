defmodule HalC2.Orchestration.NewThread do
  @moduledoc """
  What a new thread in a project runs on when nothing picked it: this MC's defaults.

  The model is the project's override in settings, else the project's own
  `defaultModelSelection`, each only while the user has not hidden that model, else the
  settings default, each only while its provider is on for the project; else the default
  model of the first provider that can start a turn (its first where it names none).
  While that model's provider is out of usage, the settings' fallback model
  (`fallbackModelSelection`) takes its place if it can run. The runtime mode is the
  project's override, else the settings default, else full access. `complete/1` records
  them on a thread being created, so no thread runs on a model it does not name;
  project rows carry them (`newThreadModelSelection`, `newThreadRuntimeMode`,
  `newThreadFallback`) so a client drafting a thread on any machine shows that machine's
  defaults (`HalC2.Shell`).
  """

  alias HalC2.ProviderUsageLimits.Spent
  alias HalC2.Settings.ModelPreferences

  @doc """
  The defaults of a new thread in `project` (a project row, or nil for none):
  `%{"modelSelection" => selection | nil, "runtimeMode" => mode, "fallback" => replaced}`.
  The selection is nil only when no provider can run at all; `replaced` is what
  `with_fallback/3` says the fallback replaced.
  """
  @spec defaults(map | nil) :: %{String.t() => term}
  def defaults(project), do: defaults(project, :read)

  @doc """
  `defaults/1` with the provider list given (`HalC2.Environment.providers/0`, read
  once for many projects), or nil to leave a project with no default of its own
  without a model, and one whose default is out of usage on it, rather than read it.
  """
  @spec defaults(map | nil, [map] | nil | :read) :: %{String.t() => term}
  def defaults(project, providers) do
    project_id = project && project["id"]
    default = configured(project) || first_ready(project_id, providers)
    {selection, replaced} = with_fallback(default, project_id, providers)

    %{
      "modelSelection" => selection,
      "runtimeMode" => runtime_mode(project_id),
      "fallback" => replaced
    }
  end

  @doc """
  The model a new thread gets where nothing chose one and its default is `default`:
  `{selection, replaced}`. That is the default and nil, or, while its provider is out of
  usage, the settings' fallback and
  `%{"defaultModelSelection" => default, "resetsAt" => iso | nil}`, whose time is when
  the default has usage again. A fallback that is off for the project, cannot start a
  turn or is out of usage itself is not used. `providers` as for `defaults/2`: read only
  when a fallback is due, and nil means none is used.
  """
  @spec with_fallback(map | nil, String.t() | nil, [map] | nil | :read) :: {map | nil, map | nil}
  def with_fallback(default, project_id, providers) do
    settings = HalC2.Settings.settings()
    fallback = settings["fallbackModelSelection"]

    with true <- providers != nil and on?(fallback, settings, project_id),
         {:until, resets_at} <- Spent.until(default),
         nil <- Spent.until(fallback),
         true <- Enum.any?(ready(project_id, providers), &same_instance?(&1, fallback)) do
      {fallback, %{"defaultModelSelection" => default, "resetsAt" => resets_at}}
    else
      _ -> {default, nil}
    end
  end

  defp same_instance?(provider, selection),
    do: provider["instanceId"] == selection["instanceId"]

  defp configured(project) do
    settings = HalC2.Settings.settings()
    project_id = project && project["id"]

    own_models(settings, project)
    |> Enum.reject(&ModelPreferences.hidden?(settings, &1))
    |> Enum.concat([settings["defaultModelSelection"]])
    |> Enum.find(&on?(&1, settings, project_id))
  end

  # The models stored for the project itself, hidden ones too.
  defp own_models(settings, project) do
    id = (project && project["id"]) || ""

    [
      get_in(settings, ["projectSettingsOverrides", id, "defaultModelSelection"]),
      project && project["defaultModelSelection"]
    ]
  end

  defp runtime_mode(project_id) do
    HalC2.Settings.resolve(HalC2.Settings.settings(), project_id)["defaultRuntimeMode"] ||
      "full-access"
  end

  @doc """
  A thread's creation `input` with what it runs on filled in where it names nothing,
  each field alone. What it does name is kept as it is. Both come from the settings as
  they are now, so a create right after a settings change gets the new default
  (`defaults/2`). A model that settings do not name is the first provider's that can run,
  which the project's row in the shell already has (`HalC2.Shell`) while its provider
  is on: the provider list probes provider CLIs and is read only when the row has none,
  or to see whether the fallback can run. Whether the default is out of usage is asked
  again here, never taken from the row.
  """
  @spec complete(map) :: map
  def complete(input) do
    if is_map(input["modelSelection"]) and is_binary(input["runtimeMode"]) do
      input
    else
      row = project(input["projectId"])
      project_id = row && row["id"]

      input
      |> fill("modelSelection", fn ->
        default = configured(row) || first_ready_from_row(row)
        default |> with_fallback(project_id, :read) |> elem(0)
      end)
      |> fill("runtimeMode", fn -> runtime_mode(project_id) end)
    end
  end

  defp fill(input, key, default) do
    if input[key] == nil, do: Map.put(input, key, default.()), else: input
  end

  # A null selection on the row is known: no provider can run. One whose provider has
  # been turned off since the row was made is not used, nor the project's own model, which
  # the user has hidden since.
  defp first_ready_from_row(row) do
    case row_default(row) do
      {:ok, nil} ->
        nil

      {:ok, selection} ->
        settings = HalC2.Settings.settings()

        if on?(selection, settings, row["id"]) and selection not in own_models(settings, row),
          do: selection,
          else: first_ready(row["id"], :read)

      :error ->
        first_ready(row && row["id"], :read)
    end
  end

  @doc """
  The default a project's row in the shell was made with, before any fallback took its
  place: `{:ok, selection | nil}`, or `:error` where the row has none yet.
  """
  @spec row_default(map | nil) :: {:ok, map | nil} | :error
  def row_default(%{"newThreadFallback" => %{"defaultModelSelection" => default}}),
    do: {:ok, default}

  def row_default(%{"newThreadModelSelection" => selection}), do: {:ok, selection}
  def row_default(_row), do: :error

  defp on?(%{"instanceId" => instance}, settings, project_id) when is_binary(instance),
    do: HalC2.Settings.provider_on?(settings, project_id, instance)

  defp on?(_selection, _settings, _project_id), do: false

  defp first_ready(_project_id, nil), do: nil

  defp first_ready(project_id, providers) do
    Enum.find_value(ready(project_id, providers), fn provider ->
      models = provider["models"] || []

      if model = Enum.find(models, List.first(models), &(&1["isDefault"] == true)),
        do: %{"instanceId" => provider["instanceId"], "model" => model["slug"]}
    end)
  end

  # The project's providers that can start a turn.
  defp ready(project_id, providers) do
    if(providers == :read,
      do: HalC2.Settings.providers_for(project_id),
      else: HalC2.Settings.providers_for(project_id, providers)
    )
    |> Enum.filter(&(HalC2.Mcp.Tools.Threads.constraints(&1) == []))
  end

  defp project(nil), do: nil

  defp project(project_id) do
    case HalC2.Shell.row(node(), project_id) do
      {"project", row} -> row
      _ -> %{"id" => project_id}
    end
  end
end
