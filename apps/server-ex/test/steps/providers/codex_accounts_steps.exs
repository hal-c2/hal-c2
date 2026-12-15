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

  # --- the standalone release channel ----------------------------------------------

  # `codex update` installs the native channel's release (the fake channel has
  # 0.163.0); npm's registry, as the MC last read it, is ahead at 0.164.0.
  step "Codex is installed from the standalone native release channel", context do
    context = World.fake_providers(context, codex_layout: :standalone)
    World.put_app_env(:provider_update_checks, true)
    :persistent_term.put({HalC2.ProviderUpdates, "codex"}, {"0.164.0", now()})
    :ok = HalC2.Settings.watch(self())
    channel(context, {200, %{"tag_name" => "rust-v0.163.0"}})
  end

  step "the MC checks whether a newer Codex release is available", context do
    context |> HalC2.Steps.Settings.Updates.check() |> await_channel_read()
  end

  step "it reads the latest version from the native release channel rather than npm", context do
    assert [_ | _] = context.channel_log.()

    assert %{"latestVersion" => "0.163.0", "status" => "behind_latest"} = advisory()
    assert advisory()["updateCommand"] =~ ~r/ update\z/
    context
  end

  step "if the native channel cannot be reached, the latest version is reported as unknown rather than falling back to npm",
       context do
    :persistent_term.erase({HalC2.ProviderUpdates, :codex_channel, "latest"})

    context
    |> channel({500, "unavailable"})
    |> HalC2.Steps.Settings.Updates.check()
    |> await_channel_read()

    assert [_ | _] = context.channel_log.()
    assert %{"latestVersion" => nil, "status" => "unknown"} = advisory()
    context
  end

  defp channel(context, answer) do
    {base, log} = HalC2.Test.FakeHttp.start(%{"/codex/channels/latest" => answer})
    World.put_app_env(:codex_release_channel_url, base <> "/codex/channels/latest")
    Map.put(context, :channel_log, fn -> HalC2.Test.FakeHttp.requests(log) end)
  end

  # Every channel read, found or not, ends with the providers announced.
  defp await_channel_read(context) do
    assert_receive {:hal_c2_providers_changed, _}, 15_000

    if :persistent_term.get({HalC2.ProviderUpdates, :codex_channel, "latest", :reading}, false),
      do: await_channel_read(context),
      else: context
  end

  defp advisory, do: HalC2.Test.AcpFixtures.provider("codex")["versionAdvisory"]

  defp now, do: System.monotonic_time(:millisecond)
end
