defmodule HalC2.RedactPropTest do
  @moduledoc """
  The laws of `HalC2.Redact`: whatever an address carries as a credential (a query or
  fragment parameter, user info, a signed path) never survives `text/1`, `term/1` at any depth
  or the log filter; neither does a bearer token, nor a failed request's credential header or
  cookie; parameters and headers that are not credentials pass through untouched; and
  redacting twice changes nothing.
  """
  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.Redact

  @credential_names ~w(wsTicket dpop token invite code state code_challenge code_verifier
                       client_secret password access_token refreshToken apiKey X-Signature)

  @signed_paths ~w(/api/assets/ /api/upgrade/ /api/attachments/upload/ /sites/site-1/
                   /hooks/scheduled-tasks/scheduled-task:1/ /review-proxy/)

  # A secret long enough that it cannot turn up in the rest of the address by chance.
  defp secret do
    let chars <-
          vector(16, oneof([range(?a, ?z), range(?A, ?Z), range(?0, ?9), oneof([?-, ?_, ?.])])) do
      "S" <> List.to_string(chars)
    end
  end

  defp address(secret) do
    let {kind, name, host, path, sep, signed} <-
          {oneof([:query, :fragment, :userinfo, :signed]), elements(@credential_names),
           elements(["127.0.0.1:3780", "mc.example", "[::1]:80"]),
           elements(["/ws", "/pair", "/", "/oauth/callback", ""]), elements(["?", "?a=1&"]),
           elements(@signed_paths)} do
      case kind do
        :query -> "http://#{host}#{path}#{sep}#{name}=#{secret}&keep=visible"
        :fragment -> "https://#{host}#{path}?keep=visible##{name}=#{secret}"
        :userinfo -> "wss://user:#{secret}@#{host}#{path}?keep=visible"
        :signed -> "http://#{host}#{signed}#{secret}?keep=visible"
      end
    end
  end

  # An address inside prose, as a log line or an exception message carries it.
  defp line(secret) do
    let {address, before, rest} <-
          {address(secret), elements(["GET ", "failed: ", "\"", "url="]),
           elements(["", " failed", "\" 500", ": closed"])} do
      before <> address <> rest
    end
  end

  property "no credential in an address survives, and the rest does" do
    forall {secret, line} <- let(s <- secret(), do: {s, line(s)}) do
      redacted = Redact.text(line)

      not String.contains?(redacted, secret) and String.contains?(redacted, "keep=visible") and
        String.contains?(redacted, "[REDACTED]") and Redact.text(redacted) == redacted
    end
  end

  property "no credential survives anywhere in a term" do
    forall {secret, line} <- let(s <- secret(), do: {s, line(s)}) do
      term = %{
        "spans" => [%{"attributes" => {:url, line}, "status" => %{"code" => 1}}],
        line: [line]
      }

      redacted = Redact.term(term)

      not String.contains?(inspect(redacted, limit: :infinity), secret) and
        get_in(redacted, ["spans", Access.at(0), "status"]) == %{"code" => 1} and
        Redact.term(redacted) == redacted
    end
  end

  property "the log filter leaves no credential in a line or its metadata" do
    forall {secret, line, form} <-
             let(s <- secret(), do: {s, line(s), elements([:string, :format, :report])}) do
      msg =
        case form do
          :string -> {:string, line}
          :format -> {~c"request ~ts", [line]}
          :report -> {:report, %{url: line}}
        end

      event = %{level: :error, msg: msg, meta: %{url: line, request_url: line, mfa: {M, :f, 0}}}
      filtered = Redact.log_filter(event, nil)

      not String.contains?(inspect(filtered, limit: :infinity), secret) and
        filtered.meta.mfa == {M, :f, 0}
    end
  end

  property "a parameter not named like a credential is left alone" do
    forall {name, value} <-
             {elements(~w(keep page limit cursor q route threadId)),
              let(chars <- non_empty(list(range(?a, ?z))), do: List.to_string(chars))} do
      line = "http://mc.example/x?#{name}=#{value}"
      Redact.text(line) == line
    end
  end

  property "a failed request's conn keeps no credential header, cookie or bearer token" do
    forall {secret, where, header} <-
             let(
               s <- secret(),
               do:
                 {s, elements([:header, :bearer, :cookie, :resp_cookie]),
                  elements(~w(authorization proxy-authorization cookie dpop x-api-key
                              x-auth-token X-Hal-Ticket))}
             ) do
      conn =
        Plug.Test.conn(:get, "/api/x?keep=visible")
        |> Plug.Conn.put_req_header("accept", "text/plain")

      conn =
        case where do
          :header ->
            Plug.Conn.put_req_header(conn, String.downcase(header), secret)

          :bearer ->
            Plug.Conn.put_req_header(conn, "authorization", "Bearer " <> secret)

          :cookie ->
            conn
            |> Plug.Conn.put_req_header("cookie", "s=" <> secret)
            |> Plug.Conn.fetch_cookies()

          :resp_cookie ->
            Plug.Conn.put_resp_cookie(conn, "s", secret)
        end

      %{meta: %{conn: redacted}} =
        Redact.log_filter(%{level: :error, msg: {:string, "boom"}, meta: %{conn: conn}}, nil)

      line = "upstream said: Bearer " <> secret

      not String.contains?(inspect(redacted, limit: :infinity), secret) and
        {"accept", "text/plain"} in redacted.req_headers and
        not String.contains?(Redact.text(line), secret) and
        Redact.text(Redact.text(line)) == Redact.text(line)
    end
  end
end
