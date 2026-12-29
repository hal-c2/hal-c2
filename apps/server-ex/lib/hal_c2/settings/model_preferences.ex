defmodule HalC2.Settings.ModelPreferences do
  @moduledoc """
  The environment's model preferences in the settings document: `favorites` (a list of
  `%{"provider" => instance, "model" => slug}`) and `providerModelPreferences` (per
  provider instance, `hiddenModels` and `modelOrder`). Every client of the environment
  shares them (upstream #16816).

  Clients change them through `hal-c2.updateModelPreferences` with one change per model
  instead of writing whole lists back, so two clients changing different models at once
  both keep their change (`HalC2.Settings.update/1` applies each request as one step).

  A list that is absent or `null` has never been kept here: a client may move the lists it
  kept on its device into it once (`"migrate"`). An empty list is the user's and stays.
  """

  @favorites "favorites"
  @preferences "providerModelPreferences"
  @lists ~w(hiddenModels modelOrder)

  @typedoc "One change, as `parse/1` gives it."
  @type change ::
          {:favorite, String.t(), String.t(), boolean}
          | {:hidden, String.t(), String.t(), boolean}
          | {:order, String.t(), [String.t()]}
          | {:migrate, list | nil, map | nil}

  @doc """
  The changes of a `hal-c2.updateModelPreferences` request, or `{:error, message}` for
  the first one that is not a change:

    * `%{"type" => "favorite", "provider", "model", "favorite" => boolean}`
    * `%{"type" => "hidden", "provider", "model", "hidden" => boolean}`
    * `%{"type" => "order", "provider", "modelOrder" => [slug]}`
    * `%{"type" => "migrate", "favorites"?, "providerModelPreferences"?}`: the device's
      lists, each taken only while the environment has none.
  """
  @spec parse(term) :: {:ok, [change]} | {:error, String.t()}
  def parse(changes) when is_list(changes) do
    Enum.reduce_while(changes, {:ok, []}, fn raw, {:ok, acc} ->
      case change(raw) do
        {:ok, change} -> {:cont, {:ok, [change | acc]}}
        :error -> {:halt, {:error, "not a model preference change: #{inspect(raw)}"}}
      end
    end)
    |> case do
      {:ok, parsed} -> {:ok, Enum.reverse(parsed)}
      error -> error
    end
  end

  def parse(_changes), do: {:error, "changes must be a list"}

  defp change(%{"type" => "favorite", "provider" => p, "model" => m, "favorite" => on})
       when is_boolean(on),
       do: with(:ok <- ids(p, m), do: {:ok, {:favorite, p, m, on}})

  defp change(%{"type" => "hidden", "provider" => p, "model" => m, "hidden" => on})
       when is_boolean(on),
       do: with(:ok <- ids(p, m), do: {:ok, {:hidden, p, m, on}})

  defp change(%{"type" => "order", "provider" => p, "modelOrder" => order}) do
    if ids(p, "-") == :ok and slugs?(order), do: {:ok, {:order, p, order}}, else: :error
  end

  defp change(%{"type" => "migrate"} = raw) do
    favorites = raw[@favorites]
    preferences = raw[@preferences]

    if (is_nil(favorites) or favorites?(favorites)) and
         (is_nil(preferences) or preferences?(preferences)),
       do: {:ok, {:migrate, favorites, preferences}},
       else: :error
  end

  defp change(_raw), do: :error

  defp ids(provider, model) when is_binary(provider) and is_binary(model) do
    if String.trim(provider) != "" and String.trim(model) != "", do: :ok, else: :error
  end

  defp ids(_provider, _model), do: :error

  defp slugs?(list), do: is_list(list) and Enum.all?(list, &is_binary/1)

  defp favorites?(list) do
    is_list(list) and
      Enum.all?(
        list,
        &match?(%{"provider" => p, "model" => m} when is_binary(p) and is_binary(m), &1)
      )
  end

  # A provider's list may be left out, but one that is there is a list of slugs: a `null`
  # taken in here would be stored as the environment's.
  defp preferences?(%{} = map) do
    Enum.all?(map, fn
      {provider, %{} = entry} when is_binary(provider) ->
        Enum.all?(@lists, &(not Map.has_key?(entry, &1) or slugs?(entry[&1])))

      _ ->
        false
    end)
  end

  defp preferences?(_map), do: false

  @doc "`settings` with `changes` (from `parse/1`) applied in order."
  @spec apply_changes(map, [change]) :: map
  def apply_changes(settings, changes), do: Enum.reduce(changes, settings, &apply_change/2)

  defp apply_change({:favorite, provider, model, on}, settings) do
    entry = %{"provider" => provider, "model" => model}
    list = favorites(settings)
    kept? = Enum.any?(list, &same?(&1, entry))

    # Favouriting a model already a favourite keeps its place.
    Map.put(
      settings,
      @favorites,
      cond do
        on and kept? -> list
        on -> list ++ [entry]
        true -> Enum.reject(list, &same?(&1, entry))
      end
    )
  end

  defp apply_change({:hidden, provider, model, on}, settings) do
    update_provider(settings, provider, fn entry ->
      hidden = Enum.reject(entry["hiddenModels"], &(&1 == model))
      Map.put(entry, "hiddenModels", if(on, do: hidden ++ [model], else: hidden))
    end)
  end

  defp apply_change({:order, provider, order}, settings),
    do: update_provider(settings, provider, &Map.put(&1, "modelOrder", order))

  # An empty device list does not claim the environment's: another client may still have
  # a saved one to move in.
  defp apply_change({:migrate, favorites, preferences}, settings) do
    settings
    |> take_unset(@favorites, favorites, &is_list/1, &(&1 != []))
    |> take_unset(@preferences, preferences, &is_map/1, &(&1 != %{}))
  end

  defp take_unset(settings, key, device, kept?, claims?) do
    if not kept?.(settings[key]) and device != nil and claims?.(device),
      do: Map.put(settings, key, device),
      else: settings
  end

  @doc """
  `written`, a client's new settings, without the favourites of the custom models it
  removes from `stored` (#3862).
  """
  @spec forget_removed(map, map) :: map
  def forget_removed(%{@favorites => list} = written, stored) when is_list(list) do
    kept =
      Enum.reject(list, fn
        %{"provider" => provider, "model" => model} ->
          model in custom(stored, provider) and model not in custom(written, provider)

        _ ->
          false
      end)

    %{written | @favorites => kept}
  end

  def forget_removed(written, _stored), do: written

  # The slugs `settings` adds to instance `id`: its `config`'s, else its driver entry's.
  defp custom(settings, id) do
    list =
      dig(settings, ["providerInstances", id, "config", "customModels"]) ||
        dig(settings, ["providers", id, "customModels"])

    for entry <- List.wrap(list),
        slug = if(is_map(entry), do: entry["slug"], else: entry),
        is_binary(slug),
        do: slug
  end

  # A hand-edited settings.json may hold anything on the way down.
  defp dig(value, []), do: value
  defp dig(%{} = map, [key | keys]), do: dig(map[key], keys)
  defp dig(_value, _keys), do: nil

  defp same?(a, b), do: a["provider"] == b["provider"] and a["model"] == b["model"]

  # Only favourites settings.json holds as objects: anything else heals away.
  defp favorites(settings) do
    case settings[@favorites] do
      list when is_list(list) -> Enum.filter(list, &is_map/1)
      _ -> []
    end
  end

  # A list settings.json holds that is not one (a hand edit, or a `null` an older MC took
  # in) reads as empty, so the change heals it.
  defp update_provider(settings, provider, fun) do
    all = preferences(settings)
    kept = if is_map(all[provider]), do: all[provider], else: %{}

    entry =
      Enum.reduce(@lists, kept, fn key, entry ->
        if is_list(entry[key]), do: entry, else: Map.put(entry, key, [])
      end)

    Map.put(settings, @preferences, Map.put(all, provider, fun.(entry)))
  end

  defp preferences(settings) do
    case settings[@preferences] do
      %{} = map -> map
      _ -> %{}
    end
  end

  @doc "Whether the user hid the model `selection` names in `settings`."
  @spec hidden?(map, term) :: boolean
  def hidden?(settings, %{"instanceId" => provider, "model" => model}),
    do: model in of(settings, provider).hidden

  def hidden?(_settings, _selection), do: false

  @doc """
  The user's slugs for the provider instance `provider` in `settings`: those they hid, their
  favourites, and the order they put models in (one it leaves out follows).
  """
  @spec of(map, String.t()) :: %{
          hidden: [String.t()],
          favorites: [String.t()],
          order: [String.t()]
        }
  def of(settings, provider) do
    entry = if is_map(preferences(settings)[provider]), do: preferences(settings)[provider]
    list = &if(is_list(entry[&1]), do: entry[&1], else: [])

    %{
      hidden: list.("hiddenModels"),
      favorites: for(f <- favorites(settings), f["provider"] == provider, do: f["model"]),
      order: list.("modelOrder")
    }
  end
end
