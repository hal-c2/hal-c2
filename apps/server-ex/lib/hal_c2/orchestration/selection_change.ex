defmodule HalC2.Orchestration.SelectionChange do
  @moduledoc """
  What changed in the model or effort between two messages of a thread, in the words the
  timeline shows above the message it took effect on ("High → Low").

  Only what the same provider instance runs is compared: another instance is handed the
  conversation, which has a mark of its own.
  """

  @efforts ~w(effort reasoningEffort)

  @doc """
  What `selection` changes from what the last of `runs` a provider began ran on, or nil.
  The providers are read only when something did change.
  """
  @spec since([map], map | nil) :: String.t() | nil
  def since(runs, selection) do
    was =
      runs
      |> Enum.filter(&(&1["startedAt"] != nil and &1["status"] != "rolled_back"))
      |> Enum.max_by(&(&1["ordinal"] || 0), fn -> %{} end)
      |> ran_on()

    if compared?(was, selection) and picks(was) != picks(selection),
      do: mark(was, selection, HalC2.Environment.providers())
  end

  @doc """
  What `run` went on with: the selection of the last steer its provider took one from, else
  the one it started with.
  """
  @spec ran_on(map) :: map | nil
  def ran_on(run), do: run["steeredSelection"] || run["modelSelection"]

  @doc """
  The mark for going from selection `was` to `now`, its models and efforts named as
  `providers` (`HalC2.Environment.providers/0`) lists them; nil when they are the same by
  name. An effort left to the model is the model's default, and one side's is left out
  where nothing says it.
  """
  @spec mark(map, map, [map]) :: String.t() | nil
  def mark(was, now, providers) do
    provider = Enum.find(providers, %{}, &(&1["instanceId"] == now["instanceId"]))
    {old_model, old_effort} = named(was, provider["models"] || [])
    {new_model, new_effort} = named(now, provider["models"] || [])

    cond do
      {old_model, old_effort} == {new_model, new_effort} -> nil
      old_model == new_model -> "#{old_effort || "Default"} → #{new_effort || "Default"}"
      old_effort == new_effort -> "#{old_model} → #{new_model}"
      true -> "#{words(old_model, old_effort)} → #{words(new_model, new_effort)}"
    end
  end

  defp compared?(%{"instanceId" => instance, "model" => was}, %{
         "instanceId" => instance,
         "model" => now
       }),
       do: is_binary(was) and is_binary(now)

  defp compared?(_was, _now), do: false

  defp picks(selection), do: {selection["model"], effort(selection)}

  defp effort(selection) do
    Enum.find_value(List.wrap(selection["options"]), fn
      %{"id" => id, "value" => value} when id in @efforts and is_binary(value) -> value
      _ -> nil
    end)
  end

  defp named(%{"model" => slug} = selection, models) do
    model =
      Enum.find(models, &(&1["slug"] == slug)) ||
        Enum.find(models, %{}, &(slug in List.wrap(&1["aliases"])))

    levels =
      Enum.find_value(List.wrap(get_in(model, ["capabilities", "optionDescriptors"])), [], fn
        %{"id" => id, "options" => options} when id in @efforts -> options
        _ -> nil
      end)

    picked = effort(selection)

    level =
      if picked,
        do: Enum.find(levels, %{"id" => picked}, &(&1["id"] == picked)),
        else: Enum.find(levels, &(&1["isDefault"] == true))

    {model["name"] || slug, level && (level["label"] || String.capitalize(level["id"]))}
  end

  defp words(model, effort), do: Enum.join(Enum.reject([model, effort], &is_nil/1), " ")
end
