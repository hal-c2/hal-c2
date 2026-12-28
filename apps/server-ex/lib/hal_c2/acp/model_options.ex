defmodule HalC2.Acp.ModelOptions do
  @moduledoc """
  Which of a registry agent's session options go with which of its models. Its reasoning
  levels (`thought_level`) and model settings (`model_config`) are named only for the
  model a session is on, so what the last session on each model offered is kept apart,
  beside the reasoning levels the agent advertises for its models in
  `models.availableModels[]._meta` (`reasoningEfforts`, `reasoningEffort` and
  `supportsReasoningEffort`). Options are ACP `configOptions` as the agent sent them.

  `HalC2.Acp` holds one per instance.
  """

  @own ["thought_level", "model_config"]
  # What an agent names is untrusted, so no more models than it may list are kept.
  @max_models 256

  # `current` is the model the instance's latest options describe, `learned` what each
  # model's own options were, `advertised` its levels as `{choices, level or nil}`.
  defstruct current: nil, learned: %{}, advertised: %{}

  @type t :: %__MODULE__{
          current: String.t() | nil,
          learned: %{String.t() => [map]},
          advertised: %{String.t() => {[map], String.t() | nil}}
        }

  @doc "Whether `option` describes the model a session is on rather than the session."
  def own?(option), do: is_map(option) and option["category"] in @own

  @doc """
  Keeps the options a session reports. `model` is the model it is on, for an agent whose
  options do not name it.
  """
  def learn(%__MODULE__{} = held, options, model) do
    current = named(options) || model

    if is_binary(current) and current != "",
      do: %{held | current: current, learned: put(held.learned, current, own(options))},
      else: %{held | current: nil}
  end

  @doc "Keeps the levels a session's `models` advertises, in place of those before."
  def advertise(%__MODULE__{} = held, models) do
    offered = if is_map(models), do: models["availableModels"], else: nil

    advertised =
      for %{"modelId" => id, "_meta" => %{} = meta} when is_binary(id) <-
            offered |> List.wrap() |> Enum.take(@max_models),
          levels = levels(meta),
          into: %{},
          do: {id, levels}

    %{held | advertised: advertised}
  end

  @doc """
  Records that a session on `model` set the model's own option `id` to `value`, `options`
  being the latest a session reported: the agent took it, so the model offers it.
  """
  def set(%__MODULE__{} = held, options, model, id, value) do
    own =
      for option <- held.learned[model] || own(for_model(held, options, model)),
          do: if(option["id"] == id, do: Map.put(option, "currentValue", value), else: option)

    %{held | learned: put(held.learned, model, own)}
  end

  @doc """
  The options to offer with `model`, `options` being the latest a session reported. A
  model no session ran on, and of which the agent advertises nothing, is offered those.
  """
  def for_model(%__MODULE__{current: current}, options, model)
      when current == nil or current == model,
      do: options

  def for_model(%__MODULE__{} = held, options, model) do
    learned = held.learned[model]
    options = if learned, do: replace(options, learned), else: options

    case held.advertised[model] do
      nil -> options
      {[], _level} -> Enum.reject(options, &(&1["category"] == "thought_level"))
      {choices, level} -> with_levels(options, choices, level, held, learned)
    end
  end

  # The level a session on the model was last on stays while it is advertised. Only a
  # session's option can be set, so levels are offered as the one it names for them.
  defp with_levels(options, choices, level, held, learned) do
    thinking = &(&1["category"] == "thought_level")
    last = Enum.find_value(learned || [], &(thinking.(&1) && &1["currentValue"]))
    level = if Enum.any?(choices, &(&1["value"] == last)), do: last, else: level
    offer = &Map.merge(&1, %{"options" => choices, "currentValue" => level})

    if Enum.any?(options, thinking) do
      Enum.map(options, &if(thinking.(&1), do: offer.(&1), else: &1))
    else
      case held.learned |> Map.values() |> Enum.concat() |> Enum.find(thinking) do
        nil -> options
        option -> options ++ [offer.(option)]
      end
    end
  end

  # `learned` in place of the options of another model, in the order those had.
  defp replace(options, learned) do
    {kept, left} =
      Enum.flat_map_reduce(options, learned, fn option, left ->
        if own?(option) do
          Enum.split_with(left, &(&1["id"] == option["id"]))
        else
          {[option], left}
        end
      end)

    kept ++ left
  end

  defp own(options), do: options |> List.wrap() |> Enum.filter(&own?/1)

  defp named(options) do
    Enum.find_value(List.wrap(options), fn
      %{"id" => "model", "currentValue" => model} when is_binary(model) and model != "" -> model
      _ -> nil
    end)
  end

  defp put(learned, model, options) do
    if map_size(learned) < @max_models or is_map_key(learned, model),
      do: Map.put(learned, model, options),
      else: learned
  end

  # `{[], nil}` for a model said to have none, nil for one nothing is said of.
  defp levels(%{"supportsReasoningEffort" => false}), do: {[], nil}

  defp levels(%{"reasoningEfforts" => [_ | _] = efforts} = meta) do
    choices =
      for %{"value" => value} = effort when is_binary(value) and value != "" <- efforts,
          do: %{"value" => value, "name" => effort["label"]}

    level = Enum.find_value(choices, &(&1["value"] == meta["reasoningEffort"] && &1["value"]))
    if choices != [], do: {choices, level}
  end

  defp levels(_meta), do: nil
end
