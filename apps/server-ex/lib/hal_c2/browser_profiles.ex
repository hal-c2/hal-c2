defmodule HalC2.BrowserProfiles do
  @moduledoc """
  The user's browser profiles as the MC sees them, and the cookies written into
  each. Profiles themselves live in the settings document (`browserProfiles`,
  `browserDefaultProfileId`; `BrowserProfile` in the contracts): the built-in
  Default and Incognito are not stored, and `resolved/1` puts the whole list
  together as `resolveBrowserProfiles` does.

  A profile's cookies are its signed-in sessions, so they are stored as a secret
  (`HalC2.Secrets`), one jar per profile under a hash of its id, never in the
  settings document. Plugins reach the jars only to write into them
  (`HalC2.Plugins.Host.browser_profiles/3`); reading one back is core's, for the
  client that runs the profile's browser. A jar left behind by a profile the user
  removed is inert: nothing lists secrets, and the id that would find it is gone.
  """

  @built_ins [
    %{"id" => "default", "name" => "Default", "kind" => "persistent"},
    %{"id" => "incognito", "name" => "Incognito", "kind" => "incognito"}
  ]
  @max_cookies 20_000
  @skipped_domains 20
  @same_site ~w(lax strict none)

  @doc "How many cookies one `put_cookies/2` may carry."
  def max_cookies, do: @max_cookies

  @doc """
  The profiles of `settings`: the built-ins first, then the stored ones, as
  `%{"id", "name", "kind"}`. One stored under a built-in's id, or a repeated id,
  is left out, and only the built-in is incognito: the same normalization as the
  contracts' `resolveBrowserProfiles`, so the list never names a profile the
  partition layer does not deliver.
  """
  def resolved(settings) do
    seen = MapSet.new(@built_ins, & &1["id"])

    stored =
      for profile <- settings["browserProfiles"] || [],
          %{"id" => id, "name" => name} = profile,
          is_binary(id) and is_binary(name),
          reduce: {seen, []} do
        {seen, kept} ->
          # Only the built-in is incognito; a stored one so labelled still keeps
          # its cookies, so it reads as what it is.
          if MapSet.member?(seen, id),
            do: {seen, kept},
            else:
              {MapSet.put(seen, id),
               kept ++ [%{"id" => id, "name" => name, "kind" => "persistent"}]}
      end
      |> elem(1)

    @built_ins ++ stored
  end

  @doc "The profile new tabs open under, when it is still there; the built-in default otherwise."
  def default_profile_id(settings) do
    id = settings["browserDefaultProfileId"]

    if Enum.any?(resolved(settings), &(&1["id"] == id)), do: id, else: "default"
  end

  @doc """
  Writes `cookies` into the jar of the profile `profile_id` of the current
  settings: `{:ok, %{"imported", "skipped", "skippedDomains"}}`, or
  `{:error, message}` when the profile is not there, is incognito (which keeps
  nothing), or the write carries more than `max_cookies/0`. A cookie that cannot
  be taken — expired, or a field that does not hold — is skipped and its domain
  named, up to a cap, rather than refusing the rest. Nothing is written where the
  machine's policy turns the import off (`import_refusal/0`).
  """
  def put_cookies(profile_id, cookies) when is_list(cookies) do
    settings = HalC2.Settings.settings()

    with nil <- import_refusal(),
         {:ok, _profile} <- writable(settings, profile_id),
         :ok <- counted(cookies) do
      {jar, imported, skipped, domains} =
        merge(jar(profile_id), cookies, DateTime.utc_now())

      :ok = HalC2.Secrets.put(secret(profile_id), JSON.encode!(jar))

      {:ok,
       %{
         "imported" => imported,
         "skipped" => skipped,
         "skippedDomains" => domains |> Enum.uniq() |> Enum.take(@skipped_domains)
       }}
    else
      refusal when is_binary(refusal) -> {:error, refusal}
      error -> error
    end
  end

  def put_cookies(_profile_id, _cookies),
    do: {:error, "Cookies are written as a list, each an object."}

  @doc "Why the machine's policy lets no browser's cookies be imported, or nil."
  def import_refusal, do: HalC2.ManagedPolicy.Limits.switched_off("browserCookieImport")

  @doc "The cookies the MC holds for `profile_id`, oldest first. Core's to read, never a plugin's."
  def cookies(profile_id), do: jar(profile_id)

  @doc "Drops the cookies the MC holds for `profile_id`: `:ok`, held or not."
  def clear_cookies(profile_id) do
    settings = HalC2.Settings.settings()

    with {:ok, _profile} <- writable(settings, profile_id),
         do: HalC2.Secrets.delete(secret(profile_id))
  end

  @doc """
  `cookies` merged into `jar` at `now`: `{jar, imported, skipped,
  skipped_domains}`, a skipped cookie with no domain counted but not named. A
  cookie's identity is its name, domain and path: one that is there is replaced,
  keeping its place; a new one goes last. Pure, so the jar's algebra is
  property-tested apart from where it is kept.
  """
  def merge(jar, cookies, now) do
    Enum.reduce(cookies, {jar, 0, 0, []}, fn cookie, {jar, imported, skipped, domains} ->
      case normalize(cookie, now) do
        {:ok, cookie} -> {put(jar, cookie), imported + 1, skipped, domains}
        {:skip, domain} -> {jar, imported, skipped + 1, domains ++ List.wrap(domain)}
      end
    end)
  end

  defp put(jar, cookie) do
    identity = identity(cookie)

    case Enum.find_index(jar, &(identity(&1) == identity)) do
      nil -> jar ++ [cookie]
      index -> List.replace_at(jar, index, cookie)
    end
  end

  defp identity(cookie), do: {cookie["name"], cookie["domain"], cookie["path"]}

  # A cookie as the jar keeps it, or `{:skip, domain}` (nil when it has none worth
  # naming). `expiresAt` absent or nil is a session cookie; one already past is
  # skipped. `sameSite` absent stays absent: the browser's own default decides.
  defp normalize(%{} = cookie, now) do
    name = text(cookie["name"], 256)
    domain = text(cookie["domain"], 253)
    value = cookie["value"]
    path = cookie["path"] || "/"

    with true <- name != nil and domain != nil and not blank?(domain),
         true <- is_binary(value) and byte_size(value) <= 8_192,
         true <- is_binary(path) and String.starts_with?(path, "/") and byte_size(path) <= 1_024,
         {:ok, same_site} <- same_site(cookie["sameSite"]),
         {:ok, expires} <- expires(cookie["expiresAt"], now) do
      {:ok,
       %{
         "name" => name,
         "value" => value,
         "domain" => domain,
         "path" => path,
         "secure" => cookie["secure"] == true,
         "httpOnly" => cookie["httpOnly"] == true,
         "hostOnly" => cookie["hostOnly"] == true
       }
       |> put_present("sameSite", same_site)
       |> put_present("expiresAt", expires)}
    else
      _ -> {:skip, if(is_binary(domain) and not blank?(domain), do: domain)}
    end
  end

  defp normalize(_cookie, _now), do: {:skip, nil}

  defp same_site(nil), do: {:ok, nil}

  defp same_site(value) when is_binary(value) do
    value = String.downcase(value)
    if value in @same_site, do: {:ok, value}, else: :error
  end

  defp same_site(_value), do: :error

  defp expires(nil, _now), do: {:ok, nil}

  defp expires(value, now) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} -> if DateTime.compare(at, now) == :gt, do: {:ok, value}, else: :error
      _ -> :error
    end
  end

  defp expires(_value, _now), do: :error

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  # A stored line the jar can trust: the trimmed text within `max`, no control
  # characters (an id or domain folds into keys elsewhere), else nil.
  defp text(value, max) when is_binary(value) do
    value = String.trim(value)

    if value != "" and String.length(value) <= max and
         not String.match?(value, ~r/[\x00-\x1F\x7F]/),
       do: value
  end

  defp text(_value, _max), do: nil

  defp blank?(value), do: String.trim(value) == ""

  defp writable(settings, profile_id) do
    case Enum.find(resolved(settings), &(&1["id"] == profile_id)) do
      nil -> {:error, "There is no browser profile #{inspect(profile_id)}."}
      %{"kind" => "incognito"} -> {:error, "Cookies cannot be kept in an incognito profile."}
      profile -> {:ok, profile}
    end
  end

  defp counted(cookies) do
    if length(cookies) <= @max_cookies,
      do: :ok,
      else: {:error, "One write may carry at most #{@max_cookies} cookies."}
  end

  defp jar(profile_id) do
    case HalC2.Secrets.get(secret(profile_id)) do
      nil -> []
      bytes -> decode(bytes)
    end
  end

  # A jar that cannot be read back (a write cut short, a hand edit) is no jar:
  # the cookies are gone, which the user sees as being signed out, not a crash.
  defp decode(bytes) do
    case JSON.decode(bytes) do
      {:ok, cookies} when is_list(cookies) -> Enum.filter(cookies, &is_map/1)
      _ -> []
    end
  end

  # The id names a secret, whose name goes into a path: a hash of it, so any id
  # settings holds is safe there.
  defp secret(profile_id),
    do:
      "browser-profile-cookies-" <> Base.encode16(:crypto.hash(:sha256, profile_id), case: :lower)
end
