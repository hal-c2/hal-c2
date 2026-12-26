defmodule HalC2.Steps.Providers.AcpRegistrySignIn do
  @moduledoc """
  Steps for `features/providers/acp-registry.feature`: signing in to a registry agent
  from HAL-C2, what is remembered of it, and what the user is told when it fails. The
  general steps are in `acp_registry_steps.exs`; the fixtures are its own
  (`HalC2.Test.AcpFixtures`).

  Sign-in RPCs go through the client "ops", so the frames the other clients await are
  never skipped while an RPC reply is awaited.
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions

  alias HalC2.Acp.SignIn
  alias HalC2.Test.AcpFixtures, as: Acp
  alias HalC2.Test.{Mc, Wait}
  alias HalC2.Test.Mc.World

  @browser %{"id" => "acme-login", "name" => "Log in with Acme"}

  # --- helpers -------------------------------------------------------------------------

  # The registry instance "acme", run as the fake agent "acme" with `control`.
  defp acme(ctx, control) do
    ctx = ctx |> ops() |> Acp.publish() |> Acp.run_as("acme", "acme")
    Acp.control(ctx, "acme", control)
    Acp.add_registry_instance("acme", "acme")
    Map.put(ctx, :auth_instance, "acme")
  end

  # Connected first: a client connecting reads every message the test process gets.
  defp ops(ctx) do
    if Map.has_key?(ctx.clients, "ops"),
      do: ctx,
      else: World.put_client(ctx, "ops", Mc.connect(ctx.mc))
  end

  defp auth_file(ctx), do: Path.join(Acp.dir(ctx), "acme.auth")

  defp status, do: Acp.provider("acme")["auth"]["status"]

  # Signs "acme" in through its browser page, as a user does from provider settings.
  defp sign_in(ctx) do
    ctx = start_sign_in(ctx, "acme-login")
    {state, ctx} = await_phase(ctx, "waiting")
    ctx = respond(ctx, state["interaction"], %{"type" => "browser", "action" => "accept"})
    {_, ctx} = await_phase(ctx, "succeeded")
    ctx
  end

  # A restart of the MC takes the clients, and what they watched, with it.
  defp watched(ctx) do
    if ctx.clients["default"] && ctx[:auth_subs][{"default", "acme"}],
      do: ctx,
      else: ctx |> Acp.watch_auth("acme") |> elem(1)
  end

  # Starts a sign-in with `method` from "ops", watched on the client "default".
  defp start_sign_in(ctx, method) do
    ctx = ctx |> ops() |> watched()
    input = %{"instanceId" => "acme", "methodId" => method}
    {state, ctx} = World.call!(ctx, "provider.auth.start", input, "ops")
    Map.put(ctx, :flow, state["flowId"])
  end

  defp await_phase(ctx, phase) do
    flow = ctx.flow
    Acp.await_auth(ctx, "acme", &(&1["flowId"] == flow and &1["phase"] == phase))
  end

  defp respond(ctx, interaction, response) do
    input = %{
      "instanceId" => "acme",
      "flowId" => ctx.flow,
      "interactionId" => interaction["id"],
      "response" => response
    }

    ctx |> World.call!("provider.auth.respond", input, "ops") |> elem(1)
  end

  # --- what is remembered of a sign-in -------------------------------------------------

  step "{string} lists its models without asking for sign-in", %{args: ["acme"]} = context do
    # It has a sign-in, and opens a session without it.
    acme(context, %{"methods" => [@browser]})
  end

  step "the sign-in state of {string} is shown as unknown", %{args: ["acme"]} = context do
    assert [_ | _] = Acp.requests(context, "acme", "session/new")
    assert %{"status" => "ready", "auth" => %{"status" => "unknown"}} = context.entry
    assert Enum.any?(context.entry["models"], &(&1["slug"] == "acme/fast"))
    # The user can still sign in to it.
    assert context.entry["setup"]["canAuthenticate"] == true
    context
  end

  step "the user signed in to {string} from HAL-C2", %{args: ["acme"]} = context do
    ctx = acme(context, %{"auth" => "file", "methods" => [@browser]})
    assert Acp.check("acme")["auth"]["status"] == "unauthenticated"
    ctx = sign_in(ctx)
    assert status() == "authenticated"
    ctx
  end

  # A restarted MC holds nothing it read from the agent, which `Mc.restart/1` keeps, as
  # the test's VM goes on. The agent here answers nothing any more.
  defp forget_as_a_new_mc(ctx) do
    Acp.control(ctx, "acme", %{"silent" => ["initialize"]})
    SignIn.forget_methods("acme")
    HalC2.Acp.forget("acme")
  end

  step "{string} is shown as signed in before the agent is started again",
       %{args: ["acme"]} = context do
    forget_as_a_new_mc(context)
    assert status() == "authenticated"

    # As a client that connects is given it, too.
    sub = 3000 + System.unique_integer([:positive])
    config = %{"type" => "config", "mc" => Atom.to_string(node())}
    client = Mc.sub(World.client(context, "default"), sub, config)
    {frame, client} = Mc.await(client, &(&1["t"] == "config" and &1["id"] == sub))
    providers = get_in(frame, ["config", "providers"]) || frame["providers"]
    acme = Enum.find(providers, &(&1["instanceId"] == "acme"))
    assert acme["auth"]["status"] == "authenticated"
    World.put_client(context, "default", client)
  end

  # What a settings change looks like from a client; `path` is within the instance.
  defp set(ctx, path, value) do
    Acp.write_settings(ctx, fn settings ->
      put_in(
        settings,
        Enum.map(["providerInstances", "acme" | path], &Access.key(&1, %{})),
        value
      )
    end)
  end

  step ~r/^(?<change>the instance is pointed at another agent|the instance's executable override changes|the instance's distribution preference changes|an environment variable of the instance changes|the instance's home or profile folder changes|a later check finds the agent signed out)$/,
       %{args: [change]} = context do
    case change do
      "the instance is pointed at another agent" ->
        ctx =
          Acp.publish(context, [Acp.acme_agent(context), Acp.acme_agent(context, id: "beta")])

        set(ctx, ["config", "agentId"], "beta")

      "the instance's executable override changes" ->
        set(context, ["config", "commandPath"], Path.join(context.mc.home, "bin/acme-dev"))

      "the instance's distribution preference changes" ->
        set(context, ["config", "distribution"], "binary")

      "an environment variable of the instance changes" ->
        variable = %{"name" => "ACME_API_KEY", "value" => "sk-one", "sensitive" => true}
        set(context, ["environment"], [variable])

      "the instance's home or profile folder changes" ->
        home = %{"name" => "HOME", "value" => Path.join(context.mc.home, "work-profile")}
        set(context, ["environment"], [home])

      "a later check finds the agent signed out" ->
        File.rm!(auth_file(context))
        assert Acp.check("acme")["auth"]["status"] == "unauthenticated"
        context
    end
  end

  # The agent itself is signed in again by then: that it answers is not a sign-in.
  step "{string} is no longer shown as signed in until it is checked again",
       %{args: ["acme"]} = context do
    not_signed_in_until_checked(context)
  end

  step "{string} is not shown as signed in until it is checked again",
       %{args: ["acme"]} = context do
    not_signed_in_until_checked(context)
  end

  defp not_signed_in_until_checked(ctx) do
    refute status() == "authenticated"
    File.write!(auth_file(ctx), "signed in")
    assert Acp.check("acme")["auth"]["status"] == "unknown"

    # The check HAL-C2 makes as the user signs in shows it.
    ctx = sign_in(ctx)
    assert status() == "authenticated"
    ctx
  end

  step "the user renames the instance", context do
    set(context, ["displayName"], "Acme at work")
  end

  step "{string} is still shown as signed in", %{args: ["acme"]} = context do
    assert %{"displayName" => "Acme at work", "auth" => %{"status" => "authenticated"}} =
             Acp.provider("acme")

    # Nor is it lost with what the MC holds of the agent.
    forget_as_a_new_mc(context)
    assert status() == "authenticated"
    context
  end

  step "the record of that sign-in on disk can no longer be read", context do
    assert [record] =
             Path.wildcard(Path.join([HalC2.Paths.data_dir(), "provider-auth", "acp-sign-in-*"]))

    text = File.read!(record)
    File.write!(record, binary_part(text, 0, div(byte_size(text), 2)))
    context
  end

  # --- sign-in methods -----------------------------------------------------------------

  # Opens sign-in on a client of its own and closes it again, so the next one to open it
  # finds no sign-in process that still has the methods.
  defp open_and_close(ctx, id) do
    name = "viewer-#{System.unique_integer([:positive])}"
    ctx = World.put_client(ctx, name, Mc.connect(ctx.mc))
    {state, ctx} = Acp.watch_auth(ctx, id, name)
    server = Process.monitor(Acp.auth_server(id))
    ctx = World.disconnect(ctx, name)
    assert_receive {:DOWN, ^server, _, _, _}, Wait.ms()
    {Enum.map(state["methods"], & &1["id"]), ctx}
  end

  step "the MC read the sign-in methods of version {string} of {string}",
       %{args: [version, "acme"]} = context do
    ctx = acme(context, %{"methods" => [@browser]})
    ctx = Acp.publish(ctx, [Acp.acme_agent(ctx, version: version)])
    assert {["acme-login"], ctx} = open_and_close(ctx, "acme")
    ctx
  end

  step "the user opens sign-in for {string} again", %{args: ["acme"]} = context do
    before = length(Acp.launches(context, "acme"))
    {methods, ctx} = open_and_close(context, "acme")
    Map.merge(ctx, %{started_before: before, offered_again: methods})
  end

  step "{string} is not started to read them again", %{args: ["acme"]} = context do
    assert context.offered_again == ["acme-login"]
    assert context.started_before > 0
    assert length(Acp.launches(context, "acme")) == context.started_before

    # Another version may offer others, so that one is asked.
    Acp.control(context, "acme", %{"methods" => [%{@browser | "id" => "acme-new"}]})
    ctx = Acp.publish(context, [Acp.acme_agent(context, version: "1.3.0")])
    assert {["acme-new"], ctx} = open_and_close(ctx, "acme")
    ctx
  end

  step "an instance that runs an executable override is asked every time", context do
    ctx = Acp.run_as(context, "acme-dev", "acme-dev")
    Acp.control(ctx, "acme-dev", %{"methods" => [@browser]})
    path = Path.join(ctx.mc.home, "bin/acme-dev")

    Acp.add_registry_instance("acme-dev", "acme", %{
      "config" => %{"agentId" => "acme", "commandPath" => path}
    })

    assert {["acme-login"], ctx} = open_and_close(ctx, "acme-dev")
    first = length(Acp.launches(ctx, "acme-dev"))
    Acp.control(ctx, "acme-dev", %{"methods" => [%{@browser | "id" => "acme-new"}]})
    assert {["acme-new"], ctx} = open_and_close(ctx, "acme-dev")
    assert length(Acp.launches(ctx, "acme-dev")) > first
    ctx
  end
end
