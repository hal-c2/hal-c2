defmodule HalC2.RedactTest do
  use ExUnit.Case, async: true

  alias HalC2.Redact

  # Found by prop/hal_c2/redact_prop_test.exs: the first parameter's value swallowed the
  # address inside it, and the ticket in that address was never read.
  test "a credential in an address held in another parameter's value is redacted" do
    assert Redact.text("url=http://127.0.0.1:3780/ws?wsTicket=s3cret&keep=visible") ==
             "url=http://127.0.0.1:3780/ws?wsTicket=[REDACTED]&keep=visible"
  end

  test "a failed request's conn in log metadata keeps no credential" do
    conn = Plug.Test.conn(:get, "/ws?dpop=s3cret&keep=visible") |> Plug.Conn.fetch_query_params()
    event = %{level: :error, msg: {:string, "boom"}, meta: %{conn: conn}}

    %{meta: %{conn: redacted}} = Redact.log_filter(event, nil)

    refute inspect(redacted, limit: :infinity) =~ "s3cret"
    assert redacted.query_params == %{"dpop" => "[REDACTED]", "keep" => "visible"}
  end

  # Found by review on #2392: only the address was scrubbed, so a request that raised in Plug
  # logged its bearer token, cookies and DPoP proof with the conn.
  test "a failed request's conn in log metadata keeps no credential header or cookie" do
    jwt = "eyJhbGciOiJFUzI1NiJ9.eyJzdWIiOiJ4In0.c2lnbmF0dXJl"

    conn =
      Plug.Test.conn(:get, "/api/orchestration/snapshot")
      |> Plug.Conn.put_req_header("authorization", "Bearer " <> jwt)
      |> Plug.Conn.put_req_header("proxy-authorization", "Basic dXNlcjpzM2NyM3Q")
      |> Plug.Conn.put_req_header("cookie", "session=s3cret-cookie")
      |> Plug.Conn.put_req_header("dpop", "s3cret-proof")
      |> Plug.Conn.put_req_header("x-api-key", "s3cret-key")
      |> Plug.Conn.put_req_header("referer", "http://mc.example/ws?wsTicket=s3cret-ticket")
      |> Plug.Conn.put_req_header("accept", "application/json")
      |> Plug.Conn.fetch_cookies()
      |> Plug.Conn.put_resp_cookie("session", "s3cret-new")
      |> Plug.Conn.put_resp_header("set-cookie", "other=s3cret-set")

    event = %{level: :error, msg: {:string, "boom"}, meta: %{conn: conn}}
    %{meta: %{conn: redacted}} = Redact.log_filter(event, nil)

    text = inspect(redacted, limit: :infinity)
    refute text =~ jwt
    refute text =~ "s3cret"
    refute text =~ "dXNlcjpzM2NyM3Q"
    assert {"accept", "application/json"} in redacted.req_headers
    assert {"authorization", "[REDACTED]"} in redacted.req_headers
    assert redacted.req_cookies == %{"session" => "[REDACTED]"}
  end

  test "a bearer token written out is redacted, a JWT without padding included" do
    jwt = "eyJhbGciOiJFUzI1NiJ9.eyJzdWIiOiJ4In0.c2lnbmF0dXJl"

    assert Redact.text("curl -H 'Authorization: Bearer #{jwt}' https://mc.example") ==
             "curl -H 'Authorization: Bearer [REDACTED]' https://mc.example"

    assert Redact.text("Basic usage is fine") == "Basic usage is fine"
  end

  # Found by review on #2392: the fast path matched three spellings of the scheme only.
  test "a bearer token is redacted whatever the case of its scheme, in log lines too" do
    assert Redact.text("Authorization: bEARER abc.def") == "Authorization: bEARER [REDACTED]"

    event = %{level: :info, msg: {"sent ~s", ["Authorization: bEARER abc.def"]}, meta: %{}}
    assert %{msg: {:string, line}} = Redact.log_filter(event, nil)
    refute line =~ "abc.def"
  end

  # Found by review on #2392: a percent-encoded name was not read as the name it decodes to.
  test "a credential under a percent-encoded name is redacted, the name kept as written" do
    assert Redact.text("http://mc/ws?ws%54icket=s3cret&access%5Ftoken=s3cret&keep%5F=visible") ==
             "http://mc/ws?ws%54icket=[REDACTED]&access%5Ftoken=[REDACTED]&keep%5F=visible"

    # Not valid percent-encoding: read as written.
    assert Redact.text("a?bad%zz=visible") == "a?bad%zz=visible"
  end

  # Found by review on #2392: `path_info` was redacted a segment at a time, where a signed
  # path's token no longer follows its prefix.
  test "a signed path's token is redacted from a logged conn's path segments" do
    conn = Plug.Test.conn(:get, "/api/assets/s3cret-token")
    event = %{level: :error, msg: {:string, "boom"}, meta: %{conn: conn}}
    %{meta: %{conn: redacted}} = Redact.log_filter(event, nil)

    assert redacted.path_info == ["api", "assets", "[REDACTED]"]
    assert redacted.request_path == "/api/assets/[REDACTED]"
    refute inspect(redacted, limit: :infinity) =~ "s3cret"
  end

  # A crash report prints a process's state, which holds the request it was making or the
  # environment of the command it was running.
  test "a credential header or variable as a pair is redacted, other pairs kept" do
    state = %{
      request:
        {~c"https://api.bitbucket.org/2.0/user",
         [{~c"authorization", ~c"Bearer s3cret"}, {~c"accept", ~c"application/json"}]},
      headers: [{"Authorization", "Basic s3cret"}, {"accept", "application/json"}],
      env: [
        {"GH_TOKEN", "s3cret"},
        {"GH_ENTERPRISE_TOKEN", "s3cret"},
        {"HAL_C2_GIT_TOKEN", "s3cret"},
        {"GH_HOST", "github.com"}
      ],
      result: {"state", "running"}
    }

    redacted = Redact.term(state)
    refute inspect(redacted, limit: :infinity, charlists: :as_lists) =~ "s3cret"
    assert {_url, [{~c"authorization", "[REDACTED]"}, accept]} = redacted.request
    assert accept == {~c"accept", ~c"application/json"}
    assert {"accept", "application/json"} in redacted.headers
    assert {"GH_HOST", "github.com"} in redacted.env
    assert redacted.result == {"state", "running"}
  end

  test "a token saved for a source control host is redacted, the host kept" do
    hosts = %{
      "github.com" => %{"provider" => "github", "token" => %{"value" => "s3cret"}},
      "ghe.example.com" => %{"provider" => "github", "token" => "s3cret"},
      "bitbucket.org" => %{"provider" => "bitbucket", "token" => %{"valueRedacted" => true}}
    }

    event = %{level: :error, msg: {:report, %{"sourceControlHosts" => hosts}}, meta: %{}}
    redacted = Redact.log_filter(event, nil)
    refute inspect(redacted, limit: :infinity) =~ "s3cret"

    assert %{"sourceControlHosts" => shown} = Redact.term(%{"sourceControlHosts" => hosts})
    assert shown["github.com"] == %{"provider" => "github", "token" => %{"value" => "[REDACTED]"}}
    assert shown["ghe.example.com"] == %{"provider" => "github", "token" => "[REDACTED]"}
    assert shown["bitbucket.org"] == hosts["bitbucket.org"]
  end

  test "what else a source control host's entry holds is hidden like any other text" do
    by_hand = %{
      "note" => "https://me:s3cret@git.example.com/a.git",
      "headers" => ["Bearer s3cret"]
    }

    for token <- ["s3cret", %{"value" => "s3cret", "was" => "https://me:s3cret@git.example.com"}] do
      hosts = %{"git.example.com" => Map.put(by_hand, "token", token)}
      shown = Redact.term(%{"sourceControlHosts" => hosts})
      refute inspect(shown, limit: :infinity) =~ "s3cret"
      assert shown["sourceControlHosts"]["git.example.com"]["note"] =~ "git.example.com/a.git"
    end
  end

  test "the token in a webhook's and a review gateway's path is redacted, the rest kept" do
    assert Redact.text("POST http://mc.example/hooks/scheduled-tasks/task-1/s3cret?keep=visible") ==
             "POST http://mc.example/hooks/scheduled-tasks/task-1/[REDACTED]?keep=visible"

    assert Redact.text("/review-proxy/s3cret/v1/messages") ==
             "/review-proxy/[REDACTED]/v1/messages"
  end
end
