defmodule HalC2.Redact do
  @moduledoc """
  Credentials that ride in a request's address, replaced by `[REDACTED]` before the MC writes
  them anywhere: the socket ticket (`wsTicket`), the DPoP proof (`dpop`), pairing tokens and
  invites, OAuth codes, states and challenges, anything named like a token, secret or
  password, a URL's user info, the token in a signed URL's path (assets, uploads,
  upgrade bundles, published sites, a scheduled task's webhook, a review's model gateway), and
  the token after `Bearer`. A conn's
  credential headers (`authorization`, `proxy-authorization`, `cookie`, `set-cookie`, `dpop`
  and any header named like a credential) and its cookies are replaced too. So are the
  same headers of a request the MC makes, a token in the environment of a command it runs
  (both `{name, value}` pairs, as a crash report prints a process's state), and the tokens
  in a `sourceControlHosts` setting (`HalC2.SourceControl.HostTokens`) or a device host's
  (`HalC2.Devices.HostTokens`).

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
  # A name may be percent-encoded (`ws%54icket`), as a server reading it decodes it.
  @param ~r/(^|[?&#;])([A-Za-z0-9_.%\-]+)=([^?=&#;\s"'<>]*)/
  @userinfo ~r{(://)[^/\s@"'<>]+@}
  # A signed URL is its own credential, in its path.
  @signed_path ~r{(/api/assets/|/api/upgrade/|/api/attachments/upload/|/sites/[^/\s?#"']+/|/hooks/scheduled-tasks/[^/\s?#"']+/|/review-proxy/)[^/\s?#"'<>]+}
  # A bearer token written out, a JWT without padding included. (`Basic` is left to the
  # header redaction: in prose it is a word.)
  @scheme ~r{\b(Bearer)(\s+)[A-Za-z0-9._~+/=-]+}i
  @scheme_word ~r/bearer/i
  @headers ~w(authorization proxy-authorization cookie set-cookie dpop)

  @doc "Whether a query or form parameter's name says it carries a credential."
  def credential_name?(name) when is_binary(name) do
    name = name |> decode() |> String.downcase() |> String.replace(["_", "-"], "")
    name in Enum.map(@names, &String.replace(&1, "_", "")) or String.ends_with?(name, @suffixes)
  end

  def credential_name?(_name), do: false

  # A name as the server reading it sees it; one that is not valid percent-encoding is as written.
  defp decode(name) do
    if String.contains?(name, "%"), do: URI.decode(name), else: name
  rescue
    ArgumentError -> name
  end

  @doc "`text` with every credential in an address, and every bearer token, it holds replaced by `[REDACTED]`."
  def text(text) when is_binary(text) do
    if String.contains?(text, ["=", "@", "/api/", "/sites/", "/hooks/", "/review-proxy/"]) or
         Regex.match?(@scheme_word, text) do
      text
      |> then(&Regex.replace(@scheme, &1, "\\1\\2#{@marker}"))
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

  @doc "`text/1` of `text` with each of the secret `values` it holds replaced too."
  def values(text, values) when is_binary(text), do: text |> replace(values) |> text()

  @doc """
  `said` with each of the secret `values` it holds replaced, and nothing else: a text, or
  every string in a term's values, as in an error an agent answered with.
  """
  def replace(said, values) do
    # The longest first: one can hold another.
    values
    |> Enum.reject(&(String.trim(&1) == ""))
    |> Enum.sort_by(&(-byte_size(&1)))
    |> then(&replaced(said, &1))
  end

  defp replaced(text, values) when is_binary(text),
    do: Enum.reduce(values, text, &String.replace(&2, &1, @marker))

  defp replaced(map, values) when is_map(map),
    do: :maps.map(fn _key, value -> replaced(value, values) end, map)

  defp replaced([head | tail], values), do: [replaced(head, values) | replaced(tail, values)]

  defp replaced(tuple, values) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> replaced(values) |> List.to_tuple()

  defp replaced(other, _values), do: other

  @doc "Every string in `term` (maps, lists, tuples and structs, at any depth) through `text/1`."
  def term(value) when is_binary(value), do: text(value)
  def term(%Plug.Conn{} = conn), do: conn(conn)

  def term(value) when is_map(value) do
    :maps.map(
      fn
        "sourceControlHosts", hosts -> saved_hosts(hosts)
        # A device host's (`HalC2.Devices.HostTokens`), in settings or in a check of one.
        key, token when key in ["accessToken", "agentToken"] -> host_token(token)
        _key, value -> term(value)
      end,
      value
    )
  end

  def term([_ | _] = list) do
    if List.improper?(list), do: list, else: Enum.map(list, &term/1)
  end

  # A header or an environment variable. Other pairs keep their value: a name like `state`
  # or `code` is a credential in an address only.
  def term({name, value}) when is_binary(value) or is_list(value) do
    if carries_credential?(name), do: {name, @marker}, else: {term(name), term(value)}
  end

  def term(value) when is_tuple(value),
    do: value |> Tuple.to_list() |> Enum.map(&term/1) |> List.to_tuple()

  def term(value), do: value

  @variable ~r/\A[A-Z][A-Z0-9_]*\z/

  defp carries_credential?(name) when is_binary(name) do
    String.downcase(name) in @headers or (name =~ @variable and credential_name?(name))
  end

  # A header as `:httpc` takes it.
  defp carries_credential?([char | _] = name) when is_integer(char),
    do:
      not List.improper?(name) and List.ascii_printable?(name) and
        carries_credential?(List.to_string(name))

  defp carries_credential?(_name), do: false

  defp host_token(%{"value" => _} = token), do: %{token | "value" => @marker}
  defp host_token(token) when is_binary(token), do: @marker
  defp host_token(token), do: term(token)

  defp saved_hosts(%{} = hosts) do
    Map.new(hosts, fn
      {host, %{"token" => %{"value" => _} = token} = entry} ->
        {host, %{term(entry) | "token" => %{term(token) | "value" => @marker}}}

      {host, %{"token" => token} = entry} when is_binary(token) ->
        {host, %{term(entry) | "token" => @marker}}

      {host, entry} ->
        {host, term(entry)}
    end)
  end

  defp saved_hosts(_hosts), do: @marker

  # The parts of a request that hold its address; the rest of a conn is left alone.
  defp conn(conn) do
    %{
      conn
      | request_path: text(conn.request_path),
        path_info: path_info(conn),
        query_string: text(conn.query_string),
        query_params: params(conn.query_params),
        params: params(conn.params),
        path_params: params(conn.path_params),
        req_headers: headers(conn.req_headers),
        resp_headers: headers(conn.resp_headers),
        req_cookies: cookies(conn.req_cookies),
        cookies: cookies(conn.cookies),
        resp_cookies: cookies(conn.resp_cookies)
    }
  end

  # The segments read in the whole path's context, where a signed path's token is seen; if
  # redacting joined two segments, every segment is withheld.
  defp path_info(%{path_info: segments, script_name: script}) do
    redacted = ("/" <> Enum.join(script ++ segments, "/")) |> text() |> String.split("/")

    if length(redacted) == length(script ++ segments) + 1,
      do: Enum.take(redacted, -length(segments)),
      else: Enum.map(segments, fn _ -> @marker end)
  end

  defp headers(headers) do
    Enum.map(headers, fn {name, value} ->
      if String.downcase(name) in @headers or credential_name?(name),
        do: {name, @marker},
        else: {name, text(value)}
    end)
  end

  # Every cookie is a credential as far as a log can tell.
  defp cookies(%Plug.Conn.Unfetched{} = unfetched), do: unfetched
  defp cookies(cookies) when is_map(cookies), do: Map.new(cookies, &{elem(&1, 0), @marker})
  defp cookies(cookies), do: cookies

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
