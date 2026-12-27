Code.require_file("../../../../plugins/cliproxyapi/mc/hubs.ex", __DIR__)
Code.require_file("../../../../plugins/cliproxyapi/mc/usage_limits.ex", __DIR__)

defmodule HalC2.CliProxyApiUsageLimitsTest do
  @moduledoc """
  The CLIProxyAPI plugin's hubs as usage limit sources
  (`HalC2Plugins.CliProxyApi.Hubs` and `.UsageLimits`, in
  `plugins/cliproxyapi/mc`): the ledger and its keys, reading a hub's pooled
  accounts, redeeming a reset credit through it, and adopting hubs once
  configured in core settings. The pooled behaviour is in
  `features/settings/usage-limit-sources.feature`.
  """
  use ExUnit.Case, async: false

  alias HalC2.Test.{FakeOp, PrivateHttps}
  alias HalC2Plugins.CliProxyApi.{Hubs, UsageLimits}

  @moduletag :tmp_dir
  @key "hub-" <> "key"
  @reference %{"provider" => "work", "reference" => "op://vault/hub/key"}

  # A CLIProxyAPI hub: its management API, and the upstream answers `api-call` relays.
  defmodule Hub do
    @moduledoc false
    @behaviour Plug

    import Plug.Conn

    def init(test), do: test

    def call(conn, test) do
      if get_req_header(conn, "authorization") != ["Bearer " <> "hub-" <> "key"] do
        send_resp(conn, 401, "")
      else
        {:ok, body, conn} = read_body(conn)
        request = if body == "", do: nil, else: JSON.decode!(body)
        send(test, {:hub, conn.request_path, request})
        route(conn, conn.request_path, request)
      end
    end

    defp route(conn, "/v0/management/auth-files", _) do
      json(conn, 200, %{
        "files" => [
          %{
            "id" => "codex-a",
            "auth_index" => "0",
            "provider" => "codex",
            "email" => "a@example.com",
            "id_token" => %{"chatgpt_account_id" => "acct-1", "chatgpt_plan_type" => "plus"}
          },
          %{
            "id" => "claude-b",
            "auth_index" => "1",
            "provider" => "claude",
            "email" => "b@example.com"
          },
          %{"id" => "codex-off", "auth_index" => "2", "provider" => "codex", "disabled" => true},
          %{"id" => "gemini-c", "auth_index" => "3", "provider" => "gemini"}
        ]
      })
    end

    defp route(conn, "/v0/management/reset-quota", _) do
      if :persistent_term.get({__MODULE__, :cooldown_fails}, false),
        do: send_resp(conn, 500, ""),
        else: json(conn, 200, %{})
    end

    defp route(conn, "/v0/management/api-call", %{"url" => url} = request) do
      json(conn, 200, %{"status_code" => 200, "body" => JSON.encode!(upstream(url, request))})
    end

    defp upstream("https://chatgpt.com/backend-api/wham/usage", _) do
      %{
        "plan_type" => "pro",
        "rate_limit" => %{
          "primary_window" => %{
            "used_percent" => 20,
            "reset_at" => 1_790_000_000,
            "limit_window_seconds" => 18_000
          },
          "secondary_window" => %{
            "used_percent" => 5,
            "reset_at" => 1_790_500_000,
            "limit_window_seconds" => 604_800
          }
        }
      }
    end

    defp upstream("https://chatgpt.com/backend-api/wham/rate-limit-reset-credits", _) do
      credit = &%{"id" => &1, "status" => &2, "reset_type" => &3, "expires_at" => &4}

      %{
        "credits" => [
          credit.("c2", "available", "codex_rate_limits", "2099-01-02T00:00:00Z"),
          credit.("c1", "available", "codex_rate_limits", "2099-01-01T00:00:00Z"),
          credit.("old", "available", "codex_rate_limits", "2000-01-01T00:00:00Z"),
          credit.("used", "redeemed", "codex_rate_limits", "2099-01-01T00:00:00Z"),
          credit.("other", "available", "something_else", "2099-01-01T00:00:00Z")
        ]
      }
    end

    defp upstream("https://chatgpt.com/backend-api/wham/rate-limit-reset-credits/consume", _),
      do: %{"code" => "reset"}

    defp upstream("https://api.anthropic.com/api/oauth/usage", _) do
      %{
        "five_hour" => %{"utilization" => 40, "resets_at" => "2026-09-24T15:00:00Z"},
        "seven_day" => %{"utilization" => 60, "resets_at" => nil},
        "limits" => [
          %{
            "kind" => "weekly_scoped",
            "percent" => 7,
            "resets_at" => nil,
            "scope" => %{"model" => %{"display_name" => "Fable"}}
          }
        ]
      }
    end

    defp json(conn, status, body) do
      conn |> put_resp_content_type("application/json") |> send_resp(status, JSON.encode!(body))
    end
  end

  # Answers with the function it was given.
  defmodule Answers do
    @moduledoc false
    @behaviour Plug
    def init(answer), do: answer
    def call(conn, answer), do: answer.(conn, [])
  end

  setup %{tmp_dir: dir} do
    :persistent_term.erase({Hub, :cooldown_fails})
    on_exit(fn -> :persistent_term.erase({Hub, :cooldown_fails}) end)
    server = start_supervised!({Bandit, plug: {Hub, self()}, port: 0, ip: :loopback})
    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    plugin_dir = Path.join(dir, "plugin")
    File.mkdir_p!(plugin_dir)
    %{url: "http://127.0.0.1:#{port}", port: port, dir: plugin_dir, home: dir}
  end

  test "a hub's accounts arrive as one snapshot, mapped like the providers' own", %{
    url: url,
    port: port,
    dir: dir
  } do
    assert {:ok, hub} =
             Hubs.add(dir, %{"url" => " #{url} ", "key" => " #{@key} ", "label" => "  "})

    assert hub["url"] == url
    assert hub["id"] == "cliproxy-127.0.0.1-#{port}"

    assert [snapshot] = UsageLimits.sources(dir)
    assert %{"id" => id, "label" => "127.0.0.1:" <> _} = snapshot
    assert id == hub["id"]
    refute Map.has_key?(snapshot, "error")
    assert %{"origin" => ^url, "endpoint" => ^url} = snapshot

    # Disabled and other providers' accounts are left out.
    assert [codex, claude] = snapshot["accounts"]

    assert %{
             "id" => "codex-a",
             "driver" => "codex",
             "email" => "a@example.com",
             "plan" => "ChatGPT Pro 200 Subscription"
           } = codex

    # As the same account is published where it is signed in; Claude's names none.
    assert codex["workspaceId"] == HalC2.ProviderUsageLimits.workspace_id("acct-1")
    refute Map.has_key?(claude, "workspaceId")

    assert [
             %{
               "id" => "primary",
               "kind" => "session",
               "usedPercent" => 20,
               "windowDurationMins" => 300
             },
             %{"id" => "secondary", "kind" => "weekly", "windowDurationMins" => 10_080}
           ] = codex["usageLimits"]["windows"]

    # Only live, available Codex credits count; the next to expire is the one to redeem.
    assert codex["usageLimits"]["resetCredits"] == %{
             "availableCount" => 2,
             "nextCreditId" => "c1",
             "nextExpiresAt" => "2099-01-01T00:00:00.000Z"
           }

    assert %{"driver" => "claudeAgent", "plan" => "Claude Subscription"} = claude

    assert [
             %{
               "id" => "five_hour",
               "usedPercent" => 40,
               "resetsAt" => "2026-09-24T15:00:00.000Z"
             },
             %{"id" => "seven_day", "usedPercent" => 60},
             %{"id" => "seven_day_fable", "label" => "Weekly · Fable", "usedPercent" => 7}
           ] = claude["usageLimits"]["windows"]

    # Every account's usage went through the hub with that account's own token.
    assert_received {:hub, "/v0/management/api-call",
                     %{"auth_index" => "0", "header" => %{"Chatgpt-Account-Id" => "acct-1"}}}

    # Anthropic answers it only when Claude Code asks (upstream #12069).
    assert_received {:hub, "/v0/management/api-call",
                     %{
                       "url" => "https://api.anthropic.com/" <> _,
                       "header" => %{"User-Agent" => "claude-code/" <> _}
                     }}

    # Adding the same hub again relabels it and switches it on.
    Hubs.set_enabled(dir, hub["id"], false)
    assert {:ok, _} = Hubs.add(dir, %{"url" => url, "key" => @key, "label" => "Team hub"})
    assert [snapshot] = UsageLimits.sources(dir)
    assert %{"label" => "Team hub", "accounts" => [_, _]} = snapshot
  end

  test "a source that cannot be read keeps its row with the reason", %{url: url, dir: dir} do
    {:ok, no_key} = Hubs.add(dir, %{"url" => url, "key" => @key})
    Hubs.remove(dir, no_key["id"])
    {:ok, no_key} = Hubs.add(dir, %{"url" => url, "key" => @key})
    File.rm!(key_path(dir, no_key))

    {:ok, _wrong} =
      Hubs.add(dir, %{"url" => String.replace(url, "127.0.0.1", "localhost"), "key" => "nope"})

    {:ok, _bad} = Hubs.add(dir, %{"url" => "not a url", "key" => @key})
    {:ok, off} = Hubs.add(dir, %{"url" => "http://hub.invalid", "key" => @key})
    Hubs.set_enabled(dir, off["id"], false)

    sources = UsageLimits.sources(dir)
    by_id = Map.new(sources, &{&1["id"], &1})
    assert map_size(by_id) == 3
    assert by_id[no_key["id"]]["error"] == "No management key configured."
    assert by_id[no_key["id"]]["accounts"] == []

    wrong = Enum.find(sources, &(&1["label"] =~ "localhost"))
    assert wrong["error"] == "The hub answered with HTTP 401. Check its management key."

    bad = Enum.find(sources, &(&1["id"] == "cliproxy-not-a-url"))
    assert bad["label"] == "cliproxy-not-a-url"
    assert bad["error"] == "The hub's URL is not valid."
  end

  test "a source says where it is served, and nothing else its URL holds", %{dir: dir} do
    # Never a user name, password, query or fragment.
    for {url, origin, path} <- [
          {"HTTP://me:pw@127.0.0.1:1/Deep/management.html?k=1#/login", "http://127.0.0.1:1",
           "/Deep"},
          {"http://127.0.0.1:2/", "http://127.0.0.1:2", ""}
        ] do
      {:ok, hub} = Hubs.add(dir, %{"url" => url, "key" => @key})
      source = Enum.find(UsageLimits.sources(dir), &(&1["id"] == hub["id"]))
      assert {source["origin"], source["endpoint"]} == {origin, origin <> path}
    end

    {:ok, hub} = Hubs.add(dir, %{"url" => "not a url", "key" => @key})
    source = Enum.find(UsageLimits.sources(dir), &(&1["id"] == hub["id"]))
    refute Map.has_key?(source, "origin") or Map.has_key?(source, "endpoint")
  end

  # Upstream #36238.
  test "a pool is back when the first of its accounts is, and a spare one stops nothing" do
    now = ~U[2026-12-27 12:00:00Z]
    at = fn hours -> now |> DateTime.add(hours, :hour) |> DateTime.to_iso8601() end
    window = &%{"id" => &1, "usedPercent" => &2, "resetsAt" => &3 && at.(&3)}
    account = &%{"usageLimits" => %{"windows" => &1}}
    reset = &UsageLimits.pool_reset(&1, &2, now)

    # An account is back once the last window it spent is.
    long = account.([window.("primary", 100, 1), window.("secondary", 100, 30)])
    short = account.([window.("primary", 100, 3), window.("secondary", 99, 40)])
    assert reset.([long, short], "gpt-5.4") == at.(3)
    assert reset.([long], nil) == at.(30)

    assert reset.([], "gpt-5.4") == nil
    assert reset.([long, account.([window.("primary", 99, 1)])], "gpt-5.4") == nil
    assert reset.([long, account.([window.("primary", 100, nil)])], "gpt-5.4") == nil
    assert reset.([account.([window.("primary", 100, -1)])], "gpt-5.4") == nil

    unread = %{"usageLimits" => %{"windows" => [], "unavailable" => %{"reason" => "probeFailed"}}}
    assert reset.([long, unread], "gpt-5.4") == nil

    # One model family's week stops only that family, the spending limit no turn.
    fable = account.([window.("five_hour", 100, 2), window.("seven_day_fable", 100, 50)])
    assert reset.([fable], "claude-fable-5-2") == at.(50)
    assert reset.([fable], "claude-opus-5-6") == at.(2)
    assert reset.([account.([window.("monthly_spending", 100, 2)])], "claude-opus-5-6") == nil
  end

  test "a limit's reset is asked of the source at the turn's endpoint", %{dir: dir} do
    back = System.os_time(:second) + 3600

    url =
      answering(fn conn ->
        body =
          if conn.request_path =~ "auth-files" do
            files =
              for id <- ["a", "b"],
                  do: %{"id" => id, "auth_index" => id, "provider" => "codex"}

            other = %{"id" => "c", "auth_index" => "c", "provider" => "claude"}
            %{"files" => [other | files]}
          else
            window = %{
              "used_percent" => 100,
              "reset_at" => back,
              "limit_window_seconds" => 18_000
            }

            usage = %{"plan_type" => "pro", "rate_limit" => %{"primary_window" => window}}
            %{"status_code" => 200, "body" => JSON.encode!(usage)}
          end

        Plug.Conn.send_resp(conn, 200, JSON.encode!(body))
      end)

    {:ok, hub} = Hubs.add(dir, %{"url" => url, "key" => @key})
    request = %{"driver" => "codex", "endpoint" => url, "model" => "gpt-5.4"}

    # The Claude account, which cannot be read here, is not of the pool a Codex turn uses.
    assert {:ok, at, _} = DateTime.from_iso8601(UsageLimits.limit_reset(dir, request))
    assert DateTime.to_unix(at) == back

    assert UsageLimits.limit_reset(dir, %{request | "endpoint" => "http://127.0.0.1:1"}) == nil
    assert UsageLimits.limit_reset(dir, %{request | "driver" => "claudeAgent"}) == nil

    own = %{"url" => url, "key" => @key}
    Hubs.set_enabled(dir, hub["id"], false)
    assert UsageLimits.limit_reset(dir, request) == nil
    assert is_binary(UsageLimits.limit_reset(dir, request, own))
  end

  test "the management key lives beside the ledger, never in it", %{url: url, dir: dir} do
    assert {:error, _} = Hubs.add(dir, %{"url" => "  ", "key" => @key})
    assert {:error, _} = Hubs.add(dir, %{"url" => url, "key" => "  "})

    {:ok, hub} = Hubs.add(dir, %{"url" => url, "key" => @key})
    path = key_path(dir, hub)
    assert File.read!(path) == @key
    assert %{mode: mode} = File.stat!(path)
    assert Bitwise.band(mode, 0o777) == 0o600
    refute File.read!(Path.join(dir, "hubs.json")) =~ @key

    # The ledger is replaced whole (a temp file renamed into place), 0600,
    # with nothing half-written left behind; a stray temp a crash orphaned
    # never stands in for it.
    assert %{mode: ledger_mode} = File.stat!(Path.join(dir, "hubs.json"))
    assert Bitwise.band(ledger_mode, 0o777) == 0o600
    assert Path.wildcard(Path.join(dir, "**/*.tmp")) == []
    File.write!(Path.join(dir, "hubs.json.tmp"), "")
    assert [%{"id" => id}] = Hubs.list(dir)
    assert id == hub["id"]
    assert key(dir, hub["id"]) == @key

    # A new key replaces it; removal forgets it.
    {:ok, _} = Hubs.add(dir, %{"url" => url, "key" => "next-key"})
    assert key(dir, hub["id"]) == "next-key"
    refute File.exists?(path)
    assert [_] = File.ls!(Path.dirname(path))
    Hubs.remove(dir, hub["id"])
    assert File.ls!(Path.dirname(path)) == []
    assert Hubs.list(dir) == []
  end

  test "hub ids match what the clients that once added hubs made" do
    assert Hubs.id_for_url("https://hub.example.ts.net:8318") ==
             "cliproxy-hub.example.ts.net-8318"

    assert Hubs.id_for_url("https://hub.example") == "cliproxy-hub.example"
    assert Hubs.id_for_url("localhost:8317") == "cliproxy-localhost-8317"
    assert Hubs.id_for_url("https://tools.example/cliproxy") == "cliproxy-tools.example"
  end

  test "a hub account's reset credit is redeemed through the hub", %{url: url, dir: dir} do
    {:ok, hub} = Hubs.add(dir, %{"url" => url, "key" => @key})

    assert {:ok, %{"outcome" => "reset"}} =
             UsageLimits.consume_source(dir, hub["id"], "codex-a", "c1")

    request_id = UsageLimits.redeem_request_id("acct-1", "c1")

    assert_received {:hub, "/v0/management/api-call",
                     %{
                       "method" => "POST",
                       "url" =>
                         "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits/consume",
                       "data" => data
                     }}

    assert JSON.decode!(data) == %{"redeem_request_id" => request_id, "credit_id" => "c1"}
    assert_received {:hub, "/v0/management/reset-quota", %{"auth_index" => "0"}}

    # A cooldown the hub would not clear is a warning on a redemption that happened.
    :persistent_term.put({Hub, :cooldown_fails}, true)

    assert {:ok,
            %{"outcome" => "reset", "warning" => "Credit redeemed, but the hub cooldown" <> _}} =
             UsageLimits.consume_source(dir, hub["id"], "codex-a", "c1")

    assert {:error, "The Codex hub account is missing or disabled."} =
             UsageLimits.consume_source(dir, hub["id"], "codex-off", "c1")

    assert {:error, "The usage limit source is missing or disabled."} =
             UsageLimits.consume_source(dir, "gone", "codex-a", "c1")

    Hubs.set_enabled(dir, hub["id"], false)

    assert {:error, "The usage limit source is missing or disabled."} =
             UsageLimits.consume_source(dir, hub["id"], "codex-a", "c1")
  end

  test "the plugin's own proxy is a source, and stands for a hub at its address", %{
    url: url,
    port: port,
    dir: dir
  } do
    own = %{"url" => url, "key" => @key}
    {:ok, same} = Hubs.add(dir, %{"url" => "http://localhost:#{port}/", "key" => @key})
    {:ok, other} = Hubs.add(dir, %{"url" => "http://hub.invalid", "key" => @key})

    assert [%{"id" => "cliproxyapi", "label" => "CLIProxyAPI"} = snapshot, %{"id" => other_id}] =
             UsageLimits.sources(dir, own)

    assert other_id == other["id"]
    refute Map.has_key?(snapshot, "error")
    assert ["codex-a", "claude-b"] = Enum.map(snapshot["accounts"], & &1["id"])

    # Its accounts' credits are redeemed through it, as a hub's are.
    assert {:ok, %{"outcome" => "reset"}} =
             UsageLimits.consume_source(dir, "cliproxyapi", "codex-a", "c1", own)

    assert_received {:hub, "/v0/management/reset-quota", %{"auth_index" => "0"}}

    assert {:error, "CLIProxyAPI is not running."} =
             UsageLimits.consume_source(dir, "cliproxyapi", "codex-a", "c1", nil)

    # A proxy that has failed says why, unless a hub at its address stands for it.
    down = %{"url" => "http://127.0.0.1:1", "error" => "The proxy exited."}

    assert [%{"id" => "cliproxyapi", "accounts" => [], "error" => "The proxy exited."}, _, _] =
             UsageLimits.sources(dir, down)

    assert [{:hub, %{"id" => same_id}}, {:hub, _}] =
             UsageLimits.targets(dir, %{down | "url" => url})

    assert same_id == same["id"]

    # One on its way is left out.
    assert [{:hub, _}, {:hub, _}] = UsageLimits.targets(dir, nil)
  end

  # A plain hub that answers as `answer.(conn)` does, and tells the test what it was asked.
  defp answering(answer) do
    test = self()

    plug = fn conn, _ ->
      send(test, {:asked, conn.request_path, Plug.Conn.get_req_header(conn, "authorization")})
      answer.(conn)
    end

    server =
      start_supervised!({Bandit, plug: {Answers, plug}, port: 0, ip: :loopback}, id: make_ref())

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    "http://127.0.0.1:#{port}"
  end

  defp error_of(dir, url, key \\ @key) do
    {:ok, hub} = Hubs.add(dir, %{"url" => url, "key" => key})
    source = Enum.find(UsageLimits.sources(dir), &(&1["id"] == hub["id"]))
    assert source["accounts"] == []
    refute source["error"] =~ key
    source["error"]
  end

  test "a hub that answers with an error, or with something else, says which", %{dir: dir} do
    bad_gateway = answering(&Plug.Conn.send_resp(&1, 502, "upstream said #{@key}"))
    assert error_of(dir, bad_gateway) == "The hub answered with HTTP 502."

    page = answering(&Plug.Conn.send_resp(&1, 200, "<html>#{@key}</html>"))
    assert error_of(dir, page) == "The hub sent an answer the MC cannot read."

    for body <- [~s({"files": "none"}), "[]", "3"] do
      other = answering(&Plug.Conn.send_resp(&1, 200, body))
      assert error_of(dir, other) == "The hub could not list accounts."
    end

    # An entry that is no account is passed over, not the end of the hub.
    odd = answering(&Plug.Conn.send_resp(&1, 200, ~s({"files": ["x", null, {"id": 1}]})))
    {:ok, hub} = Hubs.add(dir, %{"url" => odd, "key" => @key})
    source = Enum.find(UsageLimits.sources(dir), &(&1["id"] == hub["id"]))
    assert %{"accounts" => []} = source
    refute Map.has_key?(source, "error")
  end

  test "a hub that does not answer in time, or at all, says so", %{dir: dir} do
    options = Application.get_env(:hal_c2, :cliproxyapi, [])
    Application.put_env(:hal_c2, :cliproxyapi, Keyword.put(options, :hub_timeout, 150))
    on_exit(fn -> Application.put_env(:hal_c2, :cliproxyapi, options) end)

    # Takes the connection and never answers.
    {:ok, silent} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(silent)
    assert error_of(dir, "http://127.0.0.1:#{port}") == "The hub timed out."

    # The plugin's own proxy is named as itself.
    own = %{"url" => "http://127.0.0.1:#{port}", "key" => @key}
    assert [%{"error" => "CLIProxyAPI timed out."}] = UsageLimits.sources(dir, own)

    :gen_tcp.close(silent)
    assert error_of(dir, "http://127.0.0.1:#{port}") == "The hub refused the connection."
  end

  test "a redirect is reported, and the key does not follow it", %{url: url, dir: dir} do
    for status <- [301, 302, 303, 307, 308] do
      moved =
        answering(fn conn ->
          conn
          |> Plug.Conn.put_resp_header("location", url <> "/v0/management/auth-files")
          |> Plug.Conn.send_resp(status, "")
        end)

      assert error_of(dir, moved) ==
               "The hub answered with HTTP #{status}. Use the address it redirects to as its URL."

      assert_received {:asked, "/v0/management/auth-files", ["Bearer " <> @key]}
      # The place it points at is a hub that would have answered.
      refute_received {:hub, _, _}
    end
  end

  test "a key that would end the header line is refused, and never logged", %{dir: dir, url: url} do
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert error_of(dir, url, "one\r\nx-other: two") ==
                 "The hub's management key holds a line break or control character."

        # Bytes that are not Latin-1 are sent as they were saved.
        plain = answering(&Plug.Conn.send_resp(&1, 401, ""))
        assert error_of(dir, plain, "clé-ключ") =~ "HTTP 401"
        assert_received {:asked, _, ["Bearer clé-ключ"]}
      end)

    refute log =~ "x-other"
    refute log =~ "ключ"
  end

  test "a hub behind a private authority is refused until the machine trusts it", %{
    dir: dir,
    home: home
  } do
    authority = PrivateHttps.authority(home)

    ExUnit.CaptureLog.capture_log(fn ->
      port = PrivateHttps.serve(authority, "localhost", {Hub, self()})
      untrusted = error_of(dir, "https://localhost:#{port}")
      assert untrusted =~ "The hub's certificate is not trusted by this machine."

      assert untrusted =~
               "add that authority's certificate to this machine's trusted certificates"

      refute untrusted =~ ~r/skip|ignore|disable|insecure|anyway/i

      # Doing what it says is enough: the authority trusted, the hub is read.
      on_exit(fn -> :public_key.cacerts_clear() end)
      :ok = :public_key.cacerts_load(authority.ca_file)

      assert [%{"accounts" => [_, _]} = read] = UsageLimits.sources(dir)
      refute Map.has_key?(read, "error")

      other = PrivateHttps.serve(authority, "elsewhere.example", {Hub, self()})

      assert error_of(dir, "https://localhost:#{other}") ==
               "The hub's certificate is for another host name. Use the name it was issued for as its URL."
    end)
  end

  test "a hub served under a path is read there, beside others on its host", %{dir: dir} do
    url = answering(&Plug.Conn.send_resp(&1, 200, ~s({"files": []})))

    for {address, path} <- [
          {url <> "/cliproxy", "/cliproxy/v0/management/auth-files"},
          {url <> "/other/deep/", "/other/deep/v0/management/auth-files"},
          {url, "/v0/management/auth-files"}
        ] do
      {:ok, hub} = Hubs.add(dir, %{"url" => address, "key" => @key})
      assert {:ok, []} = UsageLimits.read_accounts(hub, @key)
      assert_received {:asked, ^path, _}
    end

    hubs = Hubs.list(dir)
    assert length(Enum.uniq_by(hubs, & &1["id"])) == 3
    base = Hubs.id_for_url(url)
    assert Enum.map(hubs, & &1["id"]) == [base, base <> "-other-deep", base <> "-2"]

    # The same address again, however it is written, is the hub already there. The web
    # panel's, where the key is copied from, reads the accounts under the same path.
    for again <- ["/cliproxy/", "/cliproxy/management.html", "/cliproxy/management.html#/login"] do
      {:ok, hub} = Hubs.add(dir, %{"url" => url <> again, "key" => "next-key"})
      assert hub["id"] == base
      assert {:ok, []} = UsageLimits.read_accounts(hub, "next-key")
      assert_received {:asked, "/cliproxy/v0/management/auth-files", ["Bearer next-key"]}
    end

    assert length(Hubs.list(dir)) == 3
    assert key(dir, base) == "next-key"
    assert key(dir, base <> "-2") == @key
  end

  test "addresses reach the same proxy by scheme, host, port and path" do
    assert UsageLimits.same_proxy?("http://127.0.0.1:8317", "http://localhost:8317/")
    assert UsageLimits.same_proxy?("http://[::1]:8317", "http://127.0.0.1:8317")

    assert UsageLimits.same_proxy?(
             "https://Hub.example/cliproxy/",
             "https://hub.example:443/cliproxy"
           )

    # The address of its web panel.
    for panel <- ["/management.html", "/management.html/", "/management.html#/login"] do
      assert UsageLimits.same_proxy?("https://hub.example" <> panel, "https://hub.example")

      assert UsageLimits.same_proxy?(
               "https://hub.example/cliproxy" <> panel,
               "https://hub.example/cliproxy"
             )
    end

    refute UsageLimits.same_proxy?(
             "https://hub.example/my-management.html",
             "https://hub.example"
           )

    refute UsageLimits.same_proxy?("https://hub.example", "https://hub.example/cliproxy")
    refute UsageLimits.same_proxy?("http://127.0.0.1:8317", "http://127.0.0.1:8318")
    refute UsageLimits.same_proxy?("http://hub.example", "https://hub.example")
    refute UsageLimits.same_proxy?("not a url", "not a url")
  end

  test "request ids match earlier installs, so every environment redeems one attempt" do
    assert UsageLimits.redeem_request_id("acct-1", "credit-1") ==
             "2472b232-eb38-5124-a485-dc9b3151e444"
  end

  test "hubs configured in core settings are adopted, key and all", %{
    url: url,
    dir: dir,
    home: home
  } do
    Application.put_env(:hal_c2, :home, home)
    start_supervised!(HalC2.Settings)

    sealed =
      Path.join([
        home,
        "secrets",
        "usage-limit-source-#{Base.url_encode64("hub-old", padding: false)}.bin"
      ])

    File.mkdir_p!(Path.dirname(sealed))
    File.write!(sealed, @key)

    # The bundled upgrade migration landed them in the plugin's settings.
    legacy = %{
      "hub-old" => %{
        "kind" => "cliproxy",
        "label" => "Old hub",
        "url" => url,
        "managementKey" => "••" <> "••••",
        "enabled" => false
      },
      "other-kind" => %{"kind" => "something-else", "url" => url}
    }

    # As the bundled migration left it: in the plugin's own settings.
    HalC2.Settings.update(fn settings ->
      Map.put(settings, "plugins", %{
        "cliproxyapi" => %{"settings" => %{"legacyHubs" => legacy}}
      })
    end)

    assert Hubs.migrate_legacy(dir, %{"legacyHubs" => legacy}) == :ok

    assert [%{"id" => "hub-old", "label" => "Old hub", "url" => ^url, "enabled" => false}] =
             Hubs.list(dir)

    assert key(dir, "hub-old") == @key
    refute Map.has_key?(HalC2.Settings.settings(), "usageLimitSources")
    refute File.exists?(sealed)

    # Adopted, the landing place does not stay in settings pushed to clients.
    refute get_in(HalC2.Settings.settings(), [
             "plugins",
             "cliproxyapi",
             "settings",
             "legacyHubs"
           ])

    # A second run with a ledger of its own adopts nothing.
    HalC2.Settings.update(
      &Map.put(&1, "usageLimitSources", %{"hub-new" => %{"kind" => "cliproxy", "url" => url}})
    )

    assert Hubs.migrate_legacy(dir) == :ok
    assert [%{"id" => "hub-old"}] = Hubs.list(dir)

    # A copy installed by hand gets no bundled migration: the core key is
    # adopted straight from settings, a plain key as written, and dropped.
    by_hand = Path.join(home, "by-hand")
    File.mkdir_p!(by_hand)

    HalC2.Settings.update(fn settings ->
      Map.put(settings, "usageLimitSources", %{
        "hub-hand" => %{"kind" => "cliproxy", "url" => url, "managementKey" => "plain-key"}
      })
    end)

    assert Hubs.migrate_legacy(by_hand) == :ok
    assert [%{"id" => "hub-hand", "url" => ^url}] = Hubs.list(by_hand)
    assert key(by_hand, "hub-hand") == "plain-key"
    refute Map.has_key?(HalC2.Settings.settings(), "usageLimitSources")
  end

  test "re-adding a migrated hub's address updates it under its own id", %{
    url: url,
    dir: dir,
    home: home
  } do
    Application.put_env(:hal_c2, :home, home)
    start_supervised!(HalC2.Settings)

    legacy = %{
      "hub-old" => %{"kind" => "cliproxy", "label" => "Old hub", "url" => url}
    }

    assert Hubs.migrate_legacy(dir, %{"legacyHubs" => legacy}) == :ok
    assert [%{"id" => "hub-old"}] = Hubs.list(dir)

    # The id made from the URL would be another one; the address is what
    # makes it the same hub, so it stays one hub with the new key.
    assert {:ok, hub} = Hubs.add(dir, %{"url" => url, "key" => "next-key"})
    assert hub["id"] == "hub-old"
    assert [%{"id" => "hub-old", "url" => ^url}] = Hubs.list(dir)
    assert key(dir, "hub-old") == "next-key"

    # A new address still gets an id made from it.
    assert {:ok, other} = Hubs.add(dir, %{"url" => "http://hub.invalid", "key" => @key})
    assert other["id"] == "cliproxy-hub.invalid"
    assert length(Hubs.list(dir)) == 2
  end

  # Settings that grant the plugin its permission and set up "Work" to read from, with a
  # fake `op` whose vault holds the hub's key.
  defp secrets(home) do
    Application.put_env(:hal_c2, :home, home)
    op = FakeOp.install(Path.join(home, "op"))
    FakeOp.hold(op, @reference["reference"], @key)
    start_supervised!(HalC2.Settings)
    start_supervised!(HalC2.SecretResolver)

    HalC2.Settings.update(
      &Map.merge(&1, %{
        "plugins" => %{"cliproxyapi" => %{"granted" => ["providers:configure"]}},
        "secretProviders" => %{
          "work" => %{
            "kind" => "one_password",
            "label" => "Work",
            "config" => %{"account" => "team.1password.com"}
          }
        }
      })
    )

    op
  end

  defp stored_references,
    do: get_in(HalC2.Settings.settings(), ["plugins", "cliproxyapi", "secretReferences"])

  test "a hub's key can be a secret reference, kept as written and read each time", %{
    url: url,
    dir: dir,
    home: home
  } do
    op = secrets(home)
    {:ok, %{"id" => id} = kept} = Hubs.add(dir, %{"url" => url, "key" => "a-key-kept-here"})
    assert {:ok, %{"id" => ^id} = hub} = Hubs.add(dir, %{"url" => url, "key" => @reference})

    # The key kept here is gone; settings hold the reference, and nothing the value.
    refute File.exists?(key_path(dir, kept))
    assert stored_references() == %{hub["secret"] => @reference}
    HalC2.SecretResolver.await_idle()
    assert [%{"accounts" => [_ | _]} = source] = UsageLimits.sources(dir)
    refute Map.has_key?(source, "error")

    for path <- Path.wildcard(Path.join(home, "**/*.{json,key,sqlite}")),
        do: refute(File.read!(path) =~ @key, "#{path} holds the key")

    assert {:ok, %{"outcome" => "reset"}} = UsageLimits.consume_source(dir, id, "codex-a", "c1")

    # What the vault holds now counts once secrets are refreshed.
    FakeOp.hold(op, @reference["reference"], "rotated")
    HalC2.SecretResolver.reload()
    assert [%{"error" => "The hub answered with HTTP 401." <> _}] = UsageLimits.sources(dir)

    # A key typed in takes the reference's place, and removing a hub drops either.
    {:ok, _} = Hubs.add(dir, %{"url" => url, "key" => @key})
    assert stored_references() == %{}
    assert [%{"accounts" => [_ | _]}] = UsageLimits.sources(dir)
    {:ok, _} = Hubs.add(dir, %{"url" => url, "key" => @reference})
    assert :ok = Hubs.remove(dir, id)
    assert stored_references() == %{}
    assert Hubs.list(dir) == []
  end

  test "a hub whose reference cannot be read is not asked with an empty key", %{
    dir: dir,
    home: home
  } do
    op = secrets(home)
    url = answering(&Plug.Conn.send_resp(&1, 200, "{}"))

    File.mkdir_p!(op)
    {_, 0} = System.cmd("mkfifo", [Path.join(op, "gate")])
    {:ok, %{"id" => id}} = Hubs.add(dir, %{"url" => url, "key" => @reference})
    assert [%{"accounts" => [], "error" => error}] = UsageLimits.sources(dir)
    assert error == ~s(Still reading the credential from the secret provider "Work".)

    FakeOp.lock(op)
    # From outside the VM: opening the pipe here would hold the file server `op` starts with.
    {_, 0} = System.cmd("timeout", ["30", "sh", "-c", ~s(echo go > "$0"), Path.join(op, "gate")])
    HalC2.SecretResolver.await_idle()
    File.rm!(Path.join(op, "gate"))

    unread =
      ~s(Could not read the credential from the secret provider "Work". ) <>
        "Unlock or fix it in Settings, then try again."

    assert [%{"id" => ^id, "error" => ^unread}] = UsageLimits.sources(dir)
    assert UsageLimits.consume_source(dir, id, "codex-a", "c1") == {:error, unread}

    # A value of only spaces is no key either.
    File.rm!(Path.join(op, "locked"))
    FakeOp.hold(op, @reference["reference"], "  ")
    HalC2.SecretResolver.reload()
    assert [%{"error" => "The hub's management key is empty" <> _}] = UsageLimits.sources(dir)

    # Removing the secret provider leaves the hub, saying why it has no key.
    HalC2.Settings.update(&Map.put(&1, "secretProviders", %{}))
    assert stored_references() == %{}
    assert [%{"id" => ^id, "error" => error}] = UsageLimits.sources(dir)
    assert error =~ "was removed"
    refute_received {:asked, _, _}
  end

  test "a reference whose provider is removed as it is saved is refused", %{
    url: url,
    dir: dir,
    home: home
  } do
    secrets(home)
    {:ok, hub} = Hubs.add(dir, %{"url" => url, "key" => @key})
    providers = HalC2.Settings.settings()["secretProviders"]

    # The removal is under way, not yet to be seen in the settings, when the add asks.
    {test, settings} = {self(), Process.whereis(HalC2.Settings)}
    :erlang.trace(settings, true, [:receive])

    removal =
      Task.async(fn ->
        HalC2.Settings.update(fn held ->
          send(test, :removing)

          receive do
            :go_on -> Map.put(held, "secretProviders", %{})
          after
            10_000 -> held
          end
        end)
      end)

    assert_receive :removing, 5_000
    assert_receive {:trace, ^settings, :receive, {:"$gen_call", _, {:update, _}}}
    add = Task.async(fn -> Hubs.add(dir, %{"url" => url, "key" => @reference}) end)
    assert_receive {:trace, ^settings, :receive, {:"$gen_call", _, {:update, _}}}, 5_000
    :erlang.trace(settings, false, [:receive])
    send(settings, :go_on)

    assert {:ok, _} = Task.await(removal)
    assert {:error, message} = Task.await(add)

    assert message ==
             ~s(No secret provider "work" is set up to read "#{@reference["reference"]}" from.)

    assert Hubs.list(dir) == [hub]
    assert key(dir, hub["id"]) == @key

    # One set up later under the same id is read for nobody.
    {:ok, _} = HalC2.Settings.update(&Map.put(&1, "secretProviders", providers))
    assert stored_references() in [nil, %{}]
  end

  test "a refused reference leaves the hub as it was", %{url: url, dir: dir, home: home} do
    secrets(home)
    {:ok, hub} = Hubs.add(dir, %{"url" => url, "key" => @key, "label" => "Team"})

    # One to the same missing provider that is held already makes the new one no better.
    held = %{"left" => %{@reference | "provider" => "gone"}}
    HalC2.Settings.update(&put_in(&1, ["plugins", "cliproxyapi", "secretReferences"], held))

    for {reference, reason} <- [
          {%{@reference | "provider" => "gone"}, "No secret provider"},
          {%{@reference | "reference" => "hub key"}, "Use a 1Password reference"},
          {%{"reference" => "op://vault/hub/key"}, "Not a secret reference"}
        ] do
      assert {:error, message} = Hubs.add(dir, %{"url" => url, "key" => reference})
      assert message =~ reason
    end

    assert Hubs.list(dir) == [hub]
    assert key(dir, hub["id"]) == @key
    assert stored_references() in [nil, %{}]

    # Nor is one kept for a plugin without the permission.
    HalC2.Settings.update(&put_in(&1, ["plugins", "cliproxyapi", "granted"], []))
    assert {:error, message} = Hubs.add(dir, %{"url" => url, "key" => @reference})
    assert message =~ "was not granted"
  end

  test "a ledger that cannot be read is not written over", %{url: url, dir: dir} do
    {:ok, hub} = Hubs.add(dir, %{"url" => url, "key" => @key})
    ledger = Path.join(dir, "hubs.json")
    whole = File.read!(ledger)

    for broken <- [binary_part(whole, 0, 20), "{}"] do
      File.write!(ledger, broken)

      assert {:error, "Could not read " <> _} =
               Hubs.add(dir, %{"url" => "https://hub.example", "key" => "typed-in"})

      assert {:error, "Could not read " <> _} = Hubs.remove(dir, hub["id"])
      assert :ok = Hubs.forget_unnamed(dir)
      assert File.read!(ledger) == broken
    end

    File.write!(ledger, whole)
    assert Hubs.list(dir) == [hub]
    assert key(dir, hub["id"]) == @key
  end

  test "a key file written by hand may end in a line break", %{url: url, dir: dir} do
    {:ok, hub} = Hubs.add(dir, %{"url" => url, "key" => @key})
    File.write!(key_path(dir, hub), @key <> "\r\n")
    assert [%{"accounts" => [_, _]} = source] = UsageLimits.sources(dir)
    refute Map.has_key?(source, "error")
  end

  # A second secret in the vault.
  @other_reference %{"provider" => "work", "reference" => "op://vault/other/key"}

  test "a key is only ever read for the address it was saved with", %{dir: dir, home: home} do
    op = secrets(home)
    FakeOp.hold(op, @other_reference["reference"], "other-key")

    for {old_key, new_key, read} <- [
          {"kept-here", "typed-in", "typed-in"},
          {"kept-here", @other_reference, "other-key"},
          {@reference, @other_reference, "other-key"},
          {@reference, "typed-in", "typed-in"}
        ] do
      {:ok, %{"id" => id}} = Hubs.add(dir, %{"url" => "http://hub.example", "key" => old_key})
      # What a reading that began before the change goes on with.
      old = Hubs.get(dir, id)

      # The hub at another address, then another hub that gets the id of a removed one.
      for {url, before} <- [
            {"https://hub.example", fn -> :ok end},
            {"https://hub.example/other", fn -> :ok = Hubs.remove(dir, id) end}
          ] do
        before.()
        assert {:ok, %{"id" => ^id}} = Hubs.add(dir, %{"url" => url, "key" => new_key})
        HalC2.SecretResolver.await_idle()
        assert {:error, _} = Hubs.read_key(dir, old)
        assert %{"url" => ^url} = now = Hubs.get(dir, id)
        assert Hubs.read_key(dir, now) == {:ok, read}
      end

      :ok = Hubs.remove(dir, id)
    end
  end

  test "a hub whose change could not be saved is as it was, and its key still works", %{
    dir: dir,
    home: home
  } do
    op = secrets(home)
    FakeOp.hold(op, @other_reference["reference"], "other-key")
    url = answering(&Plug.Conn.send_resp(&1, 200, ~s({"files": []})))

    for key <- [@key, @reference] do
      {:ok, %{"id" => id} = hub} = Hubs.add(dir, %{"url" => url, "key" => key})
      references = stored_references() || %{}
      HalC2.SecretResolver.await_idle()

      # A folder where the ledger is written first: no save can succeed.
      File.mkdir_p!(Path.join(dir, "hubs.json.tmp/full"))

      for new_key <- ["typed-in", @other_reference] do
        input = %{"url" => url <> "/", "key" => new_key, "label" => "New"}
        assert {:error, "Could not write " <> _} = Hubs.add(dir, input)
      end

      assert {:error, "Could not write " <> _} = Hubs.set_enabled(dir, id, false)
      assert {:error, "Could not write " <> _} = Hubs.remove(dir, id)

      assert Hubs.list(dir) == [hub]
      assert stored_references() == references
      HalC2.SecretResolver.await_idle()
      assert [%{"accounts" => []} = source] = UsageLimits.sources(dir)
      refute Map.has_key?(source, "error")
      assert {:error, _} = UsageLimits.consume_source(dir, id, "codex-a", "c1")

      for _ <- 1..2,
          do: assert_received({:asked, "/v0/management/auth-files", ["Bearer " <> @key]})

      refute_received {:asked, _, _}

      File.rm_rf!(Path.join(dir, "hubs.json.tmp"))
      assert :ok = Hubs.remove(dir, id)
    end
  end

  test "a reference that could not be dropped goes at the next change", %{dir: dir, home: home} do
    secrets(home)

    grant =
      &HalC2.Settings.update(fn s -> put_in(s, ["plugins", "cliproxyapi", "granted"], &1) end)

    add = &Hubs.add(dir, %{"url" => "https://#{&1}.example", "key" => &2})

    {:ok, %{"id" => removed}} = add.("removed", @reference)
    {:ok, _} = add.("typed", @reference)
    assert map_size(stored_references()) == 2

    # Refused for a while, the plugin still removes a hub and takes a typed key.
    grant.([])
    assert :ok = Hubs.remove(dir, removed)
    assert {:ok, _} = add.("typed", "typed-in")
    assert map_size(stored_references()) == 2

    grant.(["providers:configure"])
    {:ok, kept} = add.("kept", @reference)
    assert stored_references() == %{kept["secret"] => @reference}
  end

  test "an old key that cannot be deleted is named in the log until it goes", %{
    url: url,
    dir: dir
  } do
    {:ok, hub} = Hubs.add(dir, %{"url" => url, "key" => @key})
    path = key_path(dir, hub)
    # A folder in the key's place: deleting it as a file fails for every user.
    File.rm!(path)
    File.mkdir!(path)

    # The change itself is made.
    log = ExUnit.CaptureLog.capture_log(fn -> assert :ok = Hubs.remove(dir, hub["id"]) end)
    assert Hubs.list(dir) == []
    assert log =~ "old management key could not be deleted from #{path}"

    assert ExUnit.CaptureLog.capture_log(fn -> Hubs.forget_unnamed(dir) end) =~ path

    File.rmdir!(path)
    File.write!(path, @key)
    refute ExUnit.CaptureLog.capture_log(fn -> Hubs.forget_unnamed(dir) end) =~ path
    refute File.exists?(path)
  end

  # A hub's key as Limits reads it, or why it has none.
  defp key(dir, id) do
    {_, key} = Hubs.read_key(dir, Hubs.get(dir, id))
    key
  end

  defp key_path(dir, %{"keyFile" => name}),
    do: Path.join([dir, "hub-keys", Base.url_encode64(name, padding: false) <> ".key"])
end
