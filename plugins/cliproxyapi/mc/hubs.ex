defmodule HalC2Plugins.CliProxyApi.Hubs do
  @moduledoc """
  The CLIProxyAPI hubs whose pooled accounts join Limits, kept in the plugin's
  data folder: `hubs.json` (id, label, url, enabled) and one `0600` file per
  hub's management key under `hub-keys/`. A key the user keeps in a secret provider has
  no file: settings hold the reference (`HalC2.Plugins.Host.secret_references/3`). A hub
  here is any CLIProxyAPI the user points the plugin at for its accounts' limits. The
  proxy this plugin runs or connects to is read without being added
  (`UsageLimits.targets/2`), and a hub at its address is skipped then.

  A key is only ever sent to the address it was saved with. Limits reads a hub and then
  its key, and the user may change both in between, so every key and reference is saved
  under a new name, which the ledger holds with the address: `"keyFile"` or `"secret"`.
  (A hub from before that has neither, and its key is under its id.) Saving the ledger is
  the one step that changes a hub. The new key goes in before it, and whatever no hub
  names goes after it, or at the next change or start when that is cut short.

  Hubs once lived in core settings (`settings.usageLimitSources`, kind
  `cliproxy`), their keys sealed by the MC in `<data>/secrets`. The bundled
  package's upgrade migration moves them into this plugin's `legacyHubs`
  setting and drops the core key; the first run with no `hubs.json` adopts
  them from there, or straight from core settings for a copy installed by
  hand (`migrate_legacy/2`): label, address, enabled and key move here and
  the sealed key files are removed. Ids are kept, so a hub's rows in Limits
  do not move.
  """

  alias HalC2.Plugins.Host

  require Logger

  @plugin "cliproxyapi"

  @doc """
  Every hub, in the order they were added: `%{"id", "label", "url", "enabled"}`, and
  the name its key is kept under, `"keyFile"` or, in a secret provider, `"secret"`.
  """
  def list(dir) do
    case read(dir) do
      {:ok, hubs} -> hubs
      {:error, _} -> []
    end
  end

  @doc "The hubs Limits reads: the enabled ones."
  def enabled(dir), do: Enum.reject(list(dir), &(&1["enabled"] == false))

  @doc "One hub by id, or nil."
  def get(dir, id), do: Enum.find(list(dir), &(&1["id"] == id))

  @doc """
  The management key to ask `hub` with, never empty: the one kept here, or what its
  secret provider holds now. `{:error, message}` says why there is none.
  """
  def read_key(_dir, %{"secret" => name}) do
    with {:ok, %{"value" => value}} <-
           Host.secret_references(@plugin, "read", %{"name" => name}) do
      case String.trim(value) do
        "" -> {:error, "The hub's management key is empty in its secret provider."}
        key -> {:ok, key}
      end
    end
  end

  def read_key(dir, hub) do
    # Trimmed as a typed key is: one written by hand often ends in a line break.
    with {:ok, text} <- File.read(key_path(dir, key_name(hub))),
         key when key != "" <- String.trim(text) do
      {:ok, key}
    else
      _ -> {:error, "No management key configured."}
    end
  end

  @doc """
  Adds a hub, or updates the one at the same address (its key and label, and
  it is switched on). The same address is the same host, port and path:
  hubs under different paths of one host are kept side by side. The text is
  trimmed; a URL and a key are both needed. The key may be a secret reference
  (`HalC2.SecretProviders`), which takes the place of a key kept here, as a key
  takes the place of a reference. Answers the hub as `list/1` holds it, or an error
  that leaves every hub as it was.
  """
  def add(dir, %{"url" => url, "key" => key} = input) do
    url = String.trim(to_string(url || ""))
    key = if is_map(key), do: key, else: String.trim(to_string(key || ""))
    label = String.trim(to_string(input["label"] || ""))

    cond do
      url == "" ->
        {:error, "A hub needs its URL."}

      key == "" ->
        {:error, "A hub needs its management key."}

      true ->
        change(dir, fn hubs ->
          # An address already known keeps its hub's id (a migrated hub's id
          # is the one it had in core settings, not one made from its URL):
          # re-adding it updates that hub instead of adding a second one.
          known =
            Enum.find(hubs, &(&1["url"] == url)) ||
              Enum.find(hubs, &(place(&1["url"]) == place(url)))

          id = if known, do: known["id"], else: free_id(url, Enum.map(hubs, & &1["id"]))

          with {:ok, named} <- put_key(dir, id, key) do
            hub =
              Map.merge(named, %{
                "id" => id,
                "label" => if(label == "", do: nil, else: label),
                "url" => url,
                "enabled" => true
              })

            {:ok, Enum.reject(hubs, &(&1["id"] == id)) ++ [hub], {:ok, hub}}
          end
        end)
    end
  end

  def add(_dir, _input), do: {:error, "A hub needs its URL and management key."}

  # Keeps a hub's new key, or the reference to it, under a name no hub has had: what the
  # ledger's hub is to hold.
  defp put_key(dir, id, key) do
    name = "#{id}-#{Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)}"

    if is_map(key) do
      with {:ok, _} <-
             Host.secret_references(@plugin, "put", %{"name" => name, "reference" => key}),
           do: {:ok, %{"secret" => name}}
    else
      with :ok <- write_key(dir, name, key), do: {:ok, %{"keyFile" => name}}
    end
  end

  @doc "Removes a hub and its key, or the reference to it. The hub itself is untouched."
  def remove(dir, id),
    do: change(dir, fn hubs -> {:ok, Enum.reject(hubs, &(&1["id"] == id)), :ok} end)

  @doc "Switches a hub on or off. Off, its accounts leave Limits; its key stays."
  def set_enabled(dir, id, enabled) do
    change(dir, fn hubs ->
      hubs =
        Enum.map(hubs, fn hub ->
          if hub["id"] == id, do: Map.put(hub, "enabled", enabled == true), else: hub
        end)

      {:ok, hubs, :ok}
    end)
  end

  # Saves what `fun` makes of the hubs (`{:ok, hubs, answer}`), then forgets the keys
  # that left unnamed: the old ones, or, when it was not saved, the new.
  defp change(dir, fun) do
    answer =
      with {:ok, hubs} <- read(dir),
           {:ok, hubs, answer} <- fun.(hubs),
           :ok <- save(dir, hubs),
           do: answer

    forget_unnamed(dir)
    answer
  end

  @doc """
  Forgets every key file and secret reference no hub names, left by a change that was cut
  short or a reference that could not be dropped. One that still cannot be is left for the
  next time, with a warning that names a key file still on disk. With a ledger that cannot
  be read nothing is forgotten.
  """
  def forget_unnamed(dir) do
    with {:ok, hubs} <- read(dir) do
      {secret, kept_here} = Enum.split_with(hubs, & &1["secret"])

      # Asked only with the permission: a refusal at every start would show as a denial.
      if Host.granted?(@plugin, "providers:configure"),
        do:
          Host.secret_references(@plugin, "keep", %{"names" => Enum.map(secret, & &1["secret"])})

      keys = Path.join(dir, "hub-keys")
      named = Enum.map(kept_here, &Path.basename(key_path(dir, key_name(&1))))

      with {:ok, files} <- File.ls(keys),
           do: Enum.each(files -- named, &forget_file(Path.join(keys, &1)))
    end

    :ok
  end

  # The user may have moved this key to a vault to have no copy here.
  defp forget_file(path) do
    with {:error, reason} when reason != :enoent <- File.rm(path) do
      Logger.warning(
        "cliproxyapi: a hub's old management key could not be deleted from #{path}: " <>
          "#{:file.format_error(reason)}. It is no longer used. Deleting it is tried again " <>
          "at the next change of a hub and when the plugin starts."
      )
    end
  end

  defp key_name(hub), do: hub["keyFile"] || hub["id"]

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
  The path a hub's API sits under, from the path of its address: users copy the address
  of its web panel, whose page (`/management.html`) is not part of it.
  """
  def api_path(path) do
    path
    |> String.trim_trailing("/")
    |> String.replace_suffix("/management.html", "")
    |> String.trim_trailing("/")
  end

  # The host, port and path a hub is at, whatever its scheme.
  defp place(url) do
    [address | _] =
      url |> String.split("://", parts: 2) |> List.last() |> String.split(["?", "#"])

    [authority | path] = String.split(address, "/", parts: 2)
    {String.downcase(authority), String.trim(api_path("/" <> Enum.join(path)), "/")}
  end

  # `id_for_url/1`, or, when a hub elsewhere on that host has it, one that adds the path
  # or a number.
  defp free_id(url, taken) do
    base = id_for_url(url)
    {_authority, path} = place(url)
    slug = path |> String.downcase() |> String.replace(~r/[^a-z0-9.\-]+/, "-") |> String.trim("-")
    named = if slug == "", do: [base], else: [base, "#{base}-#{slug}"]

    named
    |> Stream.concat(Stream.map(Stream.iterate(2, &(&1 + 1)), &"#{List.last(named)}-#{&1}"))
    |> Enum.find(&(&1 not in taken))
  end

  @doc """
  Adopts hubs configured in core settings before they moved here, once: only
  when this plugin has no ledger of its own yet. The bundled package's
  upgrade migration (`migration` in `plugin.json`) has them as this plugin's
  `legacyHubs` setting and dropped the core key already; a copy installed by
  hand gets no migration, so the core settings key it is still under is
  adopted the same way and then dropped. The MC's sealed key files are
  removed after the keys are copied. `:error` when there are hubs that could not be
  adopted this time.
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
          :ok = write_key(dir, id, legacy_key(id, config))

          %{
            "id" => id,
            "label" => if(is_binary(config["label"]), do: config["label"]),
            "url" => url,
            "enabled" => config["enabled"] != false
          }
        end

      :ok = save(dir, hubs)

      if from_core?,
        do: HalC2.Settings.update(&Map.delete(&1, "usageLimitSources")),
        else: HalC2.Settings.update(&drop_legacy_hubs(&1))

      Enum.each(Map.keys(legacy), &File.rm(legacy_key_path(&1)))
      :ok
    end
  rescue
    # Migration must never keep the plugin from starting; the hubs stay in
    # settings, unread, until a run can adopt them.
    _ -> :error
  catch
    :exit, _ -> :error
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

  # The ledger's hubs, none before the first is added. One that is there and cannot be
  # read is an error: a change must not write over it.
  defp read(dir) do
    path = Path.join(dir, "hubs.json")

    with {:ok, text} <- File.read(path),
         {:ok, hubs} when is_list(hubs) <- JSON.decode(text) do
      {:ok, Enum.filter(hubs, &(is_map(&1) and is_binary(&1["id"]) and is_binary(&1["url"])))}
    else
      {:error, :enoent} -> {:ok, []}
      _ -> {:error, "Could not read #{path}. Fix or remove it, then try again."}
    end
  end

  defp save(dir, hubs), do: private(Path.join(dir, "hubs.json"), JSON.encode!(hubs))
  defp write_key(dir, name, key), do: private(key_path(dir, name), key)

  defp key_path(dir, name),
    do: Path.join([dir, "hub-keys", Base.url_encode64(to_string(name), padding: false) <> ".key"])

  # Written only after the file is the user's alone (as the plugin's other
  # ledgers and keys are), and moved into place whole: a crash mid-write
  # leaves the old ledger standing, never an empty one.
  defp private(path, contents) do
    tmp = path <> ".tmp"

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(tmp, ""),
         :ok <- File.chmod(tmp, 0o600),
         :ok <- File.write(tmp, contents),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      {:error, reason} -> {:error, "Could not write #{path}: #{:file.format_error(reason)}."}
    end
  end
end
