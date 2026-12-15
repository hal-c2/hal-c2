defmodule HalC2.Steps.Providers.CodexAccounts do
  @moduledoc """
  Steps for Codex's sign-in status as the MC reads it, in
  `features/providers/codex.feature`: the login a Codex CLI keeps in its home
  (`HalC2.ProviderUsageLimits`, `HalC2.ProviderUsageLimits.Codex`) and the hint a
  signed-out instance gives. Codex is `fake_codex.py`; `FAKE_CODEX_ACCOUNT=login`
  signs it in while its home holds an `auth.json`.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.{Host, World}

  # --- re-probing on a changed login -----------------------------------------------

  step "Codex was previously probed as not signed in", context do
    context = World.fake_providers(context)
    home = Path.join(Host.home(context), "codex-work")
    File.mkdir_p!(home)
    World.put_os_env("FAKE_CODEX_ACCOUNT", "login")
    World.merge_settings(%{"providers" => %{"codex" => %{"homePath" => home}}})
    Mc.ensure(HalC2.ProviderUsageLimits)
    :ok = HalC2.ProviderUsageLimits.refresh(["codex"])
    :sys.get_state(HalC2.ProviderUsageLimits)
    assert HalC2.ProviderUsageLimits.account_status("codex") == "unauthenticated"
    Map.put(context, :codex_home, home)
  end

  # `codex login` run in a shell: Codex writes the login into its home.
  step ~s/Codex's "auth.json" changes on disk/, context do
    File.write!(Path.join(context.codex_home, "auth.json"), ~s({"auth_mode":"chatgpt"}))
    # The watch's next look, without waiting out its interval; the call lands after it
    # and the account cast its probe sent.
    send(HalC2.ProviderUsageLimits, :watch_logins)
    :sys.get_state(HalC2.ProviderUsageLimits)
    :sys.get_state(HalC2.ProviderUsageLimits)
    context
  end

  step "the MC re-probes Codex and updates its sign-in status", context do
    {providers, context} = World.provider_list(context)
    codex = Enum.find(providers, &(&1["instanceId"] == "codex"))
    assert %{"auth" => %{"status" => "authenticated", "email" => "me@example.com"}} = codex
    refute codex["status"] == "error"

    # And `codex logout` signs it out again the same way.
    File.rm!(Path.join(context.codex_home, "auth.json"))
    send(HalC2.ProviderUsageLimits, :watch_logins)
    :sys.get_state(HalC2.ProviderUsageLimits)
    :sys.get_state(HalC2.ProviderUsageLimits)
    assert HalC2.ProviderUsageLimits.account_status("codex") == "unauthenticated"
    context
  end

  # --- the signed-out hint ---------------------------------------------------------

  step "a Codex instance configured with its own home directory is not signed in", context do
    context = World.fake_providers(context)
    World.put_os_env("FAKE_CODEX_ACCOUNT", "none")
    File.mkdir_p!(Path.join(Host.home(context), "work-codex"))

    World.merge_settings(%{
      "providerInstances" => %{
        "codex_work" => %{
          "driver" => "codex",
          "enabled" => true,
          "config" => %{"homePath" => "~/work-codex"}
        }
      }
    })

    Map.put(context, :work_home, Path.join(Host.home(context), "work-codex"))
  end

  step "the user checks its status", context do
    Mc.ensure(HalC2.ProviderUsageLimits)
    :ok = HalC2.ProviderUsageLimits.refresh(["codex", "codex_work"])
    :sys.get_state(HalC2.ProviderUsageLimits)
    {providers, context} = World.provider_list(context)
    Map.put(context, :providers, providers)
  end

  step ~s/the sign-in hint tells the user to run "codex login" with CODEX_HOME set to that expanded directory/,
       context do
    work = Enum.find(context.providers, &(&1["instanceId"] == "codex_work"))
    assert %{"status" => "error", "auth" => %{"status" => "unauthenticated"}} = work

    assert work["message"] ==
             "Codex CLI is not authenticated. Run `codex login` with CODEX_HOME set to " <>
               JSON.encode!(context.work_home) <> " and try again."

    context
  end

  step "an instance using the default home still gives the bare login command", context do
    codex = Enum.find(context.providers, &(&1["instanceId"] == "codex"))
    assert codex["message"] == "Codex CLI is not authenticated. Run `codex login` and try again."
    context
  end
end
