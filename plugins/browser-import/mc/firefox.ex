defmodule HalC2Plugins.BrowserImport.Firefox do
  @moduledoc """
  Reads the cookies of a Firefox-family profile (Firefox, Zen) from a copy of
  its `cookies.sqlite`. Their values are held in the clear, so no key is
  needed. Only the default container's cookies come over: one held for a
  container or a private window (`originAttributes`) is left out and not
  counted as skipped — it was never the user's ordinary signed-in session.
  """

  alias HalC2Plugins.BrowserImport.Sqlite

  @doc """
  The profile's cookies in the host's shape
  (`HalC2.Plugins.Host.browser_profiles/3`): `{:ok, cookies}`, or
  `{:error, :read_failed}` when the store cannot be read.
  """
  def read(store) do
    sql = """
    SELECT name, value, host, path, expiry, isSecure, isHttpOnly, sameSite, originAttributes
    FROM moz_cookies
    """

    case Sqlite.query(store, sql) do
      {:ok, rows} ->
        {:ok,
         for [name, value, host, path, expiry, secure, http_only, same_site, attributes] <- rows,
             attributes in [nil, ""],
             is_binary(name) and is_binary(host) do
           %{
             "name" => name,
             "value" => value || "",
             "domain" => host,
             "path" => path || "/",
             "secure" => secure == 1,
             "httpOnly" => http_only == 1,
             # A host with no leading dot is that host alone; with one, its subdomains too.
             "hostOnly" => not String.starts_with?(host, ".")
           }
           |> same_site(same_site)
           |> expires(expiry)
         end}

      {:error, _message} ->
        {:error, :read_failed}
    end
  end

  # `moz_cookies.sameSite`: 1 is Lax and 2 is Strict; anything else made no
  # choice the jar should second-guess, so it stays absent.
  defp same_site(cookie, 1), do: Map.put(cookie, "sameSite", "lax")
  defp same_site(cookie, 2), do: Map.put(cookie, "sameSite", "strict")
  defp same_site(cookie, _other), do: cookie

  # An out-of-range expiry is a corrupt row's, not a reason to lose the
  # whole store: like a missing one, it means no expiry (a session cookie).
  defp expires(cookie, seconds) when is_integer(seconds) and seconds > 0 do
    case DateTime.from_unix(seconds) do
      {:ok, expiry} -> Map.put(cookie, "expiresAt", DateTime.to_iso8601(expiry))
      {:error, _reason} -> cookie
    end
  end

  defp expires(cookie, _other), do: cookie
end
