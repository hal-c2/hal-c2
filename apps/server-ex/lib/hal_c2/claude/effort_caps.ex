defmodule HalC2.Claude.EffortCaps do
  @moduledoc """
  The highest effort Claude Code's own settings let a model run at (`maxEffortLevel`, and
  `modelSettings.<model>.maxEffortLevel`), as the effort choices show it. Claude Code
  runs a turn asked for more at the model's highest level under the cap, so a choice
  above it keeps its id and says so in its label: "Max (capped to Extra High)".
  """

  @levels ~w(low medium high xhigh max)
  @families ~w(opus sonnet haiku fable)

  @doc """
  `models` (a provider entry's, each with an optional `"adapter"`) with the effort choices
  above the cap `layers` set marked. In one layer a model's own cap stands in for the
  layer's, and `max` is no cap; of several layers the lowest cap holds. A custom model's
  labels are the user's and stay as they are.
  """
  @spec mark([map], [map]) :: [map]
  def mark(models, layers) do
    ids =
      for model <- models, name <- names(model), String.starts_with?(name, "claude-"), do: name

    case for(layer <- layers, caps = caps(layer, ids), caps != nil, do: caps) do
      [] -> models
      caps -> Enum.map(models, &mark_model(&1, caps))
    end
  end

  # A layer's caps: its own level and `[{model name, level}]`, nil when it sets neither.
  defp caps(layer, ids) do
    own = level(layer["maxEffortLevel"])
    settings = if is_map(layer["modelSettings"]), do: layer["modelSettings"], else: %{}

    models =
      for {key, %{"maxEffortLevel" => max}} <- settings,
          level = level(max),
          name = named(key, ids),
          do: {name, level}

    if own || models != [], do: {own, models}
  end

  defp level(value), do: if(value in @levels, do: value)

  # The model a `modelSettings` key names: a family alias (`opus`, `opus[1m]`), or the
  # longest model id the key holds, so Bedrock's and dated ids name theirs.
  defp named(key, ids) do
    key = key |> String.trim() |> String.downcase()
    alias_ = String.replace_suffix(key, "[1m]", "")

    if alias_ in @families do
      alias_
    else
      ids |> Enum.filter(&String.contains?(key, &1)) |> Enum.max_by(&byte_size/1, fn -> nil end)
    end
  end

  defp names(model) do
    for name <- [model["slug"] | model["aliases"] || []], is_binary(name) do
      name |> String.downcase() |> String.replace(~r/\[[^\]]*\]$/, "")
    end
  end

  defp mark_model(%{"isCustom" => true} = model, _caps), do: model

  defp mark_model(%{"capabilities" => %{"optionDescriptors" => [_ | _] = all}} = model, caps) do
    names = names(model)

    lowest =
      for({own, models} <- caps, cap = model_cap(models, names) || own, cap != "max", do: cap)
      |> Enum.min_by(&rank/1, fn -> nil end)

    if lowest do
      runs_at = get_in(model, ["adapter", "effortMap"]) || %{}

      put_in(
        model,
        ["capabilities", "optionDescriptors"],
        Enum.map(all, &label(&1, lowest, runs_at))
      )
    else
      model
    end
  end

  defp mark_model(model, _caps), do: model

  defp model_cap(models, names) do
    for({name, level} <- models, name in names, do: level) |> Enum.min_by(&rank/1, fn -> nil end)
  end

  defp label(%{"id" => "effort", "options" => options} = descriptor, lowest, runs_at) do
    options
    |> Enum.filter(&(rank(&1["id"]) in 0..rank(lowest)//1))
    |> Enum.max_by(&rank(&1["id"]), fn -> nil end)
    |> case do
      nil ->
        descriptor

      cap ->
        %{descriptor | "options" => Enum.map(options, &label_option(&1, cap, runs_at))}
    end
  end

  defp label(descriptor, _lowest, _runs_at), do: descriptor

  # A level Claude Code runs as another one (Ultracode as Extra High) is capped by that.
  defp label_option(%{"id" => id} = option, cap, runs_at) do
    sent = rank(Map.get(runs_at, id, id))
    shown = if rank(id) >= 0, do: rank(id), else: sent
    runs = if sent >= 0, do: sent, else: shown

    if min(shown, runs) > rank(cap["id"]),
      do: %{option | "label" => "#{option["label"]} (capped to #{cap["label"]})"},
      else: option
  end

  defp rank(level), do: Enum.find_index(@levels, &(&1 == level)) || -1
end
