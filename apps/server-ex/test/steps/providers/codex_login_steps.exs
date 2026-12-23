defmodule HalC2.Steps.Providers.CodexLogin do
  @moduledoc """
  Steps for a Codex CLI's own login in `features/providers/codex.feature`: what the MC
  says when it is signed out and how it notices that it changed
  (`HalC2.Codex.LoginWatch`). Codex runs on `fake_codex.py` and every home is the
  scenario's own.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.ProviderUsageLimits, as: Limits
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.{Host, World}

  @work "codex-work"
  @instances ["codex", @work]

  # Beside the built-in Codex, which uses the default home, one whose home is written
  # with a `~`.
  step "a Codex instance configured with its own home directory is not signed in", context do
    context = two_homes(context)
    World.put_env("FAKE_CODEX_ACCOUNT", "none")
    context
  end

  step "the user checks its status", context do
    Enum.reduce(@instances, context, fn id, context ->
      {_, context} = World.call!(context, "server.refreshProviders", %{"instanceId" => id})
      context
    end)
  end

  step ~s(the sign-in hint tells the user to run "codex login" with CODEX_HOME set to that expanded directory),
       context do
    home = Path.join(context.user_home, ".codex-work")

    assert %{"status" => "error", "auth" => %{"status" => "unauthenticated"}, "message" => hint} =
             World.provider(context, @work)

    assert hint ==
             ~s(Codex CLI is not authenticated. Run `codex login` with CODEX_HOME set to "#{home}" and try again.)

    context
  end

  step "an instance using the default home still gives the bare login command", context do
    assert %{"auth" => %{"status" => "unauthenticated"}, "message" => hint} =
             World.provider(context, "codex")

    assert hint == "Codex CLI is not authenticated. Run `codex login` and try again."
    context
  end

  # The fake is signed in while its home has an `auth.json`.
  step "Codex was previously probed as not signed in", context do
    context = two_homes(context)
    World.put_env("FAKE_CODEX_CHATGPT", "1")
    :ok = Limits.refresh(@instances)
    :sys.get_state(Limits)
    for id <- @instances, do: assert(Limits.account_status(id) == "unauthenticated")

    HalC2.Settings.watch(self())
    World.put_app_env(:codex_login_check_ms, 20)
    ExUnit.Callbacks.start_supervised!(HalC2.Codex.LoginWatch)
    Map.put(context, :work_checked, Limits.get(@work)["checkedAt"])
  end

  step ~s(Codex's "auth.json" changes on disk), context do
    login = HalC2.Codex.Home.auth_file("codex")
    assert String.starts_with?(login, context.mc.home)
    File.mkdir_p!(Path.dirname(login))
    File.write!(login, ~s({"fake_account":{"email":"sam@example.com","planType":"pro"}}))
    Map.put(context, :login, login)
  end

  step "the MC re-probes Codex and updates its sign-in status", context do
    signed_in = await_entry(context, &(&1["auth"]["email"] == "sam@example.com"))
    assert signed_in["auth"]["status"] == "authenticated"
    refute signed_in["status"] == "error"

    # Signing out in the terminal is seen the same way.
    File.rm!(context.login)
    signed_out = await_entry(context, &(&1["auth"]["status"] == "unauthenticated"))
    assert signed_out["status"] == "error"

    # The other instance's login did not change, so it was left alone.
    assert Limits.get(@work)["checkedAt"] == context.work_checked
    context
  end

  # --- shared ------------------------------------------------------------------------

  defp two_homes(context) do
    Host.provider_homes(context)
    home = Host.home(context)
    context = World.fake_providers(context)
    Mc.ensure(Limits)

    World.merge_settings(%{
      "providerInstances" => %{
        @work => %{
          "driver" => "codex",
          "enabled" => true,
          "config" => %{"homePath" => "~/.codex-work"}
        }
      }
    })

    Map.put(context, :user_home, home)
  end

  # The built-in Codex's entry once `fun` holds for it, read again on each change the MC
  # tells its clients of.
  defp await_entry(context, fun) do
    entry = World.provider(context, "codex")

    if fun.(entry) do
      entry
    else
      assert_receive {:hal_c2_providers_changed, _}, 15_000
      await_entry(context, fun)
    end
  end
end
