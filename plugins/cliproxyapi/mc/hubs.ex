defmodule HalC2Plugins.CliProxyApi.Hubs do
  @moduledoc """
  The CLIProxyAPI hubs whose pooled accounts join Limits, kept in the plugin's
  data folder: `hubs.json` (id, label, url, enabled) and one `0600` file per
  hub's management key under `hub-keys/`. A hub here is any CLIProxyAPI the
  user points the plugin at for its accounts' limits. The proxy this plugin
  runs or connects to is read without being added (`UsageLimits.targets/2`),
  and a hub at its address is skipped then.

  Hubs once lived in core settings (`settings.usageLimitSources`, kind
  `cliproxy`), their keys sealed by the MC in `<data>/secrets`. The bundled
  package's upgrade migration moves them into this plugin's `legacyHubs`
  setting and drops the core key; the first run with no `hubs.json` adopts
  them from there, or straight from core settings for a copy installed by
  hand (`migrate_legacy/2`): label, address, enabled and key move here and
  the sealed key files are removed. Ids are kept, so a hub's rows in Limits
  do not move.
  """

  @doc "Every hub, in the order they were added: `%{\"id\", \"label\", \"url\", \"enabled\"}`."
  def list(dir) do
    case read(dir) do
      hubs when is_list(hubs) ->
        Enum.filter(hubs, &(is_map(&1) and is_binary(&1["id"]) and is_binary(&1["url"])))

      _ ->
        []
    end
  end

  @doc "The hubs Limits reads: the enabled ones."
  def enabled(dir), do: Enum.reject(list(dir), &(&1["enabled"] == false))

  @doc "One hub by id, or nil."
  def get(dir, id), do: Enum.find(list(dir), &(&1["id"] == id))

  @doc "A hub's management key, or \"\"."
  def key(dir, id) do
    case File.read(key_path(dir, id)) do
      {:ok, key} -> key
      _ -> ""
    end
  end

  @doc """
  Adds a hub, or updates the one at the same address (its key and label, and
  it is switched on). The text is trimmed; a URL and a key are both needed.
  Answers the hub as `list/1` holds it.
  """
  def add(dir, %{"url" => url, "key" => key} = input) do
    url = String.trim(to_string(url || ""))
    key = String.trim(to_string(key || ""))
    label = String.trim(to_string(input["label"] || ""))

    cond do
      url == "" ->
        {:error, "A hub needs its URL."}

      key == "" ->
        {:error, "A hub needs its management key."}

      true ->
        existing = list(dir)

        # An address already known keeps its hub's id (a migrated hub's id
        # is the one it had in core settings, not one made from its URL):
        # re-adding it updates that hub instead of adding a second one.
        id =
          case Enum.find(existing, &(&1["url"] == url)) do
            %{"id" => id} -> id
            nil -> id_for_url(url)
          end

        hub = %{
          "id" => id,
          "label" => if(label == "", do: nil, else: label),
          "url" => url,
          "enabled" => true
        }

        hubs =
          existing
          |> Enum.reject(&(&1["id"] == hub["id"]))
          |> Kernel.++([hub])

        write_key(dir, hub["id"], key)
        save(dir, hubs)
        {:ok, hub}
    end
  end

  def add(_dir, _input), do: {:error, "A hub needs its URL and management key."}

  @doc "Removes a hub and deletes its key. The hub itself is untouched."
  def remove(dir, id) do
    save(dir, Enum.reject(list(dir), &(&1["id"] == id)))
    File.rm(key_path(dir, id))
    :ok
  end

  @doc "Switches a hub on or off. Off, its accounts leave Limits; its key stays."
  def set_enabled(dir, id, enabled) do
    save(
      dir,
      Enum.map(list(dir), fn hub ->
        if hub["id"] == id, do: Map.put(hub, "enabled", enabled == true), else: hub
      end)
    )

    :ok
  end

  @doc """
  A hub's id from its URL, as the clients that once added hubs made it
  (`sourceIdFromUrl`): `cliproxy-` and the authority, lowercased, with dots
  and dashes kept and any run of anything else folded to one dash. A URL with
  no scheme slugs the whole text.
  """
  def id_for_url(url) do
    authority =
      case String.split(url, "://", parts: 2) do
        [_scheme, rest] -> rest |> String.split(["/", "?", "#"], parts: 2) |> hd()
        _ -> url
      end

    slug =
      authority
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9.\-]+/, "-")
      |> String.trim("-")

    "cliproxy-" <> if(slug == "", do: "hub", else: slug)
  end

  @doc """
  Adopts hubs configured in core settings before they moved here, once: only
  when this plugin has no ledger of its own yet. The bundled package's
  upgrade migration (`migration` in `plugin.json`) has them as this plugin's
  `legacyHubs` setting and dropped the core key already; a copy installed by
  hand gets no migration, so the core settings key it is still under is
  adopted the same way and then dropped. The MC's sealed key files are
  removed after the keys are copied.
  """
  def migrate_legacy(dir, settings \\ %{}) do
    {legacy, from_core?} =
      case settings["legacyHubs"] do
        %{} = legacy -> {legacy, false}
        _ -> {HalC2.Settings.settings()["usageLimitSources"], true}
      end

    if File.exists?(Path.join(dir, "hubs.json")) or not is_map(legacy) do
      # Already adopted (perhaps by a run that stopped before cleaning up).
      if is_map(settings["legacyHubs"]),
        do: HalC2.Settings.update(&drop_legacy_hubs(&1))

      :ok
    else
      hubs =
        for {id, %{"kind" => "cliproxy", "url" => url} = config} <- Enum.sort(legacy),
            is_binary(url) do
          write_key(dir, id, legacy_key(id, config))

          %{
            "id" => id,
            "label" => if(is_binary(config["label"]), do: config["label"]),
            "url" => url,
            "enabled" => config["enabled"] != false
          }
        end

      save(dir, hubs)

      if from_core?,
        do: HalC2.Settings.update(&Map.delete(&1, "usageLimitSources")),
        else: HalC2.Settings.update(&drop_legacy_hubs(&1))

      Enum.each(Map.keys(legacy), &File.rm(legacy_key_path(&1)))
      :ok
    end
  rescue
    # Migration must never keep the plugin from starting; the hubs stay in
    # settings, unread, until a run can adopt them.
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  # The adopted hubs' landing place has served its purpose; it must not stay
  # in the plugin's settings, pushed to clients.
  defp drop_legacy_hubs(settings) do
    case get_in(settings, ["plugins", "cliproxyapi", "settings"]) do
      %{} = plugin_settings ->
        put_in(
          settings,
          ["plugins", "cliproxyapi", "settings"],
          Map.delete(plugin_settings, "legacyHubs")
        )

      _ ->
        settings
    end
  end

  # A key the core sealed in its secret store; a document still carrying one
  # in plain text (written by hand) is read as written.
  defp legacy_key(id, config) do
    case File.read(legacy_key_path(id)) do
      {:ok, key} when key != "" ->
        key

      _ ->
        case config["managementKey"] do
          key when is_binary(key) and key != "••••••" -> key
          _ -> ""
        end
    end
  end

  defp legacy_key_path(id),
    do:
      Path.join([
        HalC2.Paths.data_dir(),
        "secrets",
        "usage-limit-source-#{Base.url_encode64(id, padding: false)}.bin"
      ])

  defp read(dir) do
    with {:ok, text} <- File.read(Path.join(dir, "hubs.json")),
         {:ok, value} <- JSON.decode(text) do
      value
    else
      _ -> nil
    end
  end

  defp save(dir, hubs) do
    path = Path.join(dir, "hubs.json")
    private(path, JSON.encode!(hubs))
  end

  defp write_key(dir, id, key) do
    path = key_path(dir, id)
    File.mkdir_p!(Path.dirname(path))
    private(path, key)
  end

  defp key_path(dir, id),
    do: Path.join([dir, "hub-keys", Base.url_encode64(to_string(id), padding: false) <> ".key"])

  # Written only after the file is the user's alone (as the plugin's other
  # ledgers and keys are), and moved into place whole: a crash mid-write
  # leaves the old ledger standing, never an empty one.
  defp private(path, contents) do
    tmp = path <> ".tmp"
    File.write!(tmp, "")
    File.chmod!(tmp, 0o600)
    File.write!(tmp, contents)
    File.rename!(tmp, path)
  end
end
