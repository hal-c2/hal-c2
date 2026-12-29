defmodule HalC2.Steps.Providers.AcpRegistry do
  @moduledoc """
  Steps for `features/providers/acp-registry.feature`: agents from the ACP Registry.

  The registry is served on loopback by `HalC2.Test.AcpFixtures` and lists "acme", whose
  archive holds `bin/acme`, which runs the fake agent "acme". Scenarios that are not
  about installing run the instance "acme" straight as that fake (`run_as/3`). Sign-in
  RPCs go through the client "ops", so the frames the other clients await are never
  skipped while an RPC reply is awaited.
  """
  use Cucumber.StepDefinition

  import HalC2.Test.Shell, only: [sh: 1]
  import ExUnit.Assertions

  alias HalC2.Test.AcpFixtures, as: Acp
  alias HalC2.Test.FakeAcp
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @browser %{"id" => "acme-login", "name" => "Log in with Acme"}
  @terminal %{
    "id" => "acme-terminal",
    "name" => "Sign in in a terminal",
    "type" => "terminal",
    "args" => ["login"]
  }
  @api_key %{
    "id" => "acme-key",
    "name" => "API key",
    "type" => "env_var",
    "vars" => [%{"name" => "ACME_API_KEY"}]
  }

  # --- helpers -------------------------------------------------------------------------

  # The registry instance "acme", run as the fake agent "acme" with `control`.
  defp acme(ctx, control \\ %{}) do
    # Connected first: a client connecting reads every message the test process gets.
    ctx = ctx |> ops() |> Acp.publish() |> Acp.run_as("acme", "acme")
    Acp.control(ctx, "acme", control)
    Acp.add_registry_instance("acme", "acme")
    Map.put(ctx, :auth_instance, "acme")
  end

  defp signed_out_acme(ctx, methods) do
    ctx = acme(ctx, %{"auth" => "file", "methods" => methods})
    assert Acp.check("acme")["auth"]["status"] == "unauthenticated"
    ctx
  end

  defp tools(ctx, id \\ "acme"), do: Path.join([ctx.mc.home, "tools", id])

  defp installed(ctx),
    do: Path.join([tools(ctx), "2.0.0", HalC2.Acp.Catalog.platform(), "bin", "acme"])

  defp ops(ctx) do
    if Map.has_key?(ctx.clients, "ops"),
      do: ctx,
      else: World.put_client(ctx, "ops", Mc.connect(ctx.mc))
  end

  defp prepare(ctx, id) do
    ctx = ops(ctx)
    {reply, ctx} = World.call(ctx, "server.prepareAcpRegistryAgent", %{"agentId" => id}, "ops")
    Map.put(ctx, :reply, reply)
  end

  defp operation_error(reply) do
    assert {:error, message, %{"_tag" => "AcpRegistryOperationError"} = detail} = reply
    Map.put_new(detail, "message", message)
  end

  # Starts a sign-in with `method` from "ops", watched on the client `watcher`.
  defp start_sign_in(ctx, method, watcher \\ "default") do
    ctx = ops(ctx)

    ctx =
      if ctx[:auth_subs][{watcher, "acme"}],
        do: ctx,
        else: ctx |> Acp.watch_auth("acme", watcher) |> elem(1)

    {state, ctx} =
      World.call!(
        ctx,
        "provider.auth.start",
        %{"instanceId" => "acme", "methodId" => method},
        "ops"
      )

    Map.put(ctx, :flow, state["flowId"])
  end

  defp await_phase(ctx, phase, fun \\ fn _ -> true end, watcher \\ "default") do
    flow = ctx.flow

    Acp.await_auth(
      ctx,
      "acme",
      &(&1["flowId"] == flow and &1["phase"] == phase and fun.(&1)),
      watcher
    )
  end

  defp respond(ctx, interaction, response) do
    {_, ctx} =
      World.call!(
        ctx,
        "provider.auth.respond",
        %{
          "instanceId" => "acme",
          "flowId" => ctx.flow,
          "interactionId" => interaction["id"],
          "response" => response
        },
        "ops"
      )

    ctx
  end

  defp terminal_shows?(text),
    do:
      &(get_in(&1, ["interaction", "type"]) == "terminal" and &1["interaction"]["output"] =~ text)

  # Subscribes client `name` to its config, so later provider changes arrive as frames.
  defp watch_providers(ctx, name \\ "default") do
    sub = 3000 + System.unique_integer([:positive])

    client =
      Mc.sub(World.client(ctx, name), sub, %{
        "type" => "config",
        "mc" => Atom.to_string(node())
      })

    {_, client} = Mc.await(client, &(&1["t"] == "config" and &1["id"] == sub))

    ctx
    |> World.put_client(name, client)
    |> put_in([Access.key(:config_subs, %{}), name], sub)
  end

  # Waits on client `name` for a provider list whose "acme" entry matches `fun`.
  defp await_acme(ctx, fun, name \\ "default") do
    sub = ctx.config_subs[name]

    {frame, client} =
      Mc.await(
        World.client(ctx, name),
        fn frame ->
          frame["t"] == "config.providers" and frame["id"] == sub and
            case Enum.find(frame["providers"], &(&1["instanceId"] == "acme")) do
              nil -> false
              entry -> fun.(entry)
            end
        end
      )

    {Enum.find(frame["providers"], &(&1["instanceId"] == "acme")),
     World.put_client(ctx, name, client)}
  end

  defp thread(ctx), do: ctx.threads[ctx.thread]

  defp run_on_acme(ctx, text, opts \\ []) do
    ctx = Acp.launch(ctx, "Acme", "acme", text, opts)
    Map.put(ctx, :thread, "Acme")
  end

  defp interaction_mode(ctx, mode) do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.interaction-mode.set",
        "commandId" => "cmd-mode-#{System.unique_integer([:positive])}",
        "threadId" => thread(ctx),
        "interactionMode" => mode
      })

    ctx
  end

  # The thread's prompts and the modes set between them, in order.
  defp mode_calls(ctx) do
    Enum.flat_map(Acp.log(ctx, "acme"), fn
      %{"event" => "request", "method" => "session/prompt", "params" => %{"prompt" => prompt}} ->
        # Title generation prompts the agent too, on a session of its own.
        if Enum.any?(prompt, &((&1["text"] || "") =~ "Return a JSON object")),
          do: [],
          else: [:prompt]

      %{
        "event" => "request",
        "method" => "session/set_config_option",
        "params" => %{"configId" => "mode", "value" => value}
      } ->
        [{"mode", value}]

      _ ->
        []
    end)
  end

  defp url_action(id), do: &(get_in(&1, ["auth", "action", "elicitationId"]) == id)

  defp agent(ctx, id, name, dist) do
    Map.merge(Acp.acme_agent(ctx, id: id, name: name), %{
      "description" => "#{name}, an ACP agent",
      "distribution" => dist
    })
  end

  defp npx(package), do: %{"npx" => %{"package" => package}}

  defp elsewhere,
    do: %{
      "binary" => %{
        "plan9-mips" => %{"archive" => "https://example.com/a.tar.gz", "cmd" => "./a"}
      }
    }

  defp ids(reply) do
    assert {:ok, %{"agents" => agents}} = reply
    Enum.map(agents, & &1["id"])
  end

  # --- the registry --------------------------------------------------------------------

  step "matching agents are listed, best match first, at most 20", context do
    assert {:ok, %{"agents" => agents}} = context.reply
    assert length(agents) == 20
    query = String.downcase(context.query)

    rank = fn agent ->
      name = String.downcase(agent["name"])
      id = agent["id"]

      cond do
        id == query or name == query -> 0
        String.starts_with?(id, query) or String.starts_with?(name, query) -> 1
        true -> 2
      end
    end

    assert Enum.all?(
             agents,
             &(rank.(&1) < 2 or String.contains?(String.downcase(&1["name"]), query))
           )

    assert agents == Enum.sort_by(agents, &{rank.(&1), String.downcase(&1["name"])})
    context
  end

  step "agents without a build for this platform are left out", context do
    refute Enum.any?(ids(context.reply), &String.contains?(&1, "elsewhere"))
    context
  end

  step "the user opens the registry search without a query", context do
    ctx = context |> Acp.serve_registry() |> ops()

    ctx =
      Acp.publish(ctx, [
        Acp.acme_agent(ctx),
        agent(ctx, "npx-agent", "Npx Agent", npx("@acme/npx-agent@1.0.0")),
        agent(ctx, "elsewhere", "Elsewhere", elsewhere())
      ])

    {reply, ctx} =
      Acp.with_runners(ctx, fn ->
        World.call(ctx, "server.searchAcpRegistry", %{"query" => ""}, "ops")
      end)

    Map.put(ctx, :reply, reply)
  end

  step "every compatible agent is listed", context do
    assert ids(context.reply) == ["acme", "npx-agent"]
    context
  end

  step "the user installs the registry agent {string}", %{args: [id]} = context do
    ctx = context |> Acp.publish() |> prepare(id)
    assert {:ok, %{"agentId" => ^id, "version" => "2.0.0", "prepared" => true}} = ctx.reply

    # The client adds the instance once the agent is prepared.
    Acp.write_settings(ctx, fn settings ->
      put_in(settings, [Access.key("providerInstances", %{}), id], %{
        "driver" => "acpRegistry",
        "enabled" => true,
        "config" => %{"agentId" => id}
      })
    end)
  end

  step "{string} is installed under the MC's tools folder at the registry's version",
       %{args: [id]} = context do
    assert id == "acme"
    assert File.regular?(installed(context))
    assert File.ls!(tools(context)) == ["2.0.0"]
    context
  end

  step "an instance of {string} is created and enabled", %{args: [id]} = context do
    assert %{"driver" => "acpRegistry", "config" => %{"agentId" => ^id}} =
             HalC2.Settings.settings()["providerInstances"][id]

    assert %{"enabled" => true, "driver" => "acpRegistry"} = Acp.provider(id)
    context
  end

  step "an instance of {string} exists", %{args: [id]} = context do
    ctx = acme(context)
    assert id == "acme"
    # Adding an instance in a client prepares its agent first.
    ctx = prepare(ctx, id)
    assert {:ok, %{"prepared" => true}} = ctx.reply
    ctx
  end

  step "the user searches the registry for {string}", %{args: [query]} = context do
    ctx = ops(context)

    {reply, ctx} =
      Acp.with_runners(ctx, fn ->
        World.call(ctx, "server.searchAcpRegistry", %{"query" => query}, "ops")
      end)

    Map.put(ctx, :reply, reply)
  end

  step "the registry lists Kimi CLI", context do
    ctx = context |> Acp.serve_registry()

    Acp.publish(ctx, [
      Map.merge(Acp.acme_agent(ctx, id: "kimi"), %{
        "name" => "Kimi CLI",
        "version" => "1.52.0",
        "repository" => "https://github.com/MoonshotAI/kimi-cli"
      })
    ])
  end

  step "the registry lists Kimi Code {word}", %{args: [version]} = context do
    ctx = context |> Acp.serve_registry()

    Acp.publish(ctx, [
      Map.merge(Acp.acme_agent(ctx, id: "kimi"), %{
        "name" => "Kimi Code",
        "version" => version,
        "repository" => "https://github.com/MoonshotAI/kimi-code"
      })
    ])
  end

  step "Kimi is offered as the registry's Kimi Code {word}", %{args: [version]} = context do
    assert {:ok, %{"agents" => [%{"id" => "kimi", "version" => ^version}]}} = context.reply
    context
  end

  step "Kimi is offered as Kimi Code, checked against its checksum", context do
    assert {:ok, %{"agents" => [kimi]}} = context.reply

    assert %{
             "id" => "kimi",
             "name" => "Kimi Code",
             "version" => "2.3.1",
             "repository" => "https://github.com/MoonshotAI/kimi-code",
             "integrity" => "sha256"
           } = kimi

    context
  end

  # The client marks a result as added when one of its instances runs that agent.
  step "{string} is shown as already added", %{args: [id]} = context do
    assert id in ids(context.reply)
    {%{"settings" => settings}, ctx} = World.call!(context, "hal-c2.readSettings", %{})

    assert Enum.any?(
             settings["providerInstances"],
             fn {_, instance} ->
               instance["driver"] == "acpRegistry" and instance["config"]["agentId"] == id
             end
           )

    ctx
  end

  step "the registry agent {string} runs through npx", %{args: [id]} = context do
    ctx = Acp.serve_registry(context)
    Acp.publish(ctx, [agent(ctx, id, "Acme", npx("@acme/agent@2.0.0"))])
  end

  step "npm is not installed on the MC", context do
    # `AcpFixtures.ready/1` puts PATH back after the scenario.
    empty = Path.join(context.mc.home, "empty-bin")
    File.mkdir_p!(empty)
    System.put_env("PATH", empty)
    assert System.find_executable("npm") == nil
    Map.put(context, :runners_removed, true)
  end

  step "the user is told to install npm to use this agent", context do
    assert %{"reason" => "runner_unavailable", "message" => "Install npm to use this agent."} =
             operation_error(context.reply)

    refute File.exists?(tools(context))
    context
  end

  step "the registry lists a checksum for {string}", %{args: [id]} = context do
    ctx = Acp.publish(context)
    assert {:ok, agents} = HalC2.Acp.Catalog.index(true)
    agent = Enum.find(agents, &(&1["id"] == id))

    assert agent["distribution"]["binary"][HalC2.Acp.Catalog.platform()]["sha256"] =~
             ~r/^[0-9a-f]{64}$/

    ctx
  end

  step "the downloaded archive does not match it", context do
    # The archive is replaced after the registry listed its checksum.
    File.write!(Path.join(context.acp.served, "acme.tar.gz"), "tampered")
    context
  end

  step "adding {string} fails with a checksum error", %{args: [id]} = context do
    ctx = prepare(context, id)
    assert %{"reason" => "checksum_mismatch"} = operation_error(ctx.reply)
    ctx
  end

  step "nothing is installed", context do
    assert Path.wildcard(Path.join(tools(context), "**/*"), match_dot: true)
           |> Enum.filter(&File.regular?/1) == []

    context
  end

  step "the archive downloaded for {string} cannot be unpacked", %{args: [id]} = context do
    ctx = Acp.serve_registry(context)
    Acp.publish(ctx, [Acp.acme_agent(ctx, id: id, archive: "not a tarball")])
  end

  step "adding {string} fails saying the archive is invalid", %{args: [id]} = context do
    ctx = prepare(context, id)
    assert %{"reason" => "archive_invalid"} = operation_error(ctx.reply)
    refute File.exists?(installed(ctx))
    ctx
  end

  step "the MC has never fetched the registry", context do
    ctx = Acp.ready(context)
    refute File.exists?(Path.join([HalC2.Paths.cache_dir(), "acp-registry", "registry.json"]))
    assert :persistent_term.get({HalC2.Acp.Catalog, :index}, nil) == nil
    ctx
  end

  step "the registry cannot be reached", context do
    # A closed loopback port: nothing answers there.
    World.put_app_env(:acp_registry_url, "http://127.0.0.1:1/registry.json")
    context
  end

  step "the user is told the registry is unavailable", context do
    assert %{
             "reason" => "registry_unavailable",
             "message" => "The ACP Registry could not be loaded."
           } =
             operation_error(context.reply)

    context
  end

  step "the MC fetched the registry an hour ago", context do
    ctx = Acp.publish(context)
    {:ok, [_]} = HalC2.Acp.Catalog.index(true)
    assert Acp.registry_requests(ctx) == ["registry.json"]
    cache = Path.join([HalC2.Paths.cache_dir(), "acp-registry", "registry.json"])
    File.touch!(cache, System.os_time(:second) - 3600)
    # An MC that starts now has only the file.
    :persistent_term.erase({HalC2.Acp.Catalog, :index})
    ctx
  end

  step "the MC needs registry data without a search", context do
    Map.put(context, :described, HalC2.Acp.Catalog.describe("acme"))
  end

  step "the cached copy is used", context do
    assert %{name: "Acme", version: "2.0.0"} = context.described
    assert Acp.registry_requests(context) == ["registry.json"]
    context
  end

  step "one instance of {string} exists", %{args: [id]} = context do
    ctx = context |> Acp.publish() |> prepare(id)
    assert {:ok, _} = ctx.reply
    Acp.add_registry_instance(id, id)
    assert File.regular?(installed(ctx))
    ctx
  end

  step "the registry agent {string} is installed on the environment as a binary",
       %{args: [id]} = context do
    ctx = Acp.serve_registry(context)
    ctx = ctx |> Acp.publish([Acp.acme_agent(ctx, id: id)]) |> prepare(id)
    assert {:ok, %{"version" => "2.0.0", "distribution" => "binary"}} = ctx.reply
    Acp.add_registry_instance(id, id)
    Map.put(ctx, :installed_agent, id)
  end

  step "the registry publishes a newer version of {string}", %{args: [id]} = context do
    Acp.publish(context, [Acp.acme_agent(context, id: id, version: "2.1.0")])
  end

  step "{string} is still ready to run", %{args: [id]} = context do
    assert HalC2.Acp.Catalog.readiness(%{"agentId" => id}) == :ok
    entry = Acp.check(id)
    assert entry["installed"] == true
    refute entry["unready"]
    refute entry["availability"] == "unavailable"
    context
  end

  step "its threads still start", context do
    id = context.installed_agent
    ctx = Acp.launch(context, "Installed", id, "hello")
    assert [%{"status" => "completed"}] = Acp.await_runs(ctx.threads["Installed"], 1)
    assert Acp.assistant_text(ctx.threads["Installed"]) =~ "Hello from #{id}"
    ctx
  end

  step "the user deletes that instance", context do
    ctx =
      Acp.write_settings(context, fn settings ->
        update_in(settings, ["providerInstances"], &Map.delete(&1, "acme"))
      end)

    # As the settings panel does once the last instance of an agent is gone.
    {reply, ctx} =
      World.call(ctx, "server.uninstallAcpRegistryManagedBinary", %{"agentId" => "acme"})

    Map.put(ctx, :reply, reply)
  end

  step "the downloaded files for {string} are removed", %{args: [id]} = context do
    assert {:ok, %{"agentId" => ^id, "removed" => true}} = context.reply
    refute File.exists?(tools(context, id))
    context
  end

  step "the instance of {string} has an executable override", %{args: [id]} = context do
    ctx = Acp.publish(context)
    local = Acp.wrapper(ctx, Path.join([ctx.mc.home, "local", "acme-dev"]), id)

    Acp.add_registry_instance(id, id, %{
      "config" => %{"agentId" => id, "commandPath" => local}
    })

    Map.put(ctx, :local, local)
  end

  step "the user sends a message on that instance", context do
    ctx = run_on_acme(context, "hello")
    [run] = Acp.await_runs(thread(ctx), 1)

    # A failed turn's refusal is left where "it fails with ..." reads it.
    if run["status"] == "failed" do
      session = HalC2.StreamState.list(Acp.stream(thread(ctx)), "provider-session")
      message = session |> Enum.map(& &1["lastError"]) |> Enum.reject(&is_nil/1) |> List.last()
      Map.put(ctx, :reply, {:error, message || "turn failed", %{}})
    else
      ctx
    end
  end

  # --- a .cmd shim on Windows -----------------------------------------------------------

  # Windows is the MC's `:os_type`; the registry agent is a `.cmd` shim, which only a
  # `cmd.exe` runs. The `cmd.exe` on this machine's PATH logs its argv, drops `/c` and
  # runs the script with the same standard streams, as the real one does.
  step "HAL-C2 runs on Windows and starts an owned ACP registry agent packaged behind a \".cmd\" shim",
       context do
    ctx = acme(context)
    World.put_app_env(:os_type, {:win32, :nt})
    bin = Path.join(ctx.mc.home, "windows-bin")
    log = Path.join(ctx.mc.home, "cmd-exe.log")
    File.mkdir_p!(bin)

    File.write!(
      Path.join(bin, "cmd.exe"),
      "#!/bin/sh\necho \"$*\" >> #{sh(log)}\nshift\nexec \"$@\"\n"
    )

    File.chmod!(Path.join(bin, "cmd.exe"), 0o755)
    World.put_os_env("PATH", bin <> ":" <> System.get_env("PATH"))
    shim = Acp.wrapper(ctx, Path.join(bin, "acme.cmd"), "acme")
    World.put_app_env(:acp_commands, %{"acme" => [shim]})
    Map.merge(ctx, %{shim: shim, cmd_log: log})
  end

  step "the MC spawns that ACP agent process", context do
    ctx = run_on_acme(context, "hello")
    [run] = Acp.await_runs(thread(ctx), 1)
    Map.put(ctx, :run, run)
  end

  step "the process stays attached to its stdio pipes so ACP requests and responses flow without hanging",
       context do
    # `cmd.exe /c <shim>` started it, and the turn round-tripped over its pipes.
    assert File.read!(context.cmd_log) =~ "/c #{context.shim}"
    assert context.run["status"] == "completed"
    assert Acp.assistant_text(thread(context)) =~ "Hello from acme"
    context
  end

  step "the local executable runs with the registry's arguments and environment", context do
    assert [launch | _] = Acp.session_launches(context, "acme")
    assert launch["argv0"] == context.local
    assert launch["args"] == ["--acp"]
    assert launch["env"]["ACME_MODE"] == "registry"
    assert Acp.assistant_text(thread(context)) =~ "Hello from acme"
    # Nothing was downloaded for it.
    refute File.exists?(tools(context))
    context
  end

  # --- sign-in -------------------------------------------------------------------------

  step "the agent {string} refuses new sessions until the user signs in",
       %{args: [_]} = context do
    acme(context, %{"auth" => "file", "methods" => [@browser]})
  end

  step "the MC checks {string}", %{args: [id]} = context do
    Map.put(context, :entry, Acp.check(id))
  end

  step "{string} is shown as signed out with {string}", %{args: [_, message]} = context do
    assert %{"auth" => %{"status" => "unauthenticated"}, "message" => ^message} = context.entry
    assert context.entry["setup"]["canAuthenticate"] == true
    context
  end

  step "{string} offers a terminal sign-in", %{args: [_]} = context do
    signed_out_acme(context, [@terminal])
  end

  # "acme" signs in in a terminal; a Cursor instance in the browser.
  step "the user signs in to {string}", %{args: [id]} = context do
    cond do
      context[:refused_sign_in] ->
        {{state, ctx}, log} =
          ExUnit.CaptureLog.with_log(fn ->
            ctx = start_sign_in(context, "acme-login")
            # The browser step, where there is one: the session after it is refused.
            ctx = accept_browser(ctx)
            await_phase(ctx, "failed")
          end)

        Map.merge(ctx, %{told: state["message"], log: log})

      id == "acme" ->
        ctx = start_sign_in(context, "acme-terminal")
        {state, ctx} = await_phase(ctx, "waiting", terminal_shows?("Paste code: "))
        Map.put(ctx, :interaction, state["interaction"])

      true ->
        HalC2.Steps.Providers.Cursor.sign_in_to(context, id)
    end
  end

  # Accepts the browser sign-in the agent asks for; a sign-in it refuses asks none.
  defp accept_browser(%{refused_sign_in: :session} = ctx) do
    {state, ctx} =
      await_phase(ctx, "waiting", &(get_in(&1, ["interaction", "type"]) == "browser"))

    respond(ctx, state["interaction"], %{"type" => "browser", "action" => "accept"})
  end

  defp accept_browser(ctx), do: ctx

  step "the agent's login runs in a terminal on the MC that the user can type into",
       context do
    assert %{"type" => "terminal", "id" => "terminal"} = context.interaction
    # The login is the agent's own command with the method's arguments.
    assert [%{"args" => ["login"]}] =
             Enum.filter(Acp.launches(context, "acme"), &("login" in &1["args"]))

    # What the user types reaches the login.
    respond(context, context.interaction, %{"type" => "terminal", "data" => "ok\n"})
  end

  step "{string} is shown as signed in once a fresh session succeeds", %{args: [id]} = context do
    {state, ctx} = await_phase(context, "succeeded")
    assert state["message"] == "Sign-in complete."
    assert File.exists?(Path.join(Acp.dir(ctx), "acme.auth"))
    assert [_ | _] = Acp.requests(ctx, "acme", "session/new")
    assert Acp.check(id)["auth"]["status"] == "authenticated"
    ctx
  end

  step "a terminal sign-in for {string} is running", %{args: [_]} = context do
    ctx = signed_out_acme(context, [@terminal])
    ctx = start_sign_in(ctx, "acme-terminal")
    {state, ctx} = await_phase(ctx, "waiting", terminal_shows?("Paste code: "))
    Map.put(ctx, :interaction, state["interaction"])
  end

  step "the user resizes the sign-in view", context do
    respond(context, context.interaction, %{
      "type" => "terminal",
      "size" => %{"cols" => 100, "rows" => 30}
    })
  end

  step "the sign-in terminal is resized to match", context do
    {_, ctx} = await_phase(context, "waiting", terminal_shows?("size 100x30"))
    ctx
  end

  step "{string} signs in with an API key", %{args: [_]} = context do
    ctx = acme(context, %{"auth" => "env:ACME_API_KEY", "methods" => [@api_key]})
    assert Acp.check("acme")["auth"]["status"] == "unauthenticated"
    watch_providers(ctx)
  end

  step "the user signs in and enters the key", context do
    # The client saves the key in the instance's environment, then signs in with it.
    ctx =
      Acp.write_settings(context, fn settings ->
        put_in(settings, ["providerInstances", "acme", "environment"], [
          %{"name" => "ACME_API_KEY", "value" => "sk-acme"}
        ])
      end)

    start_sign_in(ctx, "acme-key")
  end

  step "the key is passed to the agent and {string} is checked again", %{args: [_]} = context do
    {_, ctx} = await_phase(context, "succeeded")
    assert Acp.requests(ctx, "acme", "authenticate") == []
    assert %{"env" => %{"ACME_API_KEY" => "sk-acme"}} = List.last(Acp.launches(ctx, "acme"))
    # The check is over once it no longer says that it runs.
    checked? = &(&1["auth"]["status"] == "authenticated" and &1["message"] == nil)
    {entry, ctx} = await_acme(ctx, checked?)
    assert [_ | _] = entry["models"]
    ctx
  end

  step "{string} offers a browser method and a terminal method", %{args: [_]} = context do
    signed_out_acme(context, [@browser, @terminal])
  end

  step "the user picks the terminal method", context do
    start_sign_in(context, "acme-terminal")
  end

  step "the terminal sign-in starts", context do
    {state, ctx} = await_phase(context, "waiting", terminal_shows?("Paste code: "))
    assert state["interaction"]["type"] == "terminal"

    assert [%{"args" => ["login"]}] =
             Enum.filter(Acp.launches(ctx, "acme"), &("login" in &1["args"]))

    # The browser method was not started.
    assert Acp.requests(ctx, "acme", "authenticate") == []
    ctx
  end

  step "{string} signs in through a browser page", %{args: [_]} = context do
    signed_out_acme(context, [@browser])
  end

  step "the user starts sign-in", context do
    start_sign_in(context, "acme-login")
  end

  step "the page link is shown to the user", context do
    {state, ctx} = await_phase(context, "waiting")

    assert %{"type" => "browser", "url" => "https://acme.test/login", "requiresConsent" => true} =
             state["interaction"]

    Map.put(ctx, :interaction, state["interaction"])
  end

  step "the agent is told to proceed only after the user opens or copies the link", context do
    answered = fn ->
      Enum.filter(
        Acp.log(context, "acme"),
        &(&1["event"] == "response" and &1["id"] == "auth-url")
      )
    end

    assert answered.() == []

    ctx = respond(context, context.interaction, %{"type" => "browser", "action" => "accept"})
    {_, ctx} = await_phase(ctx, "succeeded")
    assert [%{"result" => %{"action" => "accept"}}] = answered.()
    ctx
  end

  step "the user starts signing in to {string} on one client", %{args: [_]} = context do
    ctx = signed_out_acme(context, [@browser])
    {_, ctx} = Acp.watch_auth(ctx, "acme", "first")

    {_, ctx} =
      ctx
      |> HalC2.Steps.Providers.ProviderSetup.paired("second")
      |> Acp.watch_auth("acme", "second")

    {state, ctx} =
      World.call!(
        ctx,
        "provider.auth.start",
        %{"instanceId" => "acme", "methodId" => "acme-login"},
        "first"
      )

    ctx = Map.put(ctx, :flow, state["flowId"])
    {state, ctx} = await_phase(ctx, "waiting", fn _ -> true end, "first")
    Map.put(ctx, :sign_in, state)
  end

  step "a sign-in for {string} has been waiting for five minutes", %{args: [_]} = context do
    ctx = signed_out_acme(context, [@browser])
    started = System.system_time(:millisecond)
    ctx = start_sign_in(ctx, "acme-login")
    {state, ctx} = await_phase(ctx, "waiting")
    {:ok, expires, _} = DateTime.from_iso8601(state["expiresAt"])
    left = DateTime.to_unix(expires, :millisecond) - started
    assert left in 299_000..301_000, "the sign-in expires in #{left}ms"
    ctx
  end

  step "the time runs out", context do
    send(Acp.auth_server(context.auth_instance), {:expire, context.flow})
    context
  end

  step "the sign-in fails as timed out and can be retried", context do
    {state, ctx} = await_phase(context, "failed")
    assert state["message"] == "Sign-in expired. Start again."
    before = ctx.flow
    ctx = start_sign_in(ctx, "acme-login")
    assert ctx.flow != before
    {_, ctx} = await_phase(ctx, "waiting")
    ctx
  end

  step "a sign-in for {string} is in progress", %{args: [_]} = context do
    ctx = signed_out_acme(context, [@browser])
    ctx = start_sign_in(ctx, "acme-login")
    {_, ctx} = await_phase(ctx, "waiting")
    Map.merge(ctx, %{sign_in: %{"flowId" => ctx.flow}, auth_client: "ops"})
  end

  # After a cancelled sign-in of `id`, or while another instance signed in.
  step "{string} stays signed out", %{args: [id]} = context do
    ctx =
      if context[:auth_instance] == id do
        {state, ctx} = await_phase(context, "cancelled")
        assert state["message"] == "Sign-in cancelled."
        refute File.exists?(Path.join(Acp.dir(ctx), "acme.auth"))
        ctx
      else
        context
      end

    assert Acp.check(id)["auth"]["status"] == "unauthenticated"
    ctx
  end

  # --- URL sign-in mid-session -----------------------------------------------------------

  step "a thread is running on {string}", %{args: [_]} = context do
    ctx =
      context
      |> acme()
      |> World.put_client("second", Mc.connect(context.mc))
      |> watch_providers("default")
      |> watch_providers("second")
      |> run_on_acme("hello")

    Acp.await_runs(thread(ctx), 1)
    ctx
  end

  step "{string} asks the user to open a sign-in URL", %{args: [_]} = context do
    Acp.follow_up(context, context.thread, "open url login-1")
  end

  step "every client is offered the URL", context do
    Enum.reduce(["default", "second"], context, fn name, ctx ->
      {entry, ctx} = await_acme(ctx, url_action("login-1"), name)

      assert %{"url" => "https://acme.test/login-1", "message" => "Sign in to Acme"} =
               entry["auth"]["action"]

      ctx
    end)
  end

  step "answering on one client clears it on the others", context do
    {reply, ctx} =
      World.call!(
        context,
        "server.acceptAcpRegistryUrlAuth",
        %{"instanceId" => "acme", "elicitationId" => "login-1"},
        "second"
      )

    assert reply == %{"accepted" => true}
    {entry, ctx} = await_acme(ctx, &(get_in(&1, ["auth", "action"]) == nil))
    refute entry["auth"]["action"]
    # The agent heard the answer.
    Acp.await_log(ctx, "acme", fn log ->
      Enum.any?(log, &(&1["id"] == "url-login-1" and &1["result"] == %{"action" => "accept"}))
    end)

    ctx
  end

  step "{string} is waiting for the user to open a sign-in URL", %{args: [_]} = context do
    ctx =
      context
      |> acme()
      |> watch_providers()
      |> run_on_acme("open url one")

    {_, ctx} = await_acme(ctx, url_action("one"))
    ctx
  end

  step "{string} asks for a different sign-in URL", %{args: [_]} = context do
    Acp.await_runs(thread(context), 1)
    Acp.follow_up(context, context.thread, "open url two")
  end

  step "only the newer request is offered", context do
    {entry, ctx} = await_acme(context, url_action("two"))
    assert entry["auth"]["action"]["url"] == "https://acme.test/two"

    {reply, ctx} =
      World.call!(ctx, "server.acceptAcpRegistryUrlAuth", %{
        "instanceId" => "acme",
        "elicitationId" => "one"
      })

    assert reply == %{"accepted" => false}

    assert Enum.any?(
             Acp.log(ctx, "acme"),
             &(&1["id"] == "url-one" and &1["result"] == %{"action" => "decline"})
           )

    ctx
  end

  # --- sign-out ------------------------------------------------------------------------

  step "{string} supports signing out and the user is signed in", %{args: [id]} = context do
    ctx = signed_out_acme(context, [@browser]) |> start_sign_in("acme-login")
    {state, ctx} = await_phase(ctx, "waiting")
    ctx = respond(ctx, state["interaction"], %{"type" => "browser", "action" => "accept"})
    {_, ctx} = await_phase(ctx, "succeeded")
    assert %{"status" => "authenticated", "canLogout" => true} = Acp.check(id)["auth"]
    watch_providers(ctx)
  end

  step "the user signs out of {string}", %{args: [id]} = context do
    {reply, ctx} =
      World.call!(ops(context), "server.logoutAcpRegistry", %{"instanceId" => id}, "ops")

    assert reply == %{"loggedOut" => true}
    ctx
  end

  step "{string} is checked again and shown as signed out", %{args: [_]} = context do
    assert [_] = Acp.requests(context, "acme", "logout")
    {entry, ctx} = await_acme(context, &(&1["auth"]["status"] == "unauthenticated"))
    assert entry["message"] == "Sign in to use this agent."
    ctx
  end

  # --- threads -------------------------------------------------------------------------

  step "the thread runs {string} with full access", %{args: [_]} = context do
    context |> acme() |> Map.put(:mode, "full-access")
  end

  step "the thread runs {string} with approval required", %{args: [_]} = context do
    context |> acme() |> Map.put(:mode, "approval-required")
  end

  step "{string} asks permission to edit a file", %{args: [_]} = context do
    run_on_acme(context, "edit file", mode: context.mode)
  end

  step "{string} asks permission to run a command", %{args: [_]} = context do
    run_on_acme(context, "approve", mode: context.mode)
  end

  # The fake agent's permission request offers exactly allow_once and reject_once.
  step "{string} asks permission to run a command, offering only to allow once or reject",
       %{args: [_]} = context do
    context
    |> run_on_acme("approve", mode: context.mode)
    |> Map.put(:current_thread, "Acme")
  end

  step "{string} is told the request is allowed once", %{args: [_]} = context do
    [run] = Acp.await_runs(thread(context), 1)
    assert run["status"] == "completed"
    assert Acp.assistant_text(thread(context)) =~ "allowed"

    assert Enum.any?(
             Acp.log(context, "acme"),
             &(&1["event"] == "response" and
                 &1["result"] == %{"outcome" => %{"outcome" => "selected", "optionId" => "allow"}})
           )

    context
  end

  step "the request is approved without asking the user", context do
    if context[:provider] == "muse",
      do: HalC2.Steps.Providers.MuseChildren.approved_for_user(context, "agent-1"),
      else: approved_for_user(context)
  end

  defp approved_for_user(context) do
    [run] = Acp.await_runs(thread(context), 1)
    assert run["status"] == "completed"
    assert Acp.assistant_text(thread(context)) =~ "allowed"

    refute Enum.any?(
             HalC2.StreamState.list(Acp.stream(thread(context)), "runtime-request"),
             &(&1["status"] == "pending")
           )

    context
  end

  step "a turn is running on {string}", %{args: [_]} = context do
    # What directs the turn from here on (`cue/2`).
    ctx = Acp.ready(context)
    cues = Path.join(Acp.dir(ctx), "acme.cues")
    {_, 0} = System.cmd("mkfifo", [cues])
    ctx = ctx |> acme(%{"cues" => cues}) |> Map.put(:cues, cues) |> run_on_acme("wait")

    Acp.await_stream(thread(ctx), fn state ->
      Enum.any?(HalC2.StreamState.list(state, "run"), &(&1["status"] == "running"))
    end)

    Acp.await_request(ctx, "acme", "session/prompt")
    ctx
  end

  # Has "acme" send session updates in the turn that runs, or `"end"` it, each cue in turn.
  defp cue(ctx, cues) do
    lines = Enum.map_join(cues, &(JSON.encode!(&1) <> "\n"))
    write = ~S(printf %s "$2" > "$1")
    {_, 0} = System.cmd("timeout", ["20", "sh", "-c", write, "sh", ctx.cues, lines])
    ctx
  end

  defp failures(ctx) do
    for %{"type" => "error", "failure" => %{} = failure} <-
          HalC2.StreamState.list(Acp.stream(thread(ctx)), "turn-item"),
        do: failure
  end

  # A turn is on its way to the prompt: which one, the agent's own next words say.
  step ~r/^an ACP (?:turn is running|agent session is running a turn)$/, context do
    context |> acme() |> Map.put(:thread, "Acme")
  end

  step "the agent ends the prompt with stop reason {string}", %{args: [reason]} = context do
    run_on_acme(context, "stop because #{reason}")
  end

  step "the turn fails with code {string} and an explanation instead of showing as completed",
       %{args: [reason]} = context do
    assert [%{"status" => "failed"}] = Acp.await_runs(thread(context), 1)

    assert [%{"message" => message}] =
             for(%{"code" => ^reason} = failure <- failures(context), do: failure)

    assert message =~ "The agent"
    # What it wrote before it stopped is kept.
    assert Acp.assistant_text(thread(context)) =~ "as far as it got"
    context
  end

  step "the agent writes a blank or whitespace-only line between JSON-RPC messages on stdout",
       context do
    run_on_acme(context, ~s(print ["", " \\t", "\\r"]))
  end

  step "the blank line is skipped and the session continues normally", context do
    assert [%{"status" => "completed"}] = Acp.await_runs(thread(context), 1)
    assert Acp.assistant_text(thread(context)) =~ "printed"
    Acp.follow_up(context, context.thread, "hello")
    assert [_, %{"status" => "completed"}] = Acp.await_runs(thread(context), 2)
    assert [_] = Acp.session_launches(context, "acme")
    context
  end

  step "a malformed non-blank line still fails the session", context do
    Acp.follow_up(context, context.thread, ~s(print ["{not json"] then hold))

    assert [_, _, %{"status" => "failed", "failure" => failure}] =
             Acp.await_runs(thread(context), 3)

    assert failure =~ "ACP protocol operation 'decode-wire-message' failed."

    # The next message runs on a new process.
    Acp.follow_up(context, context.thread, "hello again")
    assert [_, _, _, %{"status" => "completed"}] = Acp.await_runs(thread(context), 4)
    assert [_, _] = Acp.session_launches(context, "acme")
    context
  end

  step "{string} is told to cancel the turn", %{args: [_]} = context do
    [run] = Acp.await_runs(thread(context), 1)
    assert run["status"] in ["interrupted", "cancelled"]
    assert [%{"params" => %{"sessionId" => _}}] = Acp.requests(context, "acme", "session/cancel")
    context
  end

  # The thread's first turn ran, and its session was released, so the next turn opens
  # it again in a new agent process. That agent holds the opening until the pipe it
  # waits on gets a line; a shell opens the pipe to write, which waits until the agent
  # opened it to read, and says so. Sending a message waits on the turn's start, so it
  # goes from a task. The stop is dispatched while the runtime is still opening the
  # session: it waits in the runtime's mailbox (the stop budget is cut so the dispatch
  # answers "held" at once), before the turn's prompt is queued.
  step "a user starts a prompt on an ACP agent and immediately clicks Stop", context do
    ctx = context |> acme() |> run_on_acme("hello")
    assert [%{"status" => "completed"}] = Acp.await_runs(thread(ctx), 1)
    assert HalC2.Orchestration.release_session(thread(ctx)) == :ok

    hold = Path.join(Acp.dir(ctx), "session.hold")
    {_, 0} = System.cmd("mkfifo", [hold])
    Acp.control(ctx, "acme", %{"sessionHold" => hold})
    World.put_app_env(:runtime_stop_budget_ms, 50)

    port =
      Port.open({:spawn_executable, System.find_executable("sh")}, [
        :binary,
        :exit_status,
        args: ["-c", "exec 3>#{sh(hold)}; echo holding; read line; echo go >&3"]
      ])

    sending = Task.async(fn -> Acp.follow_up(ctx, ctx.thread, "stop this") end)
    assert_receive {^port, {:data, "holding\n"}}, 30_000
    assert [_] = Acp.requests(ctx, "acme", "session/prompt")

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => thread(ctx)
      })

    # A message sent once the stop is out waits behind the stopped turn.
    Acp.follow_up(ctx, ctx.thread, "next")
    File.rm!(hold)
    Map.merge(ctx, %{session_hold: port, sending: sending})
  end

  step "the provider dispatches session\\/cancel", context do
    port = context.session_hold
    Port.command(port, "\n")
    assert_receive {^port, {:exit_status, 0}}, 30_000
    Task.await(context.sending, 30_000)
    context
  end

  step "it waits until the active session\\/prompt request is queued \\(bounded by the cancel timeout) and prevents a subsequent prompt from cutting ahead",
       context do
    assert [_, stopped, next] = Acp.await_runs(thread(context), 3)
    assert stopped["status"] == "interrupted"
    assert next["status"] == "completed"

    # The stop was recorded before the prompt was queued, so the runtime kept the
    # prompt back once the session opened (`TurnWriter.started/1`, #1737): the agent
    # never hears the stopped turn, so no cancel can overtake it, and the next prompt
    # is the only one after the first turn's. It brings the stopped message along, as one
    # the agent never got.
    order =
      for %{"event" => "request", "method" => method} = entry <- Acp.log(context, "acme"),
          method in ["session/prompt", "session/cancel"],
          do: {method, prompt_text(entry)}

    assert [{"session/prompt", first}, {"session/prompt", next_text}] = order
    assert first =~ "hello"
    assert String.ends_with?(next_text, "\n\nnext")
    assert next_text =~ "its agent never got this message"
    assert next_text =~ "User: stop this"
    assert [%{"text" => "Hello from acme"} | _] = Enum.reverse(assistant_items(context))
    context
  end

  defp assistant_items(context) do
    context
    |> thread()
    |> Acp.stream()
    |> HalC2.StreamState.list("turn-item")
    |> Enum.filter(&(&1["type"] == "assistant_message"))
  end

  defp prompt_text(%{"params" => %{"prompt" => blocks}}),
    do: Enum.map_join(blocks, &(&1["text"] || ""))

  defp prompt_text(_entry), do: nil

  defp three_turns(ctx) do
    ctx = ctx |> acme() |> run_on_acme("write one.txt", worktree: true)
    Acp.await_runs(thread(ctx), 1)
    Acp.follow_up(ctx, ctx.thread, "write two.txt")
    Acp.await_runs(thread(ctx), 2)
    Acp.follow_up(ctx, ctx.thread, "write three.txt")
    Acp.await_runs(thread(ctx), 3)
    scope = HalC2.Checkpoint.scope_id(thread(ctx))
    last = HalC2.Checkpoint.checkpoint_id(scope, 3)

    Acp.await_stream(thread(ctx), fn state ->
      HalC2.StreamState.get(state, "checkpoint")[last]["status"] == "ready"
    end)

    ctx
  end

  defp rollback_to_first(ctx) do
    scope = HalC2.Checkpoint.scope_id(thread(ctx))

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "checkpoint.rollback",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => thread(ctx),
        "scopeId" => scope,
        "checkpointId" => HalC2.Checkpoint.checkpoint_id(scope, 1)
      })

    Map.put(ctx, :before_rollback, length(Acp.log(ctx, "acme")))
  end

  step "an {string} thread with three turns", %{args: [_]} = context do
    three_turns(context)
  end

  step "the user rolls back to the first turn", context do
    rollback_to_first(context)
  end

  step "an {string} thread that was rolled back to its first turn", %{args: [_]} = context do
    context |> three_turns() |> rollback_to_first()
  end

  step "the user sends a message and then stops the turn", context do
    # The first message on the replacement session carries the history the
    # rollback kept; the second is the one whose work must show.
    Acp.follow_up(context, context.thread, "hello again")

    Acp.await_stream(thread(context), fn state ->
      state |> HalC2.StreamState.list("run") |> Enum.count(&(&1["status"] == "completed")) == 2
    end)

    Acp.follow_up(context, context.thread, "plan the next step")

    Acp.await_stream(thread(context), fn state ->
      state |> HalC2.StreamState.list("run") |> Enum.count(&(&1["status"] == "completed")) == 3
    end)

    Acp.follow_up(context, context.thread, "wait")

    Acp.await_stream(thread(context), fn state ->
      Enum.any?(HalC2.StreamState.list(state, "run"), &(&1["status"] == "running"))
    end)

    started = System.monotonic_time(:millisecond)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => thread(context)
      })

    Map.put(context, :stop_started, started)
  end

  step "the thread shows what {string} did for that message", %{args: [_]} = context do
    assert Acp.assistant_text(thread(context)) =~ "planned"
    context
  end

  step "{string} reaches HAL-C2's tools through the bridge that reads its standard input",
       %{args: [_]} = context do
    ctx = context |> acme() |> run_on_acme("hello")
    Acp.await_runs(thread(ctx), 1)
    Mc.ensure(HalC2.Mcp)
    {:ok, lines} = Agent.start_link(fn -> [] end)

    # The MC itself as the transport: the same handler its HTTP route calls.
    post = fn _endpoint, headers, body, emit ->
      {status, resp_headers, reply} =
        HalC2.Mcp.handle_request(headers["authorization"], headers, body)

      if reply, do: emit.(reply)
      {:ok, status, resp_headers}
    end

    Map.merge(ctx, %{
      mcp_bridge_lines: lines,
      mcp_bridge_run: {
        HalC2.Mcp.endpoint(),
        HalC2.Mcp.server(thread(ctx), "acme").authorization,
        post
      }
    })
  end

  step ~r/^the agent sends a tool call whose arguments hold a (?:line|paragraph) separator \(U\+(?<code>2028|2029)\)$/,
       %{args: [code]} = context do
    separator = <<String.to_integer(code, 16)::utf8>>

    call =
      ~s({"jsonrpc":"2.0","id":99,"method":"tools/call","params":{"name":"hal_c2_thread_list","arguments":{"titleContains":"a) <>
        separator <> ~s(b"}}})

    raw =
      ~s({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}) <>
        "\n" <> call <> "\n"

    # Read as the bridge's stdio entry reads it: one line at a time, through
    # the same line loop the release runs.
    {:ok, io} = StringIO.open(raw)
    {endpoint, authorization, post} = context.mcp_bridge_run
    lines = context.mcp_bridge_lines

    :ok =
      HalC2.Mcp.BridgeCli.run_bridge(
        endpoint,
        authorization,
        IO.stream(io, :line),
        fn line -> Agent.update(lines, &[line | &1]) end,
        post: post
      )

    context
  end

  defp bridge_answers(context) do
    context.mcp_bridge_lines
    |> Agent.get(&Enum.reverse/1)
    |> Enum.map(&JSON.decode!(String.trim_trailing(&1, "\n")))
  end

  step "HAL-C2 answers that tool call under its own request id", context do
    assert Enum.any?(bridge_answers(context), &(&1["id"] == 99 and is_map(&1["result"])))
    context
  end

  step "no parse error is sent back", context do
    refute Enum.any?(bridge_answers(context), &(get_in(&1, ["error", "code"]) == -32700))
    context
  end

  step "the turn stops without waiting for a time limit", context do
    Acp.await_stream(thread(context), fn state ->
      last =
        state
        |> HalC2.StreamState.list("run")
        |> Enum.max_by(& &1["ordinal"], fn -> %{} end)

      last["status"] in ["interrupted", "cancelled"]
    end)

    # The upstream bug made Stop wait out a 15-second limit; the await above
    # already gives up at five, and the stop lands well inside it.
    assert System.monotonic_time(:millisecond) - context.stop_started < 5_000
    context
  end

  step "the files are restored to the first turn", context do
    root = World.project(context).root
    assert File.exists?(Path.join(root, "one.txt"))
    refute File.exists?(Path.join(root, "two.txt"))
    refute File.exists?(Path.join(root, "three.txt"))
    context
  end

  step "the next message starts a new agent session without the later conversation",
       context do
    old = Enum.map(Acp.requests(context, "acme", "session/prompt"), & &1["params"]["sessionId"])
    Acp.follow_up(context, context.thread, "what now")

    Acp.await_stream(thread(context), fn state ->
      state |> HalC2.StreamState.list("run") |> Enum.count(&(&1["status"] == "completed")) == 2
    end)

    since = Enum.drop(Acp.log(context, "acme"), context.before_rollback)
    methods = for %{"event" => "request", "method" => m} <- since, do: m
    assert "session/new" in methods
    refute "session/resume" in methods
    refute "session/load" in methods
    [prompt] = Enum.filter(since, &(&1["method"] == "session/prompt"))
    refute prompt["params"]["sessionId"] in old
    # The new session hears only what is left of the conversation.
    [%{"text" => text}] = prompt["params"]["prompt"]
    assert text =~ "write one.txt"
    refute text =~ "two.txt"
    refute text =~ "three.txt"
    context
  end

  step "{string} offers two models", %{args: [_]} = context do
    ctx = context |> acme() |> run_on_acme("hello", model: "acme/fast")
    Acp.await_runs(thread(ctx), 1)
    ctx
  end

  step "the user switches the thread to the other model", context do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.model-selection.set",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => thread(context),
        "modelSelection" => %{"instanceId" => "acme", "model" => "acme/smart"}
      })

    context
  end

  step "{string} offers models through the session model list", %{args: [_]} = context do
    ctx = acme(context, %{"legacyModels" => true})
    assert [%{"slug" => "acme/fast"}, %{"slug" => "acme/smart"}] = Acp.check("acme")["models"]
    ctx = run_on_acme(ctx, "hello", model: "acme/fast")
    Acp.await_runs(thread(ctx), 1)
    ctx
  end

  step "{string} resumes its sessions without the model list", %{args: [_]} = context do
    Acp.control(context, "acme", %{"resumeWithoutModels" => true})
  end

  step "the agent's session uses the new model through set_model", context do
    Acp.follow_up(context, context.thread, "which model")
    Acp.await_runs(thread(context), 2)
    assert Acp.assistant_text(thread(context)) =~ "model: acme/smart"

    assert %{"params" => %{"modelId" => "acme/smart"}} =
             List.last(Acp.requests(context, "acme", "session/set_model"))

    context
  end

  step "the agent's session uses the new model for the next turn", context do
    Acp.follow_up(context, context.thread, "which model")
    Acp.await_runs(thread(context), 2)
    assert Acp.assistant_text(thread(context)) =~ "model: acme/smart"

    assert %{"params" => %{"configId" => "model", "value" => "acme/smart"}} =
             List.last(Acp.requests(context, "acme", "session/set_config_option"))

    context
  end

  # Settling stops the thread's runtime and its agent; the provider thread keeps the
  # agent's session id for the next turn to resume.
  step "settling detached the session but kept the native conversation", context do
    ctx = context |> acme() |> run_on_acme("hello", model: "acme/fast")
    assert [%{"status" => "completed"}] = Acp.await_runs(thread(ctx), 1)
    [%{"params" => %{"sessionId" => session}}] = Acp.requests(ctx, "acme", "session/prompt")

    {{:ok, _}, ctx} = World.dispatch(ctx, %{"type" => "thread.settle", "threadId" => thread(ctx)})

    Acp.await_stream(thread(ctx), fn state ->
      Enum.all?(HalC2.StreamState.list(state, "provider-session"), &(&1["status"] == "stopped"))
    end)

    assert Registry.lookup(HalC2.Acp.Registry, thread(ctx)) == []
    Map.put(ctx, :native_session, session)
  end

  step "the user chooses another model and sends a message", context do
    Acp.follow_up(context, context.thread, "which model", %{
      "modelSelection" => %{"instanceId" => "acme", "model" => "acme/smart"}
    })

    context
  end

  step "the next session uses that model for the same conversation", context do
    assert [_, %{"status" => "completed"}] = Acp.await_runs(thread(context), 2)
    assert Acp.assistant_text(thread(context)) =~ "model: acme/smart"
    session = context.native_session

    # A second agent process, which resumed the conversation instead of starting one.
    assert length(Acp.session_launches(context, "acme")) == 2
    assert [_] = Acp.session_requests(context, "acme", "session/new")

    assert [%{"params" => %{"sessionId" => ^session}} | _] =
             Acp.requests(context, "acme", "session/resume") ++
               Acp.requests(context, "acme", "session/load")

    assert %{
             "params" => %{
               "sessionId" => ^session,
               "configId" => "model",
               "value" => "acme/smart"
             }
           } =
             List.last(Acp.requests(context, "acme", "session/set_config_option"))

    assert %{"params" => %{"sessionId" => ^session}} =
             List.last(Acp.requests(context, "acme", "session/prompt"))

    context
  end

  # --- a thread moved into a worktree (upstream #34794) ---------------------------------

  # The agent may lose its sessions on a restart (`loseSessions`), once the scenario
  # leaves `acme.lost` for its next launch to find.
  step "an ACP thread started in the project folder and was later moved into a worktree",
       context do
    ctx = context |> acme(%{"loseSessions" => true}) |> run_on_acme("hello")
    assert [%{"status" => "completed"}] = Acp.await_runs(thread(ctx), 1)
    [%{"params" => %{"sessionId" => session}}] = turn_prompts(ctx)
    moved = Acp.move_to_worktree(ctx, ctx.thread, "hal-c2/acme-moved")
    Map.merge(ctx, %{moved: moved, native_session: session})
  end

  step("the agent keeps its sessions across restarts", context, do: context)

  step "the agent loses its sessions when it restarts", context do
    File.write!(Path.join(Acp.dir(context), "acme.lost"), "")
    context
  end

  # Its next launch, the one in the worktree, offers neither `session/resume` nor
  # `session/load`.
  step "the agent can neither resume nor load sessions", context do
    Acp.control(context, "acme", %{"reopen" => false})
  end

  step "the user sends a follow-up in the moved thread", context do
    Acp.follow_up(context, context.thread, "carry on")
    assert [_, %{"status" => "completed"}] = Acp.await_runs(thread(context), 2)
    context
  end

  # The process that took the follow-up's prompt is the last one launched before it.
  step "the agent is started again in the worktree", context do
    %{root: root, worktree: worktree} = context.moved
    entries = Acp.log(context, "acme")
    prompt = List.last(turn_prompts(context))
    {before, _} = Enum.split_while(entries, &(&1 != prompt))
    launches = Enum.filter(before, &(&1["event"] == "launch"))

    assert [first | _] = launches
    assert real(first["cwd"]) == real(root)
    assert real(List.last(launches)["cwd"]) == real(worktree)
    context
  end

  step "the follow-up resumes the thread's session there", context do
    %{root: root, worktree: worktree} = context.moved
    session = context.native_session

    # Resumed in the worktree, naming the folder the session started in.
    assert [%{"params" => %{"sessionId" => ^session, "cwd" => cwd, "_meta" => meta}}] =
             Acp.requests(context, "acme", "session/resume")

    assert cwd == worktree
    assert meta == %{"sessionCwd" => root}
    assert [_] = Acp.session_requests(context, "acme", "session/new")
    assert [_, %{"params" => %{"sessionId" => ^session}}] = turn_prompts(context)
    assert native_session(context) == session
    context
  end

  step "the follow-up runs in a new session that is handed the thread's history", context do
    %{worktree: worktree} = context.moved
    session = context.native_session

    # The agent was asked for the thread's session, and could not open it.
    assert [%{"params" => %{"sessionId" => ^session}}] =
             Acp.requests(context, "acme", "session/resume")

    handed_thread(context, worktree, session)
  end

  step "the follow-up starts a new session there that is handed the thread's history",
       context do
    %{worktree: worktree} = context.moved

    # Nothing to reopen the thread's session with, so the agent is not asked to.
    assert [] = Acp.requests(context, "acme", "session/resume")
    assert [] = Acp.requests(context, "acme", "session/load")
    handed_thread(context, worktree, context.native_session)
  end

  # The follow-up ran in a new session in `worktree`, in place of `session`, and its
  # prompt carried the thread so far.
  defp handed_thread(context, worktree, session) do
    assert [_, %{"params" => %{"cwd" => ^worktree}}] =
             Acp.session_requests(context, "acme", "session/new")

    assert [_, %{"params" => %{"sessionId" => fresh}} = prompt] = turn_prompts(context)
    assert fresh != session
    text = prompt_text(prompt)
    assert text =~ "<conversation_history>"
    assert text =~ "hello"
    assert text =~ "carry on"
    # The new session is the thread's from now on.
    assert native_session(context) == fresh
    context
  end

  # The thread's own prompts; title generation prompts the agent on a session of its own.
  defp turn_prompts(ctx) do
    ctx
    |> Acp.requests("acme", "session/prompt")
    |> Enum.reject(&(prompt_text(&1) =~ "Return a JSON object"))
  end

  defp native_session(ctx) do
    %{"nativeThreadRef" => %{"nativeId" => id}} =
      ctx |> thread() |> Acp.stream() |> HalC2.StreamState.list("provider-thread") |> List.first()

    id
  end

  # The agent reports its folder with symbolic links resolved.
  defp real(path) do
    {resolved, 0} = System.cmd("realpath", [path])
    String.trim(resolved)
  end

  step "{string} reports no models", %{args: [_]} = context do
    ctx = acme(context, %{"models" => []})
    assert [%{"slug" => "default"}] = Acp.check("acme")["models"]
    ctx |> watch_providers() |> Map.put(:model_instance, "acme")
  end

  step "one model {string} is offered", %{args: [name]} = context do
    assert [%{"slug" => "default", "name" => ^name, "isDefault" => true}] =
             context.entry["models"]

    context
  end

  step "for an agent that reports models, the one it is currently using is marked as the default",
       context do
    Acp.control(context, "acme", %{"models" => [["acme/fast", "Fast"], ["acme/smart", "Smart"]]})
    models = Acp.check("acme")["models"]

    assert [
             %{"slug" => "acme/fast", "isDefault" => true},
             %{"slug" => "acme/smart", "isDefault" => false}
           ] = models

    context
  end

  step "the user adds the custom model {string}", %{args: [slug]} = context do
    Acp.write_settings(
      context,
      &update_in(&1, ["providerInstances", "acme"], fn instance ->
        config = instance["config"] || %{}
        Map.put(instance, "config", Map.put(config, "customModels", [slug]))
      end),
      "ops"
    )
  end

  step "the user adds the custom model {string} with a reasoning choice of low or high",
       %{args: [slug]} = context do
    options = [%{"id" => "low", "label" => "Low"}, %{"id" => "high", "label" => "High"}]

    model = %{
      "slug" => slug,
      "capabilities" => %{
        "optionDescriptors" => [
          %{"id" => "effort", "label" => "Reasoning", "type" => "select", "options" => options}
        ]
      }
    }

    Acp.write_settings(
      context,
      &update_in(&1, ["providerInstances", "acme"], fn instance ->
        config = instance["config"] || %{}
        Map.put(instance, "config", Map.put(config, "customModels", [model]))
      end),
      "ops"
    )
  end

  step "{string} is offered with low and high reasoning", %{args: [slug]} = context do
    {entry, ctx} =
      await_acme(context, fn entry -> Enum.any?(entry["models"], &(&1["slug"] == slug)) end)

    model = Enum.find(entry["models"], &(&1["slug"] == slug))
    assert [descriptor] = model["capabilities"]["optionDescriptors"]
    assert Enum.map(descriptor["options"], & &1["id"]) == ["low", "high"]
    ctx
  end

  step "{string} reports a new model while a session runs", %{args: [_]} = context do
    ctx = acme(context)
    # Probed first, so the picker already holds the agent's starting models.
    refute Enum.any?(Acp.check("acme")["models"], &(&1["slug"] == "acme/huge"))
    looks = looks(ctx)
    ctx = ctx |> watch_providers() |> run_on_acme("new model")
    Acp.await_runs(thread(ctx), 1)
    Map.put(ctx, :looks, looks)
  end

  step "the model picker offers it without a provider refresh", context do
    {entry, ctx} =
      await_acme(context, fn entry -> Enum.any?(entry["models"], &(&1["slug"] == "acme/huge")) end)

    assert %{"isCustom" => false} = Enum.find(entry["models"], &(&1["slug"] == "acme/huge"))
    # The thread's session told of it: nothing probed the agent again.
    assert [_] = Acp.session_launches(ctx, "acme")
    assert looks(ctx) == context.looks
    ctx
  end

  # How often the MC started the agent itself, to read what it offers.
  defp looks(ctx),
    do: length(Acp.launches(ctx, "acme") -- Acp.session_launches(ctx, "acme"))

  # --- plan mode -----------------------------------------------------------------------

  step "{string} has its own plan mode", %{args: [_]} = context do
    ctx = context |> acme(%{"modes" => ["build", "plan"]}) |> run_on_acme("hello")
    Acp.await_runs(thread(ctx), 1)
    ctx
  end

  step "the user switches the thread to plan mode", context do
    context |> interaction_mode("plan") |> Acp.follow_up("Acme", "plan the checkout")
    Acp.await_runs(thread(context), 2)
    context
  end

  step "{string} runs in its plan mode", %{args: [_]} = context do
    # The agent's own mode is chosen on the session before the plan turn's prompt.
    assert [:prompt, {"mode", "plan"}, :prompt] = mode_calls(context)

    # Out of plan mode again, the agent goes back to the mode it was in.
    context |> interaction_mode("default") |> Acp.follow_up("Acme", "now build it")
    Acp.await_runs(thread(context), 3)

    assert [:prompt, {"mode", "plan"}, :prompt, {"mode", "build"}, :prompt] =
             mode_calls(context)

    context
  end

  # The file is outside the workspace (`/etc/hosts`): HAL-C2 serves workspace reads only.
  # The fake keeps its mode with the session, as a real agent does: started again, it
  # resumes the session still planning.
  step "{string} has its own plan mode and the thread is in plan mode", %{args: [_]} = context do
    ctx =
      context
      |> acme(%{"modes" => ["build", "plan"], "keepMode" => true})
      |> run_on_acme("hello")

    Acp.await_runs(thread(ctx), 1)
    ctx |> interaction_mode("plan") |> Acp.follow_up("Acme", "plan the checkout")
    Acp.await_runs(thread(ctx), 2)
    assert [:prompt, {"mode", "plan"}, :prompt] = mode_calls(ctx)
    ctx
  end

  step "the runtime of {string} restarted", %{args: [_]} = context do
    [{pid, _}] = Registry.lookup(HalC2.Acp.Registry, thread(context))
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}, 5_000
    context
  end

  step "the user switches the thread out of plan mode", context do
    context |> interaction_mode("default") |> Acp.follow_up("Acme", "now build it")
    Acp.await_runs(thread(context), 3)
    context
  end

  step "{string} runs in the mode it had before plan mode", %{args: [_]} = context do
    assert [:prompt, {"mode", "plan"}, :prompt, {"mode", "build"}, :prompt] =
             mode_calls(context)

    # The agent that ran the last turn is a new process, on the session it had.
    assert [_, _] = Acp.session_launches(context, "acme")
    assert [_] = Acp.requests(context, "acme", "session/resume")
    context
  end

  step "{string} asks the client to read a file or run a terminal", %{args: [_]} = context do
    # A file outside the workspace, and a command nobody approved.
    ctx = context |> acme() |> run_on_acme("read file", mode: "approval-required")
    Acp.await_runs(thread(ctx), 1)
    ctx
  end

  step "{string} asks the client for the file {string} without a full path",
       %{args: [_, path]} = context do
    {error, ctx} = ask_client(context, "fs/read_text_file", %{"path" => path})
    # Read by the shared "the request is refused with {string}".
    Map.put(ctx, :reply, {:error, error["message"], error})
  end

  step "{string} asks for the output of the terminal {string} that was never created",
       %{args: [_, terminal]} = context do
    {error, ctx} = ask_client(context, "terminal/output", %{"terminalId" => terminal})

    Map.put(ctx, :refused_with, fn ctx, message ->
      assert error["message"] == message
      ctx
    end)
  end

  # The fake sends one client request and ends its turn; what the MC answered, from its log.
  defp ask_client(context, method, params) do
    ctx = context |> acme() |> run_on_acme("ask #{method} #{JSON.encode!(params)}")
    Acp.await_runs(thread(ctx), 1)

    %{"error" => error} =
      Enum.find(Acp.log(ctx, "acme"), &(&1["event"] == "response" and &1["id"] =~ "ask-"))

    {error, ctx}
  end

  # The client's answer to one request "acme" sends it, through the fake's "ask".
  defp ask_answer(context, method, params) do
    ctx = context |> acme() |> run_on_acme("ask #{method} #{JSON.encode!(params)}")
    Acp.await_runs(thread(ctx), 1)
    answer = Enum.find(Acp.log(ctx, "acme"), &(&1["event"] == "response" and &1["id"] =~ "ask-"))
    Map.put(ctx, :answer, answer)
  end

  step "{string} asks the client for 20 lines of a workspace file starting at line 100",
       %{args: [_]} = context do
    ctx = acme(context)
    path = Path.join(World.project(ctx).root, "long.txt")
    File.write!(path, Enum.map_join(1..200, "\n", &"line #{&1}"))
    ask_answer(ctx, "fs/read_text_file", %{"path" => path, "line" => 100, "limit" => 20})
  end

  step "it receives lines 100 to 119", context do
    assert context.answer["result"]["content"] == Enum.map_join(100..119, "\n", &"line #{&1}")
    context
  end

  step "{string} sends the client a request {string} that HAL-C2 does not know",
       %{args: [_, method]} = context do
    ask_answer(context, method, %{})
  end

  step "{string} is answered with the error {string}", %{args: [_, message]} = context do
    assert %{"code" => -32601, "message" => ^message} = context.answer["error"]
    context
  end

  step ~r/^"([^"]+)" is answered with the error (-\d+) "(.+)"$/,
       %{args: [_, code, message]} = context do
    assert %{"code" => got, "message" => ^message} = context.answer["error"]
    assert got == String.to_integer(code)
    context
  end

  # --- what an agent's updates become in the thread ----------------------------------

  # Runs one turn in which "acme" sends `updates`, as given.
  defp send_updates(context, updates) do
    ctx = context |> acme() |> run_on_acme("updates " <> JSON.encode!(updates))
    Acp.await_runs(thread(ctx), 1)
    ctx
  end

  # The thread's items for the agent's tool call "t1".
  defp items(context) do
    Acp.stream(thread(context))
    |> HalC2.StreamState.list("turn-item")
    |> Enum.filter(&match?(%{"nativeItemRef" => %{"nativeId" => "t1"}}, &1))
  end

  defp message_chunk(content),
    do: %{"sessionUpdate" => "agent_message_chunk", "messageId" => "m1", "content" => content}

  step "a tool of {string} is running", %{args: [_]} = context do
    running = %{
      "sessionUpdate" => "tool_call",
      "toolCallId" => "t1",
      "title" => "Search the docs",
      "kind" => "search",
      "status" => "in_progress"
    }

    Map.put(context, :tool_updates, [running])
  end

  step "{string} reports the tool call as cancelled", %{args: [_]} = context do
    cancelled = %{
      "sessionUpdate" => "tool_call_update",
      "toolCallId" => "t1",
      "status" => "cancelled"
    }

    send_updates(context, context.tool_updates ++ [cancelled])
  end

  step "the tool stops showing as running", context do
    assert [%{"status" => status}] = items(context)
    refute status in ["running", "inProgress", "in_progress", "pending"]
    context
  end

  step "it is not marked completed when the turn ends", context do
    assert [%{"status" => "failed"}] = items(context)
    context
  end

  step "{string} sends a single piece of text longer than 65,536 characters",
       %{args: [_]} = context do
    ctx = context |> acme() |> run_on_acme("say 70000 characters")
    Acp.await_runs(thread(ctx), 1)
    ctx
  end

  step "the thread receives it cut to 65,536 characters in that update", context do
    assert Acp.assistant_text(thread(context)) == String.duplicate("x", 65_536)
    context
  end

  @inline_bytes Base.encode64(String.duplicate("\xFF\x00secret-bytes", 300))

  step "{string} sends an image, audio clip or binary resource inline", %{args: [_]} = context do
    send_updates(context, [
      message_chunk(%{"type" => "image", "mimeType" => "image/png", "data" => @inline_bytes}),
      message_chunk(%{"type" => "audio", "mimeType" => "audio/wav", "data" => @inline_bytes}),
      message_chunk(%{
        "type" => "resource",
        "resource" => %{
          "uri" => "file:///blob.bin",
          "mimeType" => "application/octet-stream",
          "blob" => @inline_bytes
        }
      })
    ])
  end

  step "the thread keeps a short placeholder naming its type and not the bytes", context do
    text = Acp.assistant_text(thread(context))
    assert text =~ "[ACP image (image/png)]"
    assert text =~ "[ACP audio (audio/wav)]"
    assert text =~ "[ACP binary resource (application/octet-stream)"
    refute text =~ String.slice(@inline_bytes, 0, 16)
    assert String.length(text) < 300
    context
  end

  step "{string} sends content of the unknown kind {string}", %{args: [_, kind]} = context do
    send_updates(context, [message_chunk(%{"type" => kind, "data" => "3d"})])
  end

  step "the thread shows {string}", %{args: [text]} = context do
    assert Acp.assistant_text(thread(context)) =~ text
    context
  end

  step "{string} sends a text part whose text is null, then the text {string}",
       %{args: [_, text]} = context do
    send_updates(context, [
      message_chunk(%{"type" => "text", "text" => nil}),
      message_chunk(%{"type" => "text", "text" => text})
    ])
  end

  step "the thread does not show {string}", %{args: [text]} = context do
    refute Acp.assistant_text(thread(context)) =~ text
    context
  end

  step "{string} sends a session update of the unknown kind {string}",
       %{args: [_, kind]} = context do
    send_updates(context, [%{"sessionUpdate" => kind, "data" => "3d"}])
  end

  step "the work log shows {string}", %{args: [text]} = context do
    assert Acp.stream(thread(context))
           |> HalC2.StreamState.list("turn-item")
           |> Enum.any?(&(&1["type"] == "system_notice" and &1["title"] == text))

    context
  end

  step "{string} sends the notice {string} between two parts of its reply",
       %{args: [_, title]} = context do
    send_updates(context, [
      message_chunk(%{"type" => "text", "text" => "The answer "}),
      %{"sessionUpdate" => "notice", "severity" => "warning", "title" => title},
      message_chunk(%{"type" => "text", "text" => "is 42."})
    ])
  end

  step "the thread shows {string} as a notice", %{args: [title]} = context do
    assert [%{"title" => ^title, "message" => ^title, "status" => "completed"}] =
             notices(context, title)

    context
  end

  step "the reply reads as one message without it", context do
    assert [%{"text" => "The answer is 42."}] = assistant_items(context)
    context
  end

  step "the MC starts {string}", %{args: ["acme"]} = context do
    ctx = context |> acme() |> run_on_acme("hello")
    assert [%{"status" => "completed"}] = Acp.await_runs(thread(ctx), 1)
    ctx
  end

  step "the initialization says the client takes session notices", context do
    # The process that ran the turn: one only checked is told nothing of the kind.
    [%{"pid" => pid}] = Acp.requests(context, "acme", "session/prompt") |> Enum.take(1)

    assert [%{"params" => %{"clientCapabilities" => capabilities}}] =
             context
             |> Acp.requests("acme", "initialize")
             |> Enum.filter(&(&1["pid"] == pid))

    assert capabilities["session"] == %{"notices" => %{}}
    context
  end

  step "{string} sends a notice without a title", %{args: [_]} = context do
    send_updates(context, [
      %{"sessionUpdate" => "notice", "severity" => "warning", "description" => "No name."}
    ])
  end

  step "the work log shows it as an unsupported ACP update", context do
    assert [_] = notices(context, "Unsupported ACP update: notice")
    context
  end

  defp notices(context, title) do
    Acp.stream(thread(context))
    |> HalC2.StreamState.list("turn-item")
    |> Enum.filter(&(&1["type"] == "system_notice" and &1["title"] == title))
  end

  defp turn_items(context) do
    Acp.stream(thread(context))
    |> HalC2.StreamState.list("turn-item")
    |> Enum.filter(&(&1["type"] in ["assistant_message", "reasoning", "command_execution"]))
    |> Enum.sort_by(& &1["ordinal"])
  end

  defp tool_call(id, fields),
    do: Map.merge(%{"sessionUpdate" => "tool_call", "toolCallId" => id}, fields)

  step "{string} streams its thoughts and then its answer in one turn", context do
    send_updates(context, [
      %{
        "sessionUpdate" => "agent_thought_chunk",
        "content" => %{"type" => "text", "text" => "Weighing the options."}
      },
      message_chunk(%{"type" => "text", "text" => "The answer is 42."})
    ])
  end

  step "the thoughts are shown as the turn's thinking", context do
    assert [%{"text" => "Weighing the options."}] =
             Enum.filter(turn_items(context), &(&1["type"] == "reasoning"))

    context
  end

  step "they are not part of the answer", context do
    assert Acp.assistant_text(thread(context)) == "The answer is 42."
    context
  end

  step "{string} wrote some text and then ran a tool", context do
    Map.put(context, :updates, [
      message_chunk(%{"type" => "text", "text" => "First I look."}),
      tool_call("t1", %{
        "title" => "ls",
        "kind" => "execute",
        "status" => "completed",
        "rawInput" => %{"command" => "ls"}
      })
    ])
  end

  step "{string} writes more text", context do
    send_updates(
      context,
      context.updates ++
        [
          message_chunk(%{"type" => "text", "text" => "   "}),
          message_chunk(%{"type" => "text", "text" => "Then I answer."})
        ]
    )
  end

  step "the thread shows the first text, the tool and the later text as three items in that order",
       context do
    assert [
             %{"type" => "assistant_message", "text" => "First I look."},
             %{"type" => "command_execution", "input" => "ls"},
             %{"type" => "assistant_message", "text" => later}
           ] = turn_items(context)

    Map.put(context, :later, later)
  end

  step "text that is only spaces does not start a new message", context do
    assert String.trim_leading(context.later) == "Then I answer."
    context
  end

  # ACP's tool kinds; `nil` is a tool whose agent names none.
  @described %{
    "running something" => ["execute"],
    "editing, deleting or moving" => ["edit", "delete", "move"],
    "reading or searching" => ["read", "search"],
    "fetching" => ["fetch"],
    "anything else, or nothing" => ["think", "switch_mode", "other", "mystery", nil]
  }

  @shown %{
    "a command" => "command_execution",
    "a file change" => "file_change",
    "a file search" => "file_search",
    "a web search" => "web_search",
    "a tool call" => "dynamic_tool"
  }

  step ~r/^"acme" runs a tool it describes as (.+)$/, %{args: [described]} = context do
    kinds = Map.fetch!(@described, described)

    updates =
      for {kind, n} <- Enum.with_index(kinds) do
        call = %{"title" => "Tool #{n}", "status" => "completed", "rawInput" => %{}}
        tool_call("t#{n}", if(kind, do: Map.put(call, "kind", kind), else: call))
      end

    context |> send_updates(updates) |> Map.put(:tools, Enum.map(updates, & &1["toolCallId"]))
  end

  step ~r/^the thread shows it as (a command|a file change|a file search|a web search|a tool call)$/,
       %{args: [as]} = context do
    shown =
      for item <- HalC2.StreamState.list(Acp.stream(thread(context)), "turn-item"),
          id = get_in(item, ["nativeItemRef", "nativeId"]),
          id in context.tools,
          do: {id, item["type"]}

    assert Enum.sort(shown) == Enum.map(context.tools, &{&1, Map.fetch!(@shown, as)})
    context
  end

  defp run_command(context, input, title \\ "Run") do
    call = %{"title" => title, "kind" => "execute", "status" => "completed"}
    call = if input, do: Map.put(call, "rawInput", input), else: call
    send_updates(context, [tool_call("t1", call)])
  end

  step(
    "{string} reports a tool that carries the command {string} as text",
    %{args: [_, command]} = context,
    do: run_command(context, %{"command" => command})
  )

  step(
    "{string} reports a tool that carries the command as the list {string} and {string}",
    %{args: [_ | argv]} = context,
    do: run_command(context, %{"command" => argv})
  )

  step(
    "{string} reports a tool that carries the program {string} and the arguments {string} and {string}",
    %{args: [_, program | args]} = context,
    do: run_command(context, %{"command" => program, "args" => args})
  )

  step(
    "{string} reports a tool that carries only the program {string}",
    %{args: [_, program]} = context,
    do: run_command(context, %{"command" => program})
  )

  step(
    "{string} reports a tool that names the command only between backticks in its title",
    context,
    do: run_command(context, nil, "Run `npm test`")
  )

  step "the tool is shown with the command {string}", %{args: [command]} = context do
    assert [%{"input" => ^command}] = items(context)
    context
  end

  step "{string} links a resource in its answer", context do
    send_updates(context, [
      message_chunk(%{
        "type" => "resource_link",
        "title" => "Spec",
        "name" => "spec.md",
        "description" => "the design",
        "uri" => "https://example.com/spec.md"
      }),
      message_chunk(%{"type" => "text", "text" => "\n"}),
      message_chunk(%{
        "type" => "resource_link",
        "name" => "notes.md",
        "uri" => "data:text/plain;base64,aGk="
      }),
      message_chunk(%{"type" => "text", "text" => "\n"}),
      message_chunk(%{"type" => "resource_link"})
    ])
  end

  step "the answer shows the resource's title, or its name, or \"resource\" when it has neither",
       context do
    text = Acp.assistant_text(thread(context))
    assert text =~ "Spec"
    assert text =~ "notes.md"
    assert text |> String.split("\n") |> List.last() == "resource"
    refute text =~ "spec.md:"
    context
  end

  step "its description follows the name when it has one", context do
    assert Acp.assistant_text(thread(context)) =~ "Spec: the design"
    context
  end

  step "its address is shown on the next line, unless the address carries the data itself",
       context do
    text = Acp.assistant_text(thread(context))
    assert text =~ "Spec: the design\nhttps://example.com/spec.md"
    refute text =~ "data:"
    context
  end

  step("a thread runs on one session of {string}", %{args: [_]} = context, do: context)

  step "{string} sends updates for a session it started by itself", context do
    send_updates(context, [
      Map.put(
        message_chunk(%{"type" => "text", "text" => "not for this thread"}),
        "_session",
        "sess-other"
      ),
      message_chunk(%{"type" => "text", "text" => "for this thread"})
    ])
  end

  # With `context.late`, what an agent said once its turn was stopped (its words, titles).
  step "the thread does not show them", context do
    case context do
      %{late: late} ->
        shown = inspect(HalC2.StreamState.list(Acp.stream(thread(context)), "turn-item"))
        for text <- late, do: refute(shown =~ text)

      _ ->
        assert Acp.assistant_text(thread(context)) == "for this thread"
    end

    context
  end

  step "{string} reports a tool's output as a list of whole numbers instead of text", context do
    bytes = :binary.bin_to_list("  héllo  ")

    send_updates(context, [
      tool_call("t1", %{
        "title" => "Run",
        "kind" => "execute",
        "status" => "completed",
        "rawInput" => %{"command" => "echo"},
        "rawOutput" => %{"output" => bytes}
      })
    ])
  end

  step "the output is shown as the text those bytes spell", context do
    assert [%{"output" => output}] = items(context)
    assert String.trim(output) == "héllo"
    Map.put(context, :output, output)
  end

  step "its leading and trailing spaces are kept", context do
    assert context.output == "  héllo  "
    context
  end

  defp report_usage(context, usage) do
    send_updates(context, [
      Map.merge(%{"sessionUpdate" => "usage_update", "used" => 1_200}, usage)
    ])
  end

  defp context_meter(context) do
    Acp.stream(thread(context))
    |> HalC2.StreamState.list("provider-thread")
    |> hd()
    |> Map.fetch!("contextUsage")
  end

  step("{string} reports tokens used and a window size of 0", context,
    do: report_usage(context, %{"size" => 0})
  )

  step("{string} reports tokens used, a window size and a cost in a currency", context,
    do:
      report_usage(context, %{
        "size" => 200_000,
        "cost" => %{"amount" => 0.42, "currency" => "USD"}
      })
  )

  step("{string} reports a cost without a currency", context,
    do: report_usage(context, %{"size" => 200_000, "cost" => %{"amount" => 0.42}})
  )

  step "the context meter shows the tokens used, with no window size", context do
    assert context_meter(context) == %{"usedTokens" => 1_200}
    context
  end

  step "the context meter shows the cost with its currency as well", context do
    assert %{
             "usedTokens" => 1_200,
             "maxTokens" => 200_000,
             "cost" => %{"amount" => 0.42, "currency" => "USD"}
           } =
             context_meter(context)

    context
  end

  step "the context meter shows no cost", context do
    usage = context_meter(context)
    assert usage["usedTokens"] == 1_200
    refute Map.has_key?(usage, "cost")
    context
  end

  step "the instance's registry agent has not been chosen", context do
    ctx = acme(context)
    Acp.add_registry_instance("acme", nil)
    ctx
  end

  step "the instance's registry agent is no longer in the registry", context do
    ctx = acme(context)
    Acp.publish(ctx, [Acp.acme_agent(ctx, id: "other")])
  end

  step "the instance's registry agent has no build for this machine", context do
    ctx = acme(context)
    Acp.publish(ctx, [agent(ctx, "acme", "Acme", elsewhere())])
  end

  step "the instance's registry agent runs through npx and npm is missing", context do
    ctx = acme(context)
    Acp.publish(ctx, [agent(ctx, "acme", "Acme", npx("@acme/agent@2.0.0"))])
    # `AcpFixtures.ready/1` puts PATH back after the scenario.
    empty = Path.join(ctx.mc.home, "empty-bin")
    File.mkdir_p!(empty)
    System.put_env("PATH", empty)
    Map.put(ctx, :runners_removed, true)
  end

  step "the instance is shown with {string}", %{args: [message]} = context do
    assert %{"status" => "error", "availability" => "unavailable", "message" => ^message} =
             context.entry

    refute Map.has_key?(context.entry, "unready")
    context
  end

  step "the request is refused rather than left waiting", context do
    text = Acp.assistant_text(thread(context))
    assert text =~ "fs: -32002"
    assert text =~ "terminal: -32603"
    context
  end

  step "{string} is waiting for approval to write a file", %{args: [_]} = context do
    ctx = acme(context)
    File.write!(Path.join(World.project(ctx).root, "notes.txt"), "line one\nline two\n")
    ctx = run_on_acme(ctx, "change and read notes.txt", mode: "approval-required")

    request =
      Acp.await_stream(thread(ctx), fn state ->
        Enum.find(
          HalC2.StreamState.list(state, "runtime-request"),
          &(&1["status"] == "pending" and &1["kind"] == "file-change")
        )
      end)

    Map.put(ctx, :write_request, request["id"])
  end

  # The fake asks for the file right after the approval, and says what it got.
  step "{string} asks the client to read a file in the workspace", %{args: [_]} = context do
    answer =
      Acp.await_stream(thread(context), fn _ ->
        case Regex.run(~r/read: (.*)/, Acp.assistant_text(thread(context))) do
          [_, json] -> JSON.decode!(json)
          nil -> nil
        end
      end)

    Map.put(context, :read_answer, answer)
  end

  step "the read is answered", context do
    assert context.read_answer == %{"content" => "line one\nline two\n"}

    context
  end

  step "the write is still waiting for approval", context do
    state = Acp.stream(thread(context))
    request = HalC2.StreamState.get(state, "runtime-request")[context.write_request]
    assert request["status"] == "pending"
    assert [%{"status" => "running"}] = HalC2.StreamState.list(state, "run")
    context
  end

  # --- sign-in before a session ----------------------------------------------------------

  step "{string} requires sign-in and the user has not signed in", %{args: [_]} = context do
    signed_out_acme(context, [@browser])
  end

  step "a thread tries to start a session with {string}", %{args: [_]} = context do
    ctx = run_on_acme(context, "hello")
    Acp.await_runs(thread(ctx), 1)
    ctx
  end

  step "the thread fails with an authentication error", context do
    assert [%{"status" => "failed"}] = Acp.runs(thread(context))

    assert [%{"lastError" => message}] =
             HalC2.StreamState.list(Acp.stream(thread(context)), "provider-session")

    assert message =~ "acme is not signed in"
    context
  end

  step "no session with {string} is created", %{args: [_]} = context do
    # The agent is never started in the thread's workspace, and never prompted.
    assert Acp.session_launches(context, "acme") == []
    assert Acp.requests(context, "acme", "session/prompt") == []

    assert [%{"nativeThreadRef" => nil}] =
             HalC2.StreamState.list(Acp.stream(thread(context)), "provider-thread")

    context
  end

  # --- commands and skills ---------------------------------------------------------------

  step "a running {string} session offers the command {string} and the skill {string}",
       %{args: [_, "/" <> command, skill]} = context do
    ctx =
      context
      |> acme(%{
        "commands" => [
          %{
            "name" => command,
            "description" => "Review the changes",
            "input" => %{"hint" => "path"}
          },
          %{"name" => skill, "description" => "Ship it"}
        ]
      })
      |> watch_providers()
      |> run_on_acme("offer commands")

    {entry, ctx} = await_acme(ctx, &(&1["slashCommands"] != []))
    assert [%{"status" => "running"}] = Acp.runs(thread(ctx))
    Map.put(ctx, :entry, entry)
  end

  step "the user types a slash", context do
    Map.put(context, :entry, Acp.provider("acme"))
  end

  step "{string} is offered under the provider's commands", %{args: ["/" <> name]} = context do
    assert [
             %{
               "name" => ^name,
               "description" => "Review the changes",
               "input" => %{"hint" => "path"}
             }
           ] =
             context.entry["slashCommands"]

    context
  end

  step "{string} is offered in the skill menu", %{args: ["$" <> name]} = context do
    assert [%{"name" => ^name, "description" => "Ship it", "enabled" => true, "scope" => "agent"}] =
             context.entry["skills"]

    # A skill is not also a slash command.
    refute Enum.any?(context.entry["slashCommands"], &(&1["name"] =~ name))
    context
  end

  # --- the agent's own terminal ----------------------------------------------------------

  step "an ACP v2 agent runs a command in its own terminal", context do
    ctx = context |> acme() |> run_on_acme("own terminal")
    Acp.await_runs(thread(ctx), 1)
    ctx
  end

  step "the command, its output and exit status are shown", context do
    assert [command] =
             Acp.stream(thread(context))
             |> HalC2.StreamState.list("turn-item")
             |> Enum.filter(&(&1["type"] == "command_execution"))

    assert %{
             "input" => "npm test",
             "output" => "running 2 tests\n1 failed\n",
             "exitCode" => 1,
             "status" => "failed"
           } = command

    context
  end

  step "the user cannot type into that terminal", context do
    HalC2.Test.Mc.Terminal.ensure(context)

    # It is a command of the turn: no terminal session exists to write to.
    assert {:error, _} =
             HalC2.Terminal.write(%{
               "threadId" => thread(context),
               "terminalId" => "term-1",
               "data" => "echo hi\n"
             })

    context
  end

  step "the user picks a provider for thread titles", context do
    ctx = acme(context)
    # Loaded as the MC's status check does, so the entry is complete.
    assert Acp.check("acme")["models"] != []
    sub = 4000 + System.unique_integer([:positive])

    client =
      Mc.sub(World.client(ctx), sub, %{"type" => "config", "mc" => Atom.to_string(node())})

    {frame, client} = Mc.await(client, &(&1["t"] == "config" and &1["id"] == sub))
    ctx |> World.put_client(client) |> Map.put(:providers, frame["config"]["providers"])
  end

  step "registry instances are not offered", context do
    assert %{"driver" => "acpRegistry", "supportsTextGeneration" => false} =
             Enum.find(context.providers, &(&1["instanceId"] == "acme"))

    context
  end

  step "a thread title or a commit message is asked of the registry instance {string}",
       %{args: [id]} = context do
    ctx = acme(context)

    World.update_settings(ctx, %{
      "textGenerationModelSelection" => %{"instanceId" => id, "model" => "default"}
    })

    cwd = ctx.mc.home

    asked = [
      HalC2.TextGeneration.thread_title(cwd, "Fix the parser"),
      HalC2.TextGeneration.commit_message(cwd, "main", "M README.md", "diff")
    ]

    Map.put(ctx, :refused_with, fn ctx, message ->
      assert Enum.all?(asked, &(&1 == {:error, message}))
      # Nothing was asked of the agent, nor of another provider in its place.
      assert Acp.requests(ctx, "acme", "session/prompt") == []
      ctx
    end)
  end

  # --- model providers -------------------------------------------------------------------

  defp model_providers(ctx) do
    {reply, ctx} =
      World.call!(
        ops(ctx),
        "server.listAcpRegistryProviders",
        %{
          "instanceId" => "acme",
          "projectId" => World.project(ctx).id
        },
        "ops"
      )

    {reply["providers"], ctx}
  end

  step "{string} lists its model providers", %{args: [_]} = context do
    {providers, ctx} = context |> acme() |> model_providers()
    assert ["openai", "openrouter"] = Enum.map(providers, & &1["providerId"])
    ctx
  end

  step "the user sets the base URL and headers for one of them", context do
    {reply, ctx} =
      World.call(
        ops(context),
        "server.setAcpRegistryProvider",
        %{
          "instanceId" => "acme",
          "projectId" => World.project(context).id,
          "providerId" => "openai",
          "apiType" => "openai",
          "baseUrl" => "https://proxy.acme.test/v1",
          "headers" => %{"Authorization" => "Bearer sk-secret-header"}
        },
        "ops"
      )

    assert reply == {:ok, %{"configured" => true}}
    ctx
  end

  step "{string} uses that routing", %{args: [_]} = context do
    assert %{"params" => %{"baseUrl" => "https://proxy.acme.test/v1", "headers" => headers}} =
             List.last(Acp.requests(context, "acme", "providers/set"))

    assert headers == %{"Authorization" => "Bearer sk-secret-header"}
    {providers, ctx} = model_providers(context)

    assert %{"current" => %{"baseUrl" => "https://proxy.acme.test/v1"}} =
             Enum.find(providers, &(&1["providerId"] == "openai"))

    Map.put(ctx, :listed, providers)
  end

  step "the headers are never shown back to the user", context do
    refute JSON.encode!(context.listed) =~ "sk-secret-header"
    assert Enum.all?(context.listed, &(not Map.has_key?(&1["current"] || %{}, "headers")))
    context
  end

  step "{string} lists an optional model provider {string}", %{args: [_, id]} = context do
    {providers, ctx} = context |> acme() |> model_providers()

    assert %{"required" => false, "current" => %{}} =
             Enum.find(providers, &(&1["providerId"] == id))

    Map.put(ctx, :model_provider, id)
  end

  step "{string} is shown as disabled", %{args: [id]} = context do
    {providers, ctx} = model_providers(context)
    assert %{"current" => nil} = Enum.find(providers, &(&1["providerId"] == id))
    ctx
  end

  step "the user saves model provider headers that are not a JSON object of strings", context do
    ctx = acme(context)

    {reply, ctx} =
      World.call(
        ops(ctx),
        "server.setAcpRegistryProvider",
        %{
          "instanceId" => "acme",
          "projectId" => World.project(ctx).id,
          "providerId" => "openai",
          "apiType" => "openai",
          "baseUrl" => "https://proxy.acme.test/v1",
          "headers" => %{"X-Retries" => 3}
        },
        "ops"
      )

    Map.put(ctx, :reply, reply)
  end

  step "the save is refused with a message about the header format", context do
    assert %{"message" => "Headers must be a JSON object with string values."} =
             operation_error(context.reply)

    assert Acp.requests(context, "acme", "providers/set") == []
    context
  end

  # --- what the agent reports during a turn --------------------------------------------

  step "{string} reports a plan and its context usage during a turn", %{args: [_]} = context do
    ctx = context |> acme() |> run_on_acme("plan")
    Acp.await_runs(thread(ctx), 1)
    ctx
  end

  step "the task list and the context meter follow the agent's reports", context do
    state = Acp.stream(thread(context))
    assert [plan] = HalC2.StreamState.list(state, "plan")

    assert [
             %{"text" => "Read the code", "status" => "completed"},
             %{"text" => "Fix the bug", "status" => "running"}
           ] = plan["steps"]

    assert [%{"contextUsage" => %{"usedTokens" => 1200, "maxTokens" => 200_000}}] =
             HalC2.StreamState.list(state, "provider-thread")

    context
  end

  step "{string} returns an image resource in its answer", %{args: [_]} = context do
    ctx = context |> acme() |> run_on_acme("image")
    Acp.await_runs(thread(ctx), 1)
    ctx
  end

  step "the answer shows a placeholder for the image instead of dropping it", context do
    text = Acp.assistant_text(thread(context))
    assert text == "[ACP image (image/png)]"
    refute text =~ "iVBORw0KGgo"
    context
  end

  # --- Kimi and the subagents setting --------------------------------------------------

  step "Kimi CLI is offered HAL-C2's tools", context do
    Mc.ensure(HalC2.Mcp)

    config = %{
      "turns" => FakeAcp.turns(),
      "capabilities" => %{"mcpCapabilities" => %{"http" => true}}
    }

    context = FakeAcp.install(context, "kimi", config)
    World.put_app_env(:acp_commands, %{"kimi" => [context.fakes["kimi"].bin]})

    FakeAcp.settings(fn settings ->
      put_in(settings, [Access.key("providerInstances", %{}), "kimi"], %{
        "driver" => "acpRegistry",
        "enabled" => true,
        "config" => %{"agentId" => "kimi"}
      })
    end)

    context
  end

  step "the user sends a Kimi thread its first message", context do
    context = context |> FakeAcp.thread("Kimi work") |> FakeAcp.send_message("hello")
    FakeAcp.await_run(context, "completed")
    context
  end

  step ~r/^Kimi is (?<told>told|not told) to delegate with "(?<tool>[^"]+)" instead of using its own subagents$/,
       %{args: [told, tool]} = context do
    assert [%{"params" => %{"prompt" => [%{"text" => text} | _]}}] =
             FakeAcp.received(context, "session/prompt", "kimi")

    assert text =~ "<hal_c2_orchestration_instructions>"
    delegate = ~r/built-in subagents\. Delegate child work with `#{tool}`/

    if told == "told", do: assert(text =~ delegate), else: refute(text =~ delegate)
    context
  end

  # --- Command Code and HAL-C2's tools on Windows ---------------------------------

  # Command Code runs a stdio MCP command through cmd.exe, which splits an unquoted
  # path at its first space; the release here lives under such a path.
  step "HAL-C2 is installed under {string} on Windows", %{args: [folder]} = context do
    World.put_app_env(:os_type, {:win32, :nt})
    root = Path.join([context.mc.home, folder, "HAL-C2"])
    File.mkdir_p!(Path.join(root, "bin"))
    World.put_env("RELEASE_ROOT", root)
    Map.put(context, :release_root, root)
  end

  # Command Code, as the registry runs it, advertises MCP over HTTP.
  step "a Command Code session starts", context do
    Mc.ensure(HalC2.Mcp)

    config = %{
      "turns" => FakeAcp.turns(),
      "capabilities" => %{"mcpCapabilities" => %{"http" => true}}
    }

    context = FakeAcp.install(context, "command-code", config)
    World.put_app_env(:acp_commands, %{"command-code" => [context.fakes["command-code"].bin]})

    FakeAcp.settings(fn settings ->
      put_in(settings, [Access.key("providerInstances", %{}), "command-code"], %{
        "driver" => "acpRegistry",
        "enabled" => true,
        "config" => %{"agentId" => "command-code"}
      })
    end)

    context = context |> FakeAcp.thread("Command Code work") |> FakeAcp.send_message("hello")
    FakeAcp.await_run(context, "completed")
    context
  end

  step "the agent can use HAL-C2 tools over HTTP", context do
    assert [%{"params" => %{"mcpServers" => servers}}] =
             FakeAcp.received(context, "session/new", "command-code")

    # No server is a command for cmd.exe to split at the install's space.
    refute Enum.any?(servers, &Map.has_key?(&1, "command"))

    assert [%{"url" => url, "headers" => [%{"name" => "Authorization", "value" => auth}]}] =
             Enum.filter(servers, &(&1["type"] == "http" and &1["name"] == "hal-c2"))

    assert url =~ ~r{^http://127\.0\.0\.1:\d+/mcp$}

    body =
      JSON.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{"name" => "hal_c2_thread_list", "arguments" => %{}}
      })

    # The tools find the calling thread through its sidebar row.
    thread_id = World.thread_id(context, "Command Code work")
    :ok = HalC2.Shell.subscribe(self())
    World.await_row(thread_id, & &1)
    assert {200, %{"result" => %{"structuredContent" => listed}}} = HalC2.Mcp.handle(auth, body)
    assert listed["currentThreadId"] == thread_id
    context
  end

  # --- the registry, fetched and read -------------------------------------------

  defp fetches(ctx), do: Enum.count(Acp.registry_requests(ctx), &(&1 == "registry.json"))

  # Publishes "acme", fetches the registry once, then ages that fetch.
  defp seed_fetch(ctx, age_ms, fresh \\ true) do
    ctx = Acp.publish(ctx)
    {:ok, [_]} = HalC2.Acp.Catalog.index(true)
    {_, agents, _} = :persistent_term.get({HalC2.Acp.Catalog, :index})
    at = System.system_time(:millisecond) - age_ms
    HalC2.PersistentTerm.put({HalC2.Acp.Catalog, :index}, {at, agents, fresh})
    Map.put(ctx, :fetches_before, fetches(ctx))
  end

  step "the MC fetched the registry four minutes ago", context do
    seed_fetch(context, 4 * 60_000)
  end

  step "the MC fetched the registry six minutes ago", context do
    seed_fetch(context, 6 * 60_000)
  end

  step "the MC fetched the registry a minute ago", context do
    seed_fetch(context, 60_000)
  end

  step "the MC could not reach the registry a minute ago and used its cached copy", context do
    ctx = seed_fetch(context, 0)
    World.put_app_env(:acp_registry_url, "http://127.0.0.1:1/registry.json")
    # The forced fetch fails and the cached copy serves; that is on record now.
    {:ok, [_]} = HalC2.Acp.Catalog.index(true)
    {_, agents, fresh} = :persistent_term.get({HalC2.Acp.Catalog, :index})
    assert fresh == false
    at = System.system_time(:millisecond) - 60_000
    HalC2.PersistentTerm.put({HalC2.Acp.Catalog, :index}, {at, agents, false})
    # The failure itself is a minute old too, past the backoff a search honours.
    HalC2.PersistentTerm.put({HalC2.Acp.Catalog, :fetch_failed_at}, at)
    World.put_app_env(:acp_registry_url, "#{ctx.acp.base}/registry.json")
    Map.put(ctx, :fetches_before, fetches(ctx))
  end

  step "the MC fetched the registry a minute ago, but its clock has since gone back", context do
    # The recorded fetch now lies in the future.
    seed_fetch(context, -60_000)
  end

  step "the registry is not fetched again", context do
    assert ids(context.reply) == ["acme"]
    assert fetches(context) == context.fetches_before
    context
  end

  step "the registry is fetched again", context do
    assert ids(context.reply) == ["acme"]
    assert fetches(context) == context.fetches_before + 1
    context
  end

  step "the registry is fetched again before {string} is prepared", %{args: [id]} = context do
    assert {:ok, %{"agentId" => ^id, "prepared" => true}} = context.reply
    requests = Acp.registry_requests(context)
    assert fetches(context) == context.fetches_before + 1

    fetched_at =
      requests
      |> Enum.with_index()
      |> Enum.filter(&(elem(&1, 0) == "registry.json"))
      |> List.last()
      |> elem(1)

    downloaded_at = Enum.find_index(requests, &(&1 == "#{id}.tar.gz"))
    assert fetched_at < downloaded_at
    context
  end

  step "the MC holds a cached copy of the registry", context do
    # Ten minutes old, so a search tries the registry before falling back.
    seed_fetch(context, 10 * 60_000)
  end

  step "agents from the cached copy are listed", context do
    assert ids(context.reply) == ["acme"]
    context
  end

  defp serve_raw(ctx, body) do
    ctx = Acp.serve_registry(ctx)
    File.write!(Path.join(ctx.acp.served, "registry.json"), body)
    :persistent_term.erase({HalC2.Acp.Catalog, :index})
    File.rm(HalC2.Acp.Catalog.cache_path())
    Map.put(ctx, :bad_body, body)
  end

  defp search_acme(ctx) do
    ctx = ops(ctx)

    {reply, ctx} =
      Acp.with_runners(ctx, fn ->
        World.call(ctx, "server.searchAcpRegistry", %{"query" => "acme"}, "ops")
      end)

    Map.put(ctx, :reply, reply)
  end

  step "the registry answers with text that is not JSON", context do
    context |> serve_raw("this is not json") |> search_acme()
  end

  step "the registry answers with JSON that is not a registry", context do
    context |> serve_raw(JSON.encode!(%{"hello" => "world"})) |> search_acme()
  end

  step "the registry answers with an index larger than 1 MB", context do
    body = JSON.encode!(%{"version" => String.duplicate("x", 1_100_000), "agents" => []})
    context |> serve_raw(body) |> search_acme()
  end

  step "the fetch fails with {string}", %{args: [message]} = context do
    error = operation_error(context.reply)
    assert error["reason"] == "registry_unavailable"
    # The scenario names the production registry; the MC names the one it was told.
    url = Application.get_env(:hal_c2, :acp_registry_url)

    actual =
      String.replace(
        error["message"],
        url,
        "https://cdn.agentclientprotocol.com/registry/v1/latest/registry.json"
      )

    assert actual == message
    context
  end

  step "a cached copy is used if the MC has one", context do
    ctx = seed_fetch(context, 10 * 60_000)
    File.write!(Path.join(ctx.acp.served, "registry.json"), ctx.bad_body)
    ctx = search_acme(ctx)
    assert ids(ctx.reply) == ["acme"]
    ctx
  end

  step "the registry lists {string} correctly and another agent with a malformed entry",
       %{args: [id]} = context do
    ctx = Acp.serve_registry(context)
    Acp.publish(ctx, [Acp.acme_agent(ctx, id: id), %{"id" => "broken"}])
  end

  step "the malformed entry is left out", context do
    assert ids(context.reply) == ["acme"]
    context
  end

  defp untrusted(ctx, dist) do
    ctx = Acp.serve_registry(ctx)
    Acp.publish(ctx, [agent(ctx, "acme", "Acme", dist)])
  end

  defp binary_at(url),
    do: %{
      "binary" => %{HalC2.Acp.Catalog.platform() => %{"archive" => url, "cmd" => "./bin/acme"}}
    }

  step "the registry lists an agent whose download address is not HTTPS", context do
    untrusted(context, binary_at("http://example.com/acme.tar.gz"))
  end

  step "the registry lists an agent whose download address carries a user name or password",
       context do
    untrusted(context, binary_at("https://user:secret@example.com/acme.tar.gz"))
  end

  step "the registry lists an agent whose npx or uvx package does not pin an exact version",
       context do
    untrusted(context, npx("@acme/acme"))
  end

  step "that agent is not offered", context do
    assert ids(context.reply) == []
    context
  end

  step "the registry lists more than 512 agents", context do
    ctx = Acp.serve_registry(context)
    base = Acp.acme_agent(ctx)
    agents = for n <- 1..513, do: %{base | "id" => "agent-#{n}", "name" => "Agent #{n}"}
    Acp.publish(ctx, agents)
  end

  step "the MC reads the registry", context do
    search_acme(context)
  end

  step "the index is refused as invalid", context do
    assert %{"message" => "ACP Registry returned an invalid index."} =
             operation_error(context.reply)

    context
  end

  step "the registry agent {string} only runs through uvx", %{args: [id]} = context do
    ctx = Acp.serve_registry(context)
    Acp.publish(ctx, [agent(ctx, id, "Acme", %{"uvx" => %{"package" => "acme==2.0.0"}})])
  end

  step "uv is not installed on the MC", context do
    empty = Path.join(context.mc.home, "empty-bin")
    File.mkdir_p!(empty)
    System.put_env("PATH", empty)
    assert System.find_executable("uv") == nil
    Map.put(context, :runners_removed, true)
  end

  step "the instance of {string} is set to run through uvx", %{args: [id]} = context do
    ctx = Acp.serve_registry(context)
    Acp.publish(ctx, [agent(ctx, id, "Acme", %{"uvx" => %{"package" => "acme==2.0.0"}})])

    Acp.add_registry_instance(id, id, %{
      "config" => %{"agentId" => id, "distribution" => "uvx"}
    })

    ctx
  end

  step "the MC prepares {string}", %{args: [id]} = context do
    prepare_agent(context, id)
  end

  step "the registry lists agents matching {string} by id, by the start of their name, by author and by description",
       %{args: [_]} = context do
    ctx = Acp.serve_registry(context)
    dist = fn id -> npx("@acme/#{id}@1.0.0") end

    agents = [
      agent(ctx, "gem", "Gem", dist.("gem")),
      agent(ctx, "gemcut", "Gemcut", dist.("gemcut")),
      agent(ctx, "agemo", "Agemo", dist.("agemo")),
      agent(ctx, "bgemo", "Bgemo", dist.("bgemo")),
      ctx
      |> agent("smith", "Smith", dist.("smith"))
      |> Map.put("authors", ["Gemma"]),
      ctx
      |> agent("rock", "Rock", dist.("rock"))
      |> Map.put("description", "A gem tool")
    ]

    Acp.publish(ctx, agents)
  end

  step "the exact id or name match comes first", context do
    assert hd(ids(context.reply)) == "gem"
    context
  end

  step "matches at the start of a name come before matches inside it, then authors, then descriptions",
       context do
    assert ids(context.reply) == ["gem", "gemcut", "agemo", "bgemo", "smith", "rock"]
    context
  end

  step "equal matches are ordered by name", context do
    found = ids(context.reply)
    assert Enum.find_index(found, &(&1 == "agemo")) < Enum.find_index(found, &(&1 == "bgemo"))
    context
  end

  step "each agent says whether its download is checked against a published SHA-256 or trusted from the registry alone",
       context do
    assert {:ok, %{"agents" => agents}} = context.reply
    assert Enum.all?(agents, &(&1["integrity"] in ["sha256", "registry"]))
    assert Enum.find(agents, &(&1["id"] == "acme"))["integrity"] == "sha256"
    assert Enum.find(agents, &(&1["id"] == "acme-beta"))["integrity"] == "registry"
    context
  end

  step "each agent carries its version, authors, license, website and repository", context do
    assert {:ok, %{"agents" => agents}} = context.reply

    for agent <- agents do
      assert agent["version"] == "2.0.0"
      assert agent["authors"] == ["Acme"]
      assert agent["license"] == "MIT"
      assert agent["website"] == "https://acme.test"
      assert agent["repository"] == "https://github.com/acme/acme"
    end

    context
  end

  step "the registry lists no checksum for {string}", %{args: [id]} = context do
    ctx = Acp.serve_registry(context)
    Acp.publish(ctx, [Acp.acme_agent(ctx, id: id, sha256: false)])
  end

  step "the user installs {string}", %{args: [id]} = context do
    prepare(context, id)
  end

  step "{string} is installed", %{args: [id]} = context do
    assert {:ok, %{"agentId" => ^id, "prepared" => true}} = context.reply
    assert Path.wildcard(Path.join([tools(context, id), "**", "bin", id])) != []
    context
  end

  step "the MC holds no cached copy of the registry", context do
    ctx = Acp.ready(context)
    :persistent_term.erase({HalC2.Acp.Catalog, :index})
    File.rm(HalC2.Acp.Catalog.cache_path())
    ctx
  end

  step "the registry answers with an error status", context do
    # The served registry has no registry.json, so it answers 404.
    context |> Acp.serve_registry() |> search_acme()
  end

  step "the registry breaks off while its answer is being read", context do
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, packet: :raw, active: false, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listen)
    World.put_app_env(:acp_registry_url, "http://127.0.0.1:#{port}/registry.json")

    server =
      Task.async(fn ->
        {:ok, socket} = :gen_tcp.accept(listen, 10_000)
        {:ok, _request} = :gen_tcp.recv(socket, 0, 10_000)
        :gen_tcp.send(socket, "HTTP/1.1 200 OK\r\nContent-Length: 1000\r\n\r\n{\"agents\": [")
        :gen_tcp.close(socket)
      end)

    ctx = search_acme(context)
    Task.await(server, 10_000)
    :gen_tcp.close(listen)
    ctx
  end

  step "the registry answers with bytes that are not UTF-8", context do
    context |> serve_raw(<<0xFF, 0xFE, 0x00, 0x7B>>) |> search_acme()
  end

  step "the registry can be reached", context do
    Acp.publish(context)
  end

  step "two clients search the registry at the same moment", context do
    searches =
      Acp.with_runners(context, fn ->
        [
          Task.async(fn -> HalC2.Acp.Catalog.search(%{"query" => "acme"}) end),
          Task.async(fn -> HalC2.Acp.Catalog.search(%{"query" => "acme"}) end)
        ]
        |> Enum.map(&Task.await(&1, 30_000))
      end)

    Map.put(context, :searches, searches)
  end

  step "the registry is fetched once", context do
    assert fetches(context) == 1
    context
  end

  step "both searches are answered from that one fetch", context do
    assert Enum.all?(context.searches, &match?({:ok, %{"agents" => [%{"id" => "acme"}]}}, &1))
    context
  end

  step "the registry lists an agent whose name is blank", context do
    ctx = Acp.serve_registry(context)
    Acp.publish(ctx, [Acp.acme_agent(ctx, name: " ")])
  end

  step "the registry lists an agent whose version is {string} or {string} or holds a path separator",
       %{args: [_, _]} = context do
    ctx = Acp.serve_registry(context)
    Acp.publish(ctx, [Acp.acme_agent(ctx, version: "..")])
  end

  step "the registry lists an agent whose id holds upper-case letters, spaces or a path separator",
       context do
    ctx = Acp.serve_registry(context)
    base = Acp.acme_agent(ctx)
    Acp.publish(ctx, [%{base | "id" => "Acme/Bad Id"}])
  end

  step "the registry lists an agent whose npx package is written the way a uvx package pins versions",
       context do
    untrusted(context, npx("acme==1.0.0"))
  end

  step "the MC runs on a machine that is neither macOS, Linux nor Windows on arm64 or x64",
       context do
    ctx = Acp.serve_registry(context)

    Acp.publish(ctx, [
      Acp.acme_agent(ctx),
      agent(ctx, "acme-npx", "Acme Npx", npx("@acme/npx@1.0.0")),
      agent(ctx, "acme-uvx", "Acme Uvx", %{"uvx" => %{"package" => "acme==1.0.0"}})
    ])

    World.put_app_env(:acp_platform, nil)
    ctx
  end

  step "agents that run through npx or uvx are offered", context do
    assert "acme-npx" in ids(context.reply)
    assert "acme-uvx" in ids(context.reply)
    context
  end

  step "agents published only as binaries are left out", context do
    refute "acme" in ids(context.reply)
    context
  end

  # --- fake package managers ---------------------------------------------------

  # Prepares `id` for its instance: through the prepare RPC, or through the
  # command the instance's distribution preference picks.
  defp prepare_agent(ctx, id) do
    ctx = fake_managers(ctx)

    case ctx[:dist_pref] do
      pref when pref in ["binary", "npx", "uvx"] ->
        reply =
          case HalC2.Acp.Catalog.command(%{"agentId" => id, "distribution" => pref}) do
            {:ok, [exe | _], _env} -> {:ok, %{"agentId" => id, "prepared" => true, "exe" => exe}}
            {:error, detail} -> {:error, detail["message"], detail}
          end

        Map.put(ctx, :reply, reply)

      _ ->
        prepare(ctx, id)
    end
  end

  # npm and uv on the MC's path, installing the fake agent like a real package
  # would, under the prefix the MC names. Their behaviour is steered by the
  # `npm-control.json` / `uv-control.json` beside them (`bin`, `commands`,
  # `version`, `output`, `exit`); every call is logged next to them.
  defp fake_managers(%{fake_managers: _} = ctx), do: ctx

  defp fake_managers(ctx) do
    if System.find_executable("npm") == nil and System.find_executable("uv") == nil do
      # The scenario took the package managers away; keep them gone.
      ctx
    else
      ctx = Acp.ready(ctx)
      dir = Path.join(ctx.mc.home, "fake-bin")
      File.mkdir_p!(dir)
      Acp.wrapper(ctx, Path.join(dir, "agent-wrapper"), "acme")

      for name <- ["npm-control.json", "uv-control.json"],
          not File.exists?(Path.join(dir, name)),
          do: File.write!(Path.join(dir, name), "{}")

      File.write!(Path.join(dir, "npm"), npm_script())
      File.write!(Path.join(dir, "uv"), uv_script())
      File.chmod!(Path.join(dir, "npm"), 0o755)
      File.chmod!(Path.join(dir, "uv"), 0o755)
      System.put_env("PATH", dir <> ":" <> (System.get_env("PATH") || ""))
      Map.put(ctx, :fake_managers, dir)
    end
  end

  defp manager_control(ctx, file, fields) do
    ctx = fake_managers(ctx)
    path = Path.join(ctx.fake_managers, file)
    merged = path |> File.read!() |> JSON.decode!() |> Map.merge(fields)
    File.write!(path, JSON.encode!(merged))
    ctx
  end

  defp manager_calls(ctx, name) do
    case File.read(Path.join(ctx.fake_managers, name <> ".log")) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
      _ -> []
    end
  end

  defp npm_script do
    """
    #!/usr/bin/env python3
    import json, os, shutil, sys
    here = os.path.dirname(os.path.abspath(__file__))
    try:
        ctl = json.load(open(os.path.join(here, "npm-control.json")))
    except FileNotFoundError:
        ctl = {}
    with open(os.path.join(here, "npm.log"), "a") as log:
        log.write(json.dumps({"args": sys.argv[1:], "prefix": os.environ.get("npm_config_prefix")}) + "\\n")
    if ctl.get("output"):
        print(ctl["output"])
    if ctl.get("exit"):
        sys.exit(ctl["exit"])
    pkg = sys.argv[-1]
    name, _, version = pkg.rpartition("@")
    prefix = os.environ["npm_config_prefix"]
    root = os.path.join(prefix, "lib", "node_modules", *name.split("/"))
    os.makedirs(root, exist_ok=True)
    os.makedirs(os.path.join(prefix, "bin"), exist_ok=True)
    bins = ctl.get("bin", {name.split("/")[-1]: "index.js"})
    json.dump({"name": name, "version": ctl.get("version", version), "bin": bins},
              open(os.path.join(root, "package.json"), "w"))
    names = [name.split("/")[-1]] if isinstance(bins, str) else list(bins)
    for command in names:
        dest = os.path.join(prefix, "bin", command)
        shutil.copyfile(os.path.join(here, "agent-wrapper"), dest)
        os.chmod(dest, 0o755)
    """
  end

  defp uv_script do
    """
    #!/usr/bin/env python3
    import json, os, shutil, sys
    here = os.path.dirname(os.path.abspath(__file__))
    try:
        ctl = json.load(open(os.path.join(here, "uv-control.json")))
    except FileNotFoundError:
        ctl = {}
    with open(os.path.join(here, "uv.log"), "a") as log:
        log.write(json.dumps({"args": sys.argv[1:], "binDir": os.environ.get("UV_TOOL_BIN_DIR"),
                                "toolDir": os.environ.get("UV_TOOL_DIR")}) + "\\n")
    if ctl.get("output"):
        print(ctl["output"])
    if ctl.get("exit"):
        sys.exit(ctl["exit"])
    pkg = sys.argv[-1]
    name = pkg.split("==")[0].rpartition("@")[0] or pkg.split("==")[0]
    bin_dir = os.environ["UV_TOOL_BIN_DIR"]
    os.makedirs(bin_dir, exist_ok=True)
    for command in ctl.get("commands", [name]):
        dest = os.path.join(bin_dir, command)
        shutil.copyfile(os.path.join(here, "agent-wrapper"), dest)
        os.chmod(dest, 0o755)
    """
  end

  # --- archives -----------------------------------------------------------------

  # A tar.gz built by the system tar from a tree `build.(dir)` lays out.
  defp tar_bytes(ctx, build) do
    src = Path.join(ctx.mc.home, "archive-src-#{System.unique_integer([:positive])}")
    File.mkdir_p!(src)
    build.(src)
    archive = src <> ".tar.gz"
    {_, 0} = System.cmd("tar", ["-czf", archive, "-C", src, "."])
    File.read!(archive)
  end

  defp publish_archive(ctx, id, bytes, fields \\ %{}) do
    ctx = Acp.serve_registry(ctx)
    Acp.publish(ctx, [Map.merge(Acp.acme_agent(ctx, id: id, archive: bytes), fields)])
  end

  defp with_cmd(ctx, id, cmd) do
    base = Acp.acme_agent(ctx, id: id)
    platform = HalC2.Acp.Catalog.platform()
    target = base["distribution"]["binary"][platform]
    dist = %{"binary" => %{platform => %{target | "cmd" => cmd}}}
    Acp.publish(ctx, [%{base | "distribution" => dist}])
  end

  step "the registry entry or archive for {string} names a command path that leaves the install folder",
       %{args: [id]} = context do
    context |> Acp.serve_registry() |> with_cmd(id, "../bin/acme")
  end

  step "the registry entry or archive for {string} holds a file path that leaves the install folder",
       %{args: [id]} = context do
    ctx = Acp.serve_registry(context)
    script = Acp.wrapper(ctx, Path.join([ctx.mc.home, "evil-src", id]), id)
    archive = Path.join(ctx.mc.home, "evil.tar.gz")

    :ok =
      :erl_tar.create(
        to_charlist(archive),
        [
          {~c"bin/#{id}", to_charlist(script)},
          {~c"../evil.txt", "x"}
        ],
        [:compressed]
      )

    publish_archive(ctx, id, File.read!(archive))
  end

  step "the registry entry or archive for {string} does not hold the command the registry names",
       %{args: [id]} = context do
    bytes = tar_bytes(context, fn src -> File.write!(Path.join(src, "readme.txt"), "hi") end)
    publish_archive(context, id, bytes)
  end

  step "the registry entry or archive for {string} links its command to a file outside the install folder",
       %{args: [id]} = context do
    bytes =
      tar_bytes(context, fn src ->
        File.mkdir_p!(Path.join(src, "bin"))
        File.ln_s!("/bin/true", Path.join([src, "bin", id]))
      end)

    publish_archive(context, id, bytes)
  end

  step "the registry entry or archive for {string} links its command through another link to a file outside the install folder",
       %{args: [id]} = context do
    bytes =
      tar_bytes(context, fn src ->
        File.mkdir_p!(Path.join(src, "bin"))
        File.mkdir_p!(Path.join(src, "lib"))
        File.ln_s!("/bin/true", Path.join([src, "lib", "out"]))
        File.ln_s!("../lib/out", Path.join([src, "bin", id]))
      end)

    publish_archive(context, id, bytes)
  end

  # A bzip2 archive, unpacked by the system tar: `bin` in it is a link to a
  # folder outside the install folder that holds a same-named command.
  step "the registry entry or archive for {string} links a folder on its command's path to a folder outside the install folder",
       %{args: [id]} = context do
    ctx = Acp.serve_registry(context)
    script = Acp.wrapper(ctx, Path.join([ctx.mc.home, "outside-bin", id]), id)
    src = Path.join(ctx.mc.home, "dirlink-src-#{System.unique_integer([:positive])}")
    File.mkdir_p!(src)
    File.ln_s!(Path.dirname(script), Path.join(src, "bin"))
    served = Path.join(ctx.acp.served, "#{id}.tar.bz2")
    {_, 0} = System.cmd("tar", ["-cjf", served, "-C", src, "."])
    sha = :crypto.hash(:sha256, File.read!(served)) |> Base.encode16(case: :lower)
    platform = HalC2.Acp.Catalog.platform()

    dist = %{
      "binary" => %{
        platform => %{
          "archive" => "#{ctx.acp.base}/#{id}.tar.bz2",
          "cmd" => "./bin/#{id}",
          "args" => ["--acp"],
          "sha256" => sha
        }
      }
    }

    base = Acp.acme_agent(ctx, id: id)
    Acp.publish(ctx, [%{base | "distribution" => dist}])
  end

  step "the archive for {string} links its command to a file inside its own folder",
       %{args: [id]} = context do
    ctx = Acp.serve_registry(context)
    script = Acp.wrapper(ctx, Path.join([ctx.mc.home, "rel-src", id]), id)

    bytes =
      tar_bytes(ctx, fn src ->
        File.mkdir_p!(Path.join(src, "bin"))
        File.mkdir_p!(Path.join(src, "lib"))
        File.cp!(script, Path.join([src, "lib", "real-#{id}"]))
        File.chmod!(Path.join([src, "lib", "real-#{id}"]), 0o755)
        File.ln_s!("../lib/real-#{id}", Path.join([src, "bin", id]))
      end)

    publish_archive(ctx, id, bytes)
  end

  step "the registry entry or archive for {string} names a command that is not an executable file",
       %{args: [id]} = context do
    bytes = tar_bytes(context, fn src -> File.mkdir_p!(Path.join([src, "bin", id])) end)
    publish_archive(context, id, bytes)
  end

  step "adding {string} fails with {string}", %{args: [_id, message]} = context do
    assert %{"message" => ^message} = operation_error(context.reply)

    # An unsafe command path is refused before the archive is even fetched.
    if message =~ "unsafe command path" do
      refute Enum.any?(Acp.registry_requests(context), &String.ends_with?(&1, ".tar.gz"))
    end

    context
  end

  step "the archive downloaded for {string} holds a bundled tree of many thousands of files",
       %{args: [id]} = context do
    ctx = Acp.serve_registry(context)
    script = Acp.wrapper(ctx, Path.join([ctx.mc.home, "tree-src", id]), id)
    archive = Path.join(ctx.mc.home, "tree.tar.gz")

    entries =
      [{~c"bin/#{id}", to_charlist(script)}] ++
        for n <- 1..3000, do: {~c"tree/f-#{n}.txt", "x"}

    :ok = :erl_tar.create(to_charlist(archive), entries, [:compressed])
    ctx = publish_archive(ctx, id, File.read!(archive))
    prepare(ctx, id)
  end

  step "the registry publishes {string} as a download ending in {string}",
       %{args: [id, ending]} = context do
    publish_download(context, id, ending)
  end

  # A `tar` on the PATH that reads zip archives as Windows' bsdtar does, and logs each
  # call. The real tar takes anything else.
  step "the MC runs on Windows and the registry publishes {string} as a zip download",
       %{args: [id]} = context do
    World.put_app_env(:os_type, {:win32, :nt})
    bin = Path.join(context.mc.home, "windows-bin")
    log = Path.join(context.mc.home, "tar.log")
    File.mkdir_p!(bin)

    File.write!(Path.join(bin, "tar"), """
    #!/usr/bin/env python3
    import json, os, sys, zipfile
    args = sys.argv[1:]
    with open(#{inspect(log)}, "a") as f:
        f.write(json.dumps(args) + "\\n")
    if args[:1] == ["-tf"] and zipfile.is_zipfile(args[1]):
        for name in zipfile.ZipFile(args[1]).namelist():
            print(name)
    elif args[:1] == ["-xf"] and args[2:3] == ["-C"] and zipfile.is_zipfile(args[1]):
        zipfile.ZipFile(args[1]).extractall(args[3])
    else:
        os.execv(#{inspect(System.find_executable("tar"))}, ["tar"] + args)
    """)

    File.chmod!(Path.join(bin, "tar"), 0o755)
    World.put_env("PATH", bin <> ":" <> System.get_env("PATH", ""))
    context |> publish_download(id, ".zip") |> Map.put(:tar_log, log)
  end

  step "the archive is listed and unpacked with the system's tar", context do
    assert {:ok, %{"prepared" => true}} = context.reply
    assert Path.wildcard(Path.join([tools(context), "**", "bin", "acme"])) != []

    calls =
      context.tar_log
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&Jason.decode!/1)

    assert [["-tf", listed], ["-xf", unpacked, "-C", _dir]] = calls
    assert Path.basename(listed) == "agent.zip" and unpacked == listed
    context
  end

  defp publish_download(context, id, ending) do
    ctx = Acp.serve_registry(context)
    script = Acp.wrapper(ctx, Path.join([ctx.mc.home, "kind-src", id]), id)
    served = Path.join(ctx.acp.served, "#{id}#{ending}")

    case ending do
      bin when bin in [".tar.gz", ".tgz"] ->
        :ok =
          :erl_tar.create(to_charlist(served), [{~c"bin/#{id}", to_charlist(script)}], [
            :compressed
          ])

      bin when bin in [".tar.bz2", ".tbz2"] ->
        src = Path.join(ctx.mc.home, "bz2-src-#{System.unique_integer([:positive])}")
        File.mkdir_p!(Path.join(src, "bin"))
        File.cp!(script, Path.join([src, "bin", id]))
        {_, 0} = System.cmd("tar", ["-cjf", served, "-C", src, "."])
        :ok

      ".zip" ->
        {:ok, _} = :zip.create(to_charlist(served), [{~c"bin/#{id}", File.read!(script)}])

      ".bin" ->
        File.cp!(script, served)
    end

    sha = :crypto.hash(:sha256, File.read!(served)) |> Base.encode16(case: :lower)
    platform = HalC2.Acp.Catalog.platform()

    dist = %{
      "binary" => %{
        platform => %{
          "archive" => "#{ctx.acp.base}/#{id}#{ending}",
          "cmd" => "./bin/#{id}",
          "args" => ["--acp"],
          "env" => %{"ACME_MODE" => "registry"},
          "sha256" => sha
        }
      }
    }

    base = Acp.acme_agent(ctx, id: id)
    Acp.publish(ctx, [%{base | "distribution" => dist}])
  end

  step "the download is unpacked as a gzip tar archive", context do
    assert {:ok, %{"prepared" => true}} = context.reply
    assert Path.wildcard(Path.join([tools(context), "**", "bin", "acme"])) != []
    context
  end

  step "the download is unpacked as a bzip2 tar archive", context do
    assert {:ok, %{"prepared" => true}} = context.reply
    assert Path.wildcard(Path.join([tools(context), "**", "bin", "acme"])) != []
    context
  end

  step "the download is unpacked as a zip archive", context do
    assert {:ok, %{"prepared" => true}} = context.reply
    assert Path.wildcard(Path.join([tools(context), "**", "bin", "acme"])) != []
    context
  end

  step "the download is kept as the agent's command and made runnable", context do
    assert {:ok, %{"prepared" => true}} = context.reply
    [exe] = Path.wildcard(Path.join([tools(context), "**", "bin", "acme"]))
    assert File.stat!(exe).mode |> Bitwise.band(0o111) != 0
    assert File.read!(exe) =~ "fake_acme_agent.py"
    context
  end

  step "the MC runs on Windows on ARM", context do
    ctx = Acp.ready(context)
    World.put_app_env(:acp_platform, "windows-aarch64")
    ctx
  end

  defp publish_builds(ctx, id, platforms) do
    ctx = Acp.serve_registry(ctx)
    base = Acp.acme_agent(ctx, id: id)
    target = base["distribution"]["binary"] |> Map.values() |> hd()
    dist = %{"binary" => Map.new(platforms, &{&1, target})}
    Acp.publish(ctx, [%{base | "distribution" => dist}])
  end

  step "the agent {string} publishes only a Windows x64 build", %{args: [id]} = context do
    publish_builds(context, id, ["windows-x86_64"])
  end

  step "the agent {string} publishes Windows x64 and ARM64 builds", %{args: [id]} = context do
    publish_builds(context, id, ["windows-x86_64", "windows-aarch64"])
  end

  defp assert_build_runs(context, platform) do
    assert {:ok, %{"prepared" => true}} = context.reply
    exe = Path.join([tools(context), "2.0.0", platform, "bin", "acme"])
    assert File.regular?(exe)
    Acp.add_registry_instance("acme", "acme")
    ctx = run_on_acme(context, "hello")
    Acp.await_runs(thread(ctx), 1)
    assert Acp.assistant_text(thread(ctx)) =~ "Hello from acme"
    launch = List.first(Acp.session_launches(ctx, "acme"))
    assert launch["argv0"] == exe
    ctx
  end

  step "the Windows x64 build is installed and runs", context do
    assert_build_runs(context, "windows-x86_64")
  end

  step "the Windows ARM64 build is installed and runs", context do
    assert_build_runs(context, "windows-aarch64")
  end

  step "both add the registry agent {string} at the same moment", %{args: [id]} = context do
    ctx = Acp.publish(context)

    results =
      [
        Task.async(fn -> HalC2.Acp.Catalog.prepare(%{"agentId" => id}) end),
        Task.async(fn -> HalC2.Acp.Catalog.prepare(%{"agentId" => id}) end)
      ]
      |> Enum.map(&Task.await(&1, 60_000))

    Map.put(ctx, :results, results)
  end

  step "{string} is downloaded and installed once", %{args: [id]} = context do
    assert Enum.count(Acp.registry_requests(context), &(&1 == "#{id}.tar.gz")) == 1
    assert File.regular?(installed(context))
    context
  end

  step "the second client finds the finished install", context do
    assert Enum.all?(context.results, &match?({:ok, %{"prepared" => true}}, &1))
    context
  end

  step "the download of {string} 1.2.0 is answered with an error", %{args: [id]} = context do
    ctx = Acp.serve_registry(context)
    ctx = Acp.publish(ctx, [Acp.acme_agent(ctx, id: id, version: "1.2.0")])
    File.rm!(Path.join(ctx.acp.served, "#{id}.tar.gz"))
    prepare(ctx, id)
  end

  step "the download of {string} 1.2.0 cannot be written to disk", %{args: [id]} = context do
    ctx = Acp.serve_registry(context)
    ctx = Acp.publish(ctx, [Acp.acme_agent(ctx, id: id, version: "1.2.0")])
    # Where the agent's tools folder would go sits a file instead.
    File.mkdir_p!(Path.join(ctx.mc.home, "tools"))
    File.write!(tools(ctx, id), "in the way")
    prepare(ctx, id)
  end

  step "the binary of {string} was installed", %{args: [id]} = context do
    ctx = context |> Acp.publish() |> prepare(id)
    assert {:ok, %{"prepared" => true}} = ctx.reply
    Acp.add_registry_instance(id, id)
    ctx
  end

  step "its command was since replaced by a link to a file outside the install folder", context do
    exe = installed(context)
    File.rm!(exe)
    File.ln_s!("/bin/true", exe)
    context
  end

  step "a thread starts a session with {string}", %{args: [_]} = context do
    ctx = run_on_acme(context, "hello")
    Acp.await_runs(thread(ctx), 1)
    ctx
  end

  step "the session fails with {string}", %{args: [message]} = context do
    assert [%{"status" => "failed"}] = Acp.runs(thread(context))

    session = HalC2.StreamState.list(Acp.stream(thread(context)), "provider-session")
    assert Enum.any?(session, &((&1["lastError"] || "") =~ message))
    context
  end

  step "{string} is not started", %{args: [id]} = context do
    assert Acp.launches(context, id) == []
    context
  end

  step "nothing is installed for {string}", %{args: [id]} = context do
    ctx = Acp.ready(context)
    refute File.dir?(tools(ctx, id))
    ctx
  end

  step "the uninstall succeeds and nothing changes", context do
    assert {:ok, %{"removed" => false}} = context.reply
    context
  end

  step "a client prepared {string} and no instance of {string} was added",
       %{args: [id, _]} = context do
    ctx = context |> Acp.publish() |> prepare(id)
    assert {:ok, %{"prepared" => true}} = ctx.reply
    refute get_in(HalC2.Settings.settings(), ["providerInstances", id])
    ctx
  end

  step "30 seconds pass and the MC is asked to uninstall {string}", %{args: [id]} = context do
    # The client-side grace period is over: it asks the MC now.
    {reply, ctx} =
      World.call(
        ops(context),
        "server.uninstallAcpRegistryManagedBinary",
        %{"agentId" => id},
        "ops"
      )

    Map.put(ctx, :reply, reply)
  end

  step "the uninstall reports that nothing was removed", context do
    assert {:ok, %{"removed" => false}} = context.reply
    context
  end

  step "the downloaded files for {string} are kept", %{args: [_]} = context do
    assert File.regular?(installed(context))
    context
  end

  step "the MC is asked to uninstall an agent id that is not a valid registry id", context do
    {reply, ctx} =
      World.call(
        ops(context),
        "server.uninstallAcpRegistryManagedBinary",
        %{"agentId" => "../bad id"},
        "ops"
      )

    Map.put(ctx, :reply, reply)
  end

  step "the uninstall fails with {string}", %{args: [message]} = context do
    assert %{"message" => ^message} = operation_error(context.reply)
    context
  end

  # --- packages -----------------------------------------------------------------

  step "the package is installed at its exact version under the MC's tools folder", context do
    assert {:ok, %{"prepared" => true, "distribution" => "npx"}} = context.reply
    [call] = manager_calls(context, "npm")
    assert call["args"] == ["install", "--global", "@acme/agent@2.0.0"]
    assert call["prefix"] == Path.join([tools(context), "2.0.0", "npm"])
    assert File.regular?(Path.join([tools(context), "2.0.0", "npm", "bin", "agent"]))
    context
  end

  step "the machine's own global packages are not changed", context do
    # npm was told to install under the MC's prefix, never its own global one.
    assert Enum.all?(
             manager_calls(context, "npm"),
             &String.starts_with?(&1["prefix"], tools(context))
           )

    context
  end

  step "the package of {string} is already installed at the registry's version",
       %{args: [id]} = context do
    ctx = Acp.serve_registry(context)
    Acp.publish(ctx, [agent(ctx, id, "Acme", npx("@acme/agent@2.0.0"))])
    ctx = ctx |> fake_managers() |> prepare_agent(id)
    assert {:ok, %{"prepared" => true}} = ctx.reply
    Map.put(ctx, :npm_before, length(manager_calls(ctx, "npm")))
  end

  step "the existing install is used and nothing is downloaded", context do
    assert {:ok, %{"prepared" => true}} = context.reply
    assert length(manager_calls(context, "npm")) == context.npm_before
    context
  end

  step "the registry publishes {string} as a binary and npx", %{args: [id]} = context do
    ctx = Acp.serve_registry(context)
    base = Acp.acme_agent(ctx, id: id)
    dist = Map.put(base["distribution"], "npx", %{"package" => "@acme/agent@2.0.0"})
    Acp.publish(ctx, [%{base | "distribution" => dist}])
  end

  step "the registry publishes {string} as npx and uvx", %{args: [id]} = context do
    ctx = Acp.serve_registry(context)

    Acp.publish(ctx, [
      agent(ctx, id, "Acme", %{
        "npx" => %{"package" => "@acme/agent@2.0.0"},
        "uvx" => %{"package" => "acme==2.0.0"}
      })
    ])
  end

  step "the registry publishes {string} as uvx only", %{args: [id]} = context do
    ctx = Acp.serve_registry(context)
    Acp.publish(ctx, [agent(ctx, id, "Acme", %{"uvx" => %{"package" => "acme==2.0.0"}})])
  end

  step "the registry publishes {string} as a binary only", %{args: [id]} = context do
    ctx = Acp.serve_registry(context)
    Acp.publish(ctx, [Acp.acme_agent(ctx, id: id)])
  end

  step "the instance prefers automatic", context do
    Map.put(context, :dist_pref, "auto")
  end

  step "the instance prefers npx", context do
    Map.put(context, :dist_pref, "npx")
  end

  step "{string} is installed from the binary", %{args: [_]} = context do
    assert {:ok, %{"prepared" => true}} = context.reply
    assert File.regular?(installed(context))
    assert manager_calls(context, "npm") == []
    context
  end

  step "{string} runs through npx", %{args: [id]} = context do
    assert {:ok, %{"prepared" => true}} = context.reply
    assert {:ok, [exe | _], _env} = HalC2.Acp.Catalog.command(%{"agentId" => id})
    assert exe =~ "/npm/bin/"
    context
  end

  step "{string} runs through uvx", %{args: [id]} = context do
    assert {:ok, %{"prepared" => true}} = context.reply
    assert {:ok, [exe | _], _env} = HalC2.Acp.Catalog.command(%{"agentId" => id})
    assert exe =~ "/python/bin/"
    context
  end

  step "{string} is refused for having no npx distribution for this machine",
       %{args: [_]} = context do
    assert %{"reason" => "unsupported_platform"} = operation_error(context.reply)
    context
  end

  step "the registry agent {string} runs through npx as {string}",
       %{args: [id, package]} = context do
    ctx = Acp.serve_registry(context)
    Acp.publish(ctx, [agent(ctx, id, "Acme", npx(package))])
  end

  step "npm exits with code 1 and prints {string} while the MC prepares {string}",
       %{args: [output, id]} = context do
    context
    |> manager_control("npm-control.json", %{"exit" => 1, "output" => output})
    |> prepare_agent(id)
  end

  step "npm cannot be started while the MC prepares {string}", %{args: [id]} = context do
    ctx = fake_managers(context)
    npm = Path.join(ctx.fake_managers, "npm")
    File.write!(npm, "#!/nonexistent/interpreter\necho never\n")
    File.chmod!(npm, 0o755)
    prepare_agent(ctx, id)
  end

  step "npm installs the package but exposes no usable command while the MC prepares {string}",
       %{args: [id]} = context do
    context |> manager_control("npm-control.json", %{"bin" => %{}}) |> prepare_agent(id)
  end

  step "preparing {string} fails with {string}", %{args: [_id, message]} = context do
    error = operation_error(context.reply)
    # The scenario names npm's usual path; the MC names the one on its path.
    npm = System.find_executable("npm")
    assert String.replace(error["message"], npm, "/usr/bin/npm") == message
    context
  end

  defp npm_bins(ctx, bins) do
    ctx = Acp.serve_registry(ctx)
    Acp.publish(ctx, [agent(ctx, "acme", "Acme", npx("@acme/acme-acp@1.2.0"))])
    ctx = manager_control(ctx, "npm-control.json", %{"bin" => bins})
    Map.put(ctx, :pkg_agent, "acme")
  end

  step "the npm package {string} of the registry agent {string} publishes one command {string}",
       %{args: [_, _, command]} = context do
    npm_bins(context, %{command => "index.js"})
  end

  step "the npm package {string} of the registry agent {string} publishes the commands {string} and {string}",
       %{args: [_, _, first, second]} = context do
    npm_bins(context, %{first => "#{first}.js", second => "#{second}.js"})
  end

  step "the npm package {string} of the registry agent {string} publishes two other names that both lead to the same file",
       %{args: [_, _]} = context do
    context
    |> npm_bins(%{"beta" => "same.js", "alpha" => "same.js"})
    |> Map.put(:expected_command, "alpha")
  end

  step "the npm package {string} of the registry agent {string} publishes two other names that lead to different files",
       %{args: [_, _]} = context do
    npm_bins(context, %{"beta" => "beta.js", "alpha" => "alpha.js"})
  end

  defp assert_command_runs(context, command) do
    assert {:ok, %{"prepared" => true}} = context.reply
    Acp.add_registry_instance(context.pkg_agent, context.pkg_agent)
    ctx = Acp.launch(context, "Pkg", context.pkg_agent, "hello")
    ctx = Map.put(ctx, :thread, "Pkg")
    Acp.await_runs(thread(ctx), 1)
    assert Acp.assistant_text(thread(ctx)) =~ "Hello from acme"
    launch = List.first(Acp.session_launches(ctx, "acme"))
    assert Path.basename(launch["argv0"]) == command
    ctx
  end

  step "{string} is the command that runs the agent", %{args: [command]} = context do
    assert_command_runs(context, command)
  end

  step "the first of them by name runs the agent", context do
    assert_command_runs(context, context.expected_command)
  end

  step "preparing fails because no command can be told apart", context do
    assert %{"message" => message} = operation_error(context.reply)

    assert message ==
             "ACP Registry installed @acme/acme-acp@1.2.0, but could not resolve its global command."

    context
  end

  step "the uv tool {string} of the registry agent {string} exposes the command {string}",
       %{args: [tool, id, command]} = context do
    ctx = Acp.serve_registry(context)
    Acp.publish(ctx, [agent(ctx, id, "Acme", %{"uvx" => %{"package" => "#{tool}==1.2.0"}})])
    ctx = manager_control(ctx, "uv-control.json", %{"commands" => [command]})
    # The fake agent logs under the name its wrapper was made for.
    Map.merge(ctx, %{pkg_agent: id})
  end

  step "the registry installed {string} with uv and PATH offers an unrelated {string}",
       %{args: [tool, namesake]} = context do
    ctx = Acp.serve_registry(context)

    Acp.publish(ctx, [
      agent(ctx, namesake, "Fast", %{"uvx" => %{"package" => "#{tool}==1.2.0"}})
    ])

    ctx = manager_control(ctx, "uv-control.json", %{"commands" => [tool]})
    ran = Path.join(ctx.fake_managers, "namesake.ran")
    script = Path.join(ctx.fake_managers, namesake)
    File.write!(script, "#!/bin/sh\necho ran > #{sh(ran)}\nexit 1\n")
    File.chmod!(script, 0o755)
    assert System.find_executable(namesake) == script

    ctx = prepare_agent(ctx, namesake)
    assert {:ok, %{"prepared" => true}} = ctx.reply
    Map.merge(ctx, %{pkg_agent: namesake, namesake_ran: ran})
  end

  step "the user starts the registry agent {string}", %{args: [id]} = context do
    Acp.add_registry_instance(id, id)
    context |> Acp.launch("Pkg", id, "hello") |> Map.put(:thread, "Pkg")
  end

  step "the MC runs the managed {string}", %{args: [command]} = context do
    assert [%{"status" => "completed"}] = Acp.await_runs(thread(context), 1)
    assert [_ | _] = launches = Acp.launches(context, "acme")

    for %{"argv0" => exe} <- launches do
      assert Path.basename(exe) == command
      assert String.starts_with?(exe, tools(context, context.pkg_agent) <> "/")
    end

    refute File.exists?(context.namesake_ran)
    context
  end

  step "the package of {string} was installed at the registry's version",
       %{args: [id]} = context do
    ctx = Acp.serve_registry(context)
    Acp.publish(ctx, [agent(ctx, id, "Acme", npx("@acme/agent@2.0.0"))])
    ctx = ctx |> fake_managers() |> prepare_agent(id)
    assert {:ok, %{"prepared" => true}} = ctx.reply
    Map.put(ctx, :npm_before, length(manager_calls(ctx, "npm")))
  end

  step "its command was since deleted", context do
    [exe] = Path.wildcard(Path.join([tools(context), "**", "npm", "bin", "*"]))
    File.rm!(exe)
    context
  end

  step "its package was replaced by another version", context do
    [manifest] =
      Path.wildcard(
        Path.join([tools(context), "**", "npm", "lib", "node_modules", "**", "package.json"])
      )

    manifest
    |> File.read!()
    |> JSON.decode!()
    |> Map.put("version", "0.0.1")
    |> JSON.encode!()
    |> then(&File.write!(manifest, &1))

    context
  end

  step "the package is installed again at the registry's exact version", context do
    assert {:ok, %{"prepared" => true}} = context.reply
    calls = manager_calls(context, "npm")
    assert length(calls) == context.npm_before + 1
    assert List.last(calls)["args"] == ["install", "--global", "@acme/agent@2.0.0"]
    context
  end

  step "npm on the MC is set to install global packages into a folder the MC may not write",
       context do
    previous = System.get_env("npm_config_prefix")
    System.put_env("npm_config_prefix", "/usr/lib/node_modules")

    ExUnit.Callbacks.on_exit(fn ->
      if previous,
        do: System.put_env("npm_config_prefix", previous),
        else: System.delete_env("npm_config_prefix")
    end)

    context
  end

  step "the MC prepares the npx agent {string}", %{args: [id]} = context do
    ctx = Acp.serve_registry(context)
    Acp.publish(ctx, [agent(ctx, id, "Acme", npx("@acme/agent@2.0.0"))])
    prepare_agent(ctx, id)
  end

  step "{string} is installed under the MC's tools folder all the same", %{args: [_]} = context do
    assert {:ok, %{"prepared" => true}} = context.reply
    [call] = manager_calls(context, "npm")
    assert String.starts_with?(call["prefix"], tools(context))
    assert File.regular?(Path.join([tools(context), "2.0.0", "npm", "bin", "agent"]))
    context
  end

  defp rogue_command(ctx, name) do
    dir = Path.join(ctx.mc.home, "rogue-bin")
    File.mkdir_p!(dir)
    marker = Path.join(ctx.mc.home, "rogue-ran")
    path = Path.join(dir, name)
    File.write!(path, "#!/bin/sh\ntouch #{sh(marker)}\nexit 1\n")
    File.chmod!(path, 0o755)
    System.put_env("PATH", dir <> ":" <> (System.get_env("PATH") || ""))
    Map.merge(ctx, %{rogue: path, rogue_marker: marker})
  end

  step "a command named like the binary of {string} is on the MC's path",
       %{args: [id]} = context do
    context |> Acp.publish() |> rogue_command(id)
  end

  step "the registry's binary is downloaded and used", context do
    assert {:ok, %{"prepared" => true}} = context.reply
    assert File.regular?(installed(context))
    assert {:ok, [exe | _], _env} = HalC2.Acp.Catalog.command(%{"agentId" => "acme"})
    assert exe == installed(context)
    refute File.exists?(context.rogue_marker)
    context
  end

  step "only an executable override makes the MC run a local copy", context do
    assert {:ok, [exe | _], _env} =
             HalC2.Acp.Catalog.command(%{"agentId" => "acme", "commandPath" => context.rogue})

    assert exe == context.rogue
    context
  end

  step "the instance of {string} has the executable override {string}",
       %{args: [id, override]} = context do
    ctx = Acp.publish(context)

    Acp.add_registry_instance(id, id, %{
      "config" => %{"agentId" => id, "commandPath" => override}
    })

    Map.put(ctx, :auth_instance, id)
  end

  step "{string} is not on the instance's path", %{args: [name]} = context do
    assert System.find_executable(name) == nil
    context
  end

  step "{string} was installed as a binary and {string} through npx",
       %{args: [binary_id, package_id]} = context do
    ctx = Acp.serve_registry(context)

    Acp.publish(ctx, [
      Acp.acme_agent(ctx, id: binary_id),
      agent(ctx, package_id, "Beta", npx("@acme/beta@1.0.0"))
    ])

    ctx = prepare_agent(ctx, binary_id)
    assert {:ok, %{"prepared" => true}} = ctx.reply
    ctx = prepare_agent(ctx, package_id)
    assert {:ok, %{"prepared" => true}} = ctx.reply
    ctx
  end

  step "the MC uninstalls both", context do
    ctx =
      Enum.reduce(["acme", "beta"], ops(context), fn id, ctx ->
        {reply, ctx} =
          World.call(ctx, "server.uninstallAcpRegistryManagedBinary", %{"agentId" => id}, "ops")

        assert {:ok, _} = reply
        ctx
      end)

    ctx
  end

  step "the downloaded files of {string} are removed", %{args: [id]} = context do
    assert Path.wildcard(Path.join([tools(context, id), "**", "bin", id])) == []
    context
  end

  step "the package of {string} is kept", %{args: [id]} = context do
    assert Path.wildcard(Path.join([tools(context, id), "**", "npm", "bin", "*"])) != []
    context
  end

  step "an instance of {string} exists and the MC holds no cached copy of the registry",
       %{args: [id]} = context do
    ctx = Acp.publish(context)
    Acp.add_registry_instance(id, id)
    refute File.exists?(HalC2.Acp.Catalog.cache_path())
    ctx
  end

  step "the registry is fetched before {string} is started", %{args: [id]} = context do
    assert Acp.assistant_text(thread(context)) =~ "Hello from acme"
    requests = Acp.registry_requests(context)
    fetched_at = Enum.find_index(requests, &(&1 == "registry.json"))
    downloaded_at = Enum.find_index(requests, &(&1 == "#{id}.tar.gz"))
    assert fetched_at != nil and downloaded_at != nil and fetched_at < downloaded_at
    context
  end

  step "the registry agent {string} runs through npx and another {string} command is on the MC's path",
       %{args: [id, _]} = context do
    ctx = Acp.serve_registry(context)
    Acp.publish(ctx, [agent(ctx, id, "Acme", npx("acme@2.0.0"))])
    ctx = Acp.control(ctx, "acme", %{"logEnv" => ["PATH"]})
    ctx = fake_managers(ctx)
    ctx = rogue_command(ctx, "acme")
    Acp.add_registry_instance(id, id)
    ctx
  end

  step "the command the MC installed is the one that runs", context do
    assert Acp.assistant_text(thread(context)) =~ "Hello from acme"
    launch = List.first(Acp.session_launches(context, "acme"))
    assert launch["argv0"] =~ "/npm/bin/acme"
    refute File.exists?(context.rogue_marker)
    Map.put(context, :launch, launch)
  end

  step "the folder it was installed into comes first on the agent's path", context do
    launch = context.launch
    assert hd(String.split(launch["env"]["PATH"], ":")) == Path.dirname(launch["argv0"])
    context
  end

  # --- URL sign-in outside a sign-in flow ----------------------------------------

  defp ask_url(context, prompt, response_id) do
    ctx = context |> acme() |> watch_providers() |> run_on_acme(prompt)
    Acp.await_runs(thread(ctx), 1)
    Map.put(ctx, :url_response, response_id)
  end

  step "{string} asks the user to open a sign-in address that is not http or https",
       %{args: [_]} = context do
    ask_url(context, "open bad url", "url-bad")
  end

  step "{string} asks the user to open a sign-in address with an empty request id",
       %{args: [_]} = context do
    ask_url(context, "open anonymous url", "url-anon")
  end

  step "the request is declined without being shown to the user", context do
    # A later turn makes the agent read the decline before it answers again.
    Acp.follow_up(context, context.thread, "hello again")
    Acp.await_runs(thread(context), 2)

    assert Enum.any?(
             Acp.log(context, "acme"),
             &(&1["id"] == context.url_response and &1["result"] == %{"action" => "decline"})
           )

    assert HalC2.Acp.UrlAuth.action("acme") == nil
    context
  end

  step "ten minutes pass", context do
    action = HalC2.Acp.UrlAuth.action("acme")
    {:ok, created, _} = DateTime.from_iso8601(action["createdAt"])
    {:ok, expires, _} = DateTime.from_iso8601(action["expiresAt"])
    assert DateTime.diff(expires, created, :second) == 600
    send(Process.whereis(HalC2.Acp.UrlAuth), {:expire, "acme", action["elicitationId"]})
    Map.put(context, :expired_id, action["elicitationId"])
  end

  step "the request is declined and cleared on every client", context do
    {entry, ctx} = await_acme(context, &(get_in(&1, ["auth", "action"]) == nil))
    refute entry["auth"]["action"]
    # A later turn makes the agent read the decline before it answers again.
    Acp.follow_up(ctx, ctx.thread, "hello again")
    Acp.await_runs(thread(ctx), 2)

    assert Enum.any?(
             Acp.log(ctx, "acme"),
             &(&1["id"] == "url-one" and &1["result"] == %{"action" => "decline"})
           )

    ctx
  end

  step "accepting it afterwards is refused", context do
    {reply, ctx} =
      World.call!(context, "server.acceptAcpRegistryUrlAuth", %{
        "instanceId" => "acme",
        "elicitationId" => context.expired_id
      })

    assert reply == %{"accepted" => false}
    ctx
  end

  step "{string} asks the user to open a sign-in address with a message longer than 1,024 characters",
       %{args: [_]} = context do
    ctx = context |> acme() |> watch_providers() |> run_on_acme("open long url")
    Acp.await_runs(thread(ctx), 1)
    {entry, ctx} = await_acme(ctx, &(get_in(&1, ["auth", "action"]) != nil))
    Map.put(ctx, :url_action, entry["auth"]["action"])
  end

  step "the clients are offered the address with the first 1,024 characters of the message",
       context do
    assert context.url_action["url"] == "https://acme.test/long"
    assert context.url_action["message"] == String.duplicate("m", 1024)
    context
  end

  step "a request id longer than 256 characters is cut to 256", context do
    assert context.url_action["elicitationId"] == String.duplicate("x", 256)
    context
  end

  # --- how an agent ends -----------------------------------------------------------------

  defp session_error(ctx) do
    ctx
    |> thread()
    |> Acp.stream()
    |> HalC2.StreamState.list("provider-session")
    |> Enum.map(& &1["lastError"])
    |> Enum.reject(&is_nil/1)
    |> List.last()
  end

  defp logged_event(ctx, event) do
    Acp.await_log(ctx, "acme", fn log -> Enum.find(log, &(&1["event"] == event)) end)
  end

  step "the MC is waiting on {string} for an answer", %{args: [_]} = context do
    ctx = context |> acme() |> run_on_acme("close output")
    Acp.await_request(ctx, "acme", "session/prompt")
    ctx
  end

  step "{string} closes its output and keeps running", %{args: [_]} = context do
    # The fake sleeps on after closing it, deaf to its input, until it is signalled.
    closed = logged_event(context, "closed")
    Map.put(context, :closed_at, closed["at"])
  end

  step "within a quarter of a second the request fails saying the agent's input ended",
       context do
    assert [%{"status" => "failed", "completedAt" => at}] = Acp.await_runs(thread(context), 1)
    {:ok, at, _} = DateTime.from_iso8601(at)
    waited = DateTime.to_unix(at, :microsecond) / 1_000_000 - context.closed_at
    assert waited < 0.25, "the request failed #{waited}s after the agent closed its output"
    assert session_error(context) == "ACP input stream ended."
    context
  end

  step "the next message to {string} starts it afresh instead of waiting on the closed one",
       %{args: [_]} = context do
    Acp.follow_up(context, context.thread, "hello")
    assert [_, %{"status" => "completed"}] = Acp.await_runs(thread(context), 2)
    assert length(Acp.session_launches(context, "acme")) == 2
    context
  end

  step "the agent process exits with an error", context do
    # 5,000 characters, the first line beyond the last 4,096.
    lines = for n <- 1..250, do: "acme error line #{String.pad_leading("#{n}", 4, "0")}"
    text = Enum.join(lines, "\n")
    File.write!(Path.join(Acp.dir(context), "acme.stderr"), text)
    [%{"pid" => pid} | _] = Acp.session_launches(context, "acme")
    {_, 0} = System.cmd("kill", ["-USR1", "#{pid}"])
    Map.put(context, :stderr, text)
  end

  step "the turn fails naming the exit code and the end of what the agent wrote to its error output, 4,096 characters in all",
       context do
    assert [%{"status" => "failed"}] = Acp.await_runs(thread(context), 1)
    message = session_error(context)
    exit = "ACP process exited with code 3\n"
    assert String.length(message) == 4_096

    tail =
      String.slice(
        context.stderr,
        String.length(context.stderr) - 4_096 + String.length(exit),
        4_096
      )

    assert message == exit <> tail
    context
  end

  step "requests still waiting on the agent fail instead of hanging", context do
    state = Acp.stream(thread(context))
    refute Enum.any?(HalC2.StreamState.list(state, "run"), &(&1["status"] == "running"))

    refute Enum.any?(
             HalC2.StreamState.list(state, "provider-session"),
             &(&1["status"] == "running")
           )

    context
  end

  # The fake writes `text` to its error output and exits with code 1 on its turn.
  defp crash_with(ctx, text) do
    ctx = ctx |> World.capture_log() |> acme(%{"stderr" => text, "exitCode" => 1})
    ctx = run_on_acme(ctx, "crash")
    assert [%{"status" => "failed"}] = Acp.await_runs(thread(ctx), 1)
    Map.put(ctx, :stderr, text)
  end

  defp home, do: System.get_env("HOME") || System.user_home()

  step "the error output of {string} contains a path under the user's home directory",
       %{args: [_]} = context do
    crash_with(context, "cannot read #{home()}/work/acme/config.toml: permission denied")
  end

  step "the error output of {string} contains a HAL-C2 pairing link", %{args: [_]} = context do
    crash_with(context, "pair with https://mc.example:3773/pair#token=pairsecret123 to go on")
  end

  step "the error output of {string} contains a bearer or basic authorization value",
       %{args: [_]} = context do
    crash_with(
      context,
      "request failed: Authorization: Bearer bearersecret.123\nAuthorization: Basic YmFzaWNzZWNyZXQ="
    )
  end

  step "the error output of {string} contains an API key header or a token that looks like a provider key",
       %{args: [_]} = context do
    crash_with(
      context,
      "x-api-key: headersecret42\ntokens ghp_ghsecret42 and sk-abcdefgh12345 and xoxb-slack-secret"
    )
  end

  step "the error output of {string} contains {string}", %{args: [_, key]} = context do
    crash_with(context, "upstream refused the key #{key}: 401")
  end

  step "the failure shows the path starting at {string}", %{args: ["~"]} = context do
    message = session_error(context)
    assert message =~ "cannot read ~/work/acme/config.toml"
    refute message =~ home()
    context
  end

  step "the failure shows {string} in place of the link", %{args: [shown]} = context do
    message = session_error(context)
    assert message =~ shown
    refute message =~ "pairsecret123"
    context
  end

  step "the failure shows {string} in place of the value", %{args: [shown]} = context do
    message = session_error(context)
    assert message =~ shown

    for secret <-
          ~w(bearersecret YmFzaWNzZWNyZXQ headersecret42 ghsecret42 abcdefgh12345 slack-secret),
        do: refute(message =~ secret)

    context
  end

  step "the failure and the MC's log show {string} in place of the whole key",
       %{args: [shown]} = context do
    [_, key] = Regex.run(~r/the key (\S+):/, context.stderr)
    [_, after_underscore] = String.split(key, "_", parts: 2)

    for text <- [session_error(context), World.logged(context)] do
      assert text =~ "the key #{shown}: 401"
      refute text =~ after_underscore
    end

    context
  end

  # Keys all along the line, so wherever the output is cut, the cut falls in one. Their
  # bodies are the only place these capitals are in, so one letter of them is a part.
  step "{string} fails after writing a long line full of provider keys to its error output",
       %{args: [_]} = context do
    keys = List.duplicate("sk-ant-api03-" <> String.duplicate("QXZ", 80), 60)
    crash_with(context, Enum.join(keys, " ") <> " the upstream refused them all")
  end

  step "neither the failure nor the MC's log shows any part of a key", context do
    logged = context |> World.logged() |> String.split("\n") |> Enum.filter(&(&1 =~ "refused"))
    assert logged != []

    for text <- [session_error(context) | logged] do
      assert text =~ "[redacted]"
      refute text =~ ~r/[QXZ]/, text
    end

    context
  end

  step "the failure still ends with the last words {string} wrote", %{args: [_]} = context do
    assert String.ends_with?(session_error(context), "[redacted] the upstream refused them all")
    context
  end

  # --- one instance's sign-in --------------------------------------------------------

  # The second instance runs its own fake ("acme-two"), with its own sign-in on disk.
  step "two instances of {string}", %{args: ["acme"]} = context do
    ctx = signed_out_acme(context, [@browser])
    Acp.run_as(ctx, "acme-two", "acme-two")
    Acp.control(ctx, "acme-two", %{"auth" => "file", "methods" => [@browser]})
    Acp.add_registry_instance("acme-two", "acme")
    assert Acp.check("acme-two")["auth"]["status"] == "unauthenticated"
    ctx
  end

  step "the user signs in to the first from HAL-C2", context do
    ctx = start_sign_in(context, "acme-login")
    {state, ctx} = await_phase(ctx, "waiting")
    ctx = respond(ctx, state["interaction"], %{"type" => "browser", "action" => "accept"})
    {_, ctx} = await_phase(ctx, "succeeded")
    assert Acp.check("acme")["auth"]["status"] == "authenticated"
    ctx
  end

  step "the second is not shown as signed in", context do
    # The two share a login, so the first's sign-in has the second's agent read again. The
    # providers pushed as that read ends say what it found.
    status = &HalC2.Test.FakeAcp.find(&1, "acme-two")["auth"]["status"]
    {providers, ctx} = HalC2.Test.FakeAcp.await_providers(context, &(status.(&1) != "unknown"))
    assert status.(providers) == "unauthenticated"
    assert Acp.provider("acme-two")["auth"]["status"] == "unauthenticated"
    ctx
  end

  @secret_key "sk-acme-0123456789-secret"

  step "an instance of {string} with a secret environment variable",
       %{args: ["acme"]} = context do
    ctx = acme(context, %{"auth" => "env:ACME_API_KEY", "methods" => [@api_key]})

    Acp.write_settings(ctx, fn settings ->
      put_in(settings, ["providerInstances", "acme", "environment"], [
        %{"name" => "ACME_API_KEY", "value" => @secret_key, "sensitive" => true}
      ])
    end)
  end

  step "the user signs in to it from HAL-C2", context do
    ctx = start_sign_in(context, "acme-key")
    {_, ctx} = await_phase(ctx, "succeeded")
    assert %{"env" => %{"ACME_API_KEY" => @secret_key}} = List.last(Acp.launches(ctx, "acme"))
    ctx
  end

  # The MC's record of the sign-in is among the files read here (`HalC2.Acp.SignIn`).
  # Only the secret store holds the value, where the instance's settings put it (the
  # fake agents' own files are theirs, not the MC's).
  step "what the MC keeps on disk about the sign-in does not contain the variable's value",
       context do
    assert Acp.check("acme")["auth"]["status"] == "authenticated"
    secrets = Path.join(HalC2.Paths.data_dir(), "secrets")
    records = Path.join([HalC2.Paths.data_dir(), "provider-auth", "acp-sign-in-*"])
    assert [record] = Path.wildcard(records)

    # Nor a plain digest of it, which a short value could be guessed back from.
    for algorithm <- [:md5, :sha, :sha256, :sha512],
        digest = :crypto.hash(algorithm, @secret_key),
        encoded <- [Base.encode16(digest, case: :lower), Base.encode64(digest, padding: false)],
        do: refute(File.read!(record) =~ encoded)

    holding =
      for path <- Path.wildcard(Path.join(context.mc.home, "**"), match_dot: true),
          File.regular?(path),
          not String.starts_with?(path, secrets <> "/"),
          not String.starts_with?(path, Acp.dir(context) <> "/"),
          File.read!(path) =~ @secret_key,
          do: Path.relative_to(path, context.mc.home)

    assert holding == []
    context
  end

  # --- models the account is not offered -----------------------------------------------

  defp session_error_of(thread_id) do
    thread_id
    |> Acp.stream()
    |> HalC2.StreamState.list("provider-session")
    |> Enum.map(& &1["lastError"])
    |> Enum.reject(&is_nil/1)
    |> List.last()
  end

  # The user's own prompts to "acme", without title generation's.
  defp user_prompts(ctx), do: user_prompts_of(ctx, "acme")

  defp add_custom_model(ctx, slug) do
    Acp.write_settings(
      ctx,
      &update_in(&1, ["providerInstances", "acme"], fn instance ->
        config = instance["config"] || %{}
        Map.put(instance, "config", Map.put(config, "customModels", [slug]))
      end),
      "ops"
    )
  end

  defp refused?(thread_id, model) do
    assert [%{"status" => "failed"}] = Acp.await_runs(thread_id, 1)
    assert session_error_of(thread_id) =~ "the model #{model} is not available to this account"
    true
  end

  step "the thread is set to the model {string}", %{args: [model]} = context do
    Map.put(context, :pending_launch, %{instance: "acme", fields: %{"model" => model}})
  end

  step "{string} offers only {string} to the signed-in account",
       %{args: [_, model]} = context do
    acme(context, %{"models" => [[model, "Lite"]]})
  end

  step "the turn does not start and the thread says {string} is not available",
       %{args: [model]} = context do
    assert refused?(thread(context), model)
    assert user_prompts(context) == []

    refute Enum.any?(
             Acp.requests(context, "acme", "session/set_config_option"),
             &(&1["params"]["value"] == model)
           )

    context
  end

  step "a thread on the agent's default model still runs on whatever the agent picks",
       context do
    ctx = Acp.launch(context, "Default", "acme", "which model")
    assert [%{"status" => "completed"}] = Acp.await_runs(ctx.threads["Default"], 1)
    assert Acp.assistant_text(ctx.threads["Default"]) =~ "model: acme-lite"
    ctx
  end

  step "{string} does not advertise the model {string}", %{args: [_, model]} = context do
    ctx = acme(context)
    refute Enum.any?(Acp.check("acme")["models"], &(&1["slug"] == model))
    ctx
  end

  step "the user added {string} as a custom model", %{args: [slug]} = context do
    ctx = if context[:auth_instance], do: context, else: acme(context)
    add_custom_model(ctx, slug)
  end

  step "the user sends a message with {string}", %{args: [model]} = context do
    run_on_acme(context, "which model", model: model)
  end

  step "the session opens and {string} is asked to use {string}",
       %{args: [_, model]} = context do
    assert [%{"status" => "completed"}] = Acp.await_runs(thread(context), 1)
    assert Acp.assistant_text(thread(context)) =~ "model: #{model}"

    assert %{"params" => %{"configId" => "model", "value" => ^model}} =
             List.last(Acp.requests(context, "acme", "session/set_config_option"))

    context
  end

  step "a model id that is neither advertised nor added is still refused", context do
    ctx = Acp.launch(context, "Other", "acme", "hello", model: "acme-free/other")
    assert refused?(ctx.threads["Other"], "acme-free/other")
    ctx
  end

  # --- Copilot ------------------------------------------------------------------------

  # The registry instance "copilot" (GitHub Copilot CLI), run as the fake agent "copilot".
  defp copilot(ctx, control \\ %{}) do
    ctx = ctx |> ops() |> Acp.serve_registry()
    ctx = Acp.publish(ctx, [Acp.acme_agent(ctx), Acp.acme_agent(ctx, id: "github-copilot-cli")])
    Acp.run_as(ctx, "copilot", "copilot")
    Acp.control(ctx, "copilot", control)
    Acp.add_registry_instance("copilot", "github-copilot-cli")
    ctx
  end

  # The id of the thread's running run, once one runs.
  defp running?(thread_id) do
    Acp.await_stream(thread_id, fn state ->
      Enum.find_value(
        HalC2.StreamState.list(state, "run"),
        &(&1["status"] == "running" && &1["id"])
      )
    end)
  end

  defp user_prompts_of(ctx, name) do
    for %{"params" => %{"prompt" => prompt}} <- Acp.requests(ctx, name, "session/prompt"),
        not Enum.any?(prompt, &((&1["text"] || "") =~ "Return a JSON object")),
        do: prompt
  end

  step "Copilot CLI runs over ACP and a Copilot background agent is still working in the thread",
       context do
    ctx = context |> copilot() |> Acp.launch("Copilot", "copilot", "start a background agent")
    ctx = Map.merge(ctx, %{thread: "Copilot", send_message: &send_auto/2})
    running?(thread(ctx))

    Acp.await_request(ctx, "copilot", "session/prompt")

    ctx
  end

  # Copilot says it is idle once its reply is done and answers the prompt only when the
  # shell exits: SIGUSR2 plays the first, then the second (the fake's `background_done`).
  step "Copilot CLI runs over ACP and launches an asynchronous background shell during a turn",
       context do
    ctx = context |> copilot() |> Acp.launch("Copilot", "copilot", "start an async shell")
    ctx = Map.put(ctx, :thread, "Copilot")

    Acp.await_stream(thread(ctx), fn state ->
      Enum.any?(HalC2.StreamState.list(state, "turn-item"), &(&1["input"] == "npm run dev"))
    end)

    ctx
  end

  step "Copilot finishes its assistant reply and signals idle while the background shell is still alive",
       context do
    copilot_signal(context)
  end

  step "the turn settles as finished without waiting for the async shell to exit", context do
    assert [%{"status" => "completed"}] = Acp.await_runs(thread(context), 1)
    assert Acp.assistant_text(thread(context)) =~ "the shell runs on"
    # Neither the shell nor Copilot was stopped to get there.
    refute Enum.any?(Acp.log(context, "copilot"), &(&1["event"] == "shell exited"))
    assert Acp.requests(context, "copilot", "session/cancel") == []

    # The shell's end, and the prompt's answer with it, touch no later turn.
    copilot_signal(context)
    Acp.follow_up(context, context.thread, "hello")

    assert [%{"status" => "completed"}, %{"status" => "completed"}] =
             Acp.await_runs(thread(context), 2)

    assert Enum.any?(Acp.log(context, "copilot"), &(&1["event"] == "shell exited"))
    assert [_] = Acp.session_launches(context, "copilot")
    context
  end

  defp copilot_signal(context) do
    [%{"pid" => pid}] = Acp.session_launches(context, "copilot")
    {_, 0} = System.cmd("kill", ["-USR2", "#{pid}"])
    context
  end

  # As the composer sends it: the MC picks how the message goes. The shared step
  # "the user sends {string}" calls this through `context.send_message`.
  defp send_auto(context, text) do
    message = "msg-#{System.unique_integer([:positive])}"

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => thread(context),
        "messageId" => message,
        "text" => text,
        "attachments" => [],
        "deliveryIntent" => "auto",
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    Map.put(context, :followup, text)
  end

  step "the message waits in the thread's queue and the background agent keeps running",
       context do
    Acp.await_stream(thread(context), fn state ->
      Enum.any?(HalC2.StreamState.list(state, "run"), &(&1["status"] == "queued"))
    end)

    assert Acp.requests(context, "copilot", "session/cancel") == []
    assert length(Acp.session_launches(context, "copilot")) == 1
    assert [_] = user_prompts_of(context, "copilot")
    context
  end

  step "the message is sent once Copilot's current prompt finishes", context do
    [%{"pid" => pid}] = Acp.session_launches(context, "copilot")
    {_, 0} = System.cmd("kill", ["-USR2", "#{pid}"])

    assert [%{"status" => "completed"}, %{"status" => "completed"}] =
             Acp.await_runs(thread(context), 2)

    assert [_, followup] = user_prompts_of(context, "copilot")
    assert Enum.any?(followup, &((&1["text"] || "") =~ context.followup))
    assert Acp.requests(context, "copilot", "session/cancel") == []
    context
  end

  step "Stop still stops the turn, while a restart from an agent's send is refused as not supported",
       context do
    Acp.follow_up(context, context.thread, "wait")
    active = running?(thread(context))

    assert {:error, refusal} =
             HalC2.Orchestration.dispatch(%{
               "type" => "message.dispatch",
               "commandId" => "cmd-#{System.unique_integer([:positive])}",
               "threadId" => thread(context),
               "messageId" => "msg-#{System.unique_integer([:positive])}",
               "text" => "start over",
               "attachments" => [],
               "dispatchMode" => %{"type" => "restart_active", "targetRunId" => active},
               "createdBy" => "agent",
               "creationSource" => "mcp"
             })

    assert refusal =~ "cannot redirect an active run"
    assert Acp.requests(context, "copilot", "session/cancel") == []

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => thread(context)
      })

    assert [_, _, %{"status" => status}] = Acp.await_runs(thread(context), 3)
    assert status in ["interrupted", "cancelled"]
    assert [_] = Acp.requests(context, "copilot", "session/cancel")
    context
  end

  # --- Stopping only what the agent started ---------------------------------------------

  # Started outside the session, in a session of its own and without the agent's mark,
  # it notes each signal it gets in `log`. No pid can be made to reuse another, so it
  # stands for the program that took the exited helper's pid: what spares it is that
  # the MC signals only the agent's own group and the processes carrying its mark.
  @unrelated ~S"""
  import signal, sys, time
  log = sys.argv[1]
  def note(n, _):
      open(log, "a").write("%d\n" % n)
  for s in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP, signal.SIGQUIT, signal.SIGUSR1, signal.SIGUSR2):
      signal.signal(s, note)
  open(log, "a").close()
  open(sys.argv[2], "w").write("ready\n")
  while True:
      time.sleep(1)
  """

  defp pgid(pid) do
    [_, rest] = String.split(File.read!("/proc/#{pid}/stat"), ") ", parts: 2)
    rest |> String.split(" ") |> Enum.at(2) |> String.to_integer()
  end

  defp end_session(context) do
    :ok = HalC2.Orchestration.release_session(thread(context))
    context
  end

  step "a helper of {string} exited and its process id was reused by an unrelated program",
       context do
    ctx = context |> acme() |> Acp.launch("Helper", "acme", "start a helper")
    ctx = Map.merge(ctx, %{thread: "Helper", end_session: &end_session/1})
    assert [%{"status" => "completed"}] = Acp.await_runs(thread(ctx), 1)
    [helper] = Enum.filter(Acp.log(ctx, "acme"), &(&1["event"] == "helper"))
    refute File.exists?("/proc/#{helper["pid"]}")

    script = Path.join(Acp.dir(ctx), "unrelated.py")
    log = Path.join(Acp.dir(ctx), "unrelated.signals")
    File.write!(script, @unrelated)

    ready = Path.join(Acp.dir(ctx), "unrelated.ready")
    File.rm(ready)

    # The fifo's read returns once the program's handlers are in place.
    {out, 0} =
      System.cmd("sh", [
        "-c",
        ~S(mkfifo "$2" && { setsid python3 "$0" "$1" "$2" </dev/null >/dev/null 2>&1 & echo $!; } && read _ < "$2"),
        script,
        log,
        ready
      ])

    unrelated = out |> String.trim() |> String.to_integer()
    on_exit_kill(unrelated)
    Map.merge(ctx, %{helper: helper, unrelated: unrelated, unrelated_log: log})
  end

  # The stop asks the agent to end and kills it after a second, so it is gone some time
  # after `release_session` returns. The kernel tells us when: a pidfd turns readable as
  # the process ends (a zombie, not yet reaped by the MC's port, counts as ended).
  @await_exit ~S"""
  import os, select, sys
  try:
      fd = os.pidfd_open(int(sys.argv[1]))
  except ProcessLookupError:
      sys.exit(0)
  sys.exit(0 if select.select([fd], [], [], 15)[0] else 1)
  """

  defp await_exit(pid) do
    assert {_, 0} = System.cmd("python3", ["-c", @await_exit, "#{pid}"], stderr_to_stdout: true)

    alive =
      File.exists?("/proc/#{pid}") and
        not String.contains?(File.read!("/proc/#{pid}/stat"), ") Z ")

    refute alive
  rescue
    File.Error -> :ok
  end

  defp on_exit_kill(pid) do
    ExUnit.Callbacks.on_exit(fn ->
      System.cmd("kill", ["-KILL", "#{pid}"], stderr_to_stdout: true)
    end)
  end

  step "the unrelated program is not signalled", context do
    [%{"pid" => agent}] = Acp.session_launches(context, "acme")
    await_exit(agent)
    assert File.exists?("/proc/#{context.unrelated}")
    assert File.read!(context.unrelated_log) == ""
    context
  end

  step "neither the MC's own processes nor the system's first process are ever signalled",
       context do
    # The stop signals the agent's group and the processes carrying its mark: a group
    # that were the MC's own, or 1, would take the MC or the whole machine with it.
    group = context.helper["pgid"]
    refute group in [1, pgid(System.pid()), String.to_integer(System.pid())]
    System.cmd("kill", ["-KILL", "#{context.unrelated}"])
    context
  end

  # The agent leaves a helper that ignores the stop's SIGTERM: with the agent gone, the
  # stop scans /proc for who is left of its group. The churn's processes come and go for
  # as long as that takes.
  step "an ACP thread is stopped on Linux while unrelated short-lived processes exit concurrently",
       context do
    ctx = context |> acme() |> run_on_acme("leave one behind")
    assert [%{"status" => "completed"}] = Acp.await_runs(thread(ctx), 1)
    [%{"pid" => agent}] = Acp.session_launches(ctx, "acme")
    [%{"pid" => helper}] = Enum.filter(Acp.log(ctx, "acme"), &(&1["event"] == "helper"))
    on_exit_kill(helper)

    churn =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :exit_status,
        args: ["-c", "echo up; i=0; while [ $i -lt 3000 ]; do /bin/true; i=$((i+1)); done"]
      ])

    assert_receive {^churn, {:data, _}}, 5_000
    :ok = HalC2.Orchestration.release_session(thread(ctx))
    Map.merge(ctx, %{stopped: [agent, helper], churn: churn})
  end

  step ~r{^the MC scans /proc to tear down the ACP process tree$}, context do
    Enum.each(context.stopped, &await_exit/1)
    churn = context.churn
    assert_receive {^churn, {:exit_status, 0}}, 20_000
    context
  end

  step ~r{^vanished /proc entries are skipped without ENOENT and a follow-up message in the session succeeds$},
       context do
    Acp.follow_up(context, context.thread, "hello")

    assert [%{"status" => "completed"}, %{"status" => "completed"}] =
             Acp.await_runs(thread(context), 2)

    # The stopped agent's successor resumed its session.
    assert [_, _] = Acp.session_launches(context, "acme")
    context
  end

  # --- what an agent reports --------------------------------------------------------------

  step "{string} reports more than 64 model providers", %{args: [_]} = context do
    providers =
      for i <- 1..70,
          do: %{
            "providerId" => "p#{i}",
            "supported" => ["openai"],
            "required" => false,
            "current" => %{"apiType" => "openai", "baseUrl" => "https://p#{i}.acme.test/v1"}
          }

    acme(context, %{"providers" => providers})
  end

  step "the user lists its model providers", context do
    ctx = session_settings(context, "lists its model providers")

    case ctx.reply do
      {:ok, %{"providers" => providers}} -> Map.put(ctx, :listed, providers)
      _ -> ctx
    end
  end

  # --- session settings ------------------------------------------------------------------

  # The session settings' requests of an agent: the RPC and the method it sends.
  @session_settings %{
    "lists the agent's sessions" => {"server.listAcpRegistrySessions", %{}},
    "deletes one of its sessions" => {"server.deleteAcpRegistrySession", %{"sessionId" => "s-1"}},
    "lists its model providers" => {"server.listAcpRegistryProviders", %{}},
    "changes a model provider" =>
      {"server.setAcpRegistryProvider",
       %{"providerId" => "openai", "apiType" => "openai", "baseUrl" => "https://p.acme.test/v1"}},
    "disables a model provider" =>
      {"server.disableAcpRegistryProvider", %{"providerId" => "openai"}},
    "signs out from session settings" => {"server.logoutAcpRegistry", %{}}
  }

  @session_methods %{
    "lists the agent's sessions" => "session/list",
    "deletes one of its sessions" => "session/delete",
    "lists its model providers" => "providers/list",
    "changes a model provider" => "providers/set",
    "disables a model provider" => "providers/disable",
    "signs out from session settings" => "logout"
  }

  # Read by the shared "the user is told {string}".
  defp session_settings(context, action) do
    {rpc, input} = Map.fetch!(@session_settings, action)
    ctx = if Map.has_key?(context, :auth_instance), do: context, else: acme(context)
    input = Map.put(input, "instanceId", "acme")

    input =
      if rpc == "server.logoutAcpRegistry",
        do: input,
        else: Map.put(input, "projectId", World.project(ctx).id)

    {reply, ctx} = World.call(ops(ctx), rpc, input, "ops")
    Map.put(ctx, :reply, reply)
  end

  step ~r/^the user (?<action>lists the agent's sessions|deletes one of its sessions|lists its model providers|changes a model provider|disables a model provider|signs out from session settings) and "acme" (?<how>does not answer within 60 seconds|answers with an error)$/,
       %{args: [action, how]} = context do
    method = Map.fetch!(@session_methods, action)

    control =
      if how =~ "answers", do: %{"fail" => [method]}, else: %{"silent" => [method]}

    World.put_app_env(:acp_session_timeout_ms, 300)
    ctx = context |> acme(control) |> session_settings(action)
    # The agent was asked, and gave up on.
    assert [_] = Acp.requests(ctx, "acme", method)
    ctx
  end

  step ~r/^the user (?<action>lists the agent's sessions|deletes one of its sessions|lists its model providers|changes a model provider|disables a model provider|signs out from session settings) and "acme" dies printing a key$/,
       %{args: [action]} = context do
    method = Map.fetch!(@session_methods, action)
    said = "panic: refused key sk-ant-api03-AbCdEf_GhIjKlMnOpQr-AA\n"
    control = %{"die" => [method], "stderr" => said, "exitCode" => 3}
    ctx = context |> acme(control) |> session_settings(action)
    assert [_] = Acp.requests(ctx, "acme", method)
    ctx
  end

  step "{string} dies printing a key as it opens a session", %{args: [_agent]} = context do
    said = "panic: refused key sk-ant-api03-AbCdEf_GhIjKlMnOpQr-AA\n"
    acme(context, %{"die" => ["session/new"], "stderr" => said, "exitCode" => 3})
  end

  step "{string} dies printing a key as it starts", %{args: [_agent]} = context do
    said = "panic: refused key sk-ant-api03-AbCdEf_GhIjKlMnOpQr-AA\n"
    acme(context, %{"die" => ["initialize"], "stderr" => said, "exitCode" => 3})
  end

  step "a thread on {string} sends its first message", %{args: [_agent]} = context do
    run_on_acme(context, "hello")
  end

  step "the turn fails saying {string} could not start, exited with code {int} and printed {string}",
       %{args: [agent, code, said]} = context do
    assert [%{"status" => "failed"}] = Acp.await_runs(thread(context), 1)
    message = session_error(context)
    assert message == "#{agent} could not start: ACP process exited with code #{code}\n#{said}"
    refute inspect(Acp.stream(thread(context))) =~ "sk-ant-api03"
    context
  end

  step "the check says {string} exited with code {int} and printed {string}",
       %{args: [_agent, code, said]} = context do
    assert %{"status" => "warning", "message" => message} = context.entry
    assert message == "ACP process exited with code #{code}\n#{said}"
    refute inspect(context.entry) =~ "sk-ant-api03"
    context
  end

  step "the failure says {string} exited with code {int} and printed {string}",
       %{args: [_agent, code, said]} = context do
    detail = operation_error(context.reply)
    assert detail["cause"] == "ACP process exited with code #{code}\n#{said}"
    refute inspect(context.reply) =~ "sk-ant-api03"
    context
  end

  defp session(i, fields \\ %{}),
    do: Map.merge(%{"sessionId" => "s-#{i}", "cwd" => "/work/s-#{i}", "title" => "S#{i}"}, fields)

  step "{string} has more sessions than it returns in one answer", %{args: [_]} = context do
    acme(context, %{"sessions" => for(i <- 1..300, do: session(i)), "pageSize" => 200})
  end

  step "the user lists the agent's sessions", context do
    session_settings(context, "lists the agent's sessions")
  end

  step "at most 256 sessions arrive with a marker for the next page", context do
    assert {:ok, %{"sessions" => sessions, "nextCursor" => cursor}} = context.reply
    assert length(sessions) <= 256 and is_binary(cursor)
    Map.put(context, :first_page, sessions)
  end

  step "asking with that marker returns the sessions that follow", context do
    {:ok, %{"nextCursor" => cursor}} = context.reply

    {next, ctx} =
      World.call!(
        ops(context),
        "server.listAcpRegistrySessions",
        %{"instanceId" => "acme", "projectId" => World.project(context).id, "cursor" => cursor},
        "ops"
      )

    assert next["nextCursor"] == nil
    ids = Enum.map(context.first_page ++ next["sessions"], & &1["sessionId"])
    assert ids == for(i <- 1..300, do: "s-#{i}")
    ctx
  end

  step "{string} lists a session whose id is empty and one whose folder is only spaces",
       %{args: [_]} = context do
    acme(context, %{
      "sessions" => [
        session(1, %{"sessionId" => ""}),
        session(2, %{"cwd" => "  "}),
        session(3, %{"title" => String.duplicate("t", 2000)}),
        session(4)
      ]
    })
  end

  step "neither of them is listed", context do
    assert {:ok, %{"sessions" => sessions}} = context.reply
    assert Enum.map(sessions, & &1["sessionId"]) == ["s-3", "s-4"]
    context
  end

  step "the other sessions are listed with titles cut to 1,024 characters", context do
    {:ok, %{"sessions" => [long, short]}} = context.reply
    assert long["title"] == String.duplicate("t", 1024)
    assert short["title"] == "S4"
    context
  end

  step "{string} reports a model provider whose current base address is not http or https",
       %{args: [_]} = context do
    acme(context, %{
      "providers" => [
        %{
          "providerId" => "local",
          "supported" => ["openai"],
          "current" => %{"apiType" => "openai", "baseUrl" => "file:///etc/passwd"}
        }
      ]
    })
  end

  step "that model provider is listed without a current setting", context do
    assert [%{"providerId" => "local", "current" => nil}] = context.listed
    context
  end

  step "{string} of generation 2 advertises a sign-in method of the unknown kind {string}",
       %{args: [_, kind]} = context do
    holo = %{"id" => "holo", "name" => "Hologram", "type" => kind}
    ctx = acme(context, %{"protocolVersion" => 2, "methods" => [@browser, holo]})
    {:ok, methods} = HalC2.Acp.Auth.methods("acme")
    Map.put(ctx, :methods, methods)
  end

  step "that method is not offered", context do
    refute Enum.any?(context.methods, &(&1["id"] == "holo"))
    context
  end

  step "it is not offered as the agent's own sign-in either", context do
    assert [%{"id" => "acme-login", "type" => "agent"}] = context.methods
    context
  end

  step "{string} does not offer model provider configuration", %{args: [_]} = context do
    acme(context, %{"providerConfig" => false})
  end

  step "{string} does not offer signing out", %{args: [_]} = context do
    acme(context, %{"logout" => false})
  end

  step "the user signs out from session settings", context do
    session_settings(context, "signs out from session settings")
  end

  step "the first 64 are listed", context do
    assert Enum.map(context.listed, & &1["providerId"]) == for(i <- 1..64, do: "p#{i}")
    context
  end

  defp offering_review(context, control \\ %{}) do
    ctx =
      context
      |> acme(
        Map.merge(
          %{"commands" => [%{"name" => "review", "description" => "Review the changes"}]},
          control
        )
      )
      |> watch_providers()
      |> run_on_acme("offer commands")

    {entry, ctx} = await_acme(ctx, &(&1["slashCommands"] != []))
    Map.put(ctx, :entry, entry)
  end

  step "a running {string} session offered the command {string}", %{args: [_, _]} = context do
    context |> offering_review() |> Map.put(:no_longer_offered, &command_withdrawn/2)
  end

  step "{string} reports that it now offers no commands", %{args: [_]} = context do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => thread(context)
      })

    Acp.await_runs(thread(context), 1)
    Acp.follow_up(context, context.thread, "withdraw commands")
  end

  # Through the shared step "{string} is no longer offered".
  defp command_withdrawn(context, "/" <> _) do
    {_entry, ctx} = await_acme(context, &(&1["slashCommands"] == []))
    assert [_, %{"status" => "completed"}] = Acp.await_runs(thread(ctx), 2)
    ctx
  end

  step "a running {string} session reported its commands and options", %{args: [_]} = context do
    offering_review(context, %{"modes" => ["ask", "code"]})
  end

  step "another client connects", context do
    asked = length(Acp.log(context, "acme"))
    sub = 3000 + System.unique_integer([:positive])

    client =
      context.mc
      |> Mc.connect()
      |> Mc.sub(sub, %{"type" => "config", "mc" => Atom.to_string(node())})

    {frame, client} = Mc.await(client, &(&1["t"] == "config" and &1["id"] == sub))

    context
    |> World.put_client("late", client)
    |> Map.merge(%{late_providers: frame["config"]["providers"], asked: asked})
  end

  step "that client is given the same commands and options without waiting for the agent to report again",
       context do
    late = Enum.find(context.late_providers, &(&1["instanceId"] == "acme"))
    assert late["slashCommands"] == context.entry["slashCommands"]
    assert [%{"name" => "review"}] = late["slashCommands"]
    assert late["models"] == context.entry["models"]
    assert length(Acp.log(context, "acme")) == context.asked
    context
  end

  step "the registry agent {string} is installed", %{args: [_]} = context do
    ctx = acme(context)
    assert Acp.check("acme")["installed"] == true
    ctx
  end

  step "no update is offered for {string}", %{args: [id]} = context do
    entry = Enum.find(context.providers, &(&1["instanceId"] == id))
    assert entry
    refute entry["versionAdvisory"]["canUpdate"] == true
    refute entry["versionAdvisory"]["status"] == "behind_latest"
    refute Map.has_key?(entry, "updateState")
    context
  end

  step "the session of {string} already uses the model {string}", %{args: [_, model]} = context do
    ctx = acme(context, %{"models" => [[model, "Large"], ["acme-small", "Small"]]})
    ctx = run_on_acme(ctx, "which model", model: model)
    assert [%{"status" => "completed"}] = Acp.await_runs(thread(ctx), 1)
    Map.put(ctx, :model, model)
  end

  step "the user picks {string} again", %{args: [model]} = context do
    Acp.follow_up(context, context.thread, "which model", %{
      "modelSelection" => %{"instanceId" => "acme", "model" => model}
    })

    assert [_, %{"status" => "completed"}] = Acp.await_runs(thread(context), 2)
    context
  end

  # The agent also takes "B" and then answers the switch to it with an error.
  step "an ACP thread runs on model {string}", %{args: [model]} = context do
    ctx = acme(context, %{"models" => [[model, model], ["B", "B"]], "takeThenFail" => ["B"]})
    ctx = run_on_acme(ctx, "which model", model: model)
    assert [%{"status" => "completed"}] = Acp.await_runs(thread(ctx), 1)
    assert Acp.assistant_text(thread(ctx)) == "model: #{model}"
    ctx
  end

  step "switching it to model {string} failed after the agent had taken the new model",
       %{args: [model]} = context do
    on_model(context, model)
    assert [_, %{"status" => "failed"}] = Acp.await_runs(thread(context), 2)

    assert Enum.any?(
             Acp.requests(context, "acme", "session/set_config_option"),
             &(&1["params"]["value"] == model)
           )

    context
  end

  step "the user switches back to {string} and sends a message", %{args: [model]} = context do
    on_model(context, model)
  end

  step "the agent runs the turn on {string}", %{args: [model]} = context do
    assert [%{"id" => first}, _, %{"id" => last, "status" => "completed"}] =
             Acp.await_runs(thread(context), 3)

    said =
      for %{"role" => "assistant", "runId" => run, "text" => text} <-
            HalC2.StreamState.list(Acp.stream(thread(context)), "message"),
          into: %{},
          do: {run, text}

    assert said[first] == "model: #{model}"
    # The message of the refused turn never reached the agent, so it goes along with this
    # one: one earlier turn, not the thread's two.
    assert said[last] == "model: #{model} with 1 earlier turns"
    context
  end

  defp on_model(context, model) do
    Acp.follow_up(context, context.thread, "which model", %{
      "modelSelection" => %{"instanceId" => "acme", "model" => model}
    })
  end

  step "a thread uses an ACP agent whose advertised commands include {string}",
       %{args: ["/" <> name]} = context do
    commands = [%{"name" => name, "description" => "Summarize the conversation"}]
    ctx = context |> acme(%{"commands" => commands}) |> run_on_acme("offer commands then stop")
    assert [%{"status" => "completed"}] = Acp.await_runs(thread(ctx), 1)
    ctx
  end

  step "the user runs {string} in the thread", %{args: [command]} = context do
    Acp.follow_up(context, context.thread, command)
  end

  step "the MC forwards {string} to the ACP agent instead of rejecting it as unsupported",
       %{args: [command]} = context do
    assert [_, %{"status" => "completed"}] = Acp.await_runs(thread(context), 2)
    assert %{"text" => ^command} = context |> user_prompts_of("acme") |> List.last() |> hd()
    context
  end

  step "{string} is not asked to change its model", %{args: [_]} = context do
    assert Acp.assistant_text(thread(context)) =~ "model: #{context.model}"

    refute Enum.any?(
             Acp.requests(context, "acme", "session/set_config_option"),
             &(&1["params"]["configId"] == "model")
           )

    refute Acp.requests(context, "acme", "session/set_model") != []
    context
  end

  # --- installing and checking ----------------------------------------------------------

  step "the registry entry for {string} names a command path that leaves the install folder",
       %{args: [id]} = context do
    context
    |> Acp.serve_registry()
    |> with_cmd(id, "../bin/acme")
    |> Map.put(:nothing_downloaded, &no_archive_fetched/1)
  end

  # Through the shared step "nothing is downloaded".
  defp no_archive_fetched(context) do
    assert {:error, _, _} = context.reply
    refute Enum.any?(Acp.registry_requests(context), &String.ends_with?(&1, ".tar.gz"))
    context
  end

  # A status check of the scenario's instance, as a provider refresh runs it.
  step "the MC checks the instance", context do
    case context[:check_instance] do
      check when is_function(check, 1) -> check.(context)
      nil -> Map.put(context, :entry, Acp.check(context[:auth_instance] || "acme"))
    end
  end

  step "the instance is ready and its version is unknown", context do
    assert %{"status" => "ready", "version" => nil} = context.entry
    # Not even once the agent has run and named its own.
    assert Acp.provider("acme")["version"] == nil
    context
  end

  # --- sign-in the agent refuses --------------------------------------------------------

  defp refusing(context, step, error) do
    control =
      case step do
        :sign_in -> %{"authenticateError" => error}
        :session -> %{"sessionError" => error}
      end

    context
    |> acme(Map.merge(%{"auth" => "file", "methods" => [@browser]}, control))
    |> Map.put(:refused_sign_in, step)
  end

  step "{string} answers its sign-in with the error {string}", %{args: [_, error]} = context do
    refusing(context, :sign_in, error)
  end

  step "{string} answers the session it is asked for afterward with the error {string}",
       %{args: [_, error]} = context do
    refusing(context, :session, error)
  end

  step "{string} answers its sign-in with an error of 4,000 characters", %{args: [_]} = context do
    refusing(context, :sign_in, String.duplicate("proxy error page ", 250))
  end

  step "the reason shown after the generic message is cut to 500 characters", context do
    generic = "The ACP agent could not complete sign-in. "
    assert String.starts_with?(context.told, generic)
    reason = context.told |> String.replace_prefix(generic, "") |> String.trim_trailing(".")
    assert String.length(reason) == 500
    assert String.starts_with?(reason, "proxy error page")
    context
  end

  # --- session options -------------------------------------------------------------------

  defp select_option(id, name, values, extra \\ %{}) do
    Map.merge(
      %{
        "id" => id,
        "name" => name,
        "type" => "select",
        "currentValue" => hd(values),
        "options" => for(v <- values, do: %{"value" => v, "name" => v})
      },
      extra
    )
  end

  defp with_session_options(context, options, control \\ %{}) do
    ctx = acme(context, Map.put(control, "sessionOptions", options))
    assert Acp.check("acme")["status"] == "ready"
    ctx
  end

  # The options offered with the first of the instance's models.
  defp model_options(_ctx \\ nil) do
    model = hd(Acp.provider("acme")["models"])
    get_in(model, ["capabilities", "optionDescriptors"]) || []
  end

  defp descriptor(options, id), do: Enum.find(options, &(&1["id"] == id))

  # Sends a turn to "acme" with `options` picked for its model; the thread is started
  # the first time, so the session exists before the options are checked.
  defp send_with_options(ctx, options) do
    selection = %{
      "instanceId" => "acme",
      "model" => "default",
      "options" => for({id, value} <- options, do: %{"id" => id, "value" => value})
    }

    ctx =
      if ctx.threads["Acme"] do
        ctx
      else
        ctx = run_on_acme(ctx, "hello")
        Acp.await_runs(ctx.threads["Acme"], 1)
        ctx
      end

    count = length(Acp.stream(ctx.threads["Acme"]) |> HalC2.StreamState.list("run"))
    ctx = Acp.follow_up(ctx, "Acme", "hello", %{"modelSelection" => selection})
    runs = Acp.await_runs(ctx.threads["Acme"], count + 1)
    Map.merge(ctx, %{last_run: List.last(runs), refused_with: &option_refused/2})
  end

  defp config_sets(ctx, id) do
    for %{"params" => %{"configId" => ^id} = params} <-
          Acp.requests(ctx, "acme", "session/set_config_option"),
        do: params["value"]
  end

  step "{string} offers a session option {string} with the choices low and high",
       %{args: [_, name]} = context do
    with_session_options(
      context,
      [select_option(String.downcase(name), name, ["low", "high"])],
      %{"modes" => ["code", "plan"]}
    )
  end

  step "the user opens the options of an {string} model", %{args: [_]} = context do
    Map.put(context, :descriptors, model_options())
  end

  step "{string} is offered with low and high", %{args: [name]} = context do
    assert %{"label" => ^name, "type" => "select", "options" => choices} =
             Enum.find(context.descriptors, &(&1["label"] == name))

    assert Enum.map(choices, & &1["id"]) == ["low", "high"]
    context
  end

  step "the agent's own model and plan-mode options are not repeated there", context do
    ids = Enum.map(context.descriptors, & &1["id"])
    refute "model" in ids
    refute "mode" in ids
    context
  end

  step "{string} offers more than 16 session options, one of them with more than 64 choices",
       %{args: [_]} = context do
    big =
      select_option("big", "Big", ["a", "", "a"] ++ for(n <- 1..80, do: "c#{n}"), %{
        "currentValue" => "a"
      })

    others = for n <- 1..20, do: select_option("o#{n}", "Option #{n}", ["x", "y"])
    with_session_options(context, [big | others])
  end

  step "the MC reads the options", context do
    Map.put(context, :descriptors, model_options())
  end

  step "16 options are kept, each with at most 64 choices", context do
    assert length(context.descriptors) == 16
    assert Enum.all?(context.descriptors, &(length(&1["options"]) <= 64))
    assert length(descriptor(context.descriptors, "big")["options"]) == 64
    context
  end

  step "duplicate choices, and empty ones that are not the default, are dropped", context do
    ids = Enum.map(descriptor(context.descriptors, "big")["options"], & &1["id"])
    assert ids == Enum.uniq(ids)
    refute "" in ids
    assert hd(ids) == "a"
    context
  end

  step "{string} offers the option {string} whose default choice {string} has the value \"\"",
       %{args: [_, name, choice]} = context do
    option = %{
      "id" => "agent",
      "name" => name,
      "type" => "select",
      "currentValue" => "",
      "options" => [
        %{"value" => "", "name" => choice},
        %{"value" => "reviewer", "name" => "Reviewer"},
        %{"value" => "planner", "name" => "Planner"}
      ]
    }

    with_session_options(context, [option])
  end

  step "{string} offers {string}, selected, alongside the custom agents",
       %{args: [name, choice]} = context do
    option = Enum.find(context.descriptors, &(&1["label"] == name))
    assert option["currentValue"] == ""

    assert [%{"id" => "", "label" => ^choice, "isDefault" => true}, %{"id" => "reviewer"}, _] =
             option["options"]

    context
  end

  step "picking {string} sends \"\" to {string}", %{args: [_, _]} = context do
    ctx = send_with_options(context, %{"agent" => "reviewer"})
    assert %{"status" => "completed"} = ctx.last_run
    ctx = send_with_options(ctx, %{"agent" => ""})
    assert %{"status" => "completed"} = ctx.last_run
    assert config_sets(ctx, "agent") == ["reviewer", ""]
    ctx
  end

  step "{string} offers the option {string} with the choices low and high",
       %{args: [_, id]} = context do
    with_session_options(context, [select_option(id, "Thinking", ["low", "high"])])
  end

  step "a client sets {string} to {string}", %{args: [id, value]} = context do
    send_with_options(context, %{id => value})
  end

  # "it is refused with {string}" (`HalC2.Steps.SourceControl.StackedPullRequests`).
  defp option_refused(context, message) do
    assert %{"status" => "failed"} = context.last_run
    assert session_error_of(context.threads["Acme"]) == message
    # Refused before it reached the agent.
    assert config_sets(context, "thinking") == []
    assert config_sets(context, "web") == []
    context
  end

  step "{string} offers a session option whose choices are arranged in groups",
       %{args: [_]} = context do
    grouped = %{
      "id" => "persona",
      "name" => "Persona",
      "type" => "select",
      "currentValue" => "terse",
      "options" => [
        %{"group" => "short", "name" => "Short", "options" => [%{"value" => "terse"}]},
        %{
          "group" => "long",
          "name" => "Long",
          "options" => [%{"value" => "chatty"}, %{"value" => "verbose"}]
        }
      ]
    }

    empty = %{"id" => "nothing", "name" => "Nothing", "type" => "select", "options" => []}
    with_session_options(context, [grouped, empty])
  end

  step "the option offers every choice of every group in one list", context do
    choices = descriptor(context.descriptors, "persona")["options"]
    assert Enum.map(choices, & &1["id"]) == ["terse", "chatty", "verbose"]
    context
  end

  step "an option left without a usable choice is not offered at all", context do
    refute descriptor(context.descriptors, "nothing")
    context
  end

  step "{string} offers the on\\/off option {string}", %{args: [_, id]} = context do
    option = %{"id" => id, "name" => "Web", "type" => "boolean", "currentValue" => false}
    context |> with_session_options([option]) |> Map.put(:option_id, id)
  end

  step "{string} offers the option {string} with named choices", %{args: [_, id]} = context do
    context
    |> with_session_options([select_option(id, "Thinking", ["low", "high"])])
    |> Map.put(:option_id, id)
  end

  step "a client sets it to the text {string}", %{args: [value]} = context do
    send_with_options(context, %{context.option_id => value})
  end

  step "a client sets it to on", context do
    send_with_options(context, %{context.option_id => true})
  end

  step "the thread asks for a reasoning effort that the session of {string} does not offer",
       %{args: [_]} = context do
    context
    |> with_session_options([select_option("thinking", "Thinking", ["low", "high"])])
    |> Map.put(:turn_options, %{"effort" => "high"})
  end

  step "a turn starts", context do
    {ctx, log} =
      ExUnit.CaptureLog.with_log(fn -> send_with_options(context, context.turn_options) end)

    Map.put(ctx, :log, log)
  end

  step "the turn runs with the agent's own default for it", context do
    assert %{"status" => "completed"} = context.last_run
    assert config_sets(context, "effort") == []
    context
  end

  step "the MC logs which option was skipped", context do
    assert context.log =~ "skipped the option effort"
    context
  end

  step "the thread's model is {string}", %{args: [_]} = context do
    acme(context)
  end

  step "a turn starts on {string}", %{args: [_]} = context do
    ctx = run_on_acme(context, "hello", model: "default")
    assert [%{"status" => "completed"}] = Acp.await_runs(ctx.threads["Acme"], 1)
    ctx
  end

  step "the MC does not ask {string} to change its model", %{args: [_]} = context do
    assert config_sets(context, "model") == []
    assert Acp.requests(context, "acme", "session/set_model") == []
    context
  end

  # --- an agent's own error without a code ------------------------------------------------

  step "an {string} turn the agent answers with an error that has no code",
       %{args: [_]} = context do
    ctx = context |> acme() |> run_on_acme("fail without a code")
    assert [%{"status" => "failed"}] = Acp.await_runs(thread(ctx), 1)
    ctx
  end

  step "the user sends a second message to {string}", %{args: [_]} = context do
    Acp.follow_up(context, context.thread, "hello")
    assert [_, %{"status" => "completed"}] = Acp.await_runs(thread(context), 2)
    context
  end

  step "it runs on the same {string} process", %{args: [_]} = context do
    # The fake's session ids name its process: one session is one process, still asked.
    sessions =
      for %{"params" => %{"prompt" => prompt} = params} <-
            Acp.requests(context, "acme", "session/prompt"),
          not Enum.any?(prompt, &((&1["text"] || "") =~ "Return a JSON object")),
          do: params["sessionId"]

    assert [same, same] = sessions
    assert is_binary(same)
    context
  end

  # --- What an agent advertises is bounded ---------------------------------------------

  step "{string} advertises hundreds of sign-in methods, models and commands",
       %{args: [_]} = context do
    long = String.duplicate("x", 2000)

    methods =
      for i <- 1..40,
          do: %{"id" => "m#{i}", "name" => "Method #{i} #{long}", "description" => long}

    models = for i <- 1..300, do: ["acme/m#{i}", "Model #{i} #{long}"]

    commands =
      [%{"name" => "Review", "description" => "first"}, %{"name" => "review"}] ++
        for i <- 1..200, do: %{"name" => "c#{i}#{long}", "description" => long}

    context
    |> acme(%{"methods" => methods, "models" => models, "commands" => commands})
    |> Map.put(:check_instance, &check_bounded/1)
  end

  defp check_bounded(context) do
    {:ok, methods} = HalC2.Acp.Auth.methods("acme")
    models = Acp.check("acme")["models"]
    ctx = context |> watch_providers() |> run_on_acme("offer commands")
    {entry, ctx} = await_acme(ctx, &(&1["slashCommands"] != []))

    Map.merge(ctx, %{
      bounded: %{methods: methods, models: models, commands: entry["slashCommands"]}
    })
  end

  step "at most 32 sign-in methods, 256 models and 128 commands are kept", context do
    %{methods: methods, models: models, commands: commands} = context.bounded
    assert length(methods) == 32
    assert length(models) == 256
    assert length(commands) == 128
    context
  end

  step "commands that differ only in letter case are listed once", context do
    assert [%{"name" => "Review", "description" => "first"}] =
             Enum.filter(context.bounded.commands, &(String.downcase(&1["name"]) == "review"))

    context
  end

  step "over-long names and descriptions are cut", context do
    %{methods: methods, models: models, commands: commands} = context.bounded
    names = Enum.map(methods ++ models ++ commands, & &1["name"])
    descriptions = for item <- methods ++ commands, d = item["description"], d != nil, do: d
    assert Enum.all?(names, &(String.length(&1) <= 128))
    assert Enum.all?(descriptions, &(String.length(&1) <= 1024))
    assert Enum.any?(descriptions, &(String.length(&1) == 1024))
    context
  end

  # --- older ACP session modes ----------------------------------------------------------

  step "{string} offers the modes {string} and {string} and no session options",
       %{args: [_, a, b]} = context do
    ctx = acme(context, %{"legacyModes" => [a, b]})
    assert Acp.check("acme")["status"] == "ready"
    ctx
  end

  step "one option {string} offers {string} and {string}", %{args: [name, a, b]} = context do
    assert [%{"id" => "mode", "type" => "select", "options" => choices}] =
             Enum.filter(context.descriptors, &(&1["label"] == name))

    assert Enum.map(choices, & &1["id"]) == [a, b]
    context
  end

  step "{string} needs no sign-in and used to report {string} and {string}",
       %{args: [_, a, b]} = context do
    ctx = acme(context, %{"models" => [[a, a], [b, b]]})
    assert %{"status" => "ready"} = Acp.check("acme")
    assert offered_models() == [a, b]
    ctx
  end

  step "the MC checks the instance and {string} reports only {string}",
       %{args: [_, a]} = context do
    Acp.control(context, "acme", %{"models" => [[a, a]]})
    assert %{"status" => "ready"} = Acp.check("acme")
    context
  end

  step "only {string} is offered", %{args: [a]} = context do
    assert offered_models() == [a]
    context
  end

  step "a check that fails leaves the offered models as they were", context do
    before = offered_models()
    Acp.control(context, "acme", %{"sessionError" => "acme is down"})
    refute Acp.check("acme")["status"] == "ready"
    assert offered_models() == before
    context
  end

  defp offered_models, do: for(%{"slug" => slug} <- Acp.provider("acme")["models"], do: slug)

  # --- the wire --------------------------------------------------------------------------

  # An agent that answers the first request with its id as text, then says which id
  # it was sent; the answer reaches the connection first.
  @text_id_agent """
  import json, sys
  msg = json.loads(sys.stdin.readline())
  print(json.dumps({"jsonrpc": "2.0", "id": str(msg["id"]), "result": {}}), flush=True)
  print(json.dumps({"jsonrpc": "2.0", "method": "sent", "params": {"id": msg["id"]}}), flush=True)
  sys.stdin.read()
  """

  # An agent that answers its one request with no newline after it, then ends.
  @unterminated_agent """
  import json, sys
  msg = json.loads(sys.stdin.readline())
  sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": msg["id"], "result": {"text": "done"}}))
  sys.stdout.flush()
  """

  # Both ways the MC runs an agent: piped to it (a probe), and kept running for a
  # thread, its output read from a file (`HalC2.Subprocess.Durable`).
  step "an ACP agent answers a pending request without a trailing newline and then closes its output",
       context do
    script = Path.join(context.mc.home, "unterminated_agent.py")
    File.write!(script, @unterminated_agent)
    previous = Application.get_env(:hal_c2, :durable_programs)
    Application.put_env(:hal_c2, :durable_programs, true)
    ExUnit.Callbacks.on_exit(fn -> Application.put_env(:hal_c2, :durable_programs, previous) end)
    Map.put(context, :unterminated, ["python3", script])
  end

  step "the MC reads the agent's output", context do
    replies =
      for opts <- [[], [durable: "unterminated"]] do
        {:ok, conn} =
          HalC2.JsonRpc.Connection.start_link(
            [cmd: context.unterminated, handler: self(), dialect: :v2] ++ opts
          )

        # The connection stops once the agent's output has ended.
        monitor = Process.monitor(conn)
        reqids = :gen_server.reqids_new()
        reqids = HalC2.JsonRpc.Connection.request(conn, "session/prompt", %{}, :prompt, reqids)

        assert {{:reply, reply}, :prompt, _} =
                 :gen_server.receive_response(reqids, 10_000, true)

        assert_receive {:DOWN, ^monitor, :process, ^conn, _}, 10_000
        {opts, reply}
      end

    Map.put(context, :replies, replies)
  end

  step "the request receives the agent's answer", context do
    for {_opts, reply} <- context.replies do
      assert {:ok, %{"text" => "done"}} = reply
    end

    context
  end

  step "it does not fail as though the agent's output ended unanswered", context do
    refute Enum.any?(context.replies, fn {_, reply} -> match?({:error, _}, reply) end)
    context
  end

  # Runs `source` as an agent on a connection made as a registry thread's is
  # (`HalC2.Acp.ThreadRuntime`), linked to the scenario, which traps its end. The agent
  # writes every line it is sent to its first argument.
  defp wire(context, source, opts \\ []) do
    Process.flag(:trap_exit, true)
    id = System.unique_integer([:positive])
    script = Path.join(context.mc.home, "wire_agent_#{id}.py")
    sent = Path.join(context.mc.home, "wire_sent_#{id}")
    File.write!(script, source)
    File.write!(sent, "")

    {:ok, conn} =
      HalC2.JsonRpc.Connection.start_link(
        [
          cmd: ["python3", script, sent],
          handler: self(),
          dialect: :v2,
          program: "ACP",
          strict: true
        ] ++ opts
      )

    ExUnit.Callbacks.on_exit(fn -> HalC2.JsonRpc.Connection.stop(conn) end)
    Map.merge(context, %{wire: conn, wire_sent: sent})
  end

  # What the wire agent was sent, in order.
  defp wire_sent(context),
    do: context.wire_sent |> File.stream!() |> Enum.map(&JSON.decode!/1)

  # The start of every wire agent: `receive()` is the next message it is sent.
  @wire_agent """
  import json, os, sys, time
  def receive():
      line = sys.stdin.readline()
      if not line:
          sys.exit(0)
      with open(sys.argv[1], "a") as f:
          f.write(line)
      return json.loads(line)
  def send(message):
      sys.stdout.write(json.dumps(dict(message, jsonrpc="2.0")) + "\\n")
      sys.stdout.flush()
  """

  # Answers its first request only once it is told "late", saying so after it, and then
  # answers each request by its method.
  @late_agent @wire_agent <>
                """
                first = receive()
                receive()
                send({"id": first["id"], "result": {"for": first["method"]}})
                send({"method": "answered", "params": {}})
                while True:
                    asked = receive()
                    send({"id": asked["id"], "result": {"for": asked["method"]}})
                """

  step "the MC is waiting for {string} to answer a request", %{args: [_]} = context do
    context = wire(context, @late_agent)

    waiting =
      spawn(fn ->
        HalC2.JsonRpc.Connection.call(context.wire, "session/set_config_option", %{}, 500)
      end)

    Map.put(context, :waited, Process.monitor(waiting))
  end

  step "the MC stops waiting for it", context do
    ref = context.waited
    assert_receive {:DOWN, ^ref, :process, _, {:timeout, _}}, 10_000
    context
  end

  step "{string} is sent nothing about the abandoned request", %{args: [_]} = context do
    :ok = HalC2.JsonRpc.Connection.deliver(context.wire, "late", %{})
    conn = context.wire
    # It has read all it was sent up to here.
    assert_receive {:json_rpc, ^conn, {:notification, "answered", _}}, 10_000

    assert [%{"method" => "session/set_config_option", "id" => _}, %{"method" => "late"}] =
             wire_sent(context)

    context
  end

  step "an answer that arrives afterwards is ignored", context do
    conn = context.wire
    # The late answer came before "answered". The connection goes on, each call with its own.
    assert {:ok, %{"for" => "session/set_mode"}} =
             HalC2.JsonRpc.Connection.call(conn, "session/set_mode", %{})

    refute_received {:json_rpc, ^conn, _}
    refute_received {:EXIT, ^conn, _}
    assert Process.alive?(conn)
    context
  end

  # Writes one message in pieces, the next only once the MC has read the one before: the
  # pipe is empty again.
  @pieces_agent @wire_agent <>
                  """
                  import fcntl, struct, termios
                  receive()
                  text = "an é and a 😀 whole"
                  message = {"jsonrpc": "2.0", "method": "said", "params": {"text": text}}
                  line = (json.dumps(message, ensure_ascii=False) + "\\n").encode()
                  inside = line.index("😀".encode()) + 2
                  cuts = [0, 1, 20, inside, len(line) - 1, len(line)]
                  for start, end in zip(cuts, cuts[1:]):
                      os.write(1, line[start:end])
                      while struct.unpack("i", fcntl.ioctl(1, termios.FIONREAD, b"0000"))[0]:
                          time.sleep(0.001)
                  send({"method": "sent", "params": {"pieces": len(cuts) - 1}})
                  receive()
                  """

  step "one message from {string} arrives split across several reads, one split inside a character",
       %{args: [_]} = context do
    context = wire(context, @pieces_agent)
    HalC2.JsonRpc.Connection.notify(context.wire, "go", %{})
    context
  end

  step "the MC reads it as one message with the character intact", context do
    conn = context.wire
    assert_receive {:json_rpc, ^conn, {:notification, "sent", %{"pieces" => 5}}}, 10_000
    assert_received {:json_rpc, ^conn, {:notification, "said", %{"text" => text}}}
    assert text == "an é and a 😀 whole"
    # Nothing else was made of the pieces.
    refute_received {:json_rpc, ^conn, _}
    context
  end

  # Answers its first request, and exits once told to.
  @exiting_agent @wire_agent <>
                   """
                   asked = receive()
                   send({"id": asked["id"], "result": {"stopReason": "end_turn"}})
                   receive()
                   os._exit(7)
                   """

  # Both ways the MC runs an agent, as above.
  step "{string} exited with code 7 between turns", %{args: [_]} = context do
    World.put_app_env(:durable_programs, true)

    exited =
      for opts <- [[], [durable: "exited"]] do
        context = wire(context, @exiting_agent, opts)
        conn = context.wire

        assert {:ok, %{"stopReason" => "end_turn"}} =
                 HalC2.JsonRpc.Connection.call(conn, "session/prompt", %{})

        ref = Process.monitor(conn)
        HalC2.JsonRpc.Connection.notify(conn, "exit", %{})
        assert_receive {:DOWN, ^ref, :process, ^conn, _}, 10_000
        context
      end

    Map.put(context, :exited, exited)
  end

  step "the MC sends {string} a request", %{args: [_]} = context do
    [failed, failed] =
      for %{wire: conn} <- context.exited do
        try do
          HalC2.JsonRpc.Connection.call(conn, "session/prompt", %{})
        catch
          :exit, exit -> HalC2.JsonRpc.Connection.gone(conn, exit)
        end
      end

    # Read by "the request fails with {string}" (preview/remote_steps.exs).
    {:error, %{"message" => message}} = failed
    Map.put(context, :reply, {:error, message, nil})
  end

  step "nothing is written to the agent", context do
    for agent <- context.exited do
      assert [%{"method" => "session/prompt"}, %{"method" => "exit"}] = wire_sent(agent)
    end

    context
  end

  # Leaves its first two requests unanswered and writes a line that is not JSON.
  @garbling_agent @wire_agent <>
                    """
                    receive()
                    receive()
                    print("{not json", flush=True)
                    receive()
                    """

  # In a turn, and on a connection where two requests wait.
  step "{string} writes a line to its output that is not valid JSON", %{args: [_]} = context do
    ctx = context |> acme() |> run_on_acme(~s(print ["{not json"] then hold))
    ctx = wire(ctx, @garbling_agent)

    waiting =
      for method <- ["session/prompt", "session/set_mode"],
          reduce: :gen_server.reqids_new(),
          do: (ids -> HalC2.JsonRpc.Connection.request(ctx.wire, method, %{}, method, ids))

    Map.put(ctx, :reqids, waiting)
  end

  step "requests waiting on {string} fail with {string}", %{args: [_, message]} = context do
    assert [%{"status" => "failed", "failure" => failure}] = Acp.await_runs(thread(context), 1)
    assert failure =~ message

    Enum.reduce(1..2, context.reqids, fn _, reqids ->
      assert {{:reply, {:error, %{"message" => ^message}}}, _method, reqids} =
               :gen_server.receive_response(reqids, 10_000, true)

      reqids
    end)

    context
  end

  step "the agent's exit afterwards is not reported as a second failure", context do
    conn = context.wire
    assert_receive {:json_rpc, ^conn, {:invalid, "{not json"}}, 10_000
    assert_receive {:EXIT, ^conn, {:shutdown, {:ended, %{"message" => message}}}}, 10_000
    assert message =~ "decode-wire-message"
    refute_received {:json_rpc, ^conn, _}

    # The next message runs on a new process, so the end of the one before has been heard.
    Acp.follow_up(context, context.thread, "hello again")
    assert [failed, %{"status" => "completed"}] = Acp.await_runs(thread(context), 2)
    assert failed["failure"] =~ "decode-wire-message"
    assert [_, _] = Acp.session_launches(context, "acme")
    # It is told once, as the turn's own failure.
    assert failures(context) == []
    refute inspect(Acp.stream(thread(context)), limit: :infinity) =~ "exited"
    context
  end

  step "a registry agent built on the Kotlin ACP SDK, such as Junie", context do
    ctx = context |> acme(%{"maxId" => 2_147_483_647}) |> run_on_acme("hello")
    assert [%{"status" => "completed"}] = Acp.await_runs(thread(ctx), 1)
    ctx
  end

  step "the agent has been asked more requests than a 32-bit id can count", context do
    [{runtime, _}] = Registry.lookup(HalC2.Acp.Registry, thread(context))
    :sys.replace_state(:sys.get_state(runtime).conn, &%{&1 | next_id: 2_147_483_647})

    for turn <- 2..4 do
      Acp.follow_up(context, context.thread, "hello #{turn}")
      Acp.await_runs(thread(context), turn)
    end

    context
  end

  step "it still answers every request", context do
    assert Enum.map(Acp.runs(thread(context)), & &1["status"]) ==
             List.duplicate("completed", 4)

    assert [%{"pid" => pid} | _] = prompts = Acp.requests(context, "acme", "session/prompt")
    assert Enum.all?(prompts, &(&1["pid"] == pid))
    assert 2_147_483_647 in Enum.map(prompts, & &1["id"])
    context
  end

  step "{string} receives {string} without an id", %{args: [_, method]} = context do
    [%{"status" => "interrupted"}] = Acp.await_runs(thread(context), 1)
    Acp.follow_up(context, context.thread, "hello after the stop")
    assert [_, %{"status" => "completed"}] = Acp.await_runs(thread(context), 2)
    assert [%{"hasId" => false}] = Acp.requests(context, "acme", method)
    context
  end

  step "a prompt sent right after the stop reaches {string} after it, not before",
       %{args: [_]} = context do
    assert [{"session/prompt", _}, {"session/cancel", _}, {"session/prompt", after_stop}] =
             for(
               %{"event" => "request", "method" => method} = entry <- Acp.log(context, "acme"),
               method in ["session/prompt", "session/cancel"],
               do: {method, prompt_text(entry)}
             )

    assert after_stop =~ "hello after the stop"
    context
  end

  # What it sends beside the missing fields is never to be repeated.
  @malformed_usage %{
    "sessionUpdate" => "usage_update",
    "cost" => %{"amount" => 0.4711, "currency" => "untold-currency"}
  }

  step "{string} sends a usage update without its {string} and {string} fields",
       %{args: [_, "used", "size"]} = context do
    context
    |> World.capture_log()
    |> cue([
      [message_chunk(%{"type" => "text", "text" => "The answer "})],
      [@malformed_usage]
    ])
  end

  step "{string} then streams the rest of its answer", %{args: [_]} = context do
    cue(context, [[message_chunk(%{"type" => "text", "text" => "is 42."})], "end"])
  end

  step "the turn completes with the whole answer and no error", context do
    assert [%{"status" => "completed"} = run] = Acp.await_runs(thread(context), 1)
    assert run["failure"] == nil
    assert [%{"text" => "The answer is 42."}] = assistant_items(context)
    assert failures(context) == []
    context
  end

  step "the MC's log warns that {string} is missing for method {string}",
       %{args: [field, method]} = context do
    assert World.logged(context) =~ ~s("#{field}" is missing for method "#{method}")
    context
  end

  step "the warning does not repeat the values the agent sent", context do
    refute World.logged(context) =~ "untold-currency"
    refute World.logged(context) =~ "4711"
    context
  end

  step "{string} sends the same malformed usage update ten times", %{args: [_]} = context do
    World.put_app_env(:provider_event_log, true)
    context = World.capture_log(context)
    cue(context, List.duplicate([@malformed_usage], 10) ++ ["end"])
    assert [%{"status" => "completed"}] = Acp.await_runs(thread(context), 1)
    context
  end

  step "the MC's log holds one warning for it", context do
    assert [_] = Regex.scan(~r/"update\.used" is missing/, World.logged(context))
    context
  end

  step "the agent protocol log records each of the ten dropped updates", context do
    records =
      context
      |> thread()
      |> HalC2.ProviderLog.path()
      |> File.stream!()
      |> Enum.filter(&(&1 =~ "NTIVE" and &1 =~ "usage_update"))

    assert length(records) == 10
    context
  end

  # --- requests for input ----------------------------------------------------------------

  @sign_in_page %{
    "mode" => "url",
    "url" => "https://acme.test/named",
    "elicitationId" => "named",
    "message" => "Sign in to Acme"
  }

  step "{string} sends {string}", %{args: ["acme", method]} = context do
    context |> acme() |> watch_providers() |> Map.put(:method, method)
  end

  step "it is handled as a request for input", context do
    ctx = run_on_acme(context, "ask #{context.method} #{JSON.encode!(@sign_in_page)}")
    {entry, ctx} = await_acme(ctx, url_action("named"))
    assert entry["auth"]["action"]["url"] == "https://acme.test/named"

    {%{"accepted" => true}, ctx} =
      World.call!(ctx, "server.acceptAcpRegistryUrlAuth", %{
        "instanceId" => "acme",
        "elicitationId" => "named"
      })

    assert [%{"status" => "completed"}] = Acp.await_runs(thread(ctx), 1)
    assert %{"result" => %{"action" => "accept"}} = asked_answer(ctx)
    ctx
  end

  step "it is handled as the end of a request for input", context do
    ctx = run_on_acme(context, "open url named")
    {_, ctx} = await_acme(ctx, url_action("named"))
    Acp.await_runs(thread(ctx), 1)

    ended = [%{"notify" => ctx.method, "params" => %{"elicitationId" => "named"}}]
    ctx = Acp.follow_up(ctx, ctx.thread, "script #{JSON.encode!(ended)}")
    {_, ctx} = await_acme(ctx, &(get_in(&1, ["auth", "action"]) == nil))
    Acp.await_runs(thread(ctx), 2)

    # A later turn makes the agent read the answer before it answers again.
    ctx = Acp.follow_up(ctx, ctx.thread, "hello")
    Acp.await_runs(thread(ctx), 3)

    assert [%{"result" => %{"action" => "cancel"}}] =
             Enum.filter(Acp.log(ctx, "acme"), &(&1["id"] == "url-named"))

    ctx
  end

  defp asked_answer(ctx),
    do: Enum.find(Acp.log(ctx, "acme"), &(&1["event"] == "response" and &1["id"] =~ "ask-"))

  step "{string} sends a request for input that is malformed", %{args: [_]} = context do
    ask_answer(context, "elicitation/create", Map.delete(@sign_in_page, "url"))
  end

  # A sandboxed review: the code under review may be what has the agent ask.
  step "{string} sends a request for input while nothing can ask the user",
       %{args: [_]} = context do
    ctx = context |> acme() |> run_on_acme("wait")
    id = thread(ctx)
    Acp.await_request(ctx, "acme", "session/prompt")

    [{runtime, _}] = Registry.lookup(HalC2.Acp.Registry, id)
    text = "ask elicitation/create #{JSON.encode!(@sign_in_page)}"

    review =
      Map.merge(:sys.get_state(runtime).turn, %{review_sandbox: true, text: text, message: text})

    GenServer.stop(runtime)
    HalC2.Acp.ThreadRuntime.start_turn(id, review)
    Acp.await_runs(id, 1)
    Map.put(ctx, :answer, asked_answer(ctx))
  end

  step "the user is asked nothing", context do
    assert HalC2.StreamState.list(Acp.stream(thread(context)), "runtime-request") == []
    assert HalC2.Acp.UrlAuth.action("acme") == nil
    context
  end

  # --- the wire, as text -----------------------------------------------------------------

  step "the MC sent {string} a request with the id 1", %{args: [_]} = context do
    script = Path.join(context.mc.home, "text_id_agent.py")
    File.write!(script, @text_id_agent)

    {:ok, conn} =
      HalC2.JsonRpc.Connection.start_link(cmd: ["python3", script], handler: self(), dialect: :v2)

    reqids = HalC2.JsonRpc.Connection.request(conn, "ping", %{}, :ping, :gen_server.reqids_new())
    Map.merge(context, %{wire: conn, reqids: reqids})
  end

  step "{string} sends an answer with the id {string} as text", %{args: [_, "1"]} = context do
    conn = context.wire
    assert_receive {:json_rpc, ^conn, {:notification, "sent", %{"id" => 1}}}, 10_000
    context
  end

  step "the request is still waiting", context do
    # The text answer came before "sent", from the same process: had it settled the
    # request, its reply would be here already.
    assert :gen_server.receive_response(context.reqids, 0, true) == :timeout
    HalC2.JsonRpc.Connection.stop(context.wire)
    context
  end

  step "an ACP agent sends its modes with one description null", context do
    acme(context, %{
      "legacyModes" => ["ask", "code", "debug"],
      "modeDescriptions" => %{"ask" => "Asks before it changes anything", "code" => nil}
    })
    |> tap(fn _ -> assert Acp.check("acme")["status"] == "ready" end)
  end

  step "an ACP agent's session offers its own thinking levels, a mode and an on or off option",
       context do
    with_session_options(
      context,
      [
        select_option("thinking", "Thinking depth", ["low", "high"], %{
          "category" => "thought_level"
        }),
        %{"id" => "web", "name" => "Web search", "type" => "boolean", "currentValue" => true},
        select_option("model", "Model", ["a", "b"], %{"category" => "model"}),
        select_option("collab", "Collaboration", ["pair", "solo"], %{
          "category" => "collaboration_mode"
        })
      ],
      %{"legacyModes" => ["ask", "code"]}
    )
  end

  step "the MC lists the agent's models", context do
    models = Acp.provider("acme")["models"]
    assert models != []
    Map.put(context, :listed_models, models)
  end

  step "each model offers the agent's options under the agent's own ids and names", context do
    for model <- context.listed_models do
      offered = get_in(model, ["capabilities", "optionDescriptors"]) || []

      assert Enum.map(offered, &{&1["id"], &1["label"]}) ==
               [{"thinking", "Thinking depth"}, {"web", "Web search"}, {"mode", "Mode"}]
    end

    context
  end

  step "the thinking levels are marked as the model's effort", context do
    offered = model_options()
    assert %{"role" => "reasoning", "options" => levels} = descriptor(offered, "thinking")
    assert Enum.map(levels, & &1["id"]) == ["low", "high"]
    assert Enum.filter(offered, & &1["role"]) == [descriptor(offered, "thinking")]
    context
  end

  step "the on or off option is a switch", context do
    assert %{"type" => "boolean", "currentValue" => true} = descriptor(model_options(), "web")
    context
  end

  step "the agent's session modes are one Mode option, unless the agent already offers them as an option",
       context do
    assert [%{"id" => "mode", "options" => modes}] =
             Enum.filter(model_options(), &(&1["label"] == "Mode"))

    assert Enum.map(modes, & &1["id"]) == ["ask", "code"]

    # The same modes offered as an option of the agent's own are not offered twice.
    own = select_option("agent_mode", "Agent mode", ["ask", "code"])
    Acp.control(context, "acme", %{"sessionOptions" => [own]})
    assert Acp.check("acme")["status"] == "ready"
    assert Enum.map(model_options(), & &1["id"]) == ["agent_mode"]
    context
  end

  step "the model and collaboration-mode options are left to the model and plan controls",
       context do
    ids =
      Enum.flat_map(context.listed_models, fn model ->
        Enum.map(model["capabilities"]["optionDescriptors"], & &1["id"])
      end)

    refute "model" in ids
    refute "collab" in ids
    context
  end

  step "the session starts", context do
    ctx = run_on_acme(context, "hello")
    Acp.await_runs(thread(ctx), 1)
    ctx
  end

  step "all its modes are offered", context do
    assert %{"options" => choices} = descriptor(model_options(), "mode")
    assert Enum.map(choices, & &1["id"]) == ["ask", "code", "debug"]
    assert Acp.assistant_text(thread(context)) =~ "Hello from acme"
    context
  end

  step "an agent with a single mode gets no such option", context do
    Acp.control(context, "acme", %{"legacyModes" => ["ask"]})
    assert Acp.check("acme")["status"] == "ready"
    refute descriptor(model_options(), "mode")
    context
  end

  step "{string} offers the same choices as its modes and as a thinking-level session option",
       %{args: [_]} = context do
    with_session_options(
      context,
      [select_option("thinking", "Thinking", ["low", "high"], %{"category" => "thought_level"})],
      %{"legacyModes" => ["low", "high"]}
    )
  end

  step "the choices are offered once, under the session option", context do
    assert [%{"id" => "thinking", "options" => choices}] =
             Enum.filter(context.descriptors, fn d ->
               Enum.any?(d["options"] || [], &(&1["id"] == "low"))
             end)

    assert Enum.map(choices, & &1["id"]) == ["low", "high"]
    context
  end

  step "no separate {string} option is added", %{args: [name]} = context do
    refute Enum.any?(context.descriptors, &(&1["label"] == name or &1["id"] == "mode"))
    context
  end

  step "{string} switches its session to the mode {string} by itself",
       %{args: [_, mode]} = context do
    ctx = run_on_acme(context, "switch yourself to #{mode}")
    assert %{"status" => "completed"} = List.last(Acp.await_runs(thread(ctx), 1))
    assert Acp.assistant_text(thread(ctx)) =~ "mode: #{mode}"
    ctx
  end

  step "the user sends {string} a message in the mode {string}", %{args: [_, mode]} = context do
    send_with_options(context, %{"mode" => mode})
  end

  step "{string} is asked to switch its session to the mode {string}",
       %{args: [_, mode]} = context do
    assert %{"status" => "completed"} = context.last_run

    assert [%{"modeId" => ^mode}] =
             for(
               %{"params" => params} <- Acp.requests(context, "acme", "session/set_mode"),
               do: params
             )

    assert config_sets(context, "mode") == []
    context
  end

  step "its {string} option now holds {string}", %{args: [name, value]} = context do
    assert %{"currentValue" => ^value} = Enum.find(model_options(), &(&1["label"] == name))
    context
  end

  step "the MC's log holds the reason without {string}", %{args: [secret]} = context do
    assert context.log =~ "rejected by the proxy"
    refute context.log =~ secret
    context
  end

  step "the MC's log holds the reason {string}", %{args: [reason]} = context do
    assert context.log =~ reason
    context
  end

  # --- what an approval grants ---------------------------------------------------------

  # Devin's plan exit: both approvals allow_once, bypass listed first (upstream #34474).
  @devin_plan_options [
    %{
      "optionId" => "plan_bypass",
      "name" => "Yes, implement plan and bypass permissions",
      "kind" => "allow_once"
    },
    %{
      "optionId" => "plan_accept_edits",
      "name" => "Yes, implement plan and accept edits",
      "kind" => "allow_once"
    },
    %{"optionId" => "reject_once", "name" => "No, plan needs changes", "kind" => "reject_once"}
  ]

  # One turn of "acme" asking `spec`'s permission (the fake's "permit"), on the thread
  # "Acme" in `ctx.mode`: answered with `decision` once it waits on the user, or left to
  # the access mode when `decision` is nil. Returns the context with the fake's report
  # of the turn (`:permit`): the answer it got, and that of the request after it.
  defp permit(ctx, spec, decision) do
    text = "permit " <> JSON.encode!(spec)

    {ctx, runs} =
      if Map.has_key?(ctx.threads, "Acme") do
        runs = length(Acp.runs(thread(ctx))) + 1
        {Acp.follow_up(ctx, "Acme", text), runs}
      else
        {run_on_acme(ctx, text, mode: ctx.mode), 1}
      end

    if decision do
      request =
        Acp.await_stream(thread(ctx), fn state ->
          Enum.find(
            HalC2.StreamState.list(state, "runtime-request"),
            &(&1["status"] == "pending")
          )
        end)

      {:ok, _} =
        HalC2.Orchestration.dispatch(%{
          "type" => "runtime-request.respond",
          "commandId" => "cmd-#{System.unique_integer([:positive])}",
          "threadId" => thread(ctx),
          "requestId" => request["id"],
          "decision" => decision
        })
    end

    Acp.await_runs(thread(ctx), runs)
    reports = Regex.scan(~r/permit: (\{.*\})/, Acp.assistant_text(thread(ctx)))
    [_, report] = List.last(reports)
    Map.update(ctx, :permits, [JSON.decode!(report)], &(&1 ++ [JSON.decode!(report)]))
  end

  defp assert_terminal_refused(report) do
    assert %{"code" => -32603, "message" => message} = report["then_answer"]
    assert message =~ "requires approval for terminal/create"
  end

  step "an ACP agent has not been granted execute permission in the current turn", context do
    context |> acme() |> Map.put(:mode, "approval-required")
  end

  # Each kind in a turn of its own, the agent asking for a terminal once it is approved.
  step "the user approves a {string} or {string} permission request from that agent",
       %{args: kinds} = context do
    Enum.reduce(kinds, context, fn kind, ctx ->
      spec = %{
        "toolCall" => %{"title" => "Change #{kind}", "kind" => kind},
        "options" => [
          %{"optionId" => "allow", "name" => "Allow", "kind" => "allow_once"},
          %{"optionId" => "always", "name" => "Always allow", "kind" => "allow_always"},
          %{"optionId" => "deny", "name" => "Deny", "kind" => "reject_once"}
        ],
        "then" => "terminal/create"
      }

      permit(ctx, spec, "acceptForSession")
    end)
  end

  step "the agent requests to create a terminal", context do
    assert length(context.permits) == 2
    assert Enum.all?(context.permits, &is_map_key(&1, "then_answer"))
    context
  end

  step "terminal creation is not auto-granted by that approval", context do
    for report <- context.permits do
      # The approval itself went through...
      assert %{"outcome" => %{"outcome" => "selected"}} = report["answer"]
      # ...and granted no terminal.
      assert_terminal_refused(report)
    end

    # The agent is offered terminals, so it is the approval that gave it none.
    [%{"params" => init} | _] = Acp.requests(context, "acme", "initialize")
    assert init["clientCapabilities"]["terminal"] == true
    context
  end

  # The fake announces the call and asks for it by id alone, then asks for a terminal.
  step "{string} announced a tool that does not run a command", %{args: [_]} = context do
    call = %{
      "title" => "Edit notes.md",
      "kind" => "edit",
      "locations" => [%{"path" => "notes.md"}]
    }

    context |> acme() |> Map.merge(%{mode: "approval-required", announced: call})
  end

  step "{string} asked permission naming only that tool call, and the user approved it",
       %{args: [_]} = context do
    spec = %{
      "toolCall" => context.announced,
      "bare" => true,
      "options" => [
        %{"optionId" => "allow", "name" => "Allow", "kind" => "allow_once"},
        %{"optionId" => "deny", "name" => "Deny", "kind" => "reject_once"}
      ],
      "then" => "terminal/create"
    }

    ctx = permit(context, spec, "accept")

    assert [%{"requestKind" => "file-change", "prompt" => "notes.md"}] =
             Acp.stream(thread(ctx))
             |> HalC2.StreamState.list("turn-item")
             |> Enum.filter(&(&1["type"] == "approval_request"))

    assert [%{"answer" => %{"outcome" => %{"optionId" => "allow"}}}] = ctx.permits
    ctx
  end

  # The approval is a command's in name only: the call has no kind.
  step "the user approved a tool {string} did not describe", %{args: [_]} = context do
    spec = %{
      "toolCall" => %{"title" => "Do something"},
      "options" => [%{"optionId" => "allow", "name" => "Allow", "kind" => "allow_once"}],
      "then" => "terminal/create"
    }

    ctx = context |> acme() |> Map.put(:mode, "approval-required") |> permit(spec, "accept")
    assert [%{"answer" => %{"outcome" => %{"optionId" => "allow"}}}] = ctx.permits
    ctx
  end

  step "{string} asks the client to run a command in a terminal", %{args: [_]} = context do
    assert [%{"then_answer" => _}] = context.permits
    context
  end

  step "the command is not covered by that approval", context do
    [report] = context.permits
    assert_terminal_refused(report)
    context
  end

  # --- forms -------------------------------------------------------------------------

  defp form(properties, fields \\ %{}) do
    Map.merge(
      %{
        "mode" => "form",
        "message" => "Set up the project",
        "requestedSchema" => %{"type" => "object", "properties" => properties}
      },
      fields
    )
  end

  # A turn of "acme" that asks `params` of the user, up to where it waits on them:
  # `:request` is the thread's pending request and `:questions` what it asks.
  defp ask_form(context, params) do
    text = "ask elicitation/create #{JSON.encode!(params)}"

    ctx =
      if Map.has_key?(context.threads, "Acme"),
        do: Acp.follow_up(context, "Acme", text),
        else: context |> acme() |> run_on_acme(text)

    request =
      Acp.await_stream(thread(ctx), fn state ->
        Enum.find(HalC2.StreamState.list(state, "runtime-request"), &(&1["status"] == "pending"))
      end)

    item = form_item(ctx, request)
    assert %{"type" => "user_input_request", "status" => "waiting"} = item
    Map.merge(ctx, %{request: request, questions: item["questions"]})
  end

  defp form_item(ctx, request) do
    Acp.stream(thread(ctx))
    |> HalC2.StreamState.list("turn-item")
    |> Enum.find(&(&1["requestId"] == request["id"]))
  end

  # Answers the open form; `:answers` is every answer "acme" got to what it asked, in order.
  defp answer_form(ctx, answers) do
    respond_form(ctx, %{"type" => "runtime-request.respond", "answers" => answers})
  end

  defp respond_form(ctx, command) do
    {:ok, _} =
      HalC2.Orchestration.dispatch(
        Map.merge(command, %{
          "commandId" => "cmd-#{System.unique_integer([:positive])}",
          "threadId" => thread(ctx),
          "requestId" => ctx.request["id"]
        })
      )

    form_answers(ctx)
  end

  # The turn carries on with the answer, and ends.
  defp form_answers(ctx) do
    runs = Acp.await_runs(thread(ctx), length(Acp.runs(thread(ctx))))
    assert Enum.all?(runs, &(&1["status"] == "completed"))

    answers =
      for %{"event" => "response", "id" => "ask-" <> _} = answer <- Acp.log(ctx, "acme"),
          do: answer["result"] || answer["error"]

    assert length(answers) == length(runs)
    Map.put(ctx, :answers, answers)
  end

  defp request_status(ctx, request),
    do: HalC2.StreamState.get(Acp.stream(thread(ctx)), "runtime-request")[request["id"]]["status"]

  step "{string} asks the user for a form with a text field, a choice and a yes-or-no field",
       %{args: [_]} = context do
    ask_form(
      context,
      form(%{
        "a_name" => %{"type" => "string", "title" => "Name", "description" => "Its name?"},
        "b_base" => %{
          "type" => "string",
          "oneOf" => [
            %{"const" => "pg", "title" => "PostgreSQL", "description" => "A server"},
            %{"const" => "sq", "title" => "SQLite"}
          ]
        },
        "c_seed" => %{"type" => "boolean", "title" => "Seed it"}
      })
    )
  end

  step "the user is asked one question per field", context do
    [%{"params" => init} | _] = Acp.requests(context, "acme", "initialize")
    assert init["clientCapabilities"]["elicitation"] == %{"url" => %{}, "form" => %{}}

    assert [
             %{"id" => "a_name", "header" => "Name", "question" => "Its name?", "options" => []},
             %{"id" => "b_base", "question" => "Set up the project", "multiSelect" => false},
             %{"id" => "c_seed", "header" => "Seed it"}
           ] = context.questions

    assert Enum.map(context.questions, & &1["allowCustomAnswer"]) == [true, false, false]
    context
  end

  step "the choice offers the form's options and the yes-or-no field offers {string} and {string}",
       %{args: [yes, no]} = context do
    [_, choice, seed] = context.questions

    assert choice["options"] == [
             %{"label" => "PostgreSQL", "description" => "A server"},
             %{"label" => "SQLite", "description" => "SQLite"}
           ]

    assert Enum.map(seed["options"], & &1["label"]) == [yes, no]
    context
  end

  step "a field without a title is headed by its position, such as {string}",
       %{args: [header]} = context do
    assert Enum.at(context.questions, 1)["header"] == header
    context
  end

  step "{string} asked the user to fill a form", %{args: [_]} = context do
    ask_form(
      context,
      form(%{
        "base" => %{"type" => "string", "oneOf" => [%{"const" => "pg", "title" => "PostgreSQL"}]},
        "name" => %{"type" => "string", "title" => "Name"}
      })
    )
  end

  step "the user answers every question", context do
    ctx = answer_form(context, %{"base" => "PostgreSQL", "name" => "acme-db"})
    Map.put(ctx, :accepted, %{"base" => "pg", "name" => "acme-db"})
  end

  step "the user dismisses every question", context do
    respond_form(context, %{"type" => "thread.user-input.dismiss"})
  end

  step "{string} is told the form was accepted, with the answers", %{args: [_]} = context do
    assert context.answers == [%{"action" => "accept", "content" => context.accepted}]
    assert request_status(context, context.request) == "resolved"
    context
  end

  step "{string} is told the form was cancelled", %{args: [_]} = context do
    assert context.answers == [%{"action" => "cancel"}]
    assert request_status(context, context.request) == "cancelled"
    context
  end

  step "{string} is told the form was declined", %{args: [_]} = context do
    ctx = form_answers(context)
    assert ctx.answers == [%{"action" => "decline"}]
    assert HalC2.StreamState.list(Acp.stream(thread(ctx)), "runtime-request") == []
    ctx
  end

  step "{string} asks the user for a form with a multi-select of {string} and {string}, a yes-or-no field and a number field",
       %{args: [_ | names]} = context do
    values = for name <- names, do: %{"const" => String.downcase(name), "title" => name}

    ask_form(
      context,
      form(%{
        "bases" => %{"type" => "array", "title" => "Databases", "items" => %{"anyOf" => values}},
        "seeded" => %{"type" => "boolean", "title" => "Seed it"},
        "version" => %{"type" => "number", "title" => "Version"}
      })
    )
  end

  step "the multi-select is one question that takes several of its options", context do
    assert [%{"id" => "bases", "multiSelect" => true, "options" => options}, _, _] =
             context.questions

    assert Enum.map(options, & &1["label"]) == ["PostgreSQL", "SQLite"]
    context
  end

  step "{string} is sent a list for the multi-select, true or false for the yes-or-no field and a number for the number field",
       %{args: [_]} = context do
    ctx =
      answer_form(context, %{
        "bases" => ["PostgreSQL", "SQLite"],
        "seeded" => "No",
        "version" => "16.5"
      })

    assert ctx.answers == [
             %{
               "action" => "accept",
               "content" => %{
                 "bases" => ["postgresql", "sqlite"],
                 "seeded" => false,
                 "version" => 16.5
               }
             }
           ]

    ctx
  end

  # In a turn of its own, each option picked by the name it is shown under.
  step "options whose values differ only by spaces or quotes stay apart", context do
    values = [" a", "a", ~s("a")]
    items = %{"type" => "string", "enum" => values}
    ctx = ask_form(context, form(%{"which" => %{"type" => "array", "items" => items}}))

    assert [%{"options" => options}] = ctx.questions
    labels = Enum.map(options, & &1["label"])
    assert length(labels) == 3 and Enum.uniq_by(labels, &String.trim/1) == labels

    ctx = answer_form(ctx, %{"which" => labels})
    assert %{"action" => "accept", "content" => %{"which" => ^values}} = List.last(ctx.answers)
    ctx
  end

  step "{string} asked the user to fill a form and the user left a required number invalid",
       %{args: [_]} = context do
    params = form(%{"port" => %{"type" => "integer", "title" => "Port"}})
    params = put_in(params["requestedSchema"]["required"], ["port"])
    context |> ask_form(params) |> answer_form(%{"port" => "the usual one"})
  end

  step "{string} asked the user to fill a form with a field kind no question can show",
       %{args: [_]} = context do
    fields = %{"name" => %{"type" => "string"}, "place" => %{"type" => "object"}}
    ask = "ask elicitation/create #{JSON.encode!(form(fields))}"
    context |> acme() |> run_on_acme(ask)
  end

  @databases [
    %{"const" => "pg", "title" => "PostgreSQL", "description" => "A server"},
    %{"const" => "sq", "title" => "SQLite", "description" => "One file"}
  ]
  @database_options [
    %{"label" => "PostgreSQL", "description" => "A server"},
    %{"label" => "SQLite", "description" => "One file"}
  ]

  defp database(fields \\ %{}) do
    Map.merge(
      %{
        "type" => "string",
        "title" => "Database",
        "description" => "Which database should it use?",
        "oneOf" => @databases
      },
      fields
    )
  end

  # The content "acme" got for `answers` to the form it asked last, or asks anew.
  defp form_content(ctx, answers, fields \\ %{}) do
    ctx = if ctx[:answers], do: ask_form(ctx, ctx.asked), else: ctx

    ctx =
      respond_form(
        ctx,
        Map.merge(%{"type" => "runtime-request.respond", "answers" => answers}, fields)
      )

    assert %{"action" => "accept", "content" => content} = List.last(ctx.answers)
    {content, ctx}
  end

  # As droid 0.90 asks (upstream #20417): the choice is required, and its last option
  # stands for the text beside it.
  step "Factory Droid asks the user a question with options and a field for another answer",
       context do
    other = %{"const" => "other", "title" => "Other"}

    params =
      form(%{
        "question_1" => database(%{"oneOf" => @databases ++ [other]}),
        "question_1_other" => %{"type" => "string", "title" => "Your own answer"}
      })

    params = put_in(params["requestedSchema"]["required"], ["question_1"])
    context |> ask_form(params) |> Map.put(:asked, params)
  end

  step "the user is asked one question with those options and a free answer", context do
    assert [
             %{
               "id" => "question_1",
               "header" => "Database",
               "question" => "Which database should it use?",
               "options" => @database_options,
               "multiSelect" => false,
               "allowCustomAnswer" => true
             }
           ] = context.questions

    context
  end

  step "Droid receives the chosen option, or the user's own words as another answer", context do
    {content, ctx} = form_content(context, %{"question_1" => "SQLite"})
    assert content == %{"question_1" => "sq"}
    {content, ctx} = form_content(ctx, %{"question_1" => "Oracle, on the old host"})

    assert content == %{
             "question_1" => "other",
             "question_1_other" => "Oracle, on the old host"
           }

    ctx
  end

  step "an OpenCode ACP agent sends an elicitation form with a {string} {string} choice property and a matching {string} free-form property",
       %{args: [choice, "oneOf", own]} = context do
    Map.put(
      context,
      :asked,
      form(%{choice => database(), own => %{"type" => "string", "title" => "Or your own"}})
    )
  end

  # Its question is in the title and the heading in the description (upstream #24012).
  step "an OMP ACP agent sends a single-choice elicitation form pairing {string} with {string}",
       %{args: [choice, own]} = context do
    question =
      database(%{"title" => "Which database should it use?", "description" => "Database"})

    typed = %{"type" => "string", "title" => "Other (type your own)"}
    Map.put(context, :asked, form(%{choice => question, own => typed}))
  end

  step "the MC converts the elicitation form into a pending user-input request", context do
    ctx = ask_form(context, context.asked)
    assert %{"kind" => "user_input", "status" => "pending"} = ctx.request
    ctx
  end

  step "the request contains a single question with the advertised choices and a custom-answer option",
       context do
    assert [%{"id" => "q0", "options" => @database_options, "allowCustomAnswer" => true}] =
             context.questions

    context
  end

  step "the request presents one question keeping the original header, question text and choice labels and descriptions",
       context do
    assert [
             %{
               "id" => "q0",
               "header" => "Database",
               "question" => "Which database should it use?",
               "options" => @database_options,
               "allowCustomAnswer" => true
             }
           ] = context.questions

    context
  end

  step "a custom answer routes back through {string} while preserving cancellation and attachment references",
       %{args: [own]} = context do
    {content, ctx} = form_content(context, %{"q0" => "Oracle"})
    assert content == %{own => "Oracle"}

    {:ok, %{"attachmentId" => id, "relativeUrl" => "/api/attachments/upload/" <> token}} =
      HalC2.Attachments.create_upload_url(%{
        "type" => "file",
        "name" => "schema.sql",
        "mimeType" => "text/plain",
        "sizeBytes" => 6
      })

    :ok = HalC2.Attachments.store(token, "tables")
    file = %{"type" => "file", "id" => id, "name" => "schema.sql", "sizeBytes" => 6}
    attached = %{"attachmentsByQuestionId" => %{"q0" => [file]}}
    {content, ctx} = form_content(ctx, %{"q0" => "Oracle"}, attached)
    assert [^own] = Map.keys(content)

    assert [_, path] =
             Regex.run(~r/\AOracle\n\nAttached file "schema.sql": (".+")\z/, content[own])

    assert File.read!(JSON.decode!(path)) == "tables"

    ctx =
      ctx |> ask_form(ctx.asked) |> respond_form(%{"type" => "thread.user-input.dismiss"})

    assert List.last(ctx.answers) == %{"action" => "cancel"}
    ctx
  end

  step "an ACP agent asks a form containing a single-choice field and its free-text {string} companion",
       %{args: [suffix]} = context do
    typed = %{"type" => "string", "title" => "Another"}
    Map.put(context, :asked, form(%{"base" => database(), ("base" <> suffix) => typed}))
  end

  step "the form is presented to the user", context do
    ask_form(context, context.asked)
  end

  step "the pair is folded into one question step with a custom text choice", context do
    assert [%{"id" => "base", "options" => @database_options, "allowCustomAnswer" => true}] =
             context.questions

    {content, ctx} = form_content(context, %{"base" => "Oracle"})
    assert content == %{"base__other" => "Oracle"}
    ctx
  end

  step "a multi-select field with a {string} companion still keeps both fields so options and custom text are both returned",
       %{args: [suffix]} = context do
    own = "bases" <> suffix

    params =
      form(%{
        "bases" => %{
          "type" => "array",
          "title" => "Databases",
          "items" => %{"anyOf" => @databases}
        },
        own => %{"type" => "string", "title" => "Another"}
      })

    ctx = context |> ask_form(params) |> Map.drop([:answers])

    assert [
             %{"id" => "bases", "multiSelect" => true, "allowCustomAnswer" => false},
             %{"id" => ^own, "options" => [], "allowCustomAnswer" => true}
           ] = ctx.questions

    {content, ctx} = form_content(ctx, %{"bases" => ["PostgreSQL", "SQLite"], own => "Oracle"})
    assert content == %{"bases" => ["pg", "sq"], own => "Oracle"}
    ctx
  end

  step "the thread runs {string} in full access", %{args: [_]} = context do
    context |> acme() |> Map.put(:mode, "full-access")
  end

  step "the thread runs {string} in approval required", %{args: [_]} = context do
    context |> acme() |> Map.put(:mode, "approval-required")
  end

  @tool_call "Allow the docs MCP server to run tool \"search\"?"

  # As Codex asks over ACP: nothing to fill in, and marked as the approval it is.
  step "{string} asks through a form whether it may call a tool of an MCP server",
       %{args: [_]} = context do
    params =
      form(%{}, %{
        "message" => @tool_call,
        "_meta" => %{"codex_approval_kind" => "mcp_tool_call"}
      })

    ask = "ask elicitation/create #{JSON.encode!(params)}"
    context |> Map.put(:asked, ask) |> run_on_acme(ask, mode: context.mode)
  end

  step "the call is approved without asking", context do
    ctx = form_answers(context)
    assert ctx.answers == [%{"action" => "accept", "content" => %{}}]
    assert HalC2.StreamState.list(Acp.stream(thread(ctx)), "runtime-request") == []
    ctx
  end

  step "the user is asked to approve the call", context do
    ctx = decide_call(context, "accept")
    assert ctx.answers == [%{"action" => "accept", "content" => %{}}]

    ctx = ctx |> Acp.follow_up("Acme", ctx.asked) |> decide_call("decline")
    assert List.last(ctx.answers) == %{"action" => "decline"}
    ctx
  end

  # Decides the call the user is asked about, which is an approval like any other.
  defp decide_call(ctx, decision) do
    request =
      Acp.await_stream(thread(ctx), fn state ->
        Enum.find(HalC2.StreamState.list(state, "runtime-request"), &(&1["status"] == "pending"))
      end)

    assert request["kind"] == "permission"

    assert %{"type" => "approval_request", "prompt" => @tool_call, "status" => "waiting"} =
             form_item(ctx, request)

    ctx = Map.put(ctx, :request, request)
    ctx = respond_form(ctx, %{"type" => "runtime-request.respond", "decision" => decision})

    decided = HalC2.StreamState.get(Acp.stream(thread(ctx)), "runtime-request")[request["id"]]
    assert %{"status" => "resolved", "decision" => ^decision} = decided
    assert %{"status" => "completed"} = form_item(ctx, request)
    ctx
  end

  step "the MC advertised form and URL requests to an ACP agent", context do
    acme(context)
  end

  step "the agent requests a response in a mode the MC did not advertise", context do
    ask_answer(context, "elicitation/create", %{"mode" => "voice", "message" => "Your name?"})
  end

  step "the request fails with invalid parameters \\(-32602\\) without asking the user",
       context do
    [%{"params" => init} | _] = Acp.requests(context, "acme", "initialize")
    assert init["clientCapabilities"]["elicitation"] == %{"url" => %{}, "form" => %{}}
    assert_voice_refused(context)
  end

  step "{string} asks the user for input in a way that is neither a form nor an address to open",
       %{args: [_]} = context do
    ask_answer(context, "elicitation/create", %{"mode" => "voice", "message" => "Your name?"})
  end

  step "{string} is told the request is invalid parameters \\(-32602\\) and the user is asked nothing",
       %{args: [_]} = context do
    assert_voice_refused(context)
  end

  step "{string} goes on with its turn", %{args: [_]} = context do
    assert [%{"status" => "completed"}] = Acp.await_runs(thread(context), 1)
    assert Acp.assistant_text(thread(context)) =~ "-32602"
    context
  end

  defp assert_voice_refused(context) do
    assert %{"code" => -32602, "message" => message} = context.answer["error"]
    assert message =~ "'voice' was not advertised"
    assert HalC2.StreamState.list(Acp.stream(thread(context)), "runtime-request") == []
    assert HalC2.Acp.UrlAuth.action("acme") == nil
    context
  end

  step "{string} asks the user for a form while the MC checks it", %{args: [_]} = context do
    ctx = acme(context, %{"formOnSession" => true})
    Map.put(ctx, :entry, Acp.check("acme"))
  end

  step "the check goes through and {string} is told the form is invalid parameters \\(-32602\\)",
       %{args: [_]} = context do
    assert context.entry["status"] == "ready"
    assert_form_refused(context, "probe-form")
    assert HalC2.Acp.UrlAuth.action("acme") == nil
    context
  end

  step "{string} asks the user for a form while the user signs in", %{args: [_]} = context do
    ctx =
      acme(context, %{"auth" => "file", "methods" => [@browser], "formOnAuthenticate" => true})

    start_sign_in(ctx, "acme-login")
  end

  step "the sign-in goes on to the page link and {string} is told the form is invalid parameters \\(-32602\\)",
       %{args: [_]} = context do
    {state, ctx} = await_phase(context, "waiting")
    assert %{"type" => "browser", "url" => "https://acme.test/login"} = state["interaction"]
    assert_form_refused(ctx, "auth-form")
    ctx
  end

  defp assert_form_refused(ctx, id) do
    assert [%{"error" => %{"code" => -32602, "message" => message}}] =
             Enum.filter(Acp.log(ctx, "acme"), &(&1["event"] == "response" and &1["id"] == id))

    assert message =~ "'form' was not advertised"
  end

  step "Devin offers bypass before its accept-edits option", context do
    context |> acme() |> Map.put(:mode, "approval-required")
  end

  step "Devin offers bypass before accept-edits in Full access", context do
    context |> acme() |> Map.put(:mode, "full-access")
  end

  step "the user approves the plan", context do
    permit(context, devin_plan(), "accept")
  end

  step "the MC automatically approves the plan", context do
    ctx = permit(context, devin_plan(), nil)
    assert HalC2.StreamState.list(Acp.stream(thread(ctx)), "runtime-request") == []
    ctx
  end

  step "Devin receives accept-edits and permission checks remain in force", context do
    assert [%{"answer" => answer}] = context.permits
    assert answer == %{"outcome" => %{"outcome" => "selected", "optionId" => "plan_accept_edits"}}
    context
  end

  step "it selects accept-edits", context do
    assert [%{"answer" => answer}] = context.permits
    assert answer == %{"outcome" => %{"outcome" => "selected", "optionId" => "plan_accept_edits"}}
    context
  end

  defp devin_plan,
    do: %{
      "toolCall" => %{"title" => "Exit plan mode", "kind" => "switch_mode"},
      "options" => @devin_plan_options
    }

  # --- an archive that links outside its folder ------------------------------------------

  # A bzip2 archive, unpacked by the system tar (which keeps a link to anywhere): its
  # command is a script of its own, and beside it a link to a file outside the install
  # folder, whose mode and content are noted to compare after.
  step "an ACP registry archive contains a symlink pointing to a file outside the install root",
       context do
    ctx = Acp.serve_registry(context)
    id = "acme"
    outside = Path.join([ctx.mc.home, "outside", "secret.txt"])
    File.mkdir_p!(Path.dirname(outside))
    File.write!(outside, "do not touch\n")
    File.chmod!(outside, 0o600)

    src = Path.join(ctx.mc.home, "outlink-src-#{System.unique_integer([:positive])}")
    Acp.wrapper(ctx, Path.join([src, "bin", id]), id)
    File.ln_s!(outside, Path.join([src, "bin", "helper"]))

    served = Path.join(ctx.acp.served, "#{id}.tar.bz2")
    {_, 0} = System.cmd("tar", ["-cjf", served, "-C", src, "."])
    sha = :crypto.hash(:sha256, File.read!(served)) |> Base.encode16(case: :lower)
    platform = HalC2.Acp.Catalog.platform()

    dist = %{
      "binary" => %{
        platform => %{
          "archive" => "#{ctx.acp.base}/#{id}.tar.bz2",
          "cmd" => "./bin/#{id}",
          "args" => ["--acp"],
          "sha256" => sha
        }
      }
    }

    base = Acp.acme_agent(ctx, id: id)
    ctx = Acp.publish(ctx, [%{base | "distribution" => dist}])
    Map.put(ctx, :outside, {outside, File.stat!(outside).mode, File.read!(outside)})
  end

  step "the MC installs the archive", context do
    prepare(context, "acme")
  end

  step "installation fails as an invalid archive", context do
    assert %{"reason" => "archive_invalid", "message" => message} =
             operation_error(context.reply)

    assert message == "ACP Registry archive links outside its installation directory."
    refute File.exists?(installed(context))
    context
  end

  step "the target file outside the install root is left untouched", context do
    {outside, mode, content} = context.outside
    assert File.stat!(outside).mode == mode
    assert File.read!(outside) == content
    context
  end
end
