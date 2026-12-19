defmodule HalC2.Steps.Settings.Connections do
  @moduledoc """
  Settings → Connections on the MC, the parts not in their own step files: a Tailscale
  check that does not answer (`HalC2.TailscaleServe`), against the never-answering
  `tailscale` of `HalC2.Test.FakeTailscale.hung/1`. The Background's steps are in
  `secret_providers_steps.exs`.
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions

  alias HalC2.Test.FakeTailscale
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  step "asking Tailscale for this machine's status does not answer in time", context do
    hung = FakeTailscale.hung(Mc.tmp_dir(context.mc, "tailscale"))
    World.put_app_env(:tailscale_command, hung.command)
    World.put_app_env(:tailscale_timeout_ms, 1_000)
    Map.put(context, :hung_tailscale, hung)
  end

  # The user asks for a pairing link over the tailnet, which starts by asking Tailscale
  # for this machine's name; the reply says the check timed out.
  step "the check gives up", context do
    payload = %{"label" => "Phone", "scopes" => HalC2.Auth.standard_scopes(), "tailscale" => true}

    {{:error, message, _detail}, context} =
      World.call(context, "hal-c2.createPairingLink", payload)

    assert message =~ "The Tailscale check timed out"
    context
  end

  step "no Tailscale process it started is left running, even one that ignores being asked to stop",
       context do
    assert [_pid] = FakeTailscale.await_gone(context.hung_tailscale)
    context
  end
end
