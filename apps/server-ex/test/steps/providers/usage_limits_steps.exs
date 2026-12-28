defmodule HalC2.Steps.Providers.UsageLimits.Hub do
  @moduledoc false
  # A CLIProxyAPI hub: its management API, and the upstream answers to its `api-call`
  # relays. It tells the scenario (`test`) about every request, and keeps whether a
  # credit was redeemed, whether it answers with a usage payload the MC chokes on, and
  # the `keys` of the hubs served under a path of their own, by that path, in `state`.
  @behaviour Plug

  import Plug.Conn

  def init(opts), do: opts

  def call(conn, %{test: test, state: state}) do
    [under, path] = String.split(conn.request_path, ~r"(?=/v0/)", parts: 2)
    key = Agent.get(state, &get_in(&1, [:keys, under])) || "hub-key"

    if get_req_header(conn, "authorization") != ["Bearer " <> key] do
      send_resp(conn, 401, "")
    else
      {:ok, body, conn} = read_body(conn)
      request = if body == "", do: nil, else: JSON.decode!(body)
      send(test, {:hub, conn.request_path, request})
      route(conn, path, request, Agent.get(state, & &1), state)
    end
  end

  defp route(conn, "/v0/management/auth-files", _, %{unlisted: true}, _),
    do: json(conn, %{"files" => nil})

  defp route(conn, "/v0/management/auth-files", _, %{files: files}, _),
    do: json(conn, %{"files" => files})

  defp route(conn, "/v0/management/auth-files", _, _, _) do
    json(conn, %{
      "files" => [
        %{
          "id" => "codex-a",
          "auth_index" => "0",
          "provider" => "codex",
          "email" => "a@example.com",
          "id_token" => %{"chatgpt_account_id" => "acct-1", "chatgpt_plan_type" => "pro"}
        },
        %{
          "id" => "claude-b",
          "auth_index" => "1",
          "provider" => "claude",
          "email" => "b@example.com"
        }
      ]
    })
  end

  defp route(conn, "/v0/management/reset-quota", _, %{cooldown_fails: true}, _),
    do: send_resp(conn, 500, "")

  defp route(conn, "/v0/management/reset-quota", _, _, _), do: json(conn, %{})

  defp route(conn, "/v0/management/api-call", %{"url" => url}, hub, state) do
    case upstream(url, hub, state) do
      :fail ->
        json(conn, %{"status_code" => 500, "body" => ""})

      {:fail, message} ->
        json(conn, %{"status_code" => 500, "body" => message, "error" => message})

      body ->
        json(conn, %{"status_code" => 200, "body" => JSON.encode!(body)})
    end
  end

  defp upstream("https://chatgpt.com/backend-api/wham/usage", %{leak: true}, _),
    do: {:fail, "token sk-secret-123 rejected"}

  defp upstream("https://chatgpt.com/backend-api/wham/usage", %{crash: true}, _),
    do: %{"plan_type" => "pro", "rate_limit" => "garbled"}

  defp upstream("https://chatgpt.com/backend-api/wham/usage", %{no_plan: true}, _) do
    %{
      "rate_limit" => %{
        "primary_window" => %{
          "used_percent" => 30,
          "reset_at" => 1_790_000_000,
          "limit_window_seconds" => nil
        }
      }
    }
  end

  # `spent_until` (epoch seconds) has every Codex account out until then.
  defp upstream("https://chatgpt.com/backend-api/wham/usage", hub, _) do
    used = if hub[:spent_until], do: 100, else: hub[:used] || 20

    %{
      "plan_type" => "pro",
      "rate_limit" => %{
        "primary_window" => %{
          "used_percent" => if(hub[:redeemed], do: 0, else: used),
          "reset_at" => hub[:spent_until] || 1_790_000_000,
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

  defp upstream(
         "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits",
         %{credits_fail: true},
         _
       ),
       do: :fail

  defp upstream("https://chatgpt.com/backend-api/wham/rate-limit-reset-credits", hub, _) do
    credit =
      &%{"id" => &1, "status" => &2, "reset_type" => "codex_rate_limits", "expires_at" => &3}

    %{
      "credits" => [
        credit.(
          "c1",
          if(hub[:redeemed], do: "redeemed", else: "available"),
          "2099-01-01T00:00:00Z"
        ),
        credit.("c2", "available", "2099-01-02T00:00:00Z")
      ]
    }
  end

  defp upstream("https://chatgpt.com/backend-api/wham/rate-limit-reset-credits/consume", _, state) do
    code = Agent.get(state, & &1[:answer]) || "reset"
    if code == "reset", do: Agent.update(state, &Map.put(&1, :redeemed, true))
    %{"code" => code}
  end

  defp upstream("https://api.anthropic.com/api/oauth/usage", hub, _) do
    scoped =
      if hub[:scoped],
        do: [
          %{
            "kind" => "weekly_scoped",
            "percent" => 70,
            "resets_at" => "2026-09-28T00:00:00Z",
            "scope" => %{"model" => %{"display_name" => "Sonnet"}}
          }
        ],
        else: []

    %{
      "five_hour" => %{"utilization" => 40, "resets_at" => "2026-09-24T15:00:00Z"},
      "seven_day" => %{"utilization" => 60, "resets_at" => nil},
      "limits" => scoped,
      "extra_usage" => hub[:extra_usage]
    }
  end

  defp json(conn, body),
    do: conn |> put_resp_content_type("application/json") |> send_resp(200, JSON.encode!(body))
end

defmodule HalC2.Steps.Providers.UsageLimits.Vendor do
  @moduledoc false
  # The usage endpoints of Grok, Cursor and OpenCode Go, answering the sign-in each
  # scenario stores ("vendor-token"). It tells the scenario (`test`) which paths were read.
  @behaviour Plug

  import Plug.Conn

  def init(opts), do: opts

  def call(conn, test) do
    send(test, {:vendor, conn.request_path})

    if get_req_header(conn, "authorization") != ["Bearer vendor-token"],
      do: send_resp(conn, 401, ""),
      else: route(conn, conn.method, conn.request_path)
  end

  defp route(conn, "GET", "/grok/billing-" <> unused) do
    period =
      case unused do
        "weekly-unused" ->
          %{"type" => "USAGE_PERIOD_TYPE_WEEKLY", "end" => "2026-10-05T00:00:00Z"}

        "monthly-" <> _ ->
          %{"type" => "USAGE_PERIOD_TYPE_MONTHLY", "end" => "2026-10-01T00:00:00Z"}

        _incomplete ->
          %{"type" => "USAGE_PERIOD_TYPE_MONTHLY"}
      end

    config = %{"currentPeriod" => period}

    config =
      if unused == "monthly-malformed",
        do: Map.put(config, "creditUsagePercent", "12.5"),
        else: config

    json(conn, %{"config" => config})
  end

  defp route(conn, "GET", "/grok/billing") do
    json(conn, %{
      "config" => %{
        "creditUsagePercent" => 35,
        "currentPeriod" => %{
          "type" => "USAGE_PERIOD_TYPE_MONTHLY",
          "end" => "2026-10-01T00:00:00Z"
        }
      }
    })
  end

  defp route(conn, "POST", "/aiserver.v1.DashboardService/GetCurrentPeriodUsage") do
    if get_req_header(conn, "connect-protocol-version") == ["1"],
      do:
        json(conn, %{
          "billingCycleEnd" => "1790000000000",
          "planUsage" => %{
            "totalPercentUsed" => 50,
            "autoPercentUsed" => 30,
            "apiPercentUsed" => 20
          }
        }),
      else: send_resp(conn, 400, "")
  end

  # A unified plan's one allowance, reported twice.
  defp route(conn, "POST", "/unified/aiserver.v1.DashboardService/GetCurrentPeriodUsage") do
    json(conn, %{
      "billingCycleEnd" => "1790000000000",
      "planUsage" => %{"totalPercentUsed" => 1.77, "autoPercentUsed" => 1.77}
    })
  end

  defp route(conn, "GET", "/opencode/usage") do
    window = &%{"percent" => &1, "resetsAt" => &2}

    json(conn, %{
      "usage" => %{
        "rolling" => window.(10, "2026-09-26T05:00:00Z"),
        "weekly" => window.(25, "2026-10-01T00:00:00Z"),
        "monthly" => window.(40, "2026-10-15T00:00:00Z")
      }
    })
  end

  defp route(conn, _, _), do: send_resp(conn, 404, "")

  defp json(conn, body) do
    conn |> put_resp_content_type("application/json") |> send_resp(200, JSON.encode!(body))
  end
end

defmodule HalC2.Steps.Providers.UsageLimits do
  @moduledoc """
  Steps for features/providers/usage-limits.feature: Codex and Claude subscription
  windows read by `HalC2.ProviderUsageLimits` from the fake CLIs, and CLIProxyAPI hubs
  read by the CLIProxyAPI plugin (`HalC2.Steps.HubSetup`) from a fake hub served in
  the scenario.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  # The CLIProxyAPI plugin's own modules, compiled when it loads.
  @compile {:no_warn_undefined,
            for(
              m <- [Hubs, Instances, UsageLimits],
              do: Module.concat(HalC2Plugins.CliProxyApi, m)
            )}

  alias HalC2.Steps.HubSetup
  alias HalC2.Steps.Providers.UsageLimits.{Hub, Vendor}
  alias HalC2.Test.FakeClaudeCredits
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  # Who the scenarios about one email in several workspaces are signed in as.
  @shared_email "same@example.com"

  # --- setup -----------------------------------------------------------------------

  step "a connected environment with Codex and Claude signed in with subscriptions", context do
    context = World.fake_providers(context)
    System.put_env("FAKE_CODEX_CONSUME_LOG", consumed(context))
    Mc.ensure(HalC2.BackgroundPolicy)
    # Connected before any thread's stream messages reach this process.
    World.put_client(context, World.client(context))
  end

  # The usage-limit service starts lazily, so "the MC starts" can come first.
  step "Codex and Claude report their session and weekly windows", context do
    context = limits(context)
    # One read each, the boot probe: nobody asked for it.
    assert checks(context) == %{codex: 1, claude: 1}

    Enum.reduce(["codex", "claudeAgent"], context, fn instance, context ->
      {limits, context} = usage_limits(context, instance)
      kinds = for w <- limits["windows"], do: w["kind"]
      assert "session" in kinds and "weekly" in kinds, "#{instance}: #{inspect(kinds)}"
      context
    end)
  end

  # --- turns -----------------------------------------------------------------------

  step "Codex reports a new rate-limit reading", context do
    context = limits(context)
    {limits, context} = usage_limits(context, "codex")
    assert %{"usedPercent" => 42} = window(limits, "primary")
    # The user's follow-up steers the running turn, and Codex answers it with a reading.
    context = World.post_message(context, "Codex work", "rate limit", %{"dispatchMode" => nil})
    World.await_runs(context, "Codex work", ["completed"])
    # The runtime passed the update on before the turn completed.
    :sys.get_state(HalC2.ProviderUsageLimits)
    context
  end

  step "the session window shows the new reading without a new check", context do
    {limits, context} = usage_limits(context, "codex")
    assert %{"usedPercent" => 77} = window(limits, "primary")
    assert checks(context).codex == 1
    context
  end

  # --- probes ----------------------------------------------------------------------

  step "Codex reported its windows a minute ago", context do
    context = limits(context)
    {last, context} = usage_limits(context, "codex")
    assert [_, _] = last["windows"]
    Map.put(context, :last_limits, last)
  end

  step ~r/^Codex reported the limits of "(?<workspace>[^"]+)" a minute ago$/,
       %{args: [workspace]} = context do
    World.put_env("CODEX_HOME", Path.join(context.fakes.dir, "codex-login"))
    World.put_env("FAKE_CODEX_WORKSPACE", "ws-" <> workspace)
    sign_in_to(context, workspace)
    context = limits(context)
    {last, context} = usage_limits(context, "codex")
    assert [_, _] = last["windows"]
    Map.put(context, :last_limits, last)
  end

  step "the login has since switched to {string}", %{args: [workspace]} = context do
    sign_in_to(context, workspace)
  end

  step "the limits of {string} are not shown for {string}", context do
    {limits, context} = usage_limits(context, "codex")
    assert %{"windows" => [], "unavailable" => %{"reason" => "probeFailed"}} = limits
    refute Map.has_key?(limits, "resetCredits")
    context
  end

  step "the next check of Codex fails", context do
    ran = Path.join(context.fakes.dir, "failed-check")

    World.put_app_env(:codex_command, [
      script(context, "codex-fails", "echo x >> #{ran}; exit 1")
    ])

    {_, context} = World.call!(context, "server.refreshProviders", %{"instanceId" => "codex"})
    assert File.exists?(ran)
    context
  end

  step "the windows from a minute ago are still shown", context do
    {limits, context} = usage_limits(context, "codex")
    assert limits == context.last_limits
    context
  end

  step "Codex is signed in to an Enterprise workspace that reports only its allowance, 99% left",
       context do
    context = World.fake_providers(context)
    World.put_env("FAKE_CODEX_PLAN", "enterprise")
    World.put_env("FAKE_CODEX_INDIVIDUAL_LIMIT", "99")
    # "the MC checks limits" checks the instance under test.
    Map.put(context, :vendor_instance, "codex")
  end

  step "Codex reports a monthly credit limit 1% used, with the reset Codex gave", context do
    {limits, context} = usage_limits(context, "codex")
    refute Map.has_key?(limits, "unavailable")

    assert [
             %{
               "id" => "individual",
               "kind" => "monthly",
               "label" => "Monthly credit limit",
               "usedPercent" => used,
               "resetsAt" => "2026-10-14T17:46:40.000Z"
             }
           ] = limits["windows"]

    assert used == 1.0
    context
  end

  step "a seat-based Codex workspace gives its members a monthly credit cap of zero", context do
    context = World.fake_providers(context)
    path = Path.join(context.mc.home, "codex-limits.json")
    World.put_env("FAKE_CODEX_LIMITS_FILE", path)
    resets_at = System.system_time(:second) + 7200
    cap = %{"individualLimit" => %{"remainingPercent" => 0, "resetsAt" => resets_at}}
    Map.put(context, :codex_limits, {path, Map.put(cap, "limitId", "codex")})
  end

  step "the session and weekly limits have room left",
       %{codex_limits: {path, reading}} = context do
    window = fn used, minutes ->
      resets_at = System.system_time(:second) + 60 * minutes
      %{"usedPercent" => used, "windowDurationMins" => minutes, "resetsAt" => resets_at}
    end

    plan = %{"primary" => window.(30, 300), "secondary" => window.(14, 10_080)}
    write_json(path, Map.merge(reading, plan))
    context
  end

  step("the usage limits are read", context, do: limits(context))

  step "Codex is not out of usage", context do
    {limits, context} = usage_limits(context, "codex")

    assert %{"individual" => 100, "primary" => 30, "secondary" => 14} ==
             Map.new(limits["windows"], &{&1["id"], trunc(&1["usedPercent"])})

    codex = %{"instanceId" => "codex", "model" => "gpt-5.5"}
    assert HalC2.ProviderUsageLimits.Spent.until(codex) == nil
    context
  end

  # A check stamps its readings when it starts and runs inside the usage-limit service, so
  # a live reading the service receives while the check is out waits for it and lands
  # after it. The check is asked for first and the reading cast from this same process,
  # so the service sees them in that order.
  step "Claude's limits were read live at 10:05", context do
    context = limits(context)
    check = :gen_server.send_request(HalC2.ProviderUsageLimits, {:refresh, ["claudeAgent"]})

    HalC2.ProviderUsageLimits.claude_event("claudeAgent", %{
      "rateLimitType" => "five_hour",
      "utilization" => 0.77,
      "resetsAt" => 1_790_000_000
    })

    Map.put(context, :claude_check, check)
  end

  step "a check that Claude started at 10:00 returns its limits", context do
    assert {:reply, :ok} = :gen_server.wait_response(context.claude_check, 60_000)
    context
  end

  step "the limits read at 10:05 are still shown", context do
    :sys.get_state(HalC2.ProviderUsageLimits)
    {limits, context} = usage_limits(context, "claudeAgent")
    assert %{"usedPercent" => used} = window(limits, "five_hour")
    assert used == 77.0
    context
  end

  step "a reading of 10:05 or later replaces them", context do
    HalC2.ProviderUsageLimits.claude_event("claudeAgent", %{
      "rateLimitType" => "five_hour",
      "utilization" => 0.9,
      "resetsAt" => 1_790_000_000
    })

    :sys.get_state(HalC2.ProviderUsageLimits)
    {limits, context} = usage_limits(context, "claudeAgent")
    assert window(limits, "five_hour")["usedPercent"] == 90.0

    # A check started after the live reading replaces it too.
    :ok = HalC2.ProviderUsageLimits.refresh(["claudeAgent"])
    {limits, context} = usage_limits(context, "claudeAgent")
    assert window(limits, "five_hour")["usedPercent"] == 30
    context
  end

  step "Codex is signed in with an API key", context do
    System.put_env("FAKE_CODEX_ACCOUNT", "apiKey")
    context
  end

  step "the MC checks Codex's limits", context do
    context = limits(context)
    {_, context} = World.call!(context, "server.refreshProviders", %{"instanceId" => "codex"})
    context
  end

  step "Codex's limits are reported as not supported for this account", context do
    {limits, context} = usage_limits(context, "codex")
    assert %{"windows" => [], "unavailable" => %{"reason" => "unsupported"}} = limits

    context
  end

  # The settings usage feature has no Background: this sets up the fake Codex itself.
  step "Codex is not signed in", context do
    context = World.fake_providers(context)
    System.put_env("FAKE_CODEX_ACCOUNT", "none")
    World.put_client(context, World.client(context))
  end

  step "the user views limits", context do
    context = limits(context)
    instance = context[:reset_instance] || "codex"
    {_, context} = World.call!(context, "server.refreshProviders", %{"instanceId" => instance})
    context
  end

  step "the Codex limit says to sign in with {string}", %{args: [command]} = context do
    {limits, context} = usage_limits(context, "codex")
    assert %{"reason" => "probeFailed", "message" => message} = limits["unavailable"]
    assert message =~ command
    context
  end

  step "it does not say {string}", %{args: [text]} = context do
    {limits, context} = usage_limits(context, "codex")
    refute limits["unavailable"]["message"] in [nil, text]
    context
  end

  step "the user refreshes the providers", context do
    context = context |> limits() |> Map.put(:checks_before, checks(context))
    drain_hub()
    {_, context} = World.call!(context, "server.refreshProviders", %{})
    context
  end

  step "Codex, Claude and the hub are checked again", context do
    assert checks(context) == %{
             codex: context.checks_before.codex + 1,
             claude: context.checks_before.claude + 1
           }

    assert_received {:hub, "/v0/management/auth-files", _}
    assert [%{"accounts" => [_, _]}] = HalC2.UsageLimitSources.current()
    context
  end

  # --- background checks -----------------------------------------------------------

  step "the background activity profile checks provider status every five minutes", context do
    World.merge_settings(%{"backgroundActivity" => %{"profile" => "balanced"}})
    assert HalC2.ProviderUsageLimits.interval() == :timer.minutes(5)
    context
  end

  step "a client in front shows provider status", context do
    context |> limits() |> report_activity(true)
  end

  step "no client in front shows provider status", context do
    context |> limits() |> report_activity(false)
  end

  step "the background check interval passes", context do
    World.run_periodic_checks()
    context
  end

  step "Codex and Claude are checked again", context do
    %{codex: codex, claude: claude} = context.checks_before
    assert checks(context) == %{codex: codex + 1, claude: claude + 1}
    context
  end

  step "Codex and Claude are not checked", context do
    assert checks(context) == context.checks_before
    context
  end

  # --- Codex sessions and account checks -------------------------------------------

  step "a Codex session reported its session limit 40% used", context do
    context = limits(context)
    context = World.launch_on(context, "Codex work", "codex", "session 40%")
    World.await_runs(context, "Codex work", ["completed"])
    assert session_used(context) == [40, 40]
    context
  end

  step "an account check since reads it 10% used", context do
    path = Path.join(context.fakes.dir, "limits.json")
    primary = %{"usedPercent" => 10, "windowDurationMins" => 300, "resetsAt" => 1_790_000_000}
    File.write!(path, JSON.encode!(%{"limitId" => "codex", "primary" => primary}))
    World.put_env("FAKE_CODEX_LIMITS_FILE", path)
    {_, context} = World.call!(context, "server.refreshProviders", %{"instanceId" => "codex"})
    assert session_used(context) == [10, 10]
    context
  end

  step "the session reports the same 40% again", context do
    session_reports(context, "session 40%")
  end

  step "Codex's session limit still reads 10% used on every client", context do
    assert session_used(context) == [10, 10]
    context
  end

  step "a session reading that changed replaces it", context do
    context = session_reports(context, "session 41%")
    assert session_used(context) == [41, 41]
    context
  end

  # The session's app-server sends the reading while it runs the message's turn.
  defp session_reports(context, text) do
    before = context |> World.stream("Codex work") |> HalC2.StreamState.list("run")
    context = World.post_message(context, "Codex work", text, %{})
    World.await_runs(context, "Codex work", List.duplicate("completed", length(before) + 1))
    # The runtime passed the reading on before the turn completed.
    :sys.get_state(HalC2.ProviderUsageLimits)
    context
  end

  # What two clients show of the session limit: the scenario's, and one that just connected.
  defp session_used(context) do
    for client <- [World.client(context), Mc.connect(context.mc)] do
      {providers, _} = World.provider_list(World.put_client(context, client))
      codex = Enum.find(providers, &(&1["instanceId"] == "codex"))
      window(codex["usageLimits"], "primary")["usedPercent"]
    end
  end

  # Codex sends no windows with the limit the request stops on, only an empty snapshot of
  # another allowance (upstream #27791), so the MC has to ask for them.
  step "the first request of a Codex session reports its limits", context do
    reset = DateTime.utc_now() |> DateTime.add(3, :hour) |> DateTime.truncate(:second)
    path = Path.join(context.fakes.dir, "limits.json")

    File.write!(
      path,
      JSON.encode!(%{
        "limitId" => "codex",
        "primary" => %{
          "usedPercent" => 100,
          "windowDurationMins" => 300,
          "resetsAt" => DateTime.to_unix(reset)
        },
        "secondary" => %{
          "usedPercent" => 60,
          "windowDurationMins" => 10_080,
          "resetsAt" => DateTime.to_unix(reset) + 86_400
        }
      })
    )

    World.put_env("FAKE_CODEX_LIMITS_FILE", path)
    Mc.ensure(HalC2.ProviderUsageLimits)

    context
    |> World.launch_on("Codex work", "codex", "unreported limit")
    |> Map.put(:session_reset, reset)
  end

  step "each limit shows when it resets", context do
    World.await_runs(context, "Codex work", ["failed"])

    World.await_thread(context, "Codex work", fn state ->
      HalC2.Projection.Shell.thread_shell(state)["usageLimitResetAt"]
    end)

    # The sidebar's row follows the stream a debounce later.
    :ok = HalC2.Streams.flush_shell(World.thread_id(context, "Codex work"))
    row = World.row(context, "Codex work")
    {:ok, at, _} = DateTime.from_iso8601(row["usageLimitResetAt"])
    assert DateTime.compare(at, context.session_reset) == :eq

    :sys.get_state(HalC2.ProviderUsageLimits)
    {limits, context} = usage_limits(context, "codex")
    assert [session, weekly] = for(w <- limits["windows"], do: w["resetsAt"])
    assert {:ok, ^at, _} = DateTime.from_iso8601(session)
    assert {:ok, week, _} = DateTime.from_iso8601(weekly)
    assert DateTime.diff(week, at) == 86_400
    context
  end

  step "the Codex app-server takes 6 seconds to answer a rate-limits request", context do
    context = limits(context)
    {before, context} = usage_limits(context, "codex")
    World.put_env("FAKE_CODEX_LIMITS_DELAY_MS", "6000")
    path = Path.join(context.fakes.dir, "limits.json")
    primary = %{"usedPercent" => 63, "windowDurationMins" => 300, "resetsAt" => 1_790_000_000}
    File.write!(path, JSON.encode!(%{"limitId" => "codex", "primary" => primary}))
    World.put_env("FAKE_CODEX_LIMITS_FILE", path)
    Map.put(context, :last_limits, before)
  end

  step "HAL-C2 refreshes Codex usage limits", context do
    started = System.monotonic_time(:millisecond)
    {_, context} = World.call!(context, "server.refreshProviders", %{"instanceId" => "codex"})
    Map.put(context, :refresh_ms, System.monotonic_time(:millisecond) - started)
  end

  step "HAL-C2 waits within the 20-second deadline and displays the returned Codex usage limits",
       context do
    assert context.refresh_ms in 6_000..20_000
    {limits, context} = usage_limits(context, "codex")
    refute Map.has_key?(limits, "unavailable")
    assert limits["checkedAt"] != context.last_limits["checkedAt"]
    assert %{"usedPercent" => 63} = window(limits, "primary")
    context
  end

  # The fake answers `account/read` with a ChatGPT login whatever its config says, as an
  # app-server does whose home was signed in before the instance was given its own endpoint.
  step "the Codex instance {string} routes to a custom endpoint and its home holds a ChatGPT login",
       %{args: [instance]} = context do
    trace = Path.join(context.fakes.dir, "#{instance}-trace")

    config = %{
      "model_provider" => "proxy",
      "model_providers" => %{"proxy" => %{"base_url" => "https://proxy.test/v1"}}
    }

    World.merge_settings(%{
      "providerInstances" => %{
        instance => %{
          "driver" => "codex",
          "enabled" => true,
          "environment" => [
            %{"name" => "FAKE_CODEX_CONFIG", "value" => JSON.encode!(config)},
            %{"name" => "FAKE_CODEX_TRACE", "value" => trace}
          ]
        }
      }
    })

    Map.put(context, :proxy_trace, trace)
  end

  step "the user opens Usage → Limits", context do
    context = limits(context)
    {_, context} = World.call!(context, "server.refreshProviders", %{})
    context
  end

  step "{string} shows no subscription limits", %{args: [instance]} = context do
    {limits, context} = usage_limits(context, instance)
    assert limits["windows"] == []
    refute Map.has_key?(limits, "resetCredits")
    # Its home's login was there to read, and its quota was not asked for.
    trace = File.read!(context.proxy_trace)
    assert trace =~ "account/read"
    refute trace =~ "account/rateLimits/read"
    context
  end

  step "it does not report a failed usage check either", context do
    {limits, context} = usage_limits(context, "codex-proxy")
    assert limits["unavailable"] == %{"reason" => "unsupported"}
    context
  end

  # --- Codex reset credits ---------------------------------------------------------

  step "Codex has a banked reset credit", context do
    context = limits(context)
    {last, context} = usage_limits(context, "codex")
    assert %{"availableCount" => 2} = last["resetCredits"]
    Map.put(context, :last_limits, last)
  end

  step "the user uses the reset credit", context do
    consume(context, %{"instanceId" => context[:reset_instance] || "codex"})
  end

  step "Codex's limits are checked again and show the reset", context do
    assert {:ok, %{"outcome" => "reset"}} = context.reply
    {now, context} = usage_limits(context, "codex")
    assert now["checkedAt"] != context.last_limits["checkedAt"]
    assert %{"usedPercent" => 0} = window(now, "primary")
    assert %{"availableCount" => 1} = now["resetCredits"]
    context
  end

  step "the user uses the reset credit and the following check fails", context do
    # The redemption's app-server works; every later one (the check) fails to start.
    once = Path.join(context.fakes.dir, "codex-ran")
    fake = Path.expand("../../support/fake_codex.py", __DIR__)

    codex =
      script(context, "codex-once", """
      if [ -e #{once} ]; then exit 1; fi
      touch #{once}
      exec python3 -u #{fake} "$@"
      """)

    World.put_app_env(:codex_command, [codex])
    consume(context, %{"instanceId" => "codex"})
  end

  step "a second Codex instance has a banked reset credit", context do
    context = limits(context)
    second_codex_instance(context, true)
    :ok = HalC2.ProviderUsageLimits.refresh(["codex-work"])
    {last, context} = usage_limits(context, "codex-work")
    assert %{"availableCount" => 2} = last["resetCredits"]
    context
  end

  step "the user uses the reset credit on the second Codex instance", context do
    consume(context, %{"instanceId" => "codex-work"})
  end

  step "only the second Codex instance's account redeems it and shows the reset", context do
    assert {:ok, %{"outcome" => "reset"}} = context.reply
    assert [_key] = context |> second_consumed() |> File.read!() |> String.split()
    refute File.exists?(consumed(context))

    {work, context} = usage_limits(context, "codex-work")
    assert %{"usedPercent" => 0} = window(work, "primary")
    assert %{"availableCount" => 1} = work["resetCredits"]

    {built_in, context} = usage_limits(context, "codex")
    assert %{"usedPercent" => 42} = window(built_in, "primary")
    assert %{"availableCount" => 2} = built_in["resetCredits"]
    context
  end

  # Codex failing the redemption stands in for a timeout: the MC keeps the attempt's
  # key after either.
  step "a reset credit redemption timed out", context do
    context = limits(context)
    flag = Path.join(context.fakes.dir, "consume-fails")
    File.write!(flag, "")
    System.put_env("FAKE_CODEX_CONSUME_FAIL", flag)
    context = consume(context, %{"instanceId" => "codex"})

    assert {:error, "Codex did not say whether the reset credit was used." <> _, _} =
             context.reply

    context
  end

  step "the user uses the reset credit again", context do
    context = consume(context, %{"instanceId" => "codex"})
    assert {:ok, %{"outcome" => "reset"}} = context.reply
    context
  end

  step "Codex receives the same redemption rather than a second one", context do
    assert [first, retry] = context |> consumed() |> File.read!() |> String.split()
    assert first == retry
    context
  end

  step ~r/^the user uses a reset credit on (?<target>Grok|a provider that is not set up|a Codex instance that is off|a hub that is disabled|a hub without naming a credit)$/,
       %{args: [target]} = context do
    {input, context} =
      case target do
        "Grok" ->
          {%{"instanceId" => "grok"}, context}

        "a provider that is not set up" ->
          {%{"instanceId" => "codex_personal"}, context}

        "a Codex instance that is off" ->
          context = limits(context)
          second_codex_instance(context, false)
          {%{"instanceId" => "codex-work"}, context}

        "a hub that is disabled" ->
          context = add_hub(context, %{"enabled" => false})
          assert HubSetup.hub_key(context.hub.id) == "hub-key"
          {%{"sourceId" => context.hub.id, "accountId" => "codex-a", "creditId" => "c1"}, context}

        "a hub without naming a credit" ->
          {%{"sourceId" => "hub", "accountId" => "codex-a"}, context}
      end

    consume(context, input)
  end

  step "the user redeems a reset credit for a provider account", context do
    World.put_env("FAKE_CODEX_LIMITS_FAIL", Path.join(context.fakes.dir, "failed-reads"))
    limits(context)
  end

  step "reading the refreshed usage limits fails once with a transient error and succeeds on the retry",
       context do
    redeem_with_failed_reads(context, 1)
  end

  step "the redemption is reported as confirmed with the refreshed limits", context do
    assert {:ok, %{"outcome" => "reset"}} = context.reply
    {now, context} = usage_limits(context, "codex")
    assert %{"usedPercent" => 0} = window(now, "primary")
    refute now["unavailable"]
    context
  end

  # Each redemption is one of its own, and only its reads are repeated.
  step "only after three failed reads is it reported as unconfirmed", context do
    context = redeem_with_failed_reads(context, 2)
    assert {:ok, %{"outcome" => "reset"}} = context.reply

    context = redeem_with_failed_reads(context, 3)
    assert {:error, "The reset was applied, but Codex could not confirm" <> _, _} = context.reply

    keys = context |> consumed() |> File.read!() |> String.split()
    assert length(keys) == 3 and Enum.uniq(keys) == keys
    context
  end

  # --- Claude's banked resets --------------------------------------------------------

  step "Claude has a banked reset credit", context do
    context = bank_claude(context, [FakeClaudeCredits.grant("session-1", "session", 1)])
    {last, context} = usage_limits(context, "claudeAgent")
    assert %{"usedPercent" => 30} = window(last, "five_hour")
    Map.put(context, :last_limits, last)
  end

  step "the limits show 1 reset credit banked for Claude", context do
    {limits, context} = usage_limits(context, "claudeAgent")

    assert %{"availableCount" => 1, "nextExpiresAt" => "2099-01-01T00:00:00.000Z"} =
             limits["resetCredits"]

    assert_private(context)
  end

  step "Claude's limits are checked again and show the reset", context do
    assert {:ok, %{"outcome" => "reset"}} = context.reply
    {now, context} = usage_limits(context, "claudeAgent")
    assert now["checkedAt"] != context.last_limits["checkedAt"]
    assert %{"usedPercent" => 0} = window(now, "five_hour")
    assert %{"availableCount" => 0} = now["resetCredits"]
    assert [{"session-1", _request}] = FakeClaudeCredits.claims(context.claude_credits)
    assert_private(context)
  end

  # The login file and the credit are there, so only the Mac keeps them from being used.
  step "the MC runs on macOS with Claude signed in", context do
    fake = claude_credits(context, [FakeClaudeCredits.grant("session-1", "session", 1)])
    Application.put_env(:hal_c2, :host_os, :darwin)

    context
    |> limits()
    |> Map.merge(%{claude_credits: fake, reset_instance: "claudeAgent"})
  end

  step "Claude shows no reset credits", context do
    {limits, context} = usage_limits(context, "claudeAgent")
    assert %{"usedPercent" => 30} = window(limits, "five_hour")
    refute Map.has_key?(limits, "resetCredits")
    context
  end

  step "no request for Claude's reset credits is sent", context do
    assert FakeClaudeCredits.requests(context.claude_credits) == []
    context
  end

  step "Claude has one weekly reset and two Fable resets banked", context do
    bank_claude(context, [
      FakeClaudeCredits.grant("weekly-1", "weekly", 1, "2099-01-01T00:00:00Z"),
      FakeClaudeCredits.grant("fable-1", "fable", 2, "2099-02-01T00:00:00Z")
    ])
  end

  step "the user looks at Claude's limits", context do
    {limits, context} = usage_limits(context, "claudeAgent")
    Map.put(context, :last_limits, limits)
  end

  step "the weekly reset and the Fable resets are offered apart, each with its count and expiry",
       context do
    assert [
             %{
               "label" => "Weekly reset",
               "availableCount" => 1,
               "expiresAt" => "2099-01-01T00:00:00.000Z"
             },
             %{
               "label" => "Fable reset",
               "availableCount" => 2,
               "expiresAt" => "2099-02-01T00:00:00.000Z"
             }
           ] = context.last_limits["resetCredits"]["options"]

    assert context.last_limits["resetCredits"]["availableCount"] == 3
    context
  end

  # Confirming is the client's question; the MC gets the credit the user confirmed.
  step "the user uses a Fable reset and confirms", context do
    fable = claude_reset(context.last_limits, "Fable reset")
    consume(context, %{"instanceId" => "claudeAgent", "creditId" => fable["creditId"]})
  end

  step "only the Fable allowance is refilled", context do
    assert {:ok, %{"outcome" => "reset"}} = context.reply
    assert FakeClaudeCredits.spent(context.claude_credits) == ["fable-1"]
    {now, context} = usage_limits(context, "claudeAgent")
    assert %{"usedPercent" => 0} = window(now, "seven_day_fable_1")
    assert %{"usedPercent" => 55.5} = window(now, "seven_day")
    assert %{"usedPercent" => 30} = window(now, "five_hour")
    Map.put(context, :last_limits, now)
  end

  step "the weekly reset is still banked", context do
    assert %{"availableCount" => 1} = claude_reset(context.last_limits, "Weekly reset")
    assert %{"availableCount" => 1} = claude_reset(context.last_limits, "Fable reset")
    context
  end

  # The fake Claude never answers a read that also scans the transcripts.
  step "the user has gigabytes of Claude transcripts", context do
    World.put_env("FAKE_CLAUDE_TRANSCRIPTS", "1")
    context
  end

  step "the MC reads Claude's limits", context do
    limits(context)
  end

  step "the plan's limits are shown without the check failing", context do
    {limits, context} = usage_limits(context, "claudeAgent")
    assert %{"usedPercent" => 30} = window(limits, "five_hour")
    assert %{"usedPercent" => 55.5} = window(limits, "seven_day")
    refute limits["unavailable"]
    context
  end

  step "the check does not scan the transcripts", context do
    asked =
      for %{"in" => %{"request" => %{"subtype" => "get_usage"} = request}} <-
            World.provider_log(context, "claude"),
          do: request

    assert [%{"skip_behaviors" => true}] = asked
    context
  end

  # --- hubs --------------------------------------------------------------------------

  step "the user adds a hub with its URL and management key", context do
    context |> watch_config() |> add_hub()
  end

  step "the hub's accounts are reported with their limits", context do
    {frame, client} =
      Mc.await(
        World.client(context),
        &(&1["t"] == "config.usageLimitSources" and
            match?([%{"accounts" => [_ | _]}], &1["sources"])),
        10_000
      )

    context = World.put_client(context, client)
    assert [%{"id" => id, "kind" => "cliproxyapi", "accounts" => accounts}] = frame["sources"]
    assert id == context.hub.id

    assert %{"driver" => "codex", "email" => "a@example.com", "usageLimits" => codex} =
             Enum.find(accounts, &(&1["id"] == "codex-a"))

    assert [%{"kind" => "session", "usedPercent" => 20}, %{"kind" => "weekly"}] = codex["windows"]
    assert %{"availableCount" => 2, "nextCreditId" => "c1"} = codex["resetCredits"]

    assert %{
             "driver" => "claudeAgent",
             "usageLimits" => %{"windows" => [%{"usedPercent" => 40} | _]}
           } =
             Enum.find(accounts, &(&1["id"] == "claude-b"))

    context
  end

  step "the user adds a hub with a management key", context do
    add_hub(context)
  end

  step "the key is kept in the plugin's own store", context do
    assert HubSetup.hub_key(context.hub.id) == "hub-key"
    assert File.exists?(key_path(context))
    refute File.read!(Path.join(context.mc.home, "settings.json")) =~ "hub-key"
    context
  end

  step "a hub with a saved management key", context do
    context = add_hub(context)
    assert [%{"accounts" => [_, _]}] = read_hubs()
    context
  end

  step "a hub is connected", context do
    context = context |> limits() |> add_hub()
    assert [%{"accounts" => [_, _]}] = read_hubs()
    context
  end

  step "the user adds the same hub again as {string} with its key",
       %{args: [label]} = context do
    {_id, context} = HubSetup.add_hub(context, context.hub.url, "hub-key", %{"label" => label})
    context
  end

  step "the hub still reads with its saved key", context do
    assert [%{"label" => "Team hub", "accounts" => [_, _]} = hub] = read_hubs()
    refute Map.has_key?(hub, "error")
    assert HubSetup.hub_key(context.hub.id) == "hub-key"
    context
  end

  # The scenario's host stands for the fake hub, which answers under every path.
  step "the user adds a hub at {string} with its management key", %{args: [address]} = context do
    context = context |> serve_hub() |> Map.put(:hub_address, address)
    {_id, context} = HubSetup.add_hub(context, at_hub(context, address), "hub-key")
    context
  end

  step "the hub's accounts are read from {string}", %{args: [api]} = context do
    drain_hub()
    assert [%{"accounts" => [_, _]} = source] = read_hubs()
    refute Map.has_key?(source, "error")
    # The scheme, host and port are those of the address the hub was added at.
    assert origin(api) == origin(context.hub_address)
    path = URI.parse(api).path
    asked = asked_paths()
    assert (path <> "/auth-files") in asked
    assert Enum.all?(asked, &String.starts_with?(&1, path <> "/"))
    context
  end

  step "a hub at {string} with its own management key", %{args: [address]} = context do
    context = serve_hub(context)
    add_hub_at(context, address, "key-of-a", "Hub A")
  end

  step "the user adds a hub at {string}", %{args: [address]} = context do
    add_hub_at(context, address, "key-of-b", "Hub B")
  end

  step "both hubs are listed, each with its own address, label and key", context do
    assert [%{id: a}, %{id: b}] = context.hubs_added
    assert a != b
    assert_hubs(context, context.hubs_added)
  end

  step "adding {string} again updates that hub", %{args: [address]} = context do
    assert [%{address: ^address} = first, second] = context.hubs_added
    context = add_hub_at(context, address, "next-key-of-a", "Hub A again")
    assert %{id: id} = updated = List.last(context.hubs_added)
    assert id == first.id
    assert_hubs(context, [updated, second])
  end

  step "the user removes the hub", context do
    {_, context} = HubSetup.call!(context, "removeHub", %{"id" => context.hub.id})
    context
  end

  step "its accounts are no longer reported", context do
    assert read_hubs() == []
    context
  end

  step "its key is removed from the secret store", context do
    assert File.ls!(Path.join(HubSetup.dir(), "hub-keys")) == []
    context
  end

  step ~r/^a hub (?<problem>without a management key|that cannot list its accounts)$/,
       %{args: [problem]} = context do
    case problem do
      "without a management key" -> add_hub(context, %{"managementKey" => ""})
      "that cannot list its accounts" -> context |> add_hub() |> put_hub(:unlisted, true)
    end
  end

  step "a hub whose Codex account reports usage the MC cannot read", context do
    context |> add_hub() |> put_hub(:crash, true)
  end

  step "the Codex account is reported as not read, beside the hub's other accounts", context do
    assert [%{"error" => nil, "accounts" => accounts}] =
             Enum.map(context.hubs, &Map.put_new(&1, "error", nil))

    assert %{
             "reason" => "probeFailed",
             "message" => "The hub could not read this account's usage."
           } =
             Enum.find(accounts, &(&1["id"] == "codex-a"))["usageLimits"]["unavailable"]

    assert [_ | _] = Enum.find(accounts, &(&1["id"] == "claude-b"))["usageLimits"]["windows"]
    context
  end

  step "the MC reads the hub", context do
    Map.put(context, :hubs, read_hubs())
  end

  step "the hub is reported with no accounts and the error {string}",
       %{args: [error]} = context do
    assert [%{"id" => id, "accounts" => [], "error" => ^error}] = context.hubs
    assert id == context.hub.id
    context
  end

  step "a hub account with a banked Codex reset credit", context do
    context = add_hub(context)
    [%{"accounts" => accounts}] = read_hubs()
    account = Enum.find(accounts, &(&1["id"] == "codex-a"))

    assert %{"availableCount" => 2, "nextCreditId" => credit} =
             account["usageLimits"]["resetCredits"]

    Map.put(context, :hub_credit, %{account: account, credit: credit})
  end

  step "the user uses that reset credit", context do
    drain_hub()
    %{account: account, credit: credit} = context.hub_credit

    consume(context, %{
      "sourceId" => context.hub.id,
      "accountId" => account["id"],
      "creditId" => credit
    })
  end

  step "the hub redeems it and the account's limits are read again", context do
    assert {:ok, %{"outcome" => "reset"}} = context.reply

    assert_received {:hub, "/v0/management/api-call",
                     %{
                       "method" => "POST",
                       "url" =>
                         "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits/consume"
                     }}

    assert_received {:hub, "/v0/management/reset-quota", %{"auth_index" => "0"}}

    [%{"accounts" => accounts}] = HalC2.UsageLimitSources.current()
    account = Enum.find(accounts, &(&1["id"] == "codex-a"))

    assert account["usageLimits"]["checkedAt"] !=
             context.hub_credit.account["usageLimits"]["checkedAt"]

    assert [%{"usedPercent" => 0} | _] = account["usageLimits"]["windows"]

    assert %{"availableCount" => 1, "nextCreditId" => "c2"} =
             account["usageLimits"]["resetCredits"]

    context
  end

  # --- hub edge cases ---------------------------------------------------------------

  step "a hub that lists a disabled Codex account, an enabled Claude account and a Gemini account",
       context do
    files = [
      %{"id" => "codex-off", "auth_index" => "0", "provider" => "codex", "disabled" => true},
      %{"id" => "claude-on", "auth_index" => "1", "provider" => "claude"},
      %{"id" => "gemini-x", "auth_index" => "2", "provider" => "gemini"}
    ]

    context |> add_hub() |> put_hub(:files, files)
  end

  step "only the enabled Claude account is reported", context do
    assert [%{"accounts" => [%{"id" => "claude-on"}]}] = context.hubs
    context
  end

  step "a reset credit cannot be redeemed on the disabled Codex account", context do
    settle_hub()

    context =
      consume(context, %{
        "sourceId" => context.hub.id,
        "accountId" => "codex-off",
        "creditId" => "c1"
      })

    assert {:error, "The Codex hub account is missing or disabled.", _} = context.reply

    # Only the redemption POST would prove the credit was forwarded; a usage
    # read (a GET) landing here is the MC refreshing its snapshots, not this.
    refute_received {:hub, "/v0/management/api-call",
                     %{
                       "method" => "POST",
                       "url" =>
                         "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits/consume"
                     }}

    context
  end

  step "a hub whose Codex account reports its windows but whose credit lookup fails", context do
    context |> add_hub() |> put_hub(:credits_fail, true)
  end

  step "the account shows its windows with no reset credits", context do
    [%{"accounts" => accounts}] = context.hubs
    limits = Enum.find(accounts, &(&1["id"] == "codex-a"))["usageLimits"]
    assert [%{"kind" => "session"}, %{"kind" => "weekly"}] = limits["windows"]
    refute Map.has_key?(limits, "resetCredits")
    refute Map.has_key?(limits, "unavailable")
    context
  end

  step "a hub Claude account that reports a weekly limit scoped to one model", context do
    context |> add_hub() |> put_hub(:scoped, true)
  end

  step "the account shows its session and weekly windows and the model's own weekly window",
       context do
    [%{"accounts" => accounts}] = context.hubs
    limits = Enum.find(accounts, &(&1["id"] == "claude-b"))["usageLimits"]

    assert [
             %{"kind" => "session"},
             %{"kind" => "weekly", "id" => "seven_day"},
             %{"kind" => "weekly", "id" => "seven_day_sonnet", "usedPercent" => 70}
           ] = limits["windows"]

    context
  end

  step "a hub Claude account with a monthly spending limit, 40 percent used", context do
    context
    |> add_hub()
    |> put_hub(:extra_usage, %{
      "is_enabled" => true,
      "monthly_limit" => 5000,
      "used_credits" => 2000,
      "utilization" => 40
    })
  end

  step "the account shows a monthly spending window 40 percent used", context do
    assert %{"kind" => "monthly", "usedPercent" => 40} =
             hub_claude_window(context.hubs, "monthly_spending")

    context
  end

  step "a hub Claude account whose spending limit is turned off shows no monthly spending window",
       context do
    context =
      put_hub(context, :extra_usage, %{
        "is_enabled" => false,
        "monthly_limit" => nil,
        "used_credits" => nil,
        "utilization" => 40
      })

    hubs = read_hubs()
    assert %{"kind" => "session"} = hub_claude_window(hubs, "five_hour")
    assert hub_claude_window(hubs, "monthly_spending") == nil
    context
  end

  step "a hub Codex account on the Free plan whose usage report names no plan", context do
    files = [
      %{
        "id" => "codex-free",
        "auth_index" => "0",
        "provider" => "codex",
        "id_token" => %{"chatgpt_plan_type" => "free"}
      }
    ]

    context |> add_hub() |> put_hub(:files, files) |> put_hub(:no_plan, true)
  end

  step "the account is labelled with the Free plan from its sign-in details", context do
    [%{"accounts" => [account]}] = context.hubs
    assert account["plan"] == "ChatGPT Free Subscription"
    context
  end

  step "its quota is shown as that plan's window, not as a session window", context do
    [%{"accounts" => [account]}] = context.hubs
    assert [%{"kind" => "monthly", "usedPercent" => 30}] = account["usageLimits"]["windows"]
    context
  end

  step ~r/^the hub answers the redemption with (?<answer>success|nothing to reset|no credit|already redeemed)$/,
       %{args: [answer]} = context do
    code =
      %{
        "success" => "reset",
        "nothing to reset" => "nothing_to_reset",
        "no credit" => "no_credit",
        "already redeemed" => "already_redeemed"
      }[answer]

    context = put_hub(context, :answer, code)
    drain_hub()
    %{account: account, credit: credit} = context.hub_credit

    consume(context, %{
      "sourceId" => context.hub.id,
      "accountId" => account["id"],
      "creditId" => credit
    })
  end

  step ~r/^the user is told (?<outcome>the reset was applied|there was nothing to reset right now|the account has no reset credit left|the credit was already redeemed)$/,
       %{args: [outcome]} = context do
    expected =
      %{
        "the reset was applied" => "reset",
        "there was nothing to reset right now" => "nothingToReset",
        "the account has no reset credit left" => "noCredit",
        "the credit was already redeemed" => "alreadyRedeemed"
      }[outcome]

    assert {:ok, %{"outcome" => ^expected}} = context.reply
    context
  end

  step ~r/^the hub's cooldown for that account is (?<state>cleared|left alone)$/,
       %{args: [state]} = context do
    if state == "cleared",
      do: assert_received({:hub, "/v0/management/reset-quota", %{"auth_index" => "0"}}),
      else: refute_received({:hub, "/v0/management/reset-quota", _})

    context
  end

  step "the user uses the reset credit and the hub cannot clear the account's cooldown",
       context do
    context = put_hub(context, :cooldown_fails, true)
    drain_hub()
    %{account: account, credit: credit} = context.hub_credit

    consume(context, %{
      "sourceId" => context.hub.id,
      "accountId" => account["id"],
      "creditId" => credit
    })
  end

  step "the reset is reported as applied", context do
    assert {:ok, %{"outcome" => "reset"}} = context.reply
    context
  end

  step "the user is warned that routing may resume only after the hub's cooldown expires",
       context do
    assert {:ok, %{"warning" => warning}} = context.reply
    assert warning =~ "Routing may resume after its cooldown expires"
    context
  end

  # --- failed checks ---------------------------------------------------------------

  # The turn starts on a working Codex; the checks of its limits then fail from the start.
  step "the last check of Codex's limits failed", context do
    context =
      context |> World.fake_providers() |> World.launch_on("Codex work", "codex", "wait for me")

    World.await_running(context, "Codex work")

    context = Map.put(context, :codex_command, Application.get_env(:hal_c2, :codex_command))
    World.put_app_env(:codex_command, [script(context, "codex-fails", "exit 1")])
    context = limits(context)
    {limits, context} = usage_limits(context, "codex")
    assert %{"windows" => [], "unavailable" => %{"reason" => "probeFailed"}} = limits
    context
  end

  step "a running Codex turn reports one rate-limit window", context do
    context = World.post_message(context, "Codex work", "rate limit", %{"dispatchMode" => nil})
    World.await_runs(context, "Codex work", ["completed"])
    :sys.get_state(HalC2.ProviderUsageLimits)
    context
  end

  step "that window is shown", context do
    {limits, context} = usage_limits(context, "codex")
    assert %{"usedPercent" => 77} = window(limits, "primary")
    context
  end

  step "Codex's limits still say the last check failed until a check succeeds", context do
    {limits, context} = usage_limits(context, "codex")
    assert %{"reason" => "probeFailed"} = limits["unavailable"]

    World.put_app_env(:codex_command, context.codex_command)
    {_, context} = World.call!(context, "server.refreshProviders", %{"instanceId" => "codex"})
    {limits, context} = usage_limits(context, "codex")
    refute Map.has_key?(limits, "unavailable")
    assert %{"usedPercent" => 42} = window(limits, "primary")
    context
  end

  step "a Claude subscription account whose check says it has limits but returns none", context do
    context = World.fake_providers(context)
    flag = Path.join(context.fakes.dir, "claude-usage-empty")
    File.write!(flag, "")
    System.put_env("FAKE_CLAUDE_USAGE_EMPTY", flag)
    Map.put(context, :empty_flag, flag)
  end

  step "the MC checks Claude's limits", context do
    context = limits(context)

    {_, context} =
      World.call!(context, "server.refreshProviders", %{"instanceId" => "claudeAgent"})

    context
  end

  step "the check is reported as failed, not as not supported", context do
    {limits, context} = usage_limits(context, "claudeAgent")
    assert %{"windows" => [], "unavailable" => %{"reason" => "probeFailed"}} = limits
    context
  end

  step "the next check that returns limits shows them", context do
    File.rm!(context.empty_flag)

    {_, context} =
      World.call!(context, "server.refreshProviders", %{"instanceId" => "claudeAgent"})

    {limits, context} = usage_limits(context, "claudeAgent")
    assert [_ | _] = limits["windows"]
    refute Map.has_key?(limits, "unavailable")
    context
  end

  # Upstream #15836. Both readings fail the same way to the MC: a usage read Claude
  # refuses, once with the account signed out as well. Failing from the first check, as
  # a failed check keeps an earlier good reading.
  step "reading Claude's usage limits failed or found Claude signed out", context do
    World.put_env("FAKE_CLAUDE_USAGE", "error")
    context = context |> World.fake_providers() |> limits()

    for signed_out <- ["", "1"] do
      World.put_env("FAKE_CLAUDE_NO_ACCOUNT", signed_out)
      {_, _} = World.call!(context, "server.refreshProviders", %{"instanceId" => "claudeAgent"})
      {limits, _} = usage_limits(context, "claudeAgent")
      assert %{"windows" => [], "unavailable" => %{"reason" => "probeFailed"}} = limits
    end

    context
  end

  # Signed back in, the next look reads Claude's limits rather than the failure.
  step "the user opens the usage limits again", context do
    World.put_env("FAKE_CLAUDE_USAGE", "")
    World.put_env("FAKE_CLAUDE_NO_ACCOUNT", "")
    context = Map.put(context, :checks_before, checks(context))

    {_, context} =
      World.call!(context, "server.refreshProviders", %{"instanceId" => "claudeAgent"})

    context
  end

  step "Claude's usage limits are read again", context do
    assert checks(context).claude == context.checks_before.claude + 1
    {limits, context} = usage_limits(context, "claudeAgent")
    assert %{"usedPercent" => 30} = window(limits, "five_hour")
    refute Map.has_key?(limits, "unavailable")
    context
  end

  # --- background checks off -------------------------------------------------------

  step "the health check interval is set to never", context do
    context = context |> limits() |> add_hub()
    assert [%{"accounts" => [_, _]}] = read_hubs()
    World.merge_settings(%{"backgroundActivity" => %{"profile" => "balanced"}})
    report_activity(context, true)

    World.merge_settings(%{
      "backgroundActivity" => %{
        "profile" => "custom",
        "baseProfile" => "balanced",
        "overrides" => %{"providerHealthRefreshInterval" => 0}
      }
    })

    assert HalC2.ProviderUsageLimits.interval() == :off
    drain_hub()
    context
  end

  step "a minute passes and the MC runs its periodic checks", context do
    World.run_periodic_checks()
    context
  end

  step "no usage hub is read", context do
    refute_received {:hub, "/v0/management/auth-files", _}
    context
  end

  step "refreshing by hand still reads them", context do
    {_, context} = World.call!(context, "server.refreshProviders", %{})
    assert_received {:hub, "/v0/management/auth-files", _}
    context
  end

  # --- refusals and hub safety --------------------------------------------------------

  step ~r/^Codex refuses the reset credit because (?<why>it was already redeemed|nothing needs resetting|the account has no credit)$/,
       %{args: [why]} = context do
    outcome =
      %{
        "it was already redeemed" => "alreadyRedeemed",
        "nothing needs resetting" => "nothingToReset",
        "the account has no credit" => "noCredit"
      }[why]

    context = limits(context)
    System.put_env("FAKE_CODEX_CONSUME_OUTCOME", outcome)
    context
  end

  step "the reset is not reported as applied", context do
    assert {:error, _, _} = context.reply
    context
  end

  step "a hub account whose upstream request fails with a message that holds a secret", context do
    context |> add_hub() |> put_hub(:leak, true)
  end

  step "the account is reported as not read", context do
    [%{"accounts" => accounts}] = context.hubs

    assert %{"unavailable" => %{"reason" => "probeFailed"}} =
             Enum.find(accounts, &(&1["id"] == "codex-a"))["usageLimits"]

    context
  end

  step "the secret text is not in anything sent to clients", context do
    refute inspect(context.hubs) =~ "sk-secret-123"
    refute inspect(HalC2.UsageLimitSources.current()) =~ "sk-secret-123"
    context
  end

  step "a hub that lists two accounts", context do
    context |> add_hub() |> tap(fn _ -> assert [%{"accounts" => [_, _]}] = read_hubs() end)
  end

  step "the user uses a reset credit naming an account the hub does not list", context do
    settle_hub()
    consume(context, %{"sourceId" => context.hub.id, "accountId" => "ghost", "creditId" => "c1"})
  end

  # "Nothing upstream" is about the redemption: a usage read the MC makes for its
  # own snapshots is a GET, and one landing here must not fail this. What must
  # never reach the hub is the redemption POST for the unlisted account.
  step "the MC sends nothing to the hub's upstream", context do
    refute_received {:hub, "/v0/management/api-call",
                     %{
                       "method" => "POST",
                       "url" =>
                         "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits/consume"
                     }}

    context
  end

  step "the user is told the account is missing or disabled", context do
    assert {:error, "The Codex hub account is missing or disabled.", _} = context.reply
    context
  end

  # --- enabling and disabling ------------------------------------------------------

  step "Codex and Claude reported their limits", context do
    context = limits(context)
    assert HalC2.ProviderUsageLimits.get("codex") && HalC2.ProviderUsageLimits.get("claudeAgent")
    Map.put(context, :checks_before, checks(context))
  end

  step ~r/^the user turns Claude (?<action>off|back on)$/,
       %{args: [action]} = context do
    World.merge_settings(%{
      "providers" => %{"claudeAgent" => %{"enabled" => action == "back on"}}
    })

    # The settings change is in the service's mailbox before this call.
    :sys.get_state(HalC2.ProviderUsageLimits)
    context
  end

  step "Claude reports no limits and is not checked", context do
    {limits, context} = usage_limits(context, "claudeAgent")
    assert limits == nil
    assert HalC2.ProviderUsageLimits.get("codex")
    :ok = HalC2.ProviderUsageLimits.refresh()
    assert checks(context).claude == context.checks_before.claude
    context
  end

  step "Claude's limits are read again at once", context do
    assert checks(context).claude == context.checks_before.claude + 1
    {limits, context} = usage_limits(context, "claudeAgent")
    assert [_ | _] = limits["windows"]
    context
  end

  # --- /usage-limits ----------------------------------------------------------------

  step "Pi, which reports no limits, is set up too", context do
    World.merge_settings(%{
      "providers" => %{"pi" => %{"enabled" => true, "binaryPath" => context.fakes.acp}}
    })

    context
  end

  step ~r/^a client that (?<answers>answers|does not answer) "\/usage-limits" itself reads the providers$/,
       %{args: [answers]} = context do
    context = limits(context)
    id = System.unique_integer([:positive])
    shape = %{"type" => "config", "mc" => Atom.to_string(node())}
    shape = if answers == "answers", do: Map.put(shape, "usageLimitsCommand", true), else: shape

    {frame, client} =
      World.client(context)
      |> Mc.sub(id, shape)
      |> Mc.await(&(&1["t"] == "config" and &1["id"] == id))

    context
    |> World.put_client(client)
    |> Map.merge(%{config_sub: id, providers: frame["config"]["providers"]})
  end

  step "Codex and Claude offer {string}", %{args: [command]} = context do
    for instance <- ["codex", "claudeAgent"],
        do: assert(offers?(context.providers, instance, command), instance)

    context
  end

  step "Pi does not offer {string}", %{args: [command]} = context do
    assert Enum.any?(context.providers, &(&1["instanceId"] == "pi")), "Pi is not listed"
    refute offers?(context.providers, "pi", command)
    context
  end

  step "no provider offers {string}", %{args: [command]} = context do
    offering = for p <- context.providers, offers?([p], p["instanceId"], command), do: p
    assert offering == []
    context
  end

  step "a hub that cannot be read is added", context do
    context = add_hub(context, %{"managementKey" => ""})
    read_hubs()
    context
  end

  step "Pi offers {string} so the hub's error can be shown", %{args: [command]} = context do
    id = context.config_sub

    {_frame, client} =
      Mc.await(
        World.client(context),
        &(&1["t"] == "config.providers" and &1["id"] == id and
            offers?(&1["providers"], "pi", command))
      )

    World.put_client(context, client)
  end

  defp offers?(providers, instance, "/" <> name) do
    entry = Enum.find(providers, &(&1["instanceId"] == instance))
    Enum.any?((entry || %{})["slashCommands"] || [], &(&1["name"] == name))
  end

  # --- one account, however many report it ------------------------------------------

  step "the Codex instances {string} and {string} are signed in to the same account and workspace",
       %{args: [first, second]} = context do
    context = World.fake_providers(context)

    for instance <- [first, second],
        do: codex_login(context, instance, %{name: instance, workspace: "Shared", used: 30})

    Map.put(context, :instances, [first, second])
  end

  step "that account is shown once, with the freshest usage either instance reported", context do
    # Each instance in turn has the newest reading, and the account shows that one.
    Enum.reduce(Enum.zip(context.instances, [10, 60]), context, fn {instance, used}, context ->
      put_codex_used(context, instance, used)
      {_, context} = World.call!(context, "server.refreshProviders", %{"instanceId" => instance})
      {rows, context} = account_rows(context, "codex", @shared_email)
      assert [%{reports: [_, _], freshest: freshest}] = rows
      assert freshest.from == {:instance, instance}
      assert used(freshest) == used
      Map.put(context, :account, freshest)
    end)
  end

  step "its reset credit is redeemed through the instance that reported it", context do
    {:instance, instance} = context.account.from
    [other] = context.instances -- [instance]
    assert context.account.limits["resetCredits"]["availableCount"] > 0
    context = consume(context, %{"instanceId" => instance})
    assert {:ok, %{"outcome" => "reset"}} = context.reply
    assert File.exists?(login_file(context, instance, "consumed"))
    refute File.exists?(login_file(context, other, "consumed"))
    context
  end

  step ~r/^(?<provider>Codex|Claude) is signed in as "(?<email>[^"]+)" in the workspaces "(?<first>[^"]+)" and "(?<second>[^"]+)"$/,
       %{args: [provider, @shared_email, first, second]} = context do
    context = World.fake_providers(context)

    {driver, login} =
      if provider == "Codex",
        do: {"codex", &codex_login/3},
        else: {"claudeAgent", &claude_login/3}

    login.(context, driver, %{name: first, workspace: first, used: 10})
    login.(context, "second-login", %{name: second, workspace: second, used: 60})
    Map.put(context, :driver, driver)
  end

  step "{string} and {string} each show their own limits under their own name",
       %{args: [first, second]} = context do
    {rows, context} = account_rows(context, context.driver, @shared_email)

    # What Claude has used of its session is the fake's own until the window is refilled.
    expected = if context.driver == "codex", do: {10, 60}, else: {30, 0}

    assert [{first, elem(expected, 0)}, {second, elem(expected, 1)}] |> Enum.sort() ==
             rows |> Enum.map(&{&1.freshest.name, used(&1.freshest)}) |> Enum.sort()

    assert Enum.all?(rows, &match?([_], &1.reports))

    # The provider's own id of a workspace stays on the MC.
    {providers, context} = World.provider_list(context)
    for name <- [first, second], do: refute(JSON.encode!(providers) =~ "ws-" <> name)
    context
  end

  step "a hub reports {string} without saying which workspace", %{args: [email]} = context do
    file = %{"id" => "codex-hub", "auth_index" => "0", "provider" => "codex", "email" => email}
    context |> World.fake_providers() |> serve_hub() |> put_hub(:files, [file]) |> add_hub()
  end

  step ~r/^"(?<email>[^"]+)" is signed in in (?<workspaces>one workspace|two workspaces|two workspaces, one of whose limits cannot be read)$/,
       %{args: [@shared_email, workspaces]} = context do
    codex_login(context, "codex", %{name: "Personal", workspace: "Personal", used: 10})

    if workspaces != "one workspace" do
      unread? = workspaces != "two workspaces"
      used = if unread?, do: "error", else: 60
      codex_login(context, "second-login", %{name: "Business", workspace: "Business", used: used})
    end

    Map.put(context, :workspaces, workspaces)
  end

  step "the hub's report is shown with that workspace", context do
    [_] = read_hubs()
    {rows, context} = account_rows(context, "codex", @shared_email)
    assert [%{reports: reports}] = rows

    assert [{:instance, "codex"}, {:hub, _, "codex-hub"}] =
             Enum.sort(Enum.map(reports, & &1.from))

    # Only the instance's report names the workspace.
    assert [_] = for(%{workspace: id} when is_binary(id) <- reports, do: id)
    context
  end

  step "the hub's report keeps its own row and its reset credit goes to neither workspace",
       context do
    [%{"id" => hub}] = read_hubs()
    {rows, context} = account_rows(context, "codex", @shared_email)

    assert [{:instance, "codex"}, {:instance, "second-login"}, {:hub, ^hub, "codex-hub"}] =
             rows |> Enum.map(fn %{reports: [report]} -> report.from end) |> Enum.sort()

    # The unread workspace is known all the same.
    unread = for %{reports: [%{limits: %{"unavailable" => _}} = r]} <- rows, do: r.name
    assert unread == if(context.workspaces =~ "cannot be read", do: ["Business"], else: [])

    %{reports: [report]} = Enum.find(rows, &match?(%{reports: [%{from: {:hub, _, _}}]}, &1))
    credit = report.limits["resetCredits"]["nextCreditId"]
    assert is_binary(credit)

    context =
      consume(context, %{
        "sourceId" => hub,
        "accountId" => "codex-hub",
        "creditId" => credit
      })

    assert {:ok, %{"outcome" => "reset"}} = context.reply

    for id <- ["codex", "second-login"],
        do: refute(File.exists?(login_file(context, id, "consumed")))

    context
  end

  # --- accounts without an email, on the hubs of two environments --------------------

  step "two CLIProxyAPI hubs have accounts without email sharing a filename and source identifier",
       context do
    file = %{"id" => "shared.json", "auth_index" => "0", "provider" => "codex"}
    context |> HubSetup.ensure_plugin() |> serve_hub() |> put_hub(:files, [file])
  end

  # Both of the ways a pair of hubs can be two.
  step "the hubs have different remote origins or run locally on different machines", context do
    remote = remote_hubs(context, ["hub-one.test", "hub-two.test"])

    Map.put(context, :pairs, [
      environments_read(context, remote),
      # A hub on each machine, at the address each knows its own by.
      environments_read(context, [context.hub.url, context.hub.url])
    ])
  end

  step "Usage Limits shows both quotas", context do
    for pair <- context.pairs do
      assert [%{"id" => id, "accounts" => [first]}, %{"id" => id, "accounts" => [second]}] =
               Enum.map(pair, &elem(&1, 1))

      assert %{"id" => "shared.json"} = first
      assert second["id"] == first["id"]
      refute first["email"] || second["email"]

      assert [20, 60] =
               pair |> hub_reports() |> rows() |> Enum.map(&used(&1.freshest)) |> Enum.sort()
    end

    context
  end

  step "two environments report the same email-less account from the same remote hub", context do
    file = %{"id" => "shared.json", "auth_index" => "0", "provider" => "codex"}
    context = context |> HubSetup.ensure_plugin() |> serve_hub() |> put_hub(:files, [file])
    [url] = remote_hubs(context, ["hub-one.test"])

    # One was given the hub's web page, the other its address with a slash after it.
    Map.put(context, :pair, environments_read(context, [url <> "/management.html", url <> "/"]))
  end

  step "Usage Limits counts its quota once", context do
    assert [%{reports: [_, _], freshest: freshest}] = context.pair |> hub_reports() |> rows()
    assert used(freshest) == 60
    context
  end

  # --- a turn through a hub ----------------------------------------------------------

  step "the CLIProxyAPI hub reports that all accounts are cooling down for an hour", context do
    back = System.os_time(:second) + 3600
    files = for id <- ["a", "b"], do: %{"id" => id, "auth_index" => id, "provider" => "codex"}

    context =
      context
      |> World.fake_providers()
      |> add_hub()
      |> put_hub(:files, files)
      |> put_hub(:spent_until, back)

    Map.put(context, :hub_back, back)
  end

  step "a turn hits that limit", context do
    # Routed to the hub as the plugin's own takeover routes Codex. The limit names no reset.
    args = HalC2Plugins.CliProxyApi.Instances.codex_args(context.hub.url)

    World.merge_settings(%{
      "providerInstances" => %{
        "codex" => %{"driver" => "codex", "enabled" => true, "config" => %{"launchArgs" => args}}
      }
    })

    context = World.launch_on(context, "Codex work", "codex", "unreported limit")
    World.await_runs(context, "Codex work", ["failed"])
    context
  end

  step "the thread offers to resume in an hour using the hub's reset", context do
    id = World.thread_id(context, "Codex work")
    row = World.await_row(id, &(&1["usageLimitResetAt"] != nil))
    assert row["lastErrorClass"] == "usage_limit"
    {:ok, at, _} = DateTime.from_iso8601(row["usageLimitResetAt"])
    assert DateTime.to_unix(at) == context.hub_back

    # The offer stands: taking it schedules the resume for that time.
    {_, context} =
      World.dispatch(context, %{
        "type" => "thread.metadata.update",
        "threadId" => id,
        "limitRecovery" => %{
          "runId" => row["latestRunId"],
          "resetAt" => row["usageLimitResetAt"],
          "autoResume" => true
        }
      })

    armed = World.await_row(id, &(&1["limitRecovery"]["autoResume"] == true))
    assert armed["limitRecovery"]["resetAt"] == row["usageLimitResetAt"]
    context
  end

  # --- helpers -----------------------------------------------------------------------

  # What clients list of `driver`'s account `email`: one row per account, as they merge
  # the instances' reports and the hubs'.
  defp account_rows(context, driver, email) do
    {providers, context} = World.provider_list(context)

    native =
      for %{"driver" => ^driver, "auth" => %{"email" => ^email} = auth} = entry <- providers,
          do: %{
            from: {:instance, entry["instanceId"]},
            name: entry["displayName"],
            driver: driver,
            email: email,
            workspace: auth["workspaceId"],
            limits: entry["usageLimits"]
          }

    hubs = hub_reports([{context.mc.environment, HalC2.UsageLimitSources.current()}])
    {rows(native ++ Enum.filter(hubs, &(&1.driver == driver and &1.email == email))), context}
  end

  # The accounts in `{environment, sources}` pairs (or `{environment, source}`).
  defp hub_reports(environments) do
    for {environment, sources} <- environments,
        source <- List.wrap(sources),
        account <- source["accounts"],
        do: %{
          from: {:hub, source["id"], account["id"]},
          hub: hub_identity(environment, source),
          name: nil,
          driver: account["driver"],
          email: account["email"],
          workspace: account["workspaceId"],
          limits: account["usageLimits"]
        }
  end

  # One remote hub is one hub from everywhere; a local one is its own machine's.
  defp hub_identity(environment, %{"id" => id, "endpoint" => endpoint, "origin" => origin}) do
    assert String.starts_with?(endpoint, origin)

    if URI.parse(endpoint).host in ["127.0.0.1", "localhost"],
      do: {environment, id},
      else: endpoint
  end

  # Reports of one account under one key: its email and workspace. A report naming no
  # workspace is its email's only one's, and one of its own when there are several.
  defp rows(reports) do
    known =
      reports
      |> Enum.filter(&(&1.email && &1.workspace))
      |> Enum.group_by(&{&1.driver, &1.email}, & &1.workspace)

    reports
    |> Enum.group_by(fn report ->
      account = {report.driver, report.email}

      cond do
        report.email == nil ->
          {report.hub, elem(report.from, 2), report.workspace}

        report.workspace ->
          {account, report.workspace}

        true ->
          with [_, _ | _] <- Enum.uniq(known[account] || []),
               do: report.from,
               else: (ids -> {account, List.first(ids)})
      end
    end)
    |> Enum.map(fn {_, reports} ->
      %{reports: reports, freshest: Enum.max_by(reports, & &1.limits["checkedAt"])}
    end)
  end

  defp used(%{limits: %{"windows" => windows}}),
    do: Enum.find(windows, &(&1["kind"] == "session"))["usedPercent"]

  # A Codex instance signed in as the shared email, with a login folder, a reading (or
  # "error" for one that cannot be read) and a redemption log of its own.
  defp codex_login(context, instance, %{name: name, workspace: workspace, used: used}) do
    write_json(login_file(context, instance, "auth.json"), %{
      "tokens" => %{"account_id" => "ws-" <> workspace}
    })

    put_codex_used(context, instance, used)

    login_instance(instance, "codex", name, %{
      "CODEX_HOME" => login_file(context, instance, ""),
      "FAKE_CODEX_EMAIL" => @shared_email,
      "FAKE_CODEX_WORKSPACE" => "ws-" <> workspace,
      "FAKE_CODEX_LIMITS_FILE" => login_file(context, instance, "limits.json"),
      "FAKE_CODEX_CONSUME_LOG" => login_file(context, instance, "consumed")
    })
  end

  defp put_codex_used(context, instance, used) do
    window = &%{"usedPercent" => &1, "windowDurationMins" => &2, "resetsAt" => 1_790_000_000}

    limits =
      if is_integer(used),
        do: %{
          "limitId" => "codex",
          "primary" => window.(used, 300),
          "secondary" => window.(5, 10_080)
        },
        else: used

    write_json(login_file(context, instance, "limits.json"), limits)
  end

  # The same for Claude, whose saved login names the organization. Its session window is
  # unused in the "Business" one.
  defp claude_login(context, instance, %{name: name, workspace: workspace}) do
    write_json(login_file(context, instance, ".claude.json"), %{
      "oauthAccount" => %{
        "emailAddress" => @shared_email,
        "organizationUuid" => "ws-" <> workspace
      }
    })

    refilled = login_file(context, instance, "refilled")
    if workspace == "Business", do: File.write!(refilled, "five_hour")

    login_instance(instance, "claudeAgent", name, %{
      "CLAUDE_CONFIG_DIR" => login_file(context, instance, ""),
      "FAKE_CLAUDE_REFILLED" => refilled
    })
  end

  defp login_instance(instance, driver, name, env) do
    World.merge_settings(%{
      "providerInstances" => %{
        instance => %{
          "driver" => driver,
          "enabled" => true,
          "displayName" => name,
          "environment" => for({name, value} <- env, do: %{"name" => name, "value" => value})
        }
      }
    })
  end

  defp login_file(context, instance, name),
    do: Path.join([context.fakes.dir, "logins", instance, name])

  # The hub under names that are not this machine's, which only this VM knows.
  defp remote_hubs(context, hosts) do
    lookup = :inet_db.res_option(:lookup)
    :inet_db.add_host({127, 0, 0, 1}, Enum.map(hosts, &to_charlist/1))
    :inet_db.set_lookup([:file | List.delete(lookup, :file)])

    ExUnit.Callbacks.on_exit(fn ->
      :inet_db.set_lookup(lookup)
      :inet_db.del_host({127, 0, 0, 1})
    end)

    for host <- hosts, do: "http://#{host}:#{URI.parse(context.hub.url).port}"
  end

  # What two environments read of a hub each, the second finding more of its quota used.
  # Each has the plugin's folder of its own, and the ids agree, as hubs adopted from the
  # core settings of before may.
  defp environments_read(context, urls) do
    for {url, {environment, used}} <-
          Enum.zip(urls, [{context.mc.environment, 20}, {"environment-two", 60}]) do
      dir = Path.join(context.mc.home, "hubs-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      hub = %{"kind" => "cliproxy", "url" => url, "managementKey" => "hub-key"}

      :ok =
        HalC2Plugins.CliProxyApi.Hubs.migrate_legacy(dir, %{"legacyHubs" => %{"shared" => hub}})

      put_hub(context, :used, used)
      [source] = HalC2Plugins.CliProxyApi.UsageLimits.sources(dir)
      refute source["error"]
      {environment, source}
    end
  end

  # Starts the MC's usage-limit service (if it is not running yet) and waits for its
  # boot probe of Codex and Claude.
  defp limits(context) do
    Mc.ensure(HalC2.ProviderUsageLimits)
    :ok = HalC2.ProviderUsageLimits.refresh([])
    context
  end

  # How often each fake CLI was asked for quota.
  defp checks(context) do
    %{
      codex:
        count(context, "codex", &(get_in(&1, ["in", "method"]) == "account/rateLimits/read")),
      claude: count(context, "claude", &(get_in(&1, ["in", "request", "subtype"]) == "get_usage"))
    }
  end

  defp count(context, name, fun), do: context |> World.provider_log(name) |> Enum.count(fun)

  # The provider entry's limits as clients get them.
  defp usage_limits(context, instance) do
    {providers, context} = World.provider_list(context)
    {Enum.find(providers, &(&1["instanceId"] == instance))["usageLimits"], context}
  end

  defp window(limits, id), do: Enum.find(limits["windows"], &(&1["id"] == id))

  # A client's activity lease on provider status, in front or not; the state call
  # makes sure the policy has it.
  defp report_activity(context, front?) do
    HalC2.BackgroundPolicy.report_client_activity(
      "session-#{System.unique_integer([:positive])}",
      self(),
      %{
        "clientId" => "tab-1",
        "clientKind" => "web",
        "visible" => front?,
        "focused" => front?,
        "recentlyInteracted" => false,
        "scopes" => [%{"type" => "provider-status"}],
        "observedAt" => HalC2.Orchestration.Entities.now()
      }
    )

    :sys.get_state(HalC2.BackgroundPolicy)
    assert HalC2.ProviderUsageLimits.wanted?() == front?
    Map.put(context, :checks_before, checks(context))
  end

  defp consume(context, input) do
    {reply, context} = World.call(context, "provider.consumeResetCredit", input)
    Map.put(context, :reply, reply)
  end

  # A redemption after which that many of the reads confirming it fail.
  defp redeem_with_failed_reads(context, count) do
    File.write!(System.get_env("FAKE_CODEX_LIMITS_FAIL"), "#{count}")
    context = consume(context, %{"instanceId" => "codex"})
    assert File.read!(System.get_env("FAKE_CODEX_LIMITS_FAIL")) == "0"
    context
  end

  # Anthropic's side of Claude's banked resets, for a saved login of the scenario's own.
  defp claude_credits(context, grants) do
    ExUnit.Callbacks.on_exit(&FakeClaudeCredits.stop/0)
    FakeClaudeCredits.start(context.fakes.dir, grants)
  end

  defp bank_claude(context, grants) do
    fake = claude_credits(context, grants)

    context
    |> limits()
    |> Map.merge(%{claude_credits: fake, reset_instance: "claudeAgent"})
  end

  defp claude_reset(limits, label),
    do: Enum.find(limits["resetCredits"]["options"], &(&1["label"] == label))

  # Neither the sign-in token nor the organization reaches a client.
  defp assert_private(context) do
    {providers, context} = World.provider_list(context)
    sent = JSON.encode!(providers) <> inspect(context[:reply])
    for secret <- FakeClaudeCredits.private(), do: refute(sent =~ secret)
    context
  end

  # The login Codex saves in its home, for a ChatGPT workspace.
  defp sign_in_to(context, workspace) do
    write_json(Path.join([context.fakes.dir, "codex-login", "auth.json"]), %{
      "tokens" => %{"account_id" => "ws-" <> workspace}
    })

    context
  end

  defp consumed(context), do: Path.join(context.fakes.dir, "consumed")
  defp second_consumed(context), do: Path.join(context.fakes.dir, "consumed-work")

  # A Codex instance settings add, whose redemptions the fake logs apart from the built-in's.
  defp second_codex_instance(context, enabled) do
    World.merge_settings(%{
      "providerInstances" => %{
        "codex-work" => %{
          "driver" => "codex",
          "enabled" => enabled,
          "environment" => [
            %{"name" => "FAKE_CODEX_CONSUME_LOG", "value" => second_consumed(context)}
          ]
        }
      }
    })
  end

  defp script(context, name, body) do
    path = Path.join(context.fakes.dir, name)
    File.write!(path, "#!/bin/sh\n" <> body <> "\n")
    File.chmod!(path, 0o755)
    path
  end

  # Serves the fake hub (once per scenario) and adds it to the CLIProxyAPI
  # plugin, as its page does. `extra` may switch it off, or drop its key
  # after adding (a hub whose key the plugin has lost).
  defp add_hub(context, extra \\ %{}) do
    context = serve_hub(context)
    {id, context} = HubSetup.add_hub(context, context.hub.url, "hub-key", extra)
    context = Map.put(context, :hub, Map.put(context.hub, :id, id))

    if extra["managementKey"] == "", do: HubSetup.drop_hub_key(id)
    context
  end

  defp serve_hub(%{hub: _} = context), do: context

  defp serve_hub(context) do
    state =
      ExUnit.Callbacks.start_supervised!(
        Supervisor.child_spec({Agent, fn -> %{} end}, id: :fake_hub_state)
      )

    server =
      ExUnit.Callbacks.start_supervised!(
        Supervisor.child_spec(
          {Bandit, plug: {Hub, %{test: self(), state: state}}, port: 0, ip: :loopback},
          id: :fake_hub
        )
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    Map.put(context, :hub, %{url: "http://127.0.0.1:#{port}", state: state})
  end

  # `address` on the fake hub.
  defp at_hub(context, address),
    do: context.hub.url <> String.replace_prefix(address, origin(address), "")

  defp origin(address), do: Regex.run(~r"^https?://[^/]+", address) |> hd()

  defp add_hub_at(context, address, key, label) do
    url = at_hub(context, address)
    {id, context} = HubSetup.add_hub(context, url, key, %{"label" => label})
    added = %{id: id, address: address, url: url, key: key, label: label}
    Map.update(context, :hubs_added, [added], &(&1 ++ [added]))
  end

  # The plugin's page lists exactly `hubs`, and Limits reads each at its own address
  # with its own key.
  defp assert_hubs(context, hubs) do
    {view, context} = HubSetup.call!(context, "status")

    assert Enum.sort(Enum.map(view["hubs"], &{&1["id"], &1["url"], &1["label"]})) ==
             Enum.sort(Enum.map(hubs, &{&1.id, &1.url, &1.label}))

    put_hub(context, :keys, Map.new(hubs, &{URI.parse(&1.url).path, &1.key}))
    sources = read_hubs()

    assert Enum.sort(Enum.map(sources, &{&1["id"], &1["label"]})) ==
             Enum.sort(Enum.map(hubs, &{&1.id, &1.label}))

    for source <- sources do
      refute Map.has_key?(source, "error")
      assert [_, _] = source["accounts"]
    end

    context
  end

  defp asked_paths do
    receive do
      {:hub, path, _} -> [path | asked_paths()]
    after
      0 -> []
    end
  end

  defp hub_claude_window([%{"accounts" => accounts}], id) do
    limits = Enum.find(accounts, &(&1["id"] == "claude-b"))["usageLimits"]
    Enum.find(limits["windows"], &(&1["id"] == id))
  end

  defp put_hub(context, key, value) do
    Agent.update(context.hub.state, &Map.put(&1, key, value))
    context
  end

  # Reads every hub now and returns what clients are shown.
  defp read_hubs do
    :ok = HalC2.UsageLimitSources.refresh()
    HalC2.UsageLimitSources.current()
  end

  defp watch_config(context) do
    {_, context} = World.provider_list(context)
    context
  end

  defp key_path(context), do: HubSetup.hub_key_path(context.hub.id)

  defp drain_hub do
    receive do
      {:hub, _, _} -> drain_hub()
    after
      0 -> :ok
    end
  end

  # Waits out the hub reads and redemptions the source service already queued,
  # then drops what they sent this scenario. Reads and redemptions run one at a
  # time in that process, so the state call is answered only after them, and
  # the hub reported each request here before it answered it. A bare drain
  # races a read still in flight: its requests land after the drain and look
  # like traffic from whatever the step does next.
  defp settle_hub do
    :sys.get_state(HalC2.UsageLimitSources, 120_000)
    drain_hub()
  end

  # --- Grok, Cursor and OpenCode Go ------------------------------------------------

  step ~r/^(?<provider>Cursor|Grok|OpenCode Go) is signed in with a subscription$/,
       %{args: [provider]} = context do
    dir = Path.join(context.mc.home, "vendor-auth")

    case provider do
      "Grok" ->
        write_json(Path.join(dir, ".grok/auth.json"), %{
          "https://accounts.x.ai/sign-in" => %{"key" => "vendor-token"}
        })

        vendor_instance(context, "grok", %{"GROK_HOME" => Path.join(dir, ".grok")})

      "Cursor" ->
        write_json(Path.join(dir, "config/cursor/auth.json"), %{"accessToken" => "vendor-token"})

        context
        |> vendor_instance("cursor", %{"XDG_CONFIG_HOME" => Path.join(dir, "config")})
        |> tap(&merge_vendor_config(&1, "cursor", %{"apiEndpoint" => &1.vendor}))

      "OpenCode Go" ->
        write_json(Path.join(dir, "data/opencode/auth.json"), %{
          "opencode-go" => %{"type" => "api", "key" => "vendor-token"}
        })

        vendor_instance(context, "opencode", %{"XDG_DATA_HOME" => Path.join(dir, "data")})
    end
  end

  step "a Cursor account is on a unified usage plan", context do
    dir = Path.join(context.mc.home, "vendor-auth/config")
    write_json(Path.join(dir, "cursor/auth.json"), %{"accessToken" => "vendor-token"})

    context
    |> vendor_instance("cursor", %{"XDG_CONFIG_HOME" => dir})
    |> tap(&merge_vendor_config(&1, "cursor", %{"apiEndpoint" => &1.vendor <> "/unified"}))
  end

  step "HAL-C2 reads its usage limits", context do
    Mc.ensure(HalC2.ProviderUsageLimits)

    {_, context} =
      World.call!(context, "server.refreshProviders", %{"instanceId" => context.vendor_instance})

    assert_received {:vendor, "/unified/aiserver.v1.DashboardService/GetCurrentPeriodUsage"}
    context
  end

  step "the plan is shown as a single unified meter rather than duplicated across pools",
       context do
    {limits, context} = usage_limits(context, "cursor")
    refute Map.has_key?(limits, "unavailable")

    assert [%{"kind" => "monthly", "usedPercent" => 1.77, "resetsAt" => resets_at}] =
             limits["windows"]

    assert resets_at == "2026-09-21T14:13:20.000Z"
    context
  end

  # Off macOS a Cursor login that is not in a file is its "memory" store. A file left by
  # an earlier login must not be read.
  step "Cursor is signed in through the system keychain", context do
    dir = Path.join(context.mc.home, "vendor-auth")
    write_json(Path.join(dir, "config/cursor/auth.json"), %{"accessToken" => "vendor-token"})
    store = if match?({:unix, :darwin}, :os.type()), do: "default", else: "memory"

    context
    |> vendor_instance("cursor", %{
      "XDG_CONFIG_HOME" => Path.join(dir, "config"),
      "AGENT_CLI_CREDENTIAL_STORE" => store
    })
    |> tap(&merge_vendor_config(&1, "cursor", %{"apiEndpoint" => &1.vendor}))
  end

  step "Cursor says usage needs a file-based login", context do
    {limits, context} = usage_limits(context, "cursor")

    assert %{"windows" => [], "unavailable" => %{"reason" => "unsupported", "message" => message}} =
             limits

    assert message == "Cursor usage requires a file-based login or CURSOR_AUTH_TOKEN."
    context
  end

  step "Grok is connected with an explicit API key", context do
    # A grok.com sign-in is stored too: the explicit key decides whose quota it is.
    home = Path.join(context.mc.home, "vendor-auth/.grok")

    write_json(Path.join(home, "auth.json"), %{
      "https://accounts.x.ai/sign-in" => %{"key" => "vendor-token"}
    })

    vendor_instance(context, "grok", %{"GROK_HOME" => home, "XAI_API_KEY" => "xai-key"})
  end

  step "OpenCode runs on an external server", context do
    data = Path.join(context.mc.home, "vendor-auth/data")

    write_json(Path.join(data, "opencode/auth.json"), %{
      "opencode-go" => %{"type" => "api", "key" => "vendor-token"}
    })

    context = vendor_instance(context, "opencode", %{"XDG_DATA_HOME" => data})
    merge_vendor_config(context, "opencode", %{"serverUrl" => "http://127.0.0.1:4096"})
    context
  end

  step "the MC checks limits", context do
    Mc.ensure(HalC2.ProviderUsageLimits)

    {_, context} =
      World.call!(context, "server.refreshProviders", %{"instanceId" => context.vendor_instance})

    context
  end

  step ~r/^(?<provider>Cursor|Grok|OpenCode Go) reports its (?<windows>.+)$/,
       %{args: [provider, _windows]} = context do
    {limits, context} = usage_limits(context, context.vendor_instance)
    refute Map.has_key?(limits, "unavailable")

    shown = for w <- limits["windows"], do: {w["id"], w["kind"], w["label"], w["usedPercent"]}

    case provider do
      "Cursor" ->
        assert shown == [
                 {"apiPercentUsed", "monthly", "Monthly · API", 20},
                 {"autoPercentUsed", "monthly", "Monthly · Auto", 30},
                 {"totalPercentUsed", "monthly", "Monthly", 50}
               ]

        assert Enum.all?(limits["windows"], &(&1["resetsAt"] == "2026-09-21T14:13:20.000Z"))

      "Grok" ->
        assert shown == [{"subscription", "monthly", "Monthly", 35}]
        assert window(limits, "subscription")["resetsAt"] == "2026-10-01T00:00:00.000Z"

      "OpenCode Go" ->
        assert shown == [
                 {"go_rolling", "session", "Go · Session", 10},
                 {"go_weekly", "weekly", "Go · Weekly", 25},
                 {"go_monthly", "monthly", "Go · Monthly", 40}
               ]

        assert window(limits, "go_rolling")["windowDurationMins"] == 300
    end

    context
  end

  step "Grok is signed in with a subscription as {string}", %{args: [email]} = context do
    dir = Path.join(context.mc.home, "vendor-auth")

    write_json(Path.join(dir, ".grok/auth.json"), %{
      "https://accounts.x.ai/sign-in" => %{"key" => "vendor-token", "email" => email}
    })

    vendor_instance(context, "grok", %{"GROK_HOME" => Path.join(dir, ".grok")})
  end

  step "Grok's limits name the account {string}", %{args: [email]} = context do
    # The probe records the account with a cast the refresh does not wait for.
    :sys.get_state(HalC2.ProviderUsageLimits)
    {providers, context} = World.provider_list(context)
    grok = Enum.find(providers, &(&1["instanceId"] == context.vendor_instance))
    assert grok["auth"]["email"] == email
    assert [%{"id" => "subscription"}] = grok["usageLimits"]["windows"]
    context
  end

  step "Grok is signed in with a subscription and has not used any metered credit yet",
       context do
    dir = Path.join(context.mc.home, "vendor-auth")

    write_json(Path.join(dir, ".grok/auth.json"), %{
      "https://accounts.x.ai/sign-in" => %{"key" => "vendor-token"}
    })

    context = vendor_instance(context, "grok", %{"GROK_HOME" => Path.join(dir, ".grok")})
    World.put_app_env(:grok_billing_url, context.vendor <> "/grok/billing-incomplete")
    context
  end

  step ~r/^xAI reports (?<period>a complete weekly billing period|a complete monthly billing period|an incomplete billing period) without a usage percentage$/,
       %{args: [period]} = context do
    path =
      case period do
        "a complete weekly billing period" -> "/grok/billing-weekly-unused"
        "a complete monthly billing period" -> "/grok/billing-monthly-unused"
        "an incomplete billing period" -> "/grok/billing-incomplete"
      end

    World.put_app_env(:grok_billing_url, context.vendor <> path)
    context
  end

  step "xAI reports a complete monthly billing period with a usage percentage that is not a number",
       context do
    path = "/grok/billing-monthly-malformed"
    World.put_app_env(:grok_billing_url, context.vendor <> path)
    Map.put(context, :vendor_reply, path)
  end

  step "the user opens Limits", context do
    Mc.ensure(HalC2.ProviderUsageLimits)

    payload =
      if context[:vendor_instance],
        do: %{"instanceId" => context.vendor_instance},
        else: %{}

    {_, context} = World.call!(context, "server.refreshProviders", payload)
    context
  end

  # Clients word limits with no windows and no refusal as this notice.
  step "Grok's account is listed with the notice {string}", %{args: [_notice]} = context do
    {limits, context} = usage_limits(context, "grok")
    assert %{"windows" => []} = limits
    refute Map.has_key?(limits, "unavailable")
    Map.put(context, :grok_limits, limits)
  end

  step "it is not reported as not supported", context do
    refute match?(%{"unavailable" => %{"reason" => "unsupported"}}, context.grok_limits)
    context
  end

  step ~r/^Grok's (?<kind>weekly|monthly) window reads 0% used with its reset time$/,
       %{args: [kind]} = context do
    {limits, context} = usage_limits(context, "grok")
    refute Map.has_key?(limits, "unavailable")
    assert [%{"kind" => ^kind, "usedPercent" => 0, "resetsAt" => resets}] = limits["windows"]
    ends = %{"weekly" => "2026-10-05", "monthly" => "2026-10-01"}
    assert resets == ends[kind] <> "T00:00:00.000Z"
    context
  end

  step "Grok's limits are reported as not supported for this account", context do
    {limits, context} = usage_limits(context, "grok")
    assert %{"windows" => [], "unavailable" => %{"reason" => "unsupported"}} = limits

    # A key or custom config is refused the same way before any request, so a scenario
    # about what xAI replied also needs that reply to have been read.
    if path = context[:vendor_reply], do: assert_received({:vendor, ^path})
    context
  end

  step "OpenCode's limits are reported as not available", context do
    {limits, context} = usage_limits(context, "opencode")
    assert %{"windows" => [], "unavailable" => %{"reason" => "unsupported"}} = limits
    context
  end

  @vendor_variables %{
    "grok" => ~w(GROK_ XAI_),
    "cursor" => ~w(CURSOR_ AGENT_CLI_ HAL_C2_CURSOR_),
    "opencode" => ~w(OPENCODE_)
  }

  # An enabled `providerInstances` entry for a built-in ACP agent, run by the fake
  # agent, with `env` on the instance and the vendor endpoints pointed at the fake.
  # The MC lays an instance's environment over the host's, so each of the vendor's
  # variables the host has is emptied there, leaving only the sign-in the scenario gives.
  defp vendor_instance(context, id, env) do
    emptied =
      for {name, _} <- System.get_env(),
          String.starts_with?(name, @vendor_variables[id]),
          into: %{},
          do: {name, ""}

    env = Map.merge(emptied, env)
    context = context |> World.fake_providers() |> serve_vendor()
    commands = Application.get_env(:hal_c2, :acp_commands, %{})
    World.put_app_env(:acp_commands, Map.put(commands, id, [context.fakes.acp]))
    World.put_app_env(:grok_billing_url, context.vendor <> "/grok/billing")
    World.put_app_env(:opencode_go_usage_url, context.vendor <> "/opencode/usage")
    ExUnit.Callbacks.on_exit(fn -> HalC2.Acp.forget(id) end)

    World.merge_settings(%{
      "providerInstances" => %{
        id => %{
          "driver" => id,
          "enabled" => true,
          "environment" => for({name, value} <- env, do: %{"name" => name, "value" => value})
        }
      }
    })

    Map.put(context, :vendor_instance, id)
  end

  defp merge_vendor_config(_context, id, config),
    do: World.merge_settings(%{"providerInstances" => %{id => %{"config" => config}}})

  defp serve_vendor(%{vendor: _} = context), do: context

  defp serve_vendor(context) do
    server =
      ExUnit.Callbacks.start_supervised!(
        Supervisor.child_spec({Bandit, plug: {Vendor, self()}, port: 0, ip: :loopback},
          id: :fake_vendor
        )
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    Map.put(context, :vendor, "http://127.0.0.1:#{port}")
  end

  defp write_json(path, value) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, JSON.encode!(value))
  end
end
