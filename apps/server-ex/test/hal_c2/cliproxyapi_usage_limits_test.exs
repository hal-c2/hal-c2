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

  alias HalC2Plugins.CliProxyApi.{Hubs, UsageLimits}

  @moduletag :tmp_dir
  @key "hub-" <> "key"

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

    # Disabled and other providers' accounts are left out.
    assert [codex, claude] = snapshot["accounts"]

    assert %{
             "id" => "codex-a",
             "driver" => "codex",
             "email" => "a@example.com",
             "plan" => "ChatGPT Pro 200 Subscription"
           } = codex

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
    File.rm!(key_path(dir, no_key["id"]))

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
    assert wrong["error"] == "The hub could not list accounts."

    bad = Enum.find(sources, &(&1["id"] == "cliproxy-not-a-url"))
    assert bad["label"] == "cliproxy-not-a-url"
    assert bad["error"] == "The hub could not list accounts."
  end

  test "the management key lives beside the ledger, never in it", %{url: url, dir: dir} do
    assert {:error, _} = Hubs.add(dir, %{"url" => "  ", "key" => @key})
    assert {:error, _} = Hubs.add(dir, %{"url" => url, "key" => "  "})

    {:ok, hub} = Hubs.add(dir, %{"url" => url, "key" => @key})
    path = key_path(dir, hub["id"])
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
    assert Hubs.key(dir, hub["id"]) == @key

    # A new key replaces it; removal forgets it.
    {:ok, _} = Hubs.add(dir, %{"url" => url, "key" => "next-key"})
    assert Hubs.key(dir, hub["id"]) == "next-key"
    Hubs.remove(dir, hub["id"])
    refute File.exists?(path)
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

  test "addresses reach the same proxy by scheme, host and port" do
    assert UsageLimits.same_proxy?("http://127.0.0.1:8317", "http://localhost:8317/")
    assert UsageLimits.same_proxy?("http://[::1]:8317", "http://127.0.0.1:8317")
    assert UsageLimits.same_proxy?("https://Hub.example", "https://hub.example:443/cliproxy")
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

    assert Hubs.key(dir, "hub-old") == @key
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
    assert Hubs.key(by_hand, "hub-hand") == "plain-key"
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
    assert Hubs.key(dir, "hub-old") == "next-key"

    # A new address still gets an id made from it.
    assert {:ok, other} = Hubs.add(dir, %{"url" => "http://hub.invalid", "key" => @key})
    assert other["id"] == "cliproxy-hub.invalid"
    assert length(Hubs.list(dir)) == 2
  end

  defp key_path(dir, id),
    do: Path.join([dir, "hub-keys", Base.url_encode64(id, padding: false) <> ".key"])
end
