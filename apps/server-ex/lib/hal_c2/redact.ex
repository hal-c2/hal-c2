defmodule HalC2.Redact do
  @moduledoc """
  Credentials that ride in a request's address, replaced by `[REDACTED]` before the MC writes
  them anywhere: the socket ticket (`wsTicket`), the DPoP proof (`dpop`), pairing tokens and
  invites, OAuth codes, states and challenges, anything named like a token, secret or
  password, a URL's user info, and the token in a signed URL's path (assets, uploads,
  upgrade bundles, published sites).

  Each sink calls it once, where everything it writes passes: `HalC2.Traces` for trace
  records and the spans it hands to exporters, the primary logger filter (`install/0`) for
  every log line and its metadata, and `HalC2.ProviderLog` for provider event logs.
  """

  @marker "[REDACTED]"

  @names ~w(wsticket ticket dpop proof token invite code state code_challenge
            code_verifier client_secret password secret signature sig apikey credential)
  @suffixes ~w(token secret password ticket apikey signature)

  # `name=value` at the start of a query or after `?`, `&`, `#` or `;`. A value stops at `?`
  # and `=` too, so an address inside a value (`url=http://mc/ws?wsTicket=…`) is read as well.
  @param ~r/(^|[?&#;])([A-Za-z0-9_.\-]+)=([^?=&#;\s"'<>]*)/
  @userinfo ~r{(://)[^/\s@"'<>]+@}
  # A signed URL is its own credential, in its path.
  @signed_path ~r{(/api/assets/|/api/upgrade/|/api/attachments/upload/|/sites/[^/\s?#"']+/)[^/\s?#"'<>]+}

  @doc "Whether a query or form parameter's name says it carries a credential."
  def credential_name?(name) when is_binary(name) do
    name = name |> String.downcase() |> String.replace(["_", "-"], "")
    name in Enum.map(@names, &String.replace(&1, "_", "")) or String.ends_with?(name, @suffixes)
  end

  def credential_name?(_name), do: false

  @doc "`text` with every credential in an address it holds replaced by `[REDACTED]`."
  def text(text) when is_binary(text) do
    if String.contains?(text, ["=", "@", "/api/", "/sites/"]) do
      text
      |> then(&Regex.replace(@userinfo, &1, "\\1#{@marker}@"))
      |> then(&Regex.replace(@signed_path, &1, "\\1#{@marker}"))
      |> then(
        &Regex.replace(@param, &1, fn whole, sep, name, value ->
          if value != "" and credential_name?(name), do: "#{sep}#{name}=#{@marker}", else: whole
        end)
      )
    else
      text
    end
  end

  @doc "Every string in `term` (maps, lists, tuples and structs, at any depth) through `text/1`."
  def term(value) when is_binary(value), do: text(value)
  def term(%Plug.Conn{} = conn), do: conn(conn)

  def term(value) when is_map(value), do: :maps.map(fn _key, value -> term(value) end, value)

  def term([_ | _] = list) do
    if List.improper?(list), do: list, else: Enum.map(list, &term/1)
  end

  def term(value) when is_tuple(value),
    do: value |> Tuple.to_list() |> Enum.map(&term/1) |> List.to_tuple()

  def term(value), do: value

  # The parts of a request that hold its address; the rest of a conn is left alone.
  defp conn(conn) do
    %{
      conn
      | request_path: text(conn.request_path),
        path_info: Enum.map(conn.path_info, &text/1),
        query_string: text(conn.query_string),
        query_params: params(conn.query_params),
        params: params(conn.params),
        path_params: params(conn.path_params)
    }
  end

  # A request's parameters, by name: these keys are the address's own.
  defp params(%Plug.Conn.Unfetched{} = unfetched), do: unfetched

  defp params(params) when is_map(params) do
    Map.new(params, fn {key, value} ->
      if credential_name?(key), do: {key, @marker}, else: {key, term(value)}
    end)
  end

  defp params(params), do: term(params)

  @doc """
  Installs the primary logger filter, so no log line or its metadata (a failed request's
  conn included) carries a credential in an address. Idempotent.
  """
  def install do
    case :logger.add_primary_filter(__MODULE__, {&__MODULE__.log_filter/2, nil}) do
      :ok -> :ok
      {:error, {:already_exist, _}} -> :ok
    end
  end

  @doc false
  def log_filter(%{msg: msg, meta: meta} = event, _extra) do
    %{event | msg: message(msg), meta: metadata(meta)}
  rescue
    # A filter that raises is removed, and every later line would go out unredacted.
    _ -> %{event | msg: {:string, "[log line dropped: it could not be redacted]"}, meta: %{}}
  end

  defp message({:string, chardata}), do: {:string, text(IO.chardata_to_string(chardata))}
  defp message({:report, report}), do: {:report, term(report)}

  defp message({format, args}),
    do: {:string, text(IO.chardata_to_string(:io_lib.format(format, args)))}

  defp metadata(meta) do
    Enum.reduce([:conn, :crash_reason, :url, :request_url], meta, fn key, meta ->
      case meta do
        %{^key => value} -> Map.put(meta, key, term(value))
        _ -> meta
      end
    end)
  end
end
