defmodule HalC2.ModelManifest do
  @moduledoc """
  The model manifest (`priv/model-manifest.json`): provider model catalogs, which
  models are current, and the provider versions each HAL-C2 release works with.

  Every release bundles the manifest, so an MC that never reaches the network lists
  models from it. `refresh/1` fetches the copy on `main` and keeps the last good one
  in the cache directory (`model-manifest.json`), which the next start reads back.
  Preference is the fetched copy, then the one on disk, then the bundle; a copy
  edited before the bundle (`updatedAt`) is not used, since the release then carries
  data that copy never saw. A download that is not a usable manifest changes nothing.

  An MC that runs keeps it up to date by itself (`keep/1`, at boot and as
  `HalC2.ModelRefresh` comes round): at most once an hour, counted from the last
  download over a restart too, and five minutes after one that failed. A refresh of
  every provider by hand (`server.refreshProviders`) always fetches. A provider check
  never does, so an offline MC pays no timeout there. A user who opens the model picker
  is looking for new models, so that asks too (`check/1`), at most every five minutes.
  A download is given ten seconds. `enableProviderUpdateChecks` off stops the fetch, not
  the use of a copy already on disk. The URL is `config :hal_c2, :model_manifest_url`; a
  value that is not an http(s) URL is read as a file.
  """

  @bundled_path Path.expand("../../priv/model-manifest.json", __DIR__)
  @external_resource @bundled_path
  @bundled @bundled_path |> File.read!() |> JSON.decode!()

  @url "https://raw.githubusercontent.com/hal-c2/hal-c2/main/apps/server-ex/priv/model-manifest.json"
  @key {__MODULE__, :manifest}
  # When a fetch was last tried, whatever came of it: epoch milliseconds.
  @tried_at {__MODULE__, :tried_at}
  # When one last brought a manifest, kept on disk beside it: epoch milliseconds.
  @fetched_at {__MODULE__, :fetched_at}
  @check_ms :timer.minutes(5)
  @keep_ms :timer.hours(1)

  @doc "The manifest this release carries."
  def bundled, do: Application.get_env(:hal_c2, :model_manifest_bundled, @bundled)

  @doc "The manifest in use: read from memory, never from the network."
  def current do
    with nil <- :persistent_term.get(@key, nil), do: load_once()
  end

  # One at a time, and only while there is none: a slow read of the disk copy would else
  # put it over a manifest fetched meanwhile.
  defp load_once do
    :global.trans(
      {{__MODULE__, :load}, self()},
      fn -> with nil <- :persistent_term.get(@key, nil), do: put(load()) end,
      [node()]
    )
  end

  @new_badge_ms 7 * 24 * 60 * 60 * 1000

  @doc """
  The model catalog of `driver` (`defaults`, `profiles`, `models`), or nil. Each current
  model is marked `"badge" => "new"` while `now_ms` is within seven days after its
  `releasedAt` (see `badged/2`); the mark is derived on every read, so a cached
  manifest's badges still expire.
  """
  def catalog(driver, now_ms \\ now_ms()),
    do: current() |> get_in(["providers", driver]) |> badged(now_ms)

  @doc """
  `catalog` with the new-model badges derived: a current model whose `releasedAt` (a
  date or an ISO timestamp) is at or before `now_ms` and less than seven days before
  it gets `"badge" => "new"`. A missing, invalid or future `releasedAt` gives none.
  """
  def badged(catalog, now_ms \\ now_ms())

  def badged(%{"models" => models} = catalog, now_ms) when is_list(models) do
    models =
      for model <- models do
        if new?(model, now_ms),
          do: Map.put(model, "badge", "new"),
          else: Map.delete(model, "badge")
      end

    %{catalog | "models" => models}
  end

  def badged(catalog, _now_ms), do: catalog

  defp new?(%{"status" => "current", "releasedAt" => at}, now_ms) when is_binary(at) do
    case released_ms(at) do
      nil -> false
      released -> now_ms >= released and now_ms - released < @new_badge_ms
    end
  end

  defp new?(_model, _now_ms), do: false

  defp released_ms(at) do
    case DateTime.from_iso8601(at) do
      {:ok, time, _} ->
        DateTime.to_unix(time, :millisecond)

      _ ->
        case Date.from_iso8601(at) do
          {:ok, date} ->
            date |> DateTime.new!(~T[00:00:00], "Etc/UTC") |> DateTime.to_unix(:millisecond)

          _ ->
            nil
        end
    end
  end

  # Tests set `:model_manifest_now_ms` to move the clock.
  defp now_ms,
    do: Application.get_env(:hal_c2, :model_manifest_now_ms) || System.system_time(:millisecond)

  @doc """
  The compatibility policies, the manifest in use first: a fetched policy replaces
  the bundled one for its provider, and a provider it leaves out keeps the bundled one.
  """
  def policies, do: (current()["compatibility"] || []) ++ (bundled()["compatibility"] || [])

  @doc "Where the last fetched manifest is kept."
  def cache_path, do: Path.join(HalC2.Paths.cache_dir(), "model-manifest.json")

  @doc """
  The current models of `driver` its CLI at `version` is too old for, by the version the
  manifest asks of `adapter` (`"claudeCode"`, `"codex"`): `slug`, `name`, `minVersion` and
  the badge. Clients say which update brings one, and never offer it. None while the
  version is unknown.
  """
  @spec update_required(String.t(), String.t(), String.t() | nil) :: [map]
  def update_required(driver, adapter, version) do
    with {:ok, installed} <- Version.parse(version || "") do
      for %{"status" => "current"} = model <- (catalog(driver) || %{})["models"] || [],
          min when is_binary(min) <- [get_in(model, ["adapter", adapter, "minVersion"])],
          {:ok, needed} <- [Version.parse(min)],
          Version.compare(installed, needed) == :lt,
          do: model |> Map.take(["slug", "name", "badge"]) |> Map.put("minVersion", min)
    else
      :error -> []
    end
  end

  @doc """
  Forgets the manifest in memory and when it was fetched, as a restart does; the next
  read loads the disk copy again.
  """
  def forget do
    :persistent_term.erase(@tried_at)
    :persistent_term.erase(@fetched_at)
    :persistent_term.erase(@key)
  end

  @doc """
  Fetches the manifest and returns the one in use afterwards. Never fails: a fetch
  that does not yield a usable manifest keeps the last one. `before_change` runs when it
  is another one, before anyone is offered what it lists.
  """
  @spec refresh((-> term)) :: map
  def refresh(before_change \\ fn -> :ok end) do
    one_at_a_time(fn -> update(before_change) end)
    current()
  end

  @doc """
  `refresh/1` for a user who looks at the models: fetches unless one was tried within
  five minutes. Answers whether the manifest changed.
  """
  @spec check((-> term)) :: :changed | :unchanged
  def check(before_change) do
    one_at_a_time(fn ->
      if within?(@tried_at, @check_ms), do: :unchanged, else: update(before_change)
    end)
  end

  @doc """
  `refresh/1` for an MC that keeps its manifest up to date: fetches unless a download came
  within the hour, or one was tried within five minutes. Answers whether the manifest
  changed.
  """
  @spec keep((-> term)) :: :changed | :unchanged
  def keep(before_change \\ fn -> :ok end) do
    # Loads the copy on disk, which says when it was fetched.
    _ = current()

    # Asked without the lock first, as it mostly is not due.
    if kept?(),
      do: :unchanged,
      else: one_at_a_time(fn -> if kept?(), do: :unchanged, else: update(before_change) end)
  end

  defp kept?, do: within?(@fetched_at, @keep_ms) or within?(@tried_at, @check_ms)

  # Whether what `key` holds the time of was less than `ms` ago. A clock set back leaves
  # one in the future, which holds nothing up.
  defp within?(key, ms) do
    case :persistent_term.get(key, nil) do
      nil -> false
      at -> now_ms() >= at and now_ms() - at < ms
    end
  end

  # Two fetches at once could put an older copy over a newer one.
  defp one_at_a_time(fun), do: :global.trans({{__MODULE__, :refresh}, self()}, fun, [node()])

  defp update(before_change) do
    current = current()

    with true <- HalC2.Settings.settings()["enableProviderUpdateChecks"] != false,
         :ok <- HalC2.PersistentTerm.put(@tried_at, now_ms()),
         {:ok, manifest} <- fetch(),
         :ok <- HalC2.PersistentTerm.put(@fetched_at, now_ms()) do
      # `main` can trail a release that is still being cut, and a CDN what it served last.
      older? = max(updated_ms(bundled()), updated_ms(current)) > updated_ms(manifest)
      # Written either way: a restart reads from it when a download last came.
      write_cache(if older?, do: current, else: manifest)

      if older? or manifest == current do
        :unchanged
      else
        before_change.()
        put(manifest)
        # Model lists and advisories are built from it.
        HalC2.Settings.notify_providers()
        :changed
      end
    else
      _ -> :unchanged
    end
  end

  defp put(manifest) do
    HalC2.PersistentTerm.put(@key, manifest)
    manifest
  end

  defp load do
    bundled = bundled()

    with {:ok, text} <- File.read(cache_path()),
         {:ok, %{"manifest" => manifest} = cache} <- JSON.decode(text),
         true <- valid?(manifest),
         false <- updated_ms(bundled) > updated_ms(manifest) do
      # Only the copy in use counts as fetched: a release newer than it asks again.
      with at when is_integer(at) <- cache["fetchedAtMs"],
           do: HalC2.PersistentTerm.put(@fetched_at, at)

      manifest
    else
      _ -> bundled
    end
  end

  defp write_cache(manifest) do
    path = cache_path()
    cache = %{"fetchedAtMs" => now_ms(), "manifest" => manifest}
    _ = File.mkdir_p(Path.dirname(path))
    _ = File.write(path, JSON.encode_to_iodata!(cache))
    :ok
  end

  defp fetch do
    with {:ok, text} <- read(Application.get_env(:hal_c2, :model_manifest_url, @url)),
         {:ok, manifest} <- JSON.decode(text),
         true <- valid?(manifest) do
      {:ok, manifest}
    else
      _ -> :error
    end
  rescue
    _ -> :error
  end

  # The whole answer must arrive in time, not just its headers.
  defp read("http" <> _ = url) do
    timeout = Application.get_env(:hal_c2, :model_manifest_timeout, 10_000)

    case :httpc.request(
           :get,
           {String.to_charlist(url), []},
           [timeout: timeout, ssl: :httpc.ssl_verify_host_options(true)],
           body_format: :binary
         ) do
      {:ok, {{_, 200, _}, _, body}} -> {:ok, body}
      _ -> :error
    end
  end

  defp read(path) when is_binary(path), do: File.read(path)
  defp read(_none), do: :error

  # Epoch milliseconds of `updatedAt`; a manifest without one is older than any dated one.
  defp updated_ms(manifest) do
    with at when is_binary(at) <- manifest["updatedAt"],
         {:ok, time, _} <- DateTime.from_iso8601(at) do
      DateTime.to_unix(time, :millisecond)
    else
      _ -> 0
    end
  end

  @doc """
  Whether `manifest` is one this MC can use (`ModelManifestSchema`): version 1,
  `currentModels` naming model ids per provider, catalogs whose models have unique
  ids and name profiles and a default that exist, and policies with their ranges.
  A Claude catalog is refused as a whole when a model's version gate or a profile's
  effort or context-window map is malformed: the rest being sound does not save it.
  """
  def valid?(%{"version" => 1, "currentModels" => %{} = current} = manifest) do
    Enum.all?(current, fn {_driver, models} -> strings?(models) end) and
      catalogs?(Map.get(manifest, "providers", %{})) and
      policies?(Map.get(manifest, "compatibility", []))
  end

  def valid?(_manifest), do: false

  defp catalogs?(%{} = providers),
    do: Enum.all?(providers, fn {_, catalog} -> catalog?(catalog) end)

  defp catalogs?(_), do: false

  defp catalog?(%{"profiles" => %{} = profiles, "models" => models} = catalog)
       when is_list(models) do
    slugs = for %{"slug" => slug} <- models, do: slug
    default = get_in(catalog, ["defaults", "chat"])

    Enum.all?(models, &model?(&1, profiles)) and
      Enum.all?(profiles, fn {_, profile} -> profile?(profile) end) and
      slugs == Enum.uniq(slugs) and
      (default == nil or default in slugs)
  end

  defp catalog?(_), do: false

  defp model?(%{"slug" => slug, "name" => name, "status" => status} = model, profiles) do
    text?(slug) and text?(name) and status in ["current", "legacy"] and
      (model["profile"] == nil or is_map(profiles[model["profile"]])) and
      (model["aliases"] == nil or strings?(model["aliases"])) and gates?(model)
  end

  defp model?(_, _), do: false

  # A Claude model's version gate, when it has one: semantic versions, the
  # lowest below the highest. `HalC2.Claude.Provider` compares them with
  # `Version.compare/2`, which raises on a version it cannot read.
  defp gates?(%{"adapter" => %{"claudeCode" => %{} = claude}}) do
    min = claude["minVersion"]
    max = claude["maxVersion"]

    version?(min) and version?(max) and
      (min == nil or max == nil or Version.compare(min, max) == :lt)
  end

  defp gates?(%{"adapter" => %{"claudeCode" => claude}})
       when not is_map(claude) and not is_nil(claude),
       do: false

  defp gates?(%{"adapter" => adapter}) when not is_map(adapter), do: false
  defp gates?(_model), do: true

  defp version?(nil), do: true
  defp version?(version) when is_binary(version), do: match?({:ok, _}, Version.parse(version))
  defp version?(_version), do: false

  # A profile's Claude maps, when it has them: efforts onto effort names (or
  # nothing, for one Claude has no name for), windows onto token counts.
  defp profile?(%{"adapter" => %{"claudeCode" => %{} = claude}}) do
    map?(claude["effortMap"], &(is_binary(&1) or is_nil(&1))) and
      map?(claude["contextWindowTokens"], &(is_integer(&1) and &1 > 0))
  end

  defp profile?(%{"adapter" => %{"claudeCode" => claude}})
       when not is_map(claude) and not is_nil(claude),
       do: false

  defp profile?(%{"adapter" => adapter}) when not is_map(adapter), do: false
  defp profile?(%{}), do: true
  defp profile?(_profile), do: false

  defp map?(nil, _value?), do: true

  defp map?(%{} = map, value?),
    do: Enum.all?(map, fn {key, value} -> is_binary(key) and value?.(value) end)

  defp map?(_map, _value?), do: false

  defp policies?(policies) when is_list(policies) do
    Enum.all?(policies, fn
      %{"driver" => driver, "halC2Range" => range, "ranges" => ranges} when is_list(ranges) ->
        text?(driver) and text?(range) and
          Enum.all?(
            ranges,
            &match?(%{"range" => r, "status" => s} when is_binary(r) and is_binary(s), &1)
          )

      _ ->
        false
    end)
  end

  defp policies?(_), do: false

  defp strings?(list), do: is_list(list) and Enum.all?(list, &is_binary/1)
  defp text?(value), do: is_binary(value) and String.trim(value) != ""
end
