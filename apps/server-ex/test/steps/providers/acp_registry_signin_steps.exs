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
  @terminal %{
    "id" => "acme-terminal",
    "name" => "Sign in in a terminal",
    "type" => "terminal",
    "args" => ["login"]
  }
  @shared "Another provider instance is changing this shared sign-in. Finish or cancel it first."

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

  # --- a sign-in that cannot start, or fails ---------------------------------------------

  # Signs in with `method` where that fails, which the user is told at once or once it
  # has started. `meanwhile` is what happens in between.
  defp attempt(ctx, method, meanwhile \\ & &1) do
    ctx = ctx |> ops() |> watched()
    input = %{"instanceId" => "acme", "methodId" => method}

    case World.call(ctx, "provider.auth.start", input, "ops") do
      {{:ok, state}, ctx} ->
        {state, ctx} =
          ctx |> Map.put(:flow, state["flowId"]) |> meanwhile.() |> await_phase("failed")

        Map.put(ctx, :told, state["message"])

      {{:error, _, refusal}, ctx} ->
        Map.put(ctx, :told, refusal["detail"])
    end
  end

  # A pipe in the scenario's folder that the fake agent writes a line to as it is asked to
  # `initialize`, never answering. `asked` returns once it was, `ended` once it is gone.
  defp unanswered(ctx) do
    pipe = Path.join(Acp.dir(ctx), "asked-#{System.unique_integer([:positive])}")
    {_, 0} = System.cmd("mkfifo", [pipe])
    Acp.control(ctx, "acme", %{"silent" => ["initialize"], "tells" => %{"initialize" => pipe}})

    Port.open({:spawn_executable, System.find_executable("cat")}, [
      :binary,
      :exit_status,
      args: [pipe]
    ])
  end

  defp asked(pipe), do: assert_receive({^pipe, {:data, "initialize\n"}}, Wait.ms())
  defp ended(pipe), do: assert_receive({^pipe, {:exit_status, 0}}, Wait.ms())

  step "{string} has not been installed yet", %{args: ["acme"]} = context do
    ctx = context |> ops() |> Acp.publish()
    Acp.add_registry_instance("acme", "acme")

    Map.put(ctx, :after_attempt, fn ctx ->
      # Signing in does not install it either.
      refute Enum.any?(Acp.registry_requests(ctx), &String.ends_with?(&1, ".tar.gz"))
      assert Acp.launches(ctx, "acme") == []
    end)
  end

  step "the instance of {string} is turned off", %{args: ["acme"]} = context do
    ctx = acme(context, %{"auth" => "file", "methods" => [@browser]})
    Acp.put_instance("acme", %{"enabled" => false})

    Map.put(ctx, :after_attempt, fn ctx ->
      assert Acp.requests(ctx, "acme", "authenticate") == []
    end)
  end

  # Tests shorten the 30 seconds with `:acp_initialize_timeout`.
  step "{string} does not list its sign-in methods within 30 seconds",
       %{args: ["acme"]} = context do
    ctx = context |> acme(%{"auth" => "file", "methods" => [@browser]}) |> watched()
    pipe = unanswered(ctx)
    World.put_app_env(:acp_initialize_timeout, 3000)
    # The agent that hung is stopped.
    Map.put(ctx, :after_attempt, fn _ ->
      asked(pipe)
      ended(pipe)
    end)
  end

  # The thread's turn got past the check that no sign-in runs before this one started, and
  # its agent starts while the sign-in's is still being asked.
  step "a thread starts on {string} while its methods are being read",
       %{args: ["acme"]} = context do
    ctx = context |> acme(%{"methods" => [@browser]}) |> watched()
    ctx = Acp.launch(ctx, "Acme", "acme", "hello")
    thread = ctx.threads["Acme"]
    assert [%{"status" => "completed"}] = Acp.await_runs(thread, 1)

    # Another access setting has the next turn start the agent anew.
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.runtime-mode.set",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => thread,
        "runtimeMode" => "approval-required"
      })

    [{runtime, _}] = Registry.lookup(HalC2.Acp.Registry, thread)
    :ok = :sys.suspend(runtime)
    1 = :erlang.trace(runtime, true, [:receive])
    turn = Task.async(fn -> Acp.follow_up(ctx, "Acme", "hello again") end)
    assert_receive {:trace, ^runtime, :receive, {:"$gen_call", _, {:start_turn, _}}}, Wait.ms()
    1 = :erlang.trace(runtime, false, [:receive])
    pipe = unanswered(ctx)

    Map.merge(ctx, %{
      meanwhile: fn ctx ->
        asked(pipe)
        Acp.control(ctx, "acme", %{"silent" => [], "tells" => %{}})
        :ok = :sys.resume(runtime)
        ctx
      end,
      after_attempt: fn _ ->
        ended(pipe)
        Task.await(turn, Wait.ms())
        # The thread was not held up by it.
        assert [_, %{"status" => "completed"}] = Acp.await_runs(thread, 2)
      end
    })
  end

  step "the chosen method is gone when the agent is asked again", context do
    ctx = context |> acme(%{"auth" => "file", "methods" => [@browser]}) |> watched()
    Acp.control(ctx, "acme", %{"methods" => [%{@browser | "id" => "acme-new"}]})

    Map.put(ctx, :after_attempt, fn ctx ->
      assert Acp.requests(ctx, "acme", "authenticate") == []
      # The user is offered the one it has now.
      Acp.await_auth(ctx, "acme", &match?([%{"id" => "acme-new"}], &1["methods"]))
    end)
  end

  step "the MC cannot open terminals", context do
    World.put_app_env(:pty_device, Path.join(context.mc.home, "no-ptmx"))
    context
  end

  step "the agent's own sign-in fails", context do
    control = %{"auth" => "file", "methods" => [@browser], "authenticateError" => "Token expired"}
    acme(context, control)
  end

  # Which one is looked up in the registry, which is not there (`Acp.ready/1`).
  step "how {string} is installed cannot be looked up", %{args: ["acme"]} = context do
    ctx = context |> ops() |> Acp.ready()
    Acp.add_registry_instance("acme", "acme")
    ctx
  end

  # It was added to the MC; the version published since is not what its registry says it is.
  step "{string} cannot be made ready to run", %{args: ["acme"]} = context do
    ctx = context |> ops() |> Acp.publish()
    input = %{"agentId" => "acme"}
    {_, ctx} = World.call!(ctx, "server.prepareAcpRegistryAgent", input, "ops")
    Acp.add_registry_instance("acme", "acme")
    altered = Acp.acme_agent(ctx, version: "3.0.0", sha256: String.duplicate("0", 64))
    Acp.publish(ctx, [altered])
  end

  step "the process of {string} cannot be started", %{args: ["acme"]} = context do
    ctx = context |> ops() |> Acp.publish()
    Acp.add_registry_instance("acme", "acme")
    missing = [Path.join(ctx.mc.home, "bin/no-acme")]
    Application.put_env(:hal_c2, :acp_commands, %{"acme" => missing})
    ctx
  end

  step ~r/^"acme" (?:does not complete its first exchange|fails while its sign-in methods are being read)$/,
       context do
    acme(context, %{"methods" => [@browser], "initializeError" => "acme is broken"})
  end

  # A variable without a name is one no program can be started with.
  step "the login terminal cannot be opened", context do
    acme(context, %{"methods" => [Map.put(@terminal, "env", %{"" => "x"})]})
  end

  step "{string} refuses a session after a sign-in that succeeded", %{args: ["acme"]} = context do
    control = %{"auth" => "file", "methods" => [@browser], "sessionError" => "No seats left"}
    acme(context, control)
  end

  step "the user opens sign-in for {string}", %{args: ["acme"]} = context do
    {state, ctx} = Acp.watch_auth(context, "acme")
    Map.merge(ctx, %{told: state["message"], offered: Enum.map(state["methods"], & &1["id"])})
  end

  step "the user starts signing in to {string}", %{args: ["acme"]} = context do
    # One that signs in only through a terminal, for an MC without one.
    terminal? =
      context[:auth_instance] == nil and Application.get_env(:hal_c2, :pty_device) != nil

    ctx =
      if terminal? do
        ctx = acme(context, %{"auth" => "file", "methods" => [@terminal]})
        # However a client asks: naming no method, or one it was offered elsewhere.
        first = attempt(ctx, nil)
        second = attempt(first, "acme-terminal")
        assert second.told == first.told
        refute Enum.any?(Acp.launches(ctx, "acme"), &("login" in &1["args"]))
        second
      else
        attempt(context, "acme-login", context[:meanwhile] || (& &1))
      end

    if ctx[:after_attempt], do: ctx.after_attempt.(ctx)
    ctx
  end

  step "the user starts a terminal sign-in for {string}", %{args: ["acme"]} = context do
    attempt(context, "acme-terminal")
  end

  step "the user finishes signing in to {string}", %{args: ["acme"]} = context do
    attempt(context, "acme-login", fn ctx ->
      {state, ctx} = await_phase(ctx, "waiting")
      respond(ctx, state["interaction"], %{"type" => "browser", "action" => "accept"})
    end)
  end

  step "only the browser method is offered", context do
    assert context.offered == ["acme-login"]
    # Nor is the agent told that HAL-C2 can run one.
    assert [_ | _] = asked = Acp.requests(context, "acme", "initialize")

    for %{"params" => %{"clientCapabilities" => capabilities}} <- asked,
        do: assert(capabilities["auth"] == %{"terminal" => false})

    context
  end

  # --- terminal sign-ins -----------------------------------------------------------------

  defp type(ctx, text),
    do: respond(ctx, ctx.interaction, %{"type" => "terminal", "data" => text})

  step "the login command exits with an error", context do
    context |> type("wrong\n") |> failed()
  end

  step "the login command succeeds but a new session is refused", context do
    Acp.control(context, "acme", %{
      "sessionError" => "No seats left",
      "sessionErrorCode" => -32_603
    })

    ctx = context |> type("ok\n") |> failed()
    assert File.exists?(auth_file(ctx))
    ctx
  end

  # What is typed is what fails: the sign-in was over.
  step "the user types after the terminal has closed", context do
    ctx = context |> type("wrong\n") |> failed()

    input = %{
      "instanceId" => "acme",
      "flowId" => ctx.flow,
      "interactionId" => ctx.interaction["id"],
      "response" => %{"type" => "terminal", "data" => "ok\n"}
    }

    {{:error, _, refusal}, ctx} = World.call(ctx, "provider.auth.respond", input, "ops")
    refute File.exists?(auth_file(ctx))
    Map.put(ctx, :told, refusal["detail"])
  end

  defp failed(ctx) do
    {state, ctx} = await_phase(ctx, "failed")
    Map.put(ctx, :told, state["message"])
  end

  # The agent's own reason can follow.
  step "the sign-in fails with {string}", %{args: [message]} = context do
    assert String.starts_with?(context.told, message)
    refute status() == "authenticated"
    context
  end

  # Characters that take two of the units clients count in are among them.
  step "a terminal sign-in for {string} has printed more than 16,384 characters",
       %{args: ["acme"]} = context do
    printed = Enum.map_join(1..3000, &"#{&1}😀 ")
    control = %{"auth" => "file", "methods" => [@terminal], "loginOutput" => printed}
    ctx = context |> acme(control) |> start_sign_in("acme-terminal")
    done? = &String.ends_with?(get_in(&1, ["interaction", "output"]) || "", "Paste code: ")
    {_, ctx} = Acp.await_auth(ctx, "acme", done?)
    Map.put(ctx, :printed, printed <> "Paste code: ")
  end

  # Another client of the same user: what a sign-in shows is kept from anyone else's
  # (`HalC2.ProviderAuth.view/2`).
  step "another client opens the sign-in", context do
    ctx = World.put_client(context, "other", Mc.connect(context.mc))
    {state, ctx} = Acp.watch_auth(ctx, "acme", "other")
    Map.put(ctx, :interaction, state["interaction"])
  end

  step "it receives the last 16,384 characters and where they start in the output", context do
    %{"type" => "terminal", "output" => output, "outputOffset" => stop} = context.interaction
    units = &:unicode.characters_to_binary(&1, :utf8, {:utf16, :little})
    printed = units.(context.printed)
    assert byte_size(units.(output)) == 2 * 16_384
    # `outputOffset` counts what was printed up to the end of `output`.
    start = stop - 16_384
    assert start > 0 and stop == div(byte_size(printed), 2)
    assert binary_part(printed, 2 * start, 2 * 16_384) == units.(output)
    context
  end

  # --- one login for the instances of an agent ---------------------------------------------

  step "a sign-in for one of them is running", context do
    ctx = start_sign_in(context, "acme-login")
    {_, ctx} = await_phase(ctx, "waiting")
    ctx
  end

  step "no second sign-in is started for the other", context do
    {_, ctx} = context |> Acp.watch_auth("acme-two")
    other = %{"instanceId" => "acme-two", "methodId" => "acme-login"}
    {{:error, _, refusal}, ctx} = World.call(ctx, "provider.auth.start", other, "ops")
    assert refusal["detail"] == @shared
    # Signing out would change the same login.
    {{:error, _, refusal}, ctx} = World.call(ctx, "provider.auth.logout", other, "ops")
    assert refusal["detail"] == @shared
    assert Acp.requests(ctx, "acme-two", "authenticate") == []
    assert Acp.requests(ctx, "acme-two", "logout") == []

    # The first goes on, and once it is over the other's can start.
    {state, ctx} = Acp.watch_auth(ctx, "acme")
    assert state["phase"] == "waiting"
    first = %{"instanceId" => "acme", "flowId" => ctx.flow}
    {_, ctx} = World.call!(ctx, "provider.auth.cancel", first, "ops")
    {_, ctx} = World.call!(ctx, "provider.auth.start", other, "ops")
    {_, ctx} = Acp.await_auth(ctx, "acme-two", &(&1["phase"] == "waiting"))
    ctx
  end

  # --- signing out -----------------------------------------------------------------------

  defp sign_out(ctx) do
    {{:error, _, refusal}, ctx} =
      World.call(ctx, "provider.auth.logout", %{"instanceId" => "acme"}, "ops")

    {refusal["detail"], ctx}
  end

  step "the user signs out of {string} and the agent refuses or cannot sign out",
       %{args: ["acme"]} = context do
    ctx = context |> acme(%{"methods" => [@browser], "logout" => false}) |> watched()
    {cannot, ctx} = sign_out(ctx)
    assert Acp.requests(ctx, "acme", "logout") == []

    Acp.control(ctx, "acme", %{"logout" => true, "logoutError" => "Not while syncing"})
    {refused, ctx} = sign_out(ctx)
    assert [_] = Acp.requests(ctx, "acme", "logout")
    assert refused == cannot <> " Not while syncing."

    # Every client that has the sign-in open is told, too.
    {_, ctx} =
      Acp.await_auth(ctx, "acme", &(&1["phase"] == "failed" and &1["message"] == refused))

    Map.put(ctx, :told, cannot)
  end

  # Tests shorten the minute with `:acp_session_timeout_ms`.
  step "the user signs out of {string} and the agent does not finish in 60 seconds",
       %{args: ["acme"]} = context do
    ctx = acme(context, %{"methods" => [@browser], "silent" => ["logout"]})
    Application.put_env(:hal_c2, :acp_session_timeout_ms, 300)
    {told, ctx} = sign_out(ctx)
    assert [_] = Acp.requests(ctx, "acme", "logout")
    Map.put(ctx, :told, told)
  end

  # --- what a method takes when done by hand -----------------------------------------------

  # A check, as a client that has sign-in open sees it.
  defp check_methods(ctx) do
    Acp.check("acme")
    {state, ctx} = Acp.watch_auth(ctx, "acme")
    Map.put(ctx, :methods, Map.new(state["methods"], &{&1["id"], &1}))
  end

  step "{string} offers a terminal sign-in that adds the argument {string} and sets the variable {string} to {string}",
       %{args: ["acme", argument, name, value]} = context do
    by_hand = Map.merge(@terminal, %{"args" => [argument], "env" => %{name => value}})
    long = %{by_hand | "id" => "acme-long", "args" => [argument, String.duplicate("x", 2048)]}

    context
    |> acme(%{"auth" => "file", "methods" => [by_hand, long]})
    |> Map.put(:check_instance, &check_methods/1)
  end

  step "the method carries the command line {string} followed by the agent's command and {string}",
       %{args: [set, argument]} = context do
    line = context.methods["acme-terminal"]["command"]
    assert String.starts_with?(line, set <> " ")

    assert line |> String.replace_prefix(set, "") |> OptionParser.split() ==
             Acp.agent_cmd(context, "acme") ++ [argument]

    # A shell runs the agent's login with it.
    System.cmd("sh", ["-c", "eval \"$1\" </dev/null", "sh", line])

    assert %{"args" => [^argument], "env" => %{"ACME_MODE" => "team plan"}} =
             List.last(Acp.launches(context, "acme"))

    context
  end

  step "a command line longer than 2,048 characters is left out", context do
    assert %{"type" => "terminal"} = long = context.methods["acme-long"]
    refute Map.has_key?(long, "command")
    context
  end

  step "{string} offers a sign-in method that reads more than 16 variables and links to an address that is not http or https",
       %{args: ["acme"]} = context do
    vars = for i <- 1..18, do: %{"name" => "ACME_KEY_#{i}"}
    keys = %{"id" => "acme-keys", "name" => "Keys", "type" => "env_var", "vars" => vars}
    linked = %{keys | "id" => "acme-linked"} |> Map.put("link", "https://acme.test/keys")
    methods = [Map.put(keys, "link", "acme://keys"), linked]

    context
    |> acme(%{"methods" => methods})
    |> Map.put(:check_instance, &check_methods/1)
  end

  step "the method names the first 16 variables", context do
    names = for i <- 1..16, do: "ACME_KEY_#{i}"
    assert %{"type" => "credentials", "envVarNames" => ^names} = context.methods["acme-keys"]
    context
  end

  step "it carries no link", context do
    refute Map.has_key?(context.methods["acme-keys"], "link")
    # One to a web address is kept.
    assert context.methods["acme-linked"]["link"] == "https://acme.test/keys"
    context
  end

  # --- a session the agent refuses for want of a sign-in ---------------------------------

  # What was asked of the agent since `ctx.asked`, the length of its log then.
  defp asked_since(ctx, method) do
    ctx
    |> Acp.log("acme")
    |> Enum.drop(ctx.asked)
    |> Enum.filter(&(&1["event"] == "request" and &1["method"] == method))
  end

  defp thread_on_acme(ctx, title) do
    ctx = Map.put(ctx, :asked, length(Acp.log(ctx, "acme")))
    ctx = Acp.launch(ctx, title, "acme", "hello")
    [run] = Acp.await_runs(ctx.threads[title], 1)
    Map.put(ctx, :run, run)
  end

  step "the instance of {string} is set to the sign-in method {string}",
       %{args: ["acme", method]} = context do
    terminal = %{@terminal | "id" => "terminal"}
    ctx = acme(context, %{"auth" => "file", "methods" => [@browser, terminal]})
    ctx = set(ctx, ["config", "authMethodId"], method)
    assert Acp.check("acme")["auth"]["status"] == "unauthenticated"
    ctx
  end

  step "a thread starts a session on it", context do
    thread_on_acme(context, "Acme")
  end

  step ~r/^the session fails with '(?<message>.+)'$/, %{args: [message]} = context do
    assert %{"status" => "failed", "failure" => ^message} = context.run
    sessions = HalC2.StreamState.list(Acp.stream(context.threads["Acme"]), "provider-session")
    assert Enum.map(sessions, & &1["lastError"]) == [message]
    # Nor was the agent asked to sign in another way.
    assert asked_since(context, "authenticate") == []
    assert asked_since(context, "session/prompt") == []
    context
  end

  step "{string} can sign in by itself without the user", %{args: ["acme"]} = context do
    alone = %{"id" => "acme-alone", "name" => "Use this machine's login", "type" => "agent"}
    control = %{"auth" => "file", "methods" => [@terminal, alone], "signsInAlone" => true}
    acme(context, control)
  end

  # The agent was signed in when it was last checked, and no longer is.
  step "{string} refuses a new session saying sign-in is required",
       %{args: ["acme"]} = context do
    File.write!(auth_file(context), "signed in")
    assert Acp.check("acme")["status"] == "ready"
    File.rm!(auth_file(context))
    thread_on_acme(context, "Acme")
  end

  step "the MC asks {string} to sign in and tries the session once more",
       %{args: ["acme"]} = context do
    assert %{"status" => "completed"} = context.run
    assert [%{"params" => %{"methodId" => "acme-alone"}}] = asked_since(context, "authenticate")
    assert [_, _] = asked_since(context, "session/new")

    # Once: an agent that says it signed in and refuses again is not asked again.
    File.rm!(auth_file(context))
    Acp.control(context, "acme", %{"signsInAlone" => "forgets"})
    again = thread_on_acme(context, "Again")
    assert %{"status" => "failed", "failure" => failure} = again.run
    assert failure =~ "Authentication required"
    assert [_] = asked_since(again, "authenticate")
    assert [_, _] = asked_since(again, "session/new")
    context
  end
end
