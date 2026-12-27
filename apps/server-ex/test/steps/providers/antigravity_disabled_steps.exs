defmodule HalC2.Steps.Providers.AntigravityDisabled do
  @moduledoc """
  Steps for `features/providers/provider-instances.feature` on a disabled Antigravity:
  its saved sign-in changes on disk, as it does when the user signs in or out in another
  client, and the runtime is the scripted fake (`HalC2.Test.FakeAcp`).
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions

  alias HalC2.Acp.Antigravity
  alias HalC2.Steps.Providers.Antigravity, as: Steps
  alias HalC2.Test.FakeAcp

  @instance "antigravity"

  step "the Antigravity instance is disabled", context do
    FakeAcp.install(context, @instance, %{}, binary: "agy_acp_server.par", enabled: false)
  end

  step "the user signs in or out of Antigravity elsewhere", context do
    Steps.signed_in(context)
    assert %{"models" => [_ | _]} = Antigravity.account(@instance)
    signed_in = FakeAcp.entry(@instance)

    File.rm!(Antigravity.token_path(@instance))
    Antigravity.drop_account(@instance)
    Map.put(context, :shown, signed_in: signed_in, signed_out: FakeAcp.entry(@instance))
  end

  step "the Antigravity instance shows no account and no model list", context do
    for {change, entry} <- context.shown do
      assert %{"status" => "disabled", "models" => []} = entry
      shown = Map.take(entry["auth"], ~w(status type label email))
      assert shown == %{"status" => "unknown"}, "#{change}: #{inspect(shown)}"
    end

    # Nothing asked the runtime either.
    assert FakeAcp.starts(context, @instance) == []
    context
  end
end
