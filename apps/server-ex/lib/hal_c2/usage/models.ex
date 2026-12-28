defmodule HalC2.Usage.Models do
  @moduledoc """
  Which models usage counts, and under which name.

  A filter is `%{"include" => selectors, "exclude" => selectors}`, either part optional,
  each selector `%{"model" => id}` or `%{"provider" => provider, "model" => id}`. It
  matches a record's own model id and provider ("claude", "codex", a plugin's id), before
  a mapping renames it. `exclude` wins over `include`.

  `usageModelAliases` in settings maps a model id to the one its usage counts as.
  """

  @doc """
  The one form of a filter, so that equal filters compare equal: `{:ok, filter}`,
  `{:ok, nil}` when it limits nothing, or `:error` when it is not a filter. An empty
  `include` counts no model at all.
  """
  def filter(nil), do: {:ok, nil}

  def filter(%{} = filter) do
    with {:ok, include} <- selectors(filter["include"]),
         {:ok, exclude} <- selectors(filter["exclude"]) do
      parts = [{"include", include}, {"exclude", if(exclude != [], do: exclude)}]

      filter =
        for {part, selectors} when selectors != nil <- parts, into: %{}, do: {part, selectors}

      {:ok, if(filter != %{}, do: filter)}
    end
  end

  def filter(_), do: :error

  defp selectors(nil), do: {:ok, nil}

  defp selectors(selectors) when is_list(selectors) do
    selectors = Enum.map(selectors, &selector/1)
    if :error in selectors, do: :error, else: {:ok, selectors |> Enum.uniq() |> Enum.sort()}
  end

  defp selectors(_), do: :error

  defp selector(%{"model" => model} = selector) when is_binary(model) do
    case {String.trim(model), selector["provider"]} do
      {"", _} ->
        :error

      {model, nil} ->
        %{"model" => model}

      {model, provider} when is_binary(provider) ->
        case String.trim(provider) do
          "" -> :error
          provider -> %{"model" => model, "provider" => provider}
        end

      _ ->
        :error
    end
  end

  defp selector(_), do: :error

  @doc "Whether `filter` (`filter/1`) counts `provider`'s `model`."
  def keep?(nil, _provider, _model), do: true

  def keep?(filter, provider, model) do
    model = String.trim(model)

    selected? = fn selectors ->
      Enum.any?(selectors, &(&1["model"] == model and &1["provider"] in [nil, provider]))
    end

    (filter["include"] == nil or selected?.(filter["include"])) and
      not selected?.(filter["exclude"] || [])
  end

  @doc """
  `usageModelAliases` from settings, each model id with the one at the end of its chain of
  mappings. A mapping that leads into a loop counts for nothing.
  """
  def aliases(settings) do
    aliases =
      case settings["usageModelAliases"] do
        %{} = aliases ->
          for {model, target} when is_binary(target) <- aliases,
              model = String.trim(model),
              target = String.trim(target),
              model != "" and target != "",
              into: %{},
              do: {model, target}

        _ ->
          %{}
      end

    for {model, target} <- aliases,
        target = last(aliases, target, [model]),
        into: %{},
        do: {model, target}
  end

  defp last(aliases, model, seen) do
    cond do
      model in seen -> nil
      next = aliases[model] -> last(aliases, next, [model | seen])
      true -> model
    end
  end
end
