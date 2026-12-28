defmodule HalC2.ProviderUsageLimitsTest do
  use ExUnit.Case, async: false

  import Bitwise, only: [&&&: 2]
  import ExUnit.CaptureLog

  alias HalC2.ProviderUsageLimits, as: Limits
  alias HalC2.ProviderUsageLimits.{Claude, ClaudeResetCredits, Codex}
  alias HalC2.Test.Env
  alias HalC2.Test.FakeClaudeCredits, as: Credits
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @fake_codex Path.expand("../support/fake_codex.py", __DIR__)
  @fake_claude Path.expand("../support/fake_claude.py", __DIR__)

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :codex_command, ["python3", @fake_codex])
    Application.put_env(:hal_c2, :claude_command, ["python3", @fake_claude])
    System.put_env("FAKE_CODEX_CONSUME_LOG", Path.join(dir, "consumed"))

    on_exit(fn ->
      Application.delete_env(:hal_c2, :codex_command)
      Application.delete_env(:hal_c2, :claude_command)

      for var <-
            ~w(FAKE_CODEX_CONSUME_LOG FAKE_CODEX_CONSUME_FAIL FAKE_CODEX_ACCOUNT FAKE_CLAUDE_USAGE),
          do: System.delete_env(var)
    end)

    start_supervised!(HalC2.Settings)
    %{dir: dir}
  end

  defp start do
    start_supervised!(HalC2.ProviderUsageLimits)
    # Waits for the boot probe.
    :ok = Limits.refresh([])
  end

  test "probes shape Codex windows and credits and Claude's session, weekly and model weeklies" do
    :ok = HalC2.Settings.watch(self())
    start()
    assert_receive {:hal_c2_providers_changed, _}, 5_000

    codex = Limits.get("codex")

    # The main bucket wins over the legacy snapshot naming Spark; `secondary` without a
    # duration is the weekly one on a paid plan.
    assert codex["windows"] == [
             %{
               "id" => "primary",
               "kind" => "session",
               "label" => "Session",
               "usedPercent" => 42,
               "windowDurationMins" => 300,
               "resetsAt" => "2026-09-21T14:13:20.000Z"
             },
             %{
               "id" => "secondary",
               "kind" => "weekly",
               "label" => "Weekly",
               "usedPercent" => 10.5,
               "windowDurationMins" => 7 * 24 * 60,
               "resetsAt" => "2026-09-27T09:06:40.000Z"
             }
           ]

    assert codex["resetCredits"] == %{
             "availableCount" => 2,
             "nextExpiresAt" => "2026-11-18T11:06:40.000Z"
           }

    claude = Limits.get("claudeAgent")

    assert [
             %{"id" => "five_hour", "kind" => "session", "usedPercent" => 30} = five,
             %{"id" => "seven_day", "kind" => "weekly", "usedPercent" => 55.5} = week,
             %{"id" => "seven_day_fable_1", "label" => "Weekly · Fable 1", "usedPercent" => 12} =
               scoped
           ] = claude["windows"]

    assert five["resetsAt"] == "2026-09-24T15:00:00.123Z"
    refute Map.has_key?(week, "resetsAt")
    assert scoped["resetsAt"] == "2026-09-30T00:00:00.000Z"

    entries = HalC2.Environment.providers()
    assert %{"usageLimits" => ^codex} = Enum.find(entries, &(&1["instanceId"] == "codex"))
  end

  test "a turn's updates merge by window id onto what the probe drew" do
    start()

    # The overage-included bucket takes the model name the probe saw; a window sent
    # without its reset keeps the known one.
    Limits.claude_event("claudeAgent", %{
      "rateLimitType" => "seven_day_overage_included",
      "utilization" => 0.2,
      "resetsAt" => 1_790_000_000
    })

    Limits.claude_event("claudeAgent", %{"rateLimitType" => "five_hour", "utilization" => 0.5})
    Limits.claude_event("claudeAgent", %{"rateLimitType" => "overage", "utilization" => 0.9})
    :sys.get_state(Limits)

    windows = Map.new(Limits.get("claudeAgent")["windows"], &{&1["id"], &1})
    assert windows["seven_day_fable_1"]["usedPercent"] == 20.0
    assert windows["seven_day_fable_1"]["resetsAt"] == "2026-09-21T14:13:20.000Z"
    assert windows["five_hour"]["usedPercent"] == 50.0
    assert windows["five_hour"]["resetsAt"] == "2026-09-24T15:00:00.123Z"
    assert map_size(windows) == 3

    # Codex's notification is partial: Spark's allowance never lands on the main rows,
    # and credits the probe read stay.
    before = Limits.get("codex")

    Limits.update(
      "codex",
      Codex.windows(%{"limitId" => "codex_spark", "primary" => %{"usedPercent" => 1}})
    )

    Limits.update("codex", Codex.windows(%{"primary" => %{"usedPercent" => 43}}))
    :sys.get_state(Limits)

    after_update = Limits.get("codex")
    assert [%{"id" => "primary", "usedPercent" => 43} = primary, _] = after_update["windows"]
    assert primary["resetsAt"] == hd(before["windows"])["resetsAt"]
    assert after_update["resetCredits"] == before["resetCredits"]
  end

  test "turns on two instances of one driver keep their own windows" do
    start()

    Limits.update(
      "codex",
      Codex.windows(%{"limitId" => "codex", "primary" => %{"usedPercent" => 42}})
    )

    Limits.update(
      "codex-work",
      Codex.windows(%{"limitId" => "codex", "primary" => %{"usedPercent" => 77}})
    )

    Limits.claude_event("claudeAgent", %{"rateLimitType" => "five_hour", "utilization" => 0.3})

    Limits.claude_event("claude-work", %{"rateLimitType" => "five_hour", "utilization" => 0.9})
    :sys.get_state(Limits)

    assert [%{"id" => "primary", "usedPercent" => 42}, _] = Limits.get("codex")["windows"]
    assert [%{"id" => "primary", "usedPercent" => 77}] = Limits.get("codex-work")["windows"]

    claude = Map.new(Limits.get("claudeAgent")["windows"], &{&1["id"], &1})
    work = Map.new(Limits.get("claude-work")["windows"], &{&1["id"], &1})
    assert round(claude["five_hour"]["usedPercent"]) == 30
    assert round(work["five_hour"]["usedPercent"]) == 90
  end

  # The overage bucket's name is the one each instance's own probe saw (seeded
  # here as two probes would leave it), so one account's overage event never
  # lands on the other's model-scoped window.
  test "each instance's overage event takes its own probe's bucket name" do
    start()

    :sys.replace_state(Limits, fn state ->
      %{state | claude_names: %{"claudeAgent" => "Fable 1", "claude-work" => "Opus 2"}}
    end)

    for {instance, used} <- [{"claudeAgent", 0.2}, {"claude-work", 0.7}] do
      Limits.claude_event(instance, %{
        "rateLimitType" => "seven_day_overage_included",
        "utilization" => used,
        "resetsAt" => 1_790_000_000
      })
    end

    :sys.get_state(Limits)

    personal = Map.new(Limits.get("claudeAgent")["windows"], &{&1["id"], &1})
    work = Map.new(Limits.get("claude-work")["windows"], &{&1["id"], &1})

    assert personal["seven_day_fable_1"]["usedPercent"] == 20.0
    assert work["seven_day_opus_2"]["usedPercent"] == 70.0
    refute Map.has_key?(personal, "seven_day_opus_2")
    refute Map.has_key?(work, "seven_day_fable_1")
  end

  # A turn carried from elsewhere can name an instance settings here do not
  # know: both runtimes publish its quota onto the built-in driver instead of
  # a phantom entry no probe will ever refresh. Driven through each runtime's
  # own message entry, against settings with no added instances.
  test "an update from an instance settings do not know lands on the built-in driver" do
    start()

    # Attribution is resolved once, where the instance is captured: a turn
    # naming an unknown instance is captured as the built-in driver.
    assert {:ok, %{instance: "codex"} = codex_state} =
             HalC2.Codex.ThreadRuntime.code_change(
               0,
               %{turn: %{ids: %{instance: "codex-gone"}}, v: 0},
               nil
             )

    assert {:noreply, _} =
             HalC2.Codex.ThreadRuntime.handle_info(
               {:json_rpc, nil,
                {:notification, "account/rateLimits/updated",
                 %{
                   "rateLimits" => %{
                     "limitId" => "codex",
                     "primary" => %{"usedPercent" => 88, "windowDurationMins" => 300}
                   }
                 }}},
               codex_state
             )

    assert {:noreply, _} =
             HalC2.Claude.ThreadRuntime.handle_info(
               {:claude, nil,
                {:message,
                 %{
                   "type" => "rate_limit_event",
                   "rate_limit_info" => %{
                     "rateLimitType" => "five_hour",
                     "utilization" => 0.66,
                     "resetsAt" => 1_790_000_000
                   }
                 }}},
               %{turn: nil, wake: nil, last_ids: %{instance: "claude-gone"}}
             )

    :sys.get_state(Limits)

    assert [%{"id" => "primary", "usedPercent" => 88} | _] = Limits.get("codex")["windows"]
    assert Limits.get("codex-gone") == nil

    claude = Map.new(Limits.get("claudeAgent")["windows"], &{&1["id"], &1})
    assert claude["five_hour"]["usedPercent"] == 66.0
    assert Limits.get("claude-gone") == nil
  end

  # A sandboxed review's agent (#1412) runs on its sandbox's API key, not this
  # machine's account: what it reports of its quota is not this machine's.
  test "a sandboxed review's quota leaves this machine's account alone" do
    start()

    assert {:noreply, _} =
             HalC2.Codex.ThreadRuntime.handle_info(
               {:json_rpc, nil,
                {:notification, "account/rateLimits/updated",
                 %{
                   "rateLimits" => %{
                     "limitId" => "codex",
                     "primary" => %{"usedPercent" => 88, "windowDurationMins" => 300}
                   }
                 }}},
               %{instance: "codex", turn: nil, sandboxed: true, v: 0}
             )

    for state <- [
          %{
            turn: %{sandbox: true, ids: %{instance: "claudeAgent"}},
            interrupted: false,
            wake: nil,
            last_ids: nil
          },
          %{turn: nil, wake: nil, last_ids: %{instance: "claudeAgent"}, launch: %{sandbox: true}}
        ] do
      assert {:noreply, _} =
               HalC2.Claude.ThreadRuntime.handle_info(
                 {:claude, nil,
                  {:message,
                   %{
                     "type" => "rate_limit_event",
                     "rate_limit_info" => %{
                       "rateLimitType" => "five_hour",
                       "utilization" => 0.66,
                       "resetsAt" => 1_790_000_000
                     }
                   }}},
                 state
               )
    end

    :sys.get_state(Limits)
    # What the boot probe of this machine's accounts found stands.
    used = fn instance ->
      for window <- (Limits.get(instance) || %{})["windows"] || [], do: window["usedPercent"]
    end

    refute 88 in used.("codex")
    refute 66.0 in used.("claudeAgent")
  end

  # An upgrade that lands while a turn runs has no `:instance` in the old
  # state; the turn's own ids say whose quota its updates are.
  test "a Codex runtime upgraded mid-turn keeps that turn's instance" do
    start()

    {:ok, _} =
      HalC2.Settings.update(
        &put_in(&1, [Access.key("providerInstances", %{}), "codex-work"], %{
          "driver" => "codex"
        })
      )

    assert {:ok, %{instance: "codex-work"} = upgraded} =
             HalC2.Codex.ThreadRuntime.code_change(
               0,
               %{turn: %{ids: %{instance: "codex-work"}}, v: 0},
               nil
             )

    assert {:ok, %{instance: nil}} =
             HalC2.Codex.ThreadRuntime.code_change(0, %{turn: nil, v: 0}, nil)

    assert {:noreply, _} =
             HalC2.Codex.ThreadRuntime.handle_info(
               {:json_rpc, nil,
                {:notification, "account/rateLimits/updated",
                 %{
                   "rateLimits" => %{
                     "limitId" => "codex",
                     "primary" => %{"usedPercent" => 88, "windowDurationMins" => 300}
                   }
                 }}},
               upgraded
             )

    :sys.get_state(Limits)

    assert [%{"id" => "primary", "usedPercent" => 88} | _] =
             Limits.get("codex-work")["windows"]

    assert [%{"id" => "primary", "usedPercent" => 42} | _] = Limits.get("codex")["windows"]
  end

  # A runtime that started after the thread's last turn knows no turn ids;
  # quota its background work reports joins that turn's instance, recovered
  # from the thread the same way its other between-turns work recovers it.
  test "Claude quota after a restart joins the thread's latest turn's instance",
       %{dir: dir} do
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start()

    {:ok, _} =
      HalC2.Settings.update(
        &put_in(&1, [Access.key("providerInstances", %{}), "claude-work"], %{
          "driver" => "claudeAgent"
        })
      )

    run = %{
      "id" => "run-1",
      "ordinal" => 1,
      "providerInstanceId" => "claude-work",
      "activeAttemptId" => "att-1",
      "rootNodeId" => "root-1",
      "providerThreadId" => "pth-1"
    }

    {:ok, _} =
      HalC2.Streams.commit("th-limits", :thread, [
        {"thread", "th-limits", HalC2.Patch.diff(nil, %{"id" => "th-limits", "title" => "t"})},
        {"run", "run-1", HalC2.Patch.diff(nil, run)}
      ])

    assert {:noreply, %{last_ids: %{instance: "claude-work"}}} =
             HalC2.Claude.ThreadRuntime.handle_info(
               {:claude, nil,
                {:message,
                 %{
                   "type" => "rate_limit_event",
                   "rate_limit_info" => %{
                     "rateLimitType" => "five_hour",
                     "utilization" => 0.66,
                     "resetsAt" => 1_790_000_000
                   }
                 }}},
               %{turn: nil, wake: nil, last_ids: nil, thread_id: "th-limits"}
             )

    :sys.get_state(Limits)

    work = Map.new(Limits.get("claude-work")["windows"], &{&1["id"], &1})
    assert work["five_hour"]["usedPercent"] == 66.0
  end

  # The same recovery on Codex's side: upgraded between turns there is no
  # captured instance yet, and a late update from the still-connected
  # app-server recovers the latest turn's instance from the thread.
  test "Codex quota after a between-turns upgrade joins the latest turn's instance",
       %{dir: dir} do
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start()

    {:ok, _} =
      HalC2.Settings.update(
        &put_in(&1, [Access.key("providerInstances", %{}), "codex-work"], %{
          "driver" => "codex"
        })
      )

    run = %{
      "id" => "run-1",
      "ordinal" => 1,
      "providerInstanceId" => "codex-work",
      "activeAttemptId" => "att-1",
      "rootNodeId" => "root-1",
      "providerThreadId" => "pth-1"
    }

    {:ok, _} =
      HalC2.Streams.commit("th-limits", :thread, [
        {"thread", "th-limits", HalC2.Patch.diff(nil, %{"id" => "th-limits", "title" => "t"})},
        {"run", "run-1", HalC2.Patch.diff(nil, run)}
      ])

    assert {:ok, %{instance: nil} = upgraded} =
             HalC2.Codex.ThreadRuntime.code_change(
               0,
               %{turn: nil, thread_id: "th-limits", v: 0},
               nil
             )

    assert {:noreply, %{instance: "codex-work"}} =
             HalC2.Codex.ThreadRuntime.handle_info(
               {:json_rpc, nil,
                {:notification, "account/rateLimits/updated",
                 %{
                   "rateLimits" => %{
                     "limitId" => "codex",
                     "primary" => %{"usedPercent" => 88, "windowDurationMins" => 300}
                   }
                 }}},
               upgraded
             )

    :sys.get_state(Limits)

    assert [%{"id" => "primary", "usedPercent" => 88} | _] =
             Limits.get("codex-work")["windows"]

    assert [%{"id" => "primary", "usedPercent" => 42} | _] = Limits.get("codex")["windows"]
  end

  # Attribution is pinned where the instance is captured: removing the
  # instance from settings while its turn runs does not move the rest of
  # that turn's quota onto the built-in account.
  test "an instance removed mid-turn does not re-attribute the turn" do
    start()

    add = fn id, driver ->
      {:ok, _} =
        HalC2.Settings.update(
          &put_in(&1, [Access.key("providerInstances", %{}), id], %{"driver" => driver})
        )
    end

    add.("codex-work", "codex")
    add.("claude-work", "claudeAgent")

    assert {:ok, %{instance: "codex-work"} = codex_state} =
             HalC2.Codex.ThreadRuntime.code_change(
               0,
               %{turn: %{ids: %{instance: "codex-work"}}, v: 0},
               nil
             )

    claude_event = fn used ->
      {:claude, nil,
       {:message,
        %{
          "type" => "rate_limit_event",
          "rate_limit_info" => %{
            "rateLimitType" => "five_hour",
            "utilization" => used,
            "resetsAt" => 1_790_000_000
          }
        }}}
    end

    assert {:noreply, claude_state} =
             HalC2.Claude.ThreadRuntime.handle_info(
               claude_event.(0.5),
               %{
                 turn: %{ids: %{instance: "claude-work"}},
                 interrupted: false,
                 wake: nil,
                 last_ids: nil
               }
             )

    {:ok, _} = HalC2.Settings.update(&Map.put(&1, "providerInstances", %{}))

    assert {:noreply, _} =
             HalC2.Codex.ThreadRuntime.handle_info(
               {:json_rpc, nil,
                {:notification, "account/rateLimits/updated",
                 %{
                   "rateLimits" => %{
                     "limitId" => "codex",
                     "primary" => %{"usedPercent" => 88, "windowDurationMins" => 300}
                   }
                 }}},
               codex_state
             )

    assert {:noreply, _} =
             HalC2.Claude.ThreadRuntime.handle_info(claude_event.(0.66), claude_state)

    :sys.get_state(Limits)

    assert [%{"id" => "primary", "usedPercent" => 88} | _] =
             Limits.get("codex-work")["windows"]

    assert [%{"id" => "primary", "usedPercent" => 42} | _] = Limits.get("codex")["windows"]

    work = Map.new(Limits.get("claude-work")["windows"], &{&1["id"], &1})
    assert work["five_hour"]["usedPercent"] == 66.0

    claude = Map.new(Limits.get("claudeAgent")["windows"], &{&1["id"], &1})
    assert round(claude["five_hour"]["usedPercent"]) == 30
  end

  # A cast in the mailbox across a hot upgrade still has the pre-instance
  # shape, from when every Claude event was the built-in's. It must land
  # there, not crash the process (and its ETS table with it).
  test "a pre-upgrade claude_event cast queued across the upgrade lands on the built-in" do
    start()
    pid = Process.whereis(Limits)
    :ok = :sys.suspend(pid)

    GenServer.cast(
      pid,
      {:claude_event,
       %{"rateLimitType" => "five_hour", "utilization" => 0.77, "resetsAt" => 1_790_000_000}}
    )

    :ok = :sys.change_code(pid, Limits, nil, :hot)
    :ok = :sys.resume(pid)
    _ = :sys.get_state(Limits)

    assert Process.whereis(Limits) == pid
    claude = Map.new(Limits.get("claudeAgent")["windows"], &{&1["id"], &1})
    assert claude["five_hour"]["usedPercent"] == 77.0
  end

  # A removed instance's bucket name goes with its published limits, so the
  # id being reused later cannot write under the old account's model name.
  test "a probe drops the bucket names of instances settings no longer have" do
    start()

    :sys.replace_state(Limits, fn state ->
      %{state | claude_names: %{"claudeAgent" => "Fable 1", "claude-gone" => "Opus 2"}}
    end)

    :ok = Limits.refresh([])

    assert :sys.get_state(Limits).claude_names == %{"claudeAgent" => "Fable 1"}
  end

  test "a provider's auth names the account its probe saw, so clients can merge it" do
    start()
    # The account arrives as a cast after the probe; a call after it has been handled.
    _ = :sys.get_state(Limits)

    assert %{
             "auth" => %{
               "status" => "authenticated",
               "email" => "me@example.com",
               "label" => "ChatGPT Pro 200 Subscription"
             }
           } =
             Limits.put(%{"instanceId" => "codex", "auth" => %{"status" => "authenticated"}})

    assert %{
             "auth" => %{
               "email" => "me@example.com",
               "type" => "max",
               "label" => "Claude Max Subscription"
             }
           } =
             Limits.put(%{
               "instanceId" => "claudeAgent",
               "auth" => %{"status" => "authenticated"}
             })
  end

  # Upstream #17711: one email in two workspaces is two accounts.
  test "an account is published with the workspace it is signed in to", %{dir: dir} do
    login = fn folder, name, json ->
      File.mkdir_p!(Path.join(dir, folder))
      File.write!(Path.join([dir, folder, name]), JSON.encode!(json))
      Path.join(dir, folder)
    end

    codex = &login.("codex", "auth.json", %{"tokens" => %{"account_id" => &1}})

    claude =
      &login.("claude", ".claude.json", %{
        "oauthAccount" => %{"emailAddress" => "me@example.com", "organizationUuid" => &1}
      })

    World.put_env("CODEX_HOME", codex.("personal"))
    World.put_env("CLAUDE_CONFIG_DIR", claude.("org-a"))
    # Codex names no workspace in its quota answer: its login does.
    start()

    shown = fn instance ->
      _ = :sys.get_state(Limits)
      entry = %{"instanceId" => instance, "auth" => %{"status" => "authenticated"}}
      Limits.put(entry)["auth"]
    end

    assert shown.("codex")["workspaceId"] == Limits.workspace_id("personal")
    assert shown.("claudeAgent")["workspaceId"] == Limits.workspace_id("org-a")

    codex.("business")
    claude.("org-b")
    :ok = Limits.refresh(["codex", "claudeAgent"])
    assert shown.("codex")["workspaceId"] == Limits.workspace_id("business")
    assert shown.("claudeAgent")["workspaceId"] == Limits.workspace_id("org-b")

    # A login kept outside the file: the quota answer names the workspace.
    File.rm!(Path.join(dir, "codex/auth.json"))
    World.put_env("FAKE_CODEX_WORKSPACE", "team")
    :ok = Limits.refresh(["codex"])
    assert shown.("codex")["workspaceId"] == Limits.workspace_id("team")

    # A Claude on a token of the environment does not run on the saved login.
    World.put_env("CLAUDE_CODE_OAUTH_TOKEN", "tok")
    :ok = Limits.refresh(["claudeAgent"])
    assert %{"email" => _} = auth = shown.("claudeAgent")
    refute Map.has_key?(auth, "workspaceId")
  end

  test "a workspace is published as a hash, and only of an id" do
    id = Limits.workspace_id("org-a")
    assert id =~ ~r/^[0-9a-f]+$/
    assert id == HalC2.Plugins.Host.workspace_id("org-a")
    assert id != Limits.workspace_id("org-b")
    for none <- [nil, "", 7], do: assert(Limits.workspace_id(none) == nil)
  end

  # Anthropic renamed Max 5x to Max and Max 20x to Ultra; the CLI still reports the old ids.
  test "a Claude subscription is labelled by its current plan name" do
    for {subscription, label} <- [
          {"claude_max_5x_subscription", "Claude Max Subscription"},
          {"max5", "Claude Max Subscription"},
          {"claude_max_20x_subscription", "Claude Ultra Subscription"},
          {"max20", "Claude Ultra Subscription"},
          {"max", "Claude Max Subscription"}
        ] do
      assert Claude.account(%{"subscriptionType" => subscription}) ==
               %{"type" => subscription, "label" => label}
    end
  end

  test "API key accounts are unsupported and ignore turn updates" do
    System.put_env("FAKE_CODEX_ACCOUNT", "apiKey")
    System.put_env("FAKE_CLAUDE_USAGE", "unsupported")
    start()

    assert %{"windows" => [], "unavailable" => %{"reason" => "unsupported"}} = Limits.get("codex")
    assert %{"unavailable" => %{"reason" => "unsupported"}} = Limits.get("claudeAgent")

    Limits.update("codex", Codex.windows(%{"primary" => %{"usedPercent" => 43}}))
    :sys.get_state(Limits)
    assert %{"windows" => []} = Limits.get("codex")
  end

  test "a failed probe keeps the last good windows, and says why when there are none", %{
    dir: dir
  } do
    Application.put_env(:hal_c2, :codex_command, ["python3", Path.join(dir, "missing.py")])
    start()

    assert %{
             "unavailable" => %{
               "reason" => "probeFailed",
               "message" => "Codex could not be started to read usage."
             }
           } = Limits.get("codex")

    Application.put_env(:hal_c2, :codex_command, ["python3", @fake_codex])
    :ok = Limits.refresh(["codex"])
    good = Limits.get("codex")
    assert [_, _] = good["windows"]

    Application.put_env(:hal_c2, :codex_command, ["python3", Path.join(dir, "missing.py")])
    :ok = Limits.refresh(["codex"])
    assert Limits.get("codex") == good
  end

  # hal-c2/hal-c2#1372. The account, commands and limits go by the setup they were read for.
  describe "a failed Claude check" do
    setup %{dir: dir} do
      Env.put_system("CLAUDE_CONFIG_DIR", sign_in(dir, "personal", "org-a"))
      Env.put_system("FAKE_CLAUDE_COMMANDS", ~s(["compact", "review"]))
      for name <- ~w(ANTHROPIC_API_KEY FAKE_CLAUDE_EXIT_AT_START), do: Env.delete_system(name)
      on_exit(fn -> :persistent_term.erase({HalC2.Claude.Provider, :capabilities}) end)
      start()
      assert %{"auth" => %{"email" => "personal@example.com"}} = shown()
      :ok
    end

    test "keeps the last known account, commands and limits, and says so, until one succeeds" do
      good = Limits.get("claudeAgent")
      refute shown()["message"]

      for _ <- 1..2 do
        fail_check()
        shown = shown()
        assert %{"email" => "personal@example.com", "type" => "max"} = shown["auth"]
        assert ["compact", "review"] = commands(shown)
        assert shown["status"] == "ready"
        assert shown["message"] =~ "Claude's last status check failed."
        assert shown["checkedAt"] == good["checkedAt"]
        assert Limits.get("claudeAgent") == good
      end

      # `claude auth status` failing as well says it once.
      entry = Limits.put(HalC2.Claude.Provider.check_failed(shown(), good["checkedAt"]))
      assert entry["message"] == shown()["message"]
      assert Limits.account_checked_at("claudeAgent") == good["checkedAt"]

      :ok = Limits.refresh(["claudeAgent"])
      refute shown()["message"]
      assert shown()["checkedAt"] == "now"
    end

    test "shows only the failure once the setup that decides the account changed", %{dir: dir} do
      personal = System.get_env("CLAUDE_CONFIG_DIR")

      changes = [
        home: fn -> System.put_env("CLAUDE_CONFIG_DIR", sign_in(dir, "work", "org-a")) end,
        key: fn -> System.put_env("ANTHROPIC_API_KEY", "sk-ant-secret") end,
        organization: fn -> sign_in(dir, "personal", "org-b") end,
        settings: fn ->
          File.write!(
            Path.join(personal, "settings.json"),
            ~s({"env": {"ANTHROPIC_AUTH_TOKEN": "tok"}})
          )
        end
      ]

      for {what, change} <- changes do
        change.()
        fail_check()
        shown = shown()
        assert shown["auth"] == %{"status" => "unknown"}, "#{what}"
        assert shown["status"] == "warning"
        assert shown["message"] == "Claude Agent CLI failed while checking account status."
        assert commands(shown) == []
        assert %{"windows" => [], "unavailable" => %{}} = Limits.get("claudeAgent")
        refute Limits.account_checked_at("claudeAgent")
        refute inspect(:ets.tab2list(Limits)) =~ "sk-ant-secret"

        # Undone, and checked again.
        System.put_env("CLAUDE_CONFIG_DIR", personal)
        System.delete_env("ANTHROPIC_API_KEY")
        File.rm(Path.join(personal, "settings.json"))
        sign_in(dir, "personal", "org-a")
        :ok = Limits.refresh(["claudeAgent"])
        assert %{"auth" => %{"email" => "personal@example.com"}} = shown()
      end
    end

    test "notices a sign-in variable that changed while Claude's settings set it too" do
      settings = Path.join(System.get_env("CLAUDE_CONFIG_DIR"), "settings.json")
      File.write!(settings, ~s({"env": {"ANTHROPIC_API_KEY": "sk-ant-settings"}}))
      System.put_env("ANTHROPIC_API_KEY", "sk-ant-first")
      :ok = Limits.refresh(["claudeAgent"])
      # What the check found is still in the service's mailbox when a refresh answers.
      :sys.get_state(Limits)
      assert Limits.account_checked_at("claudeAgent")

      System.put_env("ANTHROPIC_API_KEY", "sk-ant-second")
      refute Limits.account_checked_at("claudeAgent")
    end

    test "keeps what a version before setups were recorded left" do
      forget({:checked, "claudeAgent"})
      fail_check()
      assert %{"status" => "ready", "auth" => %{"email" => "personal@example.com"}} = shown()

      # With no limits left there is nothing to date it by, so it goes.
      forget("claudeAgent")
      fail_check()
      assert %{"status" => "warning", "auth" => %{"status" => "unknown"}} = shown()
    end

    # The `initialize` read outlives its five minutes; the account it named does not go.
    test "of `claude auth status` alone keeps the account too, by its setup", %{dir: dir} do
      claude = Path.join(dir, "claude")

      File.write!(claude, """
      #!/bin/sh
      if [ "$1" = auth ]; then exec sleep 60; fi
      if [ "$1" = --version ]; then echo "2.1.400 (Claude Code)"; exit; fi
      exec python3 -u '#{@fake_claude}' "$@"
      """)

      File.chmod!(claude, 0o755)
      Env.put_app(:claude_command, [claude])
      Env.put_app(:claude_health_timeout_ms, 300)
      :ok = HalC2.Claude.Provider.load()
      :ok = Limits.refresh(["claudeAgent"])
      :persistent_term.erase({HalC2.Claude.Provider, :capabilities})
      :ok = HalC2.Settings.watch(self())

      assert %{"auth" => %{"email" => "personal@example.com"}, "status" => "ready"} =
               await_auth(&(to_string(&1["message"]) =~ "Claude's last status check failed."))

      # Another sign-in: nothing is known of it.
      sign_in(dir, "personal", "org-b")
      entry = HalC2.Claude.Provider.entry()
      assert entry["auth"] == %{"status" => "unknown"}
      assert entry["message"] =~ "Timed out while running command."
    end

    # The sign-in is read beside the entry, which changes once it is known.
    defp await_auth(done?) do
      entry = Limits.put(HalC2.Claude.Provider.entry())

      if done?.(entry) do
        entry
      else
        assert_receive {:hal_c2_providers_changed, _}
        await_auth(done?)
      end
    end

    # Only the service writes its table.
    defp forget(key) do
      :sys.replace_state(Limits, fn state ->
        :ets.delete(Limits, key)
        state
      end)
    end

    defp fail_check do
      System.put_env("FAKE_CLAUDE_EXIT_AT_START", "no such account")
      :ok = Limits.refresh(["claudeAgent"])
      System.delete_env("FAKE_CLAUDE_EXIT_AT_START")
    end

    defp shown do
      :sys.get_state(Limits)

      Limits.put(%{
        "instanceId" => "claudeAgent",
        "status" => "ready",
        "checkedAt" => "now",
        "auth" => %{"status" => "authenticated"}
      })
    end

    defp commands(entry),
      do: for(%{"name" => name} <- entry["slashCommands"] || [], name != "usage", do: name)

    # A Claude folder signed in as `who`, of `organization`.
    defp sign_in(dir, who, organization) do
      folder = Path.join(dir, "claude-#{who}")
      File.mkdir_p!(folder)

      account = %{"emailAddress" => "#{who}@example.com", "organizationUuid" => organization}
      File.write!(Path.join(folder, ".claude.json"), JSON.encode!(%{"oauthAccount" => account}))
      folder
    end
  end

  # A redemption holds the service longer than a refresh waits for it; the refresh used
  # to exit its caller (a client's Refresh, a login being moved here).
  test "a check asked for while the service is busy is made later, and its caller goes on" do
    start()
    before = Limits.get("codex")["checkedAt"]
    Application.put_env(:hal_c2, :limits_refresh_wait_ms, 20)
    on_exit(fn -> Application.delete_env(:hal_c2, :limits_refresh_wait_ms) end)

    :ok = :sys.suspend(Limits)
    assert :ok = Limits.refresh(["codex"])
    assert Limits.get("codex")["checkedAt"] == before

    :ok = :sys.resume(Limits)
    # This call lands after the check that was left waiting.
    :sys.get_state(Limits)
    assert Limits.get("codex")["checkedAt"] > before
  end

  test "a read of the hubs asked for while one is under way does not exit its caller" do
    pid = start_supervised!(HalC2.UsageLimitSources)
    :ok = HalC2.UsageLimitSources.refresh()
    Application.put_env(:hal_c2, :limits_refresh_wait_ms, 20)
    on_exit(fn -> Application.delete_env(:hal_c2, :limits_refresh_wait_ms) end)

    :ok = :sys.suspend(pid)
    assert :ok = HalC2.UsageLimitSources.refresh()
    assert {:messages, [{:"$gen_call", _, :refresh}]} = Process.info(pid, :messages)
    :ok = :sys.resume(pid)
  end

  # Upstream #36189: a quota answer had three seconds of the probe's time, however much was left.
  test "a failed check keeps no limits of a workspace the login has left", %{dir: dir} do
    on_exit(fn -> for var <- ~w(CODEX_HOME FAKE_CODEX_WORKSPACE), do: System.delete_env(var) end)
    System.put_env("CODEX_HOME", dir)
    System.put_env("FAKE_CODEX_WORKSPACE", "personal")

    sign_in = fn workspace ->
      login = %{"tokens" => %{"account_id" => workspace}}
      File.write!(Path.join(dir, "auth.json"), JSON.encode!(login))
    end

    sign_in.("personal")
    start()
    assert %{"windows" => [_, _] = windows, "resetCredits" => %{}} = Limits.get("codex")

    Application.put_env(:hal_c2, :codex_command, ["false"])
    :ok = Limits.refresh(["codex"])
    assert %{"windows" => ^windows} = Limits.get("codex")

    sign_in.("business")
    :ok = Limits.refresh(["codex"])
    dropped = Limits.get("codex")
    assert %{"windows" => [], "unavailable" => %{"reason" => "probeFailed"}} = dropped
    refute Map.has_key?(dropped, "resetCredits")

    # What a turn reports from then on is the new workspace's, which a failed check keeps.
    Limits.update("codex", [Map.put(hd(windows), "usedPercent", 7)])
    :ok = Limits.refresh(["codex"])
    assert %{"windows" => [%{"id" => "primary", "usedPercent" => 7}]} = Limits.get("codex")
  end

  test "a Codex check waits for a slow quota answer until the probe's own deadline" do
    World.put_env("FAKE_CODEX_LIMITS_DELAY_MS", "3500")
    start()
    assert [_, _] = Limits.get("codex")["windows"]

    World.put_app_env(:codex_usage_deadline_ms, 1_500)
    before = Limits.get("codex")
    :ok = Limits.refresh(["codex"])
    assert Limits.get("codex") == before

    assert %{"unavailable" => %{"message" => "Codex did not answer the usage request."}} =
             Codex.probe(HalC2.Orchestration.Entities.now())
  end

  # Upstream #18622: the login in the home of an instance on another endpoint is not whose
  # quota its turns use, so it is never asked for.
  test "a Codex instance on another endpoint shows no quota of its home's login", %{dir: dir} do
    trace = Path.join(dir, "trace")
    World.put_env("FAKE_CODEX_TRACE", trace)
    asked? = fn -> File.read!(trace) =~ "account/rateLimits/read" end
    now = HalC2.Orchestration.Entities.now()

    for config <- [
          %{"model_provider" => "proxy", "model_providers" => %{"proxy" => %{}}},
          %{"openai_base_url" => "https://proxy.test/v1"},
          %{"openai_base_url" => "http://api.openai.com/v1"},
          %{"model_providers" => %{"openai" => %{"base_url" => "https://proxy.test"}}},
          %{"openai_base_url" => 7}
        ] do
      World.put_env("FAKE_CODEX_CONFIG", JSON.encode!(config))
      assert %{"windows" => [], "unavailable" => %{"reason" => "unsupported"}} = Codex.probe(now)
      refute asked?.(), inspect(config)
    end

    # Its settings can name the endpoint too, which this app-server's config does not show.
    World.put_env("FAKE_CODEX_CONFIG", "{}")
    env = [%{"name" => "OPENAI_BASE_URL", "value" => "https://proxy.test/v1"}]
    put_codex_work(%{"environment" => env})

    assert %{"unavailable" => %{"reason" => "unsupported"}} = Codex.probe(now, "codex-work")
    refute asked?.()

    # So can its launch arguments, a profile they name included.
    home = Path.join(dir, "work-home")
    File.mkdir_p!(home)
    File.write!(Path.join(home, "work.config.toml"), ~s(openai_base_url = "https://proxy.test"))

    for args <- ["--profile work", ~s(-c 'chatgpt_base_url="https://proxy.test"')] do
      put_codex_work(%{"config" => %{"homePath" => home, "launchArgs" => args}})

      assert %{"unavailable" => %{"reason" => "unsupported"}} = Codex.probe(now, "codex-work"),
             args

      refute asked?.()
    end

    # Not knowing the endpoint is a failed check, and still not a reason to ask.
    World.put_env("FAKE_CODEX_CONFIG", "error")
    assert %{"unavailable" => %{"reason" => "probeFailed"}} = Codex.probe(now)
    refute asked?.()

    World.put_env(
      "FAKE_CODEX_CONFIG",
      ~s({"model_provider":"openai","chatgpt_base_url":"https://chatgpt.com/backend-api/"})
    )

    assert %{"windows" => [_, _]} = Codex.probe(now)
  end

  @tag :capture_log
  test "a Codex reset credit redeems once per attempt and confirms the new limits", %{dir: dir} do
    start()
    flag = Path.join(dir, "fail-once")
    File.write!(flag, "")
    System.put_env("FAKE_CODEX_CONSUME_FAIL", flag)

    assert {:error,
            %{
              "_tag" => "ProviderSetupError",
              "detail" =>
                "Codex did not say whether the reset credit was used. Check your limits first; " <>
                  "using it again repeats this attempt and spends no second credit."
            }} =
             Limits.consume_reset_credit(%{"instanceId" => "codex"})

    assert {:ok, %{"outcome" => "reset"}} =
             Limits.consume_reset_credit(%{"instanceId" => "codex"})

    assert {:ok, %{"outcome" => "reset"}} =
             Limits.consume_reset_credit(%{"instanceId" => "codex"})

    # The retry after the failure is the same attempt; the next redemption is a new one.
    assert [first, retry, next] = dir |> Path.join("consumed") |> File.read!() |> String.split()
    assert first == retry
    assert next != first

    assert {:error, %{"detail" => "No reset credit left."}} =
             Limits.consume_reset_credit(%{"instanceId" => "claudeAgent"})

    assert {:error, %{"detail" => "Provider instance not found."}} =
             Limits.consume_reset_credit(%{"instanceId" => "nope"})
  end

  @tag :capture_log
  test "a second Codex instance redeems on its own account, with its own attempt", %{dir: dir} do
    log = Path.join(dir, "consumed-work")
    put_codex_work(%{"environment" => [%{"name" => "FAKE_CODEX_CONSUME_LOG", "value" => log}]})
    start()
    :ok = Limits.refresh(["codex-work"])
    assert %{"availableCount" => 2} = Limits.get("codex-work")["resetCredits"]

    flag = Path.join(dir, "fail-once")
    File.write!(flag, "")
    System.put_env("FAKE_CODEX_CONSUME_FAIL", flag)

    assert {:error, %{"instanceId" => "codex-work"}} =
             Limits.consume_reset_credit(%{"instanceId" => "codex-work"})

    # The built-in instance's redemption is not that pending attempt.
    assert {:ok, _} = Limits.consume_reset_credit(%{"instanceId" => "codex"})

    assert [built_in] = dir |> Path.join("consumed") |> File.read!() |> String.split()
    assert [failed] = log |> File.read!() |> String.split()
    assert built_in != failed

    File.rm!(Path.join(dir, "consumed.reset"))
    :ok = Limits.refresh(["codex"])

    assert {:ok, %{"outcome" => "reset"}} =
             Limits.consume_reset_credit(%{"instanceId" => "codex-work"})

    assert [^failed, ^failed] = log |> File.read!() |> String.split()

    # The confirming probe read that instance's account, and only that one's changed.
    assert %{"availableCount" => 1} = Limits.get("codex-work")["resetCredits"]
    assert [%{"id" => "primary", "usedPercent" => 0} | _] = Limits.get("codex-work")["windows"]
    assert %{"availableCount" => 2} = Limits.get("codex")["resetCredits"]
    assert [%{"id" => "primary", "usedPercent" => 42} | _] = Limits.get("codex")["windows"]
  end

  test "a Codex instance that is off redeems nothing", %{dir: dir} do
    log = Path.join(dir, "consumed-work")

    put_codex_work(%{
      "enabled" => false,
      "environment" => [%{"name" => "FAKE_CODEX_CONSUME_LOG", "value" => log}]
    })

    start()

    assert {:error, %{"detail" => "Provider instance not found."}} =
             Limits.consume_reset_credit(%{"instanceId" => "codex-work"})

    refute File.exists?(log)
  end

  @tag :capture_log
  test "removing a Codex instance forgets its pending redemption", %{dir: dir} do
    log = Path.join(dir, "consumed-work")
    entry = %{"environment" => [%{"name" => "FAKE_CODEX_CONSUME_LOG", "value" => log}]}
    put_codex_work(entry)
    start()

    flag = Path.join(dir, "fail-once")
    File.write!(flag, "")
    System.put_env("FAKE_CODEX_CONSUME_FAIL", flag)
    assert {:error, _} = Limits.consume_reset_credit(%{"instanceId" => "codex-work"})

    {:ok, _} = HalC2.Settings.update(&Map.put(&1, "providerInstances", %{}))
    :ok = Limits.refresh([])
    put_codex_work(entry)
    :ok = Limits.refresh([])

    assert {:ok, _} = Limits.consume_reset_credit(%{"instanceId" => "codex-work"})
    assert [first, second] = log |> File.read!() |> String.split()
    assert first != second
  end

  test "a hot upgrade keeps pending redemptions, and saves them" do
    old = %{claude_names: %{}, providers: %{}}

    assert {:ok, %{redeem_keys: keys} = upgraded} =
             Limits.code_change(0, Map.put(old, :redeem_key, "k"), nil)

    assert keys == %{{"codex", nil} => "k"}
    refute Map.has_key?(upgraded, :redeem_key)
    assert saved() == [["codex", nil, "k"]]

    # From when every Codex instance had one, in memory only.
    assert {:ok, %{redeem_keys: keys} = upgraded} =
             Limits.code_change(0, Map.put(old, :redeem_keys, %{"codex-work" => "w"}), nil)

    assert keys == %{{"codex-work", nil} => "w"}
    assert saved() == [["codex-work", nil, "w"]]
    assert {:ok, ^upgraded} = Limits.code_change(0, upgraded, nil)

    assert {:ok, %{redeem_keys: keys}} =
             Limits.code_change(0, Map.put(old, :redeem_key, nil), nil)

    assert keys == %{}
  end

  # --- a credit is spent once each time it is asked for ------------------------------

  @tag :capture_log
  test "a redemption whose answer was lost is the same one after a restart", %{dir: dir} do
    start()
    fail_next_redemption(dir)
    assert {:error, _} = Limits.consume_reset_credit(%{"instanceId" => "codex"})
    assert [["codex", nil, key]] = saved()
    assert (File.stat!(attempts_file()).mode &&& 0o777) == 0o600

    stop_supervised!(HalC2.ProviderUsageLimits)
    start()
    # A restart asks for nothing by itself.
    assert consumed(dir) == [key]

    assert {:ok, %{"outcome" => "reset"}} =
             Limits.consume_reset_credit(%{"instanceId" => "codex"})

    assert consumed(dir) == [key, key]
    assert saved() == []
  end

  @tag :capture_log
  test "a redemption that cannot be saved is not asked for", %{dir: dir} do
    start()
    File.mkdir_p!(attempts_file())

    assert {:error, %{"detail" => "HAL-C2 could not save the attempt, so no credit was used."}} =
             Limits.consume_reset_credit(%{"instanceId" => "codex"})

    assert consumed(dir) == []
  end

  test "two clients asking at once spend one credit and get the same answer", %{dir: dir} do
    start()

    replies = at_once([%{"instanceId" => "codex"}, %{"instanceId" => "codex", "creditId" => "x"}])
    assert replies == [ok: %{"outcome" => "reset"}, ok: %{"outcome" => "reset"}]
    assert [first] = consumed(dir)

    # One who asks after that answer asks for another.
    assert {:ok, _} = Limits.consume_reset_credit(%{"instanceId" => "codex"})
    assert [^first, second] = consumed(dir)
    assert second != first
  end

  test "a request that waited too long for its turn uses no credit", %{dir: dir} do
    start()
    long_ago = System.monotonic_time() - System.convert_time_unit(61, :second, :native)

    assert {:error, %{"detail" => "HAL-C2 was busy, so no credit was used. Try again."}} =
             GenServer.call(Limits, {:redeem, "codex", "codex", nil, long_ago})

    assert consumed(dir) == []
  end

  test "the new limits are read up to three times before a reset is unconfirmed", %{dir: dir} do
    start()
    flag = Path.join(dir, "limits-fail")
    System.put_env("FAKE_CODEX_LIMITS_FAIL", flag)
    on_exit(fn -> System.delete_env("FAKE_CODEX_LIMITS_FAIL") end)

    File.write!(flag, "2")

    assert {:ok, %{"outcome" => "reset"}} =
             Limits.consume_reset_credit(%{"instanceId" => "codex"})

    assert %{"usedPercent" => 0} = hd(Limits.get("codex")["windows"])

    File.write!(flag, "3")

    assert {:error, %{"detail" => detail}} =
             Limits.consume_reset_credit(%{"instanceId" => "codex"})

    assert detail ==
             "The reset was applied, but Codex could not confirm the new limits. Refresh to check."

    # It was applied, so asking again is another redemption.
    assert saved() == []
  end

  describe "Claude's banked resets" do
    setup %{dir: dir} do
      fake =
        Credits.start(dir, [
          Credits.grant("week-1", "weekly", 1, "2099-02-01T00:00:00Z"),
          Credits.grant("fable-1", "fable", 2, "2099-03-01T00:00:00Z")
        ])

      on_exit(&Credits.stop/0)
      start()
      %{fake: fake}
    end

    test "are offered by kind, and a named one refills only its own limit", %{fake: fake} do
      credits = Limits.get("claudeAgent")["resetCredits"]
      assert %{"availableCount" => 3, "nextCreditId" => "week-1"} = credits
      assert credits["nextExpiresAt"] == "2099-02-01T00:00:00.000Z"

      assert [
               %{"creditId" => "week-1", "label" => "Weekly reset", "availableCount" => 1},
               %{
                 "creditId" => "fable-1",
                 "label" => "Fable reset",
                 "availableCount" => 2,
                 "expiresAt" => "2099-03-01T00:00:00.000Z"
               }
             ] = credits["options"]

      assert {:ok, %{"outcome" => "reset"}} = use_reset("fable-1")
      assert Credits.spent(fake) == ["fable-1"]
      assert used() == [30, 55.5, 0]

      assert [%{"creditId" => "week-1"}, %{"creditId" => "fable-1", "availableCount" => 1}] =
               Limits.get("claudeAgent")["resetCredits"]["options"]

      # With none named, the one Claude would use next.
      assert {:ok, %{"outcome" => "reset"}} = use_reset()
      assert Credits.spent(fake) == ["fable-1", "week-1"]
      assert used() == [30, 0, 0]
    end

    @tag :capture_log
    test "are spent once when Claude's answer is lost, also across a restart", %{fake: fake} do
      Credits.answer(fake, [:lost])
      assert {:error, %{"detail" => detail}} = use_reset("fable-1")
      assert detail =~ "Claude did not say whether the reset credit was used."

      stop_supervised!(HalC2.ProviderUsageLimits)
      start()

      # The one left unanswered comes before the one Claude would use next.
      assert {:ok, %{"outcome" => "reset"}} = use_reset()
      assert [{"fable-1", id}, {"fable-1", id}] = Credits.claims(fake)
      assert Credits.spent(fake) == ["fable-1"]
    end

    test "are spent once when two clients ask at once", %{fake: fake} do
      claude = %{"instanceId" => "claudeAgent"}
      replies = at_once([claude, Map.put(claude, "creditId", "week-1")])
      assert replies == [ok: %{"outcome" => "reset"}, ok: %{"outcome" => "reset"}]
      assert [{"week-1", _}] = Credits.claims(fake)

      # Another kind of reset is a request of its own.
      replies = at_once([Map.put(claude, "creditId", "fable-1"), claude])
      assert [{:ok, _}, {:ok, _}] = replies
      assert Credits.spent(fake) == ["week-1", "fable-1"]
    end

    test "that are not offered are not asked for", %{fake: fake} do
      assert {:error, %{"detail" => "No reset credit left."}} = use_reset("../other")
      assert Credits.claims(fake) == []
    end

    test "say what Claude answered, and nothing private", %{fake: fake} do
      log =
        capture_log(fn ->
          for {answer, expected} <- [
                {{200, %{"result" => "cooldown"}},
                 "Claude resets are cooling down. Try again later."},
                {{429, %{}}, "Claude is rate limiting resets. Try again soon."},
                {{401, %{}}, "Sign in to Claude again to redeem resets."},
                {{200, %{"result" => "unavailable"}}, "Claude did not say"},
                {{500, %{"error" => "org-private"}}, "Claude did not say"}
              ] do
            Credits.answer(fake, [answer])
            assert {:error, error} = use_reset("week-1")
            assert error["detail"] =~ expected
            for private <- Credits.private(), do: refute(inspect(error) =~ private)
          end

          # The server is gone: the reason would name its address, which holds the organization.
          Application.put_env(:hal_c2, :claude_reset_credits_url, "http://127.0.0.1:1")
          assert {:error, error} = use_reset("week-1")
          assert error["detail"] =~ "Claude did not say"
        end)

      for private <- Credits.private(), do: refute(log =~ private)

      # None of these said the reset was used up, so they were all the same attempt.
      assert [{"week-1", id} | rest] = Credits.claims(fake)
      assert Enum.all?(rest, &(&1 == {"week-1", id}))

      Application.put_env(:hal_c2, :claude_reset_credits_url, fake.url)

      for {result, outcome} <- [
            {"not_limited", "nothingToReset"},
            {"already_used", "alreadyRedeemed"},
            {"ineligible", "noCredit"}
          ] do
        Credits.answer(fake, [{200, %{"result" => result}}])
        assert {:ok, %{"outcome" => ^outcome}} = use_reset("week-1")
      end

      # Each of those answers ended its attempt.
      assert Credits.claims(fake) |> Enum.uniq() |> length() == 3
      assert Credits.spent(fake) == []
    end

    test "are not read on macOS, for a token from the environment or without a plan",
         %{fake: fake} do
      asked = length(Credits.requests(fake))
      account = %{"subscriptionType" => "max"}
      assert %{} = ClaudeResetCredits.read("claudeAgent", account)
      assert length(Credits.requests(fake)) == asked + 1

      for other <- [%{}, nil, Map.put(account, "apiKeySource", "ANTHROPIC_API_KEY")],
          do: assert(ClaudeResetCredits.read("claudeAgent", other) == nil)

      System.put_env("CLAUDE_CODE_OAUTH_TOKEN", "sk-ant-oat-other")
      on_exit(fn -> System.delete_env("CLAUDE_CODE_OAUTH_TOKEN") end)
      assert ClaudeResetCredits.read("claudeAgent", account) == nil
      System.delete_env("CLAUDE_CODE_OAUTH_TOKEN")

      Application.put_env(:hal_c2, :host_os, :darwin)
      assert ClaudeResetCredits.read("claudeAgent", account) == nil
      assert {:error, %{"detail" => "Sign in to Claude again" <> _}} = use_reset("week-1")
      assert length(Credits.requests(fake)) == asked + 1
    end

    test "count only what can be used now" do
      now = ~U[2026-12-23 12:00:00Z]

      block = fn grants, next ->
        ClaudeResetCredits.credits(
          %{"eligible" => true, "grants" => grants, "next_grant_id" => next},
          now
        )
      end

      good = Credits.grant("full-1", "full", 1, nil)

      unusable = [
        Credits.grant("old", "weekly", 1, "2026-12-23T11:59:59Z"),
        Credits.grant("odd", "weekly", 1, "soon"),
        Credits.grant("no/slash", "weekly", 1),
        Map.put(Credits.grant("paused", "weekly", 1), "paused", true),
        Map.put(Credits.grant("later", "weekly", 1), "usable_now", false),
        Map.put(Credits.grant("bad", "weekly", 1), "resets_left", "2"),
        "garbage"
      ]

      assert %{"availableCount" => 1, "nextCreditId" => "full-1", "options" => [option]} =
               credits = block.([good | unusable], "full-1")

      assert option["label"] == "Full reset"
      refute Map.has_key?(option, "expiresAt")
      refute Map.has_key?(credits, "nextExpiresAt")
      assert block.(unusable, "old") == %{"availableCount" => 0}
      assert ClaudeResetCredits.credits(%{"eligible" => false}, now) == nil
      assert ClaudeResetCredits.credits(nil, now) == nil
    end
  end

  defp use_reset(credit \\ nil) do
    input = %{"instanceId" => "claudeAgent"}
    Limits.consume_reset_credit(if(credit, do: Map.put(input, "creditId", credit), else: input))
  end

  defp used, do: for(window <- Limits.get("claudeAgent")["windows"], do: window["usedPercent"])

  # Asks for each input while the service is held, so all are waiting when it starts on one.
  defp at_once(inputs) do
    :ok = :sys.suspend(Limits)
    pid = Process.whereis(Limits)
    tasks = Enum.map(inputs, &Task.async(fn -> Limits.consume_reset_credit(&1) end))
    await_queued(pid, length(inputs))
    :ok = :sys.resume(Limits)
    Task.await_many(tasks, 60_000)
  end

  defp await_queued(pid, count) do
    {:messages, messages} = Process.info(pid, :messages)

    unless Enum.count(messages, &match?({:"$gen_call", _, {:redeem, _, _, _, _}}, &1)) == count do
      Process.sleep(5)
      await_queued(pid, count)
    end
  end

  defp fail_next_redemption(dir) do
    flag = Path.join(dir, "fail-once")
    File.write!(flag, "")
    System.put_env("FAKE_CODEX_CONSUME_FAIL", flag)
  end

  defp consumed(dir) do
    case File.read(Path.join(dir, "consumed")) do
      {:ok, log} -> String.split(log)
      {:error, :enoent} -> []
    end
  end

  defp attempts_file, do: Path.join(HalC2.Paths.data_dir(), "reset-credit-attempts.json")
  defp saved, do: attempts_file() |> File.read!() |> JSON.decode!()

  defp put_codex_work(fields) do
    {:ok, _} =
      HalC2.Settings.update(
        &put_in(
          &1,
          [Access.key("providerInstances", %{}), "codex-work"],
          Map.put(fields, "driver", "codex")
        )
      )
  end

  test "shaping without a probe" do
    # Free and Go plans have one monthly allowance.
    assert [%{"id" => "primary", "kind" => "monthly", "label" => "Monthly"}] =
             Codex.windows(%{"planType" => "free", "primary" => %{"usedPercent" => 150}})
             |> Enum.map(&Map.take(&1, ~w(id kind label)))

    assert [%{"usedPercent" => 100}] =
             Codex.windows(%{"planType" => "go", "primary" => %{"usedPercent" => 150}})

    assert {%{"unavailable" => %{"reason" => "unsupported"}}, nil} =
             Claude.limits(%{"rate_limits_available" => true, "rate_limits" => nil}, "t")

    # An overage event before any probe named the bucket draws nothing.
    assert Claude.event_window(
             %{"rateLimitType" => "seven_day_overage_included", "utilization" => 0.5},
             nil
           ) == nil
  end

  # The plugin host hears of it (`HalC2.Plugins.provider_account/1`); this test stands
  # in for the host, so every cast to it arrives here before `:sys.get_state/1` answers.
  test "plugins hear once when another account signs in to an instance, never on a sign-out" do
    Process.register(self(), HalC2.Plugins)
    start()
    account = fn instance, account -> Limits.remember_account(instance, account) end
    heard = fn -> :sys.get_state(Limits) end

    # The first account seen is no change, nor the same one's plan or label changing.
    account.("codex-work", %{"type" => "chatgpt", "email" => "a@example.com"})
    account.("codex-work", %{"type" => "chatgpt", "email" => "a@example.com", "label" => "Pro"})
    heard.()
    refute_received {:"$gen_cast", {:provider_account, "codex-work"}}

    # Signing out is no other account; signing back in to the same one is none either.
    account.("codex-work", %{"status" => "unauthenticated", "message" => "Sign in."})
    account.("codex-work", %{"type" => "chatgpt", "email" => "a@example.com"})
    heard.()
    refute_received {:"$gen_cast", {:provider_account, "codex-work"}}

    # Another account, after a sign-out or straight away, and an API key in its place.
    account.("codex-work", %{"status" => "unauthenticated", "message" => "Sign in."})
    account.("codex-work", %{"type" => "chatgpt", "email" => "b@example.com"})
    heard.()
    assert_received {:"$gen_cast", {:provider_account, "codex-work"}}
    refute_received {:"$gen_cast", {:provider_account, "codex-work"}}

    account.("codex-work", %{"type" => "apiKey", "label" => "OpenAI API Key"})
    heard.()
    assert_received {:"$gen_cast", {:provider_account, "codex-work"}}
    refute_received {:"$gen_cast", {:provider_account, _}}
  end

  # #2326: two Claude API keys report the same account, so a usage-limit pause set under
  # one outlived the swap to another.
  test "plugins hear when another Claude API key takes an instance's place, and never see it" do
    Process.register(self(), HalC2.Plugins)
    start()
    api_key = %{"type" => "apiKey", "label" => "Claude API Key"}
    account = fn key -> Claude.key(api_key, %{"ANTHROPIC_API_KEY" => key}) end
    remember = fn key -> Limits.remember_account("claude-work", api_key, account.(key)) end

    remember.("sk-ant-one")
    remember.("sk-ant-one")
    :sys.get_state(Limits)
    refute_received {:"$gen_cast", {:provider_account, "claude-work"}}

    remember.("sk-ant-two")
    :sys.get_state(Limits)
    assert_received {:"$gen_cast", {:provider_account, "claude-work"}}
    refute_received {:"$gen_cast", {:provider_account, _}}

    assert Limits.put(%{"instanceId" => "claude-work", "auth" => %{}})["auth"] == api_key
    assert Claude.key(%{"type" => "max"}, %{"ANTHROPIC_API_KEY" => "sk-ant-one"}) == nil
  end

  # Upstream #29855: a key Claude reads by itself pays, whatever subscription is signed in.
  test "a Claude account names the login that pays" do
    label = fn account, env -> Claude.account(account, env)["label"] end
    max = %{"subscriptionType" => "max"}
    subscription = label.(max, %{})

    for none <- [nil, "", "none"] do
      assert label.(Map.put(max, "apiKeySource", none), %{}) == subscription
    end

    for source <- ["ANTHROPIC_API_KEY", "apiKeyHelper", "/login managed key"] do
      keyed = Map.put(max, "apiKeySource", source)
      assert label.(keyed, %{}) == "Claude API Key"

      assert label.(keyed, %{"ANTHROPIC_BASE_URL" => "https://proxy.test"}) ==
               "Custom API endpoint"

      assert label.(keyed, %{"CLAUDE_CODE_USE_BEDROCK" => "1"}) == "Amazon Bedrock"
      assert label.(Map.put(keyed, "apiProvider", "vertex"), %{}) == "Google Vertex AI"
    end

    assert subscription not in [nil, "Claude API Key"]
  end

  describe "with_command/2" do
    @limits %{"windows" => []}

    defp provider(driver, extra \\ %{}) do
      Map.merge(
        %{
          "instanceId" => driver,
          "driver" => driver,
          "enabled" => true,
          "installed" => true,
          "availability" => "available",
          "slashCommands" => [%{"name" => "review"}]
        },
        extra
      )
    end

    defp names(entry), do: Enum.map(entry["slashCommands"] || [], & &1["name"])

    test "a provider showing limits offers the command once, in its workspaces too" do
      codex =
        provider("codex", %{
          "usageLimits" => @limits,
          "slashCommands" => [%{"name" => "usage-limits", "description" => "old"}],
          "workspaceSnapshots" => [%{"cwd" => "/w", "slashCommands" => []}]
        })

      [codex] = Limits.with_command([codex], [])
      assert names(codex) == ["usage-limits"]
      assert hd(codex["slashCommands"])["description"] == "Show this provider's usage limits"
      assert [%{"slashCommands" => [%{"name" => "usage-limits"}]}] = codex["workspaceSnapshots"]
    end

    test "providers that cannot show limits are left alone" do
      providers = [
        provider("codex"),
        provider("claudeAgent", %{"usageLimits" => @limits, "enabled" => false}),
        provider("grok", %{"usageLimits" => @limits, "availability" => "unavailable"}),
        provider("cursor", %{"usageLimits" => @limits, "installed" => false})
      ]

      assert Limits.with_command(providers, []) == providers
    end

    test "a hub account covers its driver, and a failed hub covers every driver" do
      providers = [provider("codex"), provider("pi")]
      hub = %{"accounts" => [%{"driver" => "codex"}], "error" => nil}

      assert [["review", "usage-limits"], ["review"]] =
               Enum.map(Limits.with_command(providers, [hub]), &names/1)

      failed = %{"accounts" => [], "error" => "No management key configured."}

      assert [["review", "usage-limits"], ["review", "usage-limits"]] =
               Enum.map(Limits.with_command(providers, [failed]), &names/1)

      assert Limits.command_coverage([hub, failed]) == MapSet.new(["codex", :any])
      assert Limits.command_coverage(nil) == MapSet.new()
    end
  end

  # Review of #1284: `CURSOR_AUTH_TOKEN` was read before the API key the sidecar runs on,
  # so the dashboard showed another account's quota.
  describe "Cursor usage" do
    defmodule CursorPlug do
      @behaviour Plug
      import Plug.Conn

      def init(config), do: config

      def call(conn, {test, plan}) do
        [auth] = get_req_header(conn, "authorization")
        send(test, {:cursor_request, conn.request_path, auth})

        body =
          case conn.request_path do
            "/auth/exchange_user_api_key" -> %{"accessToken" => "from-key"}
            _ -> %{"planUsage" => plan}
          end

        conn
        |> put_resp_content_type("application/json")
        |> send_resp(200, JSON.encode!(body))
      end
    end

    defp cursor_usage(environment, plan \\ %{"totalPercentUsed" => 10}) do
      plug = {CursorPlug, {self(), plan}}
      server = start_supervised!({Bandit, plug: plug, port: 0, ip: :loopback})
      {:ok, {_, port}} = ThousandIsland.listener_info(server)
      Application.put_env(:hal_c2, :cursor_api_url, "http://127.0.0.1:#{port}")
      on_exit(fn -> Application.delete_env(:hal_c2, :cursor_api_url) end)

      {:ok, _} =
        HalC2.Settings.put(
          %{
            "providerInstances" => %{
              "cursor" => %{
                "driver" => "cursor",
                "enabled" => true,
                "environment" =>
                  for({name, value} <- environment, do: %{"name" => name, "value" => value})
              }
            }
          },
          elem(HalC2.Settings.get(), 1)
        )

      HalC2.ProviderUsageLimits.Acp.probe("cursor", "2026-11-08T00:00:00Z")
    end

    test "the sidecar's API key is read before a CURSOR_AUTH_TOKEN" do
      cursor_usage([{"CURSOR_API_KEY", "key-1"}, {"CURSOR_AUTH_TOKEN", "token-1"}])

      assert_received {:cursor_request, "/auth/exchange_user_api_key", "Bearer key-1"}

      assert_received {:cursor_request, "/aiserver.v1.DashboardService/GetCurrentPeriodUsage",
                       "Bearer from-key"}

      refute_received {:cursor_request, _, "Bearer token-1"}
    end

    test "the token is the fallback when there is no API key" do
      cursor_usage([{"CURSOR_AUTH_TOKEN", "token-1"}])

      assert_received {:cursor_request, "/aiserver.v1.DashboardService/GetCurrentPeriodUsage",
                       "Bearer token-1"}
    end

    # Upstream #34506: a unified plan reports only the total and the auto bucket, the same.
    for {plan, ids} <- [
          {%{"totalPercentUsed" => 1.77, "autoPercentUsed" => 1.77}, ["autoPercentUsed"]},
          {%{"totalPercentUsed" => 40, "autoPercentUsed" => 60},
           ["autoPercentUsed", "totalPercentUsed"]},
          {%{"totalPercentUsed" => 100, "apiPercentUsed" => 100},
           ["apiPercentUsed", "totalPercentUsed"]}
        ] do
      test "a plan of #{inspect(Map.values(plan))} shows #{Enum.join(ids, " and ")}" do
        usage = cursor_usage([{"CURSOR_AUTH_TOKEN", "t"}], unquote(Macro.escape(plan)))
        assert Enum.map(usage["windows"], & &1["id"]) == unquote(ids)
      end
    end
  end

  describe "a Grok billing period xAI shapes otherwise" do
    defmodule GrokPlug do
      @behaviour Plug

      def init(config), do: config

      def call(conn, config),
        do: Plug.Conn.send_resp(conn, 200, JSON.encode!(%{"config" => config}))
    end

    defp grok_usage(config) do
      server =
        start_supervised!(
          Supervisor.child_spec({Bandit, plug: {GrokPlug, config}, port: 0, ip: :loopback},
            id: make_ref()
          )
        )

      {:ok, {_, port}} = ThousandIsland.listener_info(server)
      Application.put_env(:hal_c2, :grok_billing_url, "http://127.0.0.1:#{port}/billing")
      on_exit(fn -> Application.delete_env(:hal_c2, :grok_billing_url) end)

      HalC2.ProviderUsageLimits.Acp.probe("grok", "2026-11-22T00:00:00Z")
    end

    setup %{dir: dir} do
      auth = %{"https://accounts.x.ai/sign-in" => %{"key" => "token"}}
      File.write!(Path.join(dir, "auth.json"), JSON.encode!(auth))
      Application.put_env(:hal_c2, :acp_commands, %{"grok" => ["true"]})
      on_exit(fn -> Application.delete_env(:hal_c2, :acp_commands) end)

      # Emptied, this machine's own Grok and xAI variables stay out of it.
      environment =
        for({name, _} <- System.get_env(), String.starts_with?(name, ~w(GROK_ XAI_)), do: name)
        |> Map.new(&{&1, ""})
        |> Map.put("GROK_HOME", dir)

      {:ok, _} =
        HalC2.Settings.put(
          %{
            "providerInstances" => %{
              "grok" => %{
                "driver" => "grok",
                "enabled" => true,
                "environment" =>
                  for({name, value} <- environment, do: %{"name" => name, "value" => value})
              }
            }
          },
          elem(HalC2.Settings.get(), 1)
        )

      :ok
    end

    test "a type that is not a string is no known kind" do
      for type <- [%{"name" => "WEEKLY"}, [1000], 7] do
        period = %{"type" => type, "end" => "2026-12-01T00:00:00Z"}

        assert %{"windows" => []} = grok_usage(%{"currentPeriod" => period})

        assert %{"windows" => [%{"kind" => "other", "usedPercent" => 12}]} =
                 grok_usage(%{"currentPeriod" => period, "creditUsagePercent" => 12})
      end
    end

    test "a period that is not an object still shows the percentage" do
      for period <- ["weekly", ["weekly"], 7] do
        assert %{"windows" => [%{"kind" => "other", "usedPercent" => 12} = window]} =
                 grok_usage(%{"currentPeriod" => period, "creditUsagePercent" => 12})

        refute Map.has_key?(window, "resetsAt")
      end
    end
  end
end
