defmodule HalC2.Steps.Providers.CodexUpdates do
  @moduledoc """
  Steps for how the MC learns of newer Codex releases, in `features/providers/codex.feature`
  (`HalC2.ProviderUpdates`). The release channel is a loopback service and the `npm` on
  the PATH a script, which has a newer Codex than the channel.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions
  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.Test.{CallTrace, FakeHttp}
  alias HalC2.Test.Mc.World

  @channel {HalC2.ProviderUpdates, :codex_channel, "latest"}

  # Codex's own installer keeps it under `packages/standalone` in the Codex home.
  step "Codex is installed from the standalone native release channel", context do
    World.fake_providers(context, codex_layout: :standalone, codex_version: "0.163.0")
  end

  step "the MC checks whether a newer Codex release is available", context do
    bin = Path.join(context.mc.home, "npm-bin")
    log = Path.join(context.mc.home, "npm.log")
    File.mkdir_p!(bin)

    File.write!(Path.join(bin, "npm"), """
    #!/bin/sh
    echo "$@" >> #{sh(log)}
    echo '"9.9.9"'
    """)

    File.chmod!(Path.join(bin, "npm"), 0o755)
    World.put_env("PATH", bin <> ":" <> System.get_env("PATH"))

    release = %{"tag_name" => "rust-v0.164.0", "assets" => []}
    {url, _} = FakeHttp.start(%{"/latest" => {200, release}})
    World.put_app_env(:codex_channels_url, url)

    HalC2.Settings.watch(self())
    World.put_app_env(:provider_update_checks, true)
    Map.put(context, :npm_log, log)
  end

  step "it reads the latest version from the native release channel rather than npm", context do
    assert %{"latestVersion" => "0.164.0", "status" => "behind_latest"} = await_latest(context)
    refute_npm_asked(context)
    context
  end

  step "if the native channel cannot be reached, the latest version is reported as unknown rather than falling back to npm",
       context do
    {url, channel} = FakeHttp.start(%{"/latest" => {503, %{"error" => "unavailable"}}})
    World.put_app_env(:codex_channels_url, url)
    :persistent_term.erase(@channel)
    # A lookup is over when it takes its mark away.
    CallTrace.calls({HalC2.PersistentTerm, :put, 2}, [
      [Tuple.insert_at(@channel, 3, :reading), false]
    ])

    assert %{"latestVersion" => nil} = World.provider(context, "codex")["versionAdvisory"]
    assert_receive {:trace, _, :call, {HalC2.PersistentTerm, :put, _}}, 15_000
    assert [%{"path" => "/latest"} | _] = FakeHttp.requests(channel)

    assert %{"latestVersion" => nil, "status" => "unknown"} =
             World.provider(context, "codex")["versionAdvisory"]

    refute_npm_asked(context)
    context
  end

  # Codex's advisory once it names a latest version, read again on each change the MC
  # tells its clients of.
  defp await_latest(context) do
    case World.provider(context, "codex")["versionAdvisory"] do
      %{"latestVersion" => nil} ->
        assert_receive {:hal_c2_providers_changed, _}, 15_000
        await_latest(context)

      advisory ->
        advisory
    end
  end

  # Other providers may look themselves up there.
  defp refute_npm_asked(context) do
    log = with {:ok, text} <- File.read(context.npm_log), do: text, else: (_ -> "")
    refute log =~ "@openai/codex"
  end
end
