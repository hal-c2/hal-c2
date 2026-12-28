defmodule HalC2.Steps.Providers.AcpRegistryReady do
  @moduledoc """
  Steps for `features/providers/acp-registry.feature`: what a registry agent needs before
  it can run, which is its install, its check and its sign-in. The general steps are in
  `acp_registry_steps.exs`; the fixtures are its own (`HalC2.Test.AcpFixtures`).
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions

  alias HalC2.Acp.{Catalog, InstallLock}
  alias HalC2.Test.AcpFixtures, as: Acp
  alias HalC2.Test.{ArchiveServer, CallTrace, Mc, Wait}
  alias HalC2.Test.Mc.{Terminal, World}

  @terminal %{
    "id" => "acme-terminal",
    "name" => "Sign in in a terminal",
    "type" => "terminal",
    "args" => ["login"]
  }

  # --- helpers -------------------------------------------------------------------------

  defp ops(ctx) do
    if Map.has_key?(ctx.clients, "ops"),
      do: ctx,
      else: World.put_client(ctx, "ops", Mc.connect(ctx.mc))
  end

  defp prepare(ctx, id) do
    {reply, ctx} =
      World.call(ops(ctx), "server.prepareAcpRegistryAgent", %{"agentId" => id}, "ops")

    Map.put(ctx, :reply, reply)
  end

  # Installed for real, and run from there rather than as the fixture's stand-in.
  defp install_and_run(ctx, id) do
    ctx = prepare(ctx, id)
    assert {:ok, %{"prepared" => true}} = ctx.reply
    commands = Application.get_env(:hal_c2, :acp_commands, %{})
    World.put_app_env(:acp_commands, Map.delete(commands, id))
    ctx
  end

  defp installed(ctx, id \\ "acme"),
    do: Path.join([ctx.mc.home, "tools", id, "2.0.0", Catalog.platform(), "bin", id])

  # The registry entry of `id` with its archive somewhere else, and no checksum.
  defp archived_at(agent, url) do
    target = ["distribution", "binary", Catalog.platform()]
    agent |> put_in(target ++ ["archive"], url) |> update_in(target, &Map.delete(&1, "sha256"))
  end

  defp lower_limits(limits), do: World.put_app_env(:acp_install_limits, limits)

  # --- installing ----------------------------------------------------------------------

  step "the registry agent {string} is still downloading", %{args: [id]} = context do
    url = ArchiveServer.start(:stalls)
    other = context |> Acp.acme_agent(id: id) |> archived_at(url)
    ctx = context |> Acp.publish([Acp.acme_agent(context), other]) |> install_and_run("acme")

    CallTrace.calls({HalC2.Acp.Download, :save, 6}, [[url, :_, :_, :_, :_, :_]])
    download = Task.async(fn -> Catalog.prepare(%{"agentId" => id}) end)
    assert_receive {:trace, _, :call, _}, Wait.ms()
    Map.put(ctx, :download, download)
  end

  step "the user starts a thread on {string}", %{args: [id]} = context do
    Acp.launch(context, "On #{id}", id, "hello")
  end

  step "{string} answers without waiting for {string} to finish installing",
       %{args: [id, other]} = context do
    thread = context.threads["On #{id}"]
    assert [%{"status" => "completed"}] = Acp.await_runs(thread, 1)
    assert Acp.assistant_text(thread) =~ "Hello from #{id}"

    assert Task.yield(context.download, 0) == nil
    refute File.exists?(installed(context, other))
    Task.shutdown(context.download, :brutal_kill)
    context
  end

  step "the download of {string} is larger than 1 GB", %{args: [id]} = context do
    download(context, id, {:announces, 1024 * 1024 * 1024 + 1}, %{})
  end

  # The MC's limit is 20 minutes; the scenario waits out one of its own.
  step "the download of {string} is not answered in 20 minutes", %{args: [id]} = context do
    assert Catalog.limits().answer_ms == 20 * 60_000
    download(context, id, :silent, %{answer_ms: 50})
  end

  step "the download of {string} stalls while being read", %{args: [id]} = context do
    download(context, id, :stalls, %{read_ms: 50})
  end

  defp download(context, id, answer, limits) do
    ctx = Acp.serve_registry(context)
    lower_limits(limits)
    agent = Acp.acme_agent(ctx, id: id, version: "1.2.0")
    ctx |> Acp.publish([archived_at(agent, ArchiveServer.start(answer))]) |> prepare(id)
  end

  step "another install of {string} holds the install lock and makes no progress",
       %{args: [id]} = context do
    test = self()

    holder =
      ExUnit.Callbacks.start_supervised!(
        {Task,
         fn ->
           InstallLock.run(id, 0, fn ->
             send(test, {:install_held, id})
             Process.sleep(:infinity)
           end)
         end}
      )

    assert_receive {:install_held, ^id}, Wait.ms()
    context |> Acp.publish() |> Map.put(:install_holder, holder)
  end

  # The MC's limit is 30 seconds; the scenario waits out one of its own.
  step "the user installs {string} and 30 seconds pass", %{args: [id]} = context do
    assert Catalog.limits().lock_ms == 30_000
    lower_limits(%{lock_ms: 50})
    prepare(context, id)
  end

  step "adding {string} fails saying it timed out waiting for the install lock",
       %{args: [id]} = context do
    message = "Timed out waiting for ACP Registry install lock #{id}."
    assert {:error, ^message, %{"_tag" => "AcpRegistryOperationError"}} = context.reply
    refute File.exists?(installed(context))
    context
  end

  # The MC's lock belongs to the process that installs and goes with it, so what an
  # install that died left behind is taken over at once, not only after five minutes.
  step "a lock left behind for more than five minutes is taken over", context do
    ref = Process.monitor(context.install_holder)
    Process.exit(context.install_holder, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}, Wait.ms()

    ctx = prepare(context, "acme")
    assert {:ok, %{"prepared" => true}} = ctx.reply
    assert File.regular?(installed(ctx))
    ctx
  end

  step "npx is only on the path set in the environment variables of the {string} instance",
       %{args: [id]} = context do
    ctx = context |> ops() |> Acp.serve_registry()
    dist = %{"npx" => %{"package" => "@acme/agent@2.0.0", "args" => ["--acp"]}}
    Acp.publish(ctx, [Acp.acme_agent(ctx, id: id, dist: dist)])

    # The MC's own path keeps python3, which runs the fake agent, and has no npm or npx.
    # `AcpFixtures.ready/1` puts it back after the scenario.
    mc_path = Path.join(ctx.mc.home, "mc-bin")
    File.mkdir_p!(mc_path)

    # The interpreter itself: a version manager's stand-in would look for its own tools.
    {python, 0} = System.cmd("python3", ["-c", "import sys; print(sys.executable)"])
    File.ln_s!(String.trim(python), Path.join(mc_path, "python3"))

    for tool <- ~w(sh mkdir cp),
        do: File.ln_s!(System.find_executable(tool), Path.join(mc_path, tool))

    own = Path.join(ctx.mc.home, "instance-bin")
    Acp.wrapper(ctx, Path.join(own, "agent"), id)

    for tool <- ~w(npm npx) do
      File.write!(Path.join(own, tool), """
      #!/bin/sh
      root="$npm_config_prefix/lib/node_modules/@acme/agent"
      mkdir -p "$root" "$npm_config_prefix/bin"
      echo '{"name":"@acme/agent","version":"2.0.0","bin":{"agent":"x"}}' > "$root/package.json"
      cp "${0%/*}/agent" "$npm_config_prefix/bin/agent"
      """)

      File.chmod!(Path.join(own, tool), 0o755)
    end

    System.put_env("PATH", mc_path)
    assert System.find_executable("npx") == nil and System.find_executable("npm") == nil

    Acp.add_registry_instance(id, id, %{
      "environment" => [%{"name" => "PATH", "value" => own <> ":" <> mc_path}]
    })

    Map.put(ctx, :auth_instance, id)
  end

  step "{string} is found ready to run through npx", %{args: [id]} = context do
    assert %{"installed" => true, "status" => "ready", "availability" => "available"} =
             context.entry

    # Its models come from the agent the check started, out of the package.
    assert Enum.any?(context.entry["models"], &(&1["slug"] == "acme/fast"))
    assert {:ok, [exe, "--acp"], _env} = HalC2.Acp.command(id)
    assert exe =~ ~r{/tools/#{id}/2\.0\.0/npm/bin/agent$}
    context
  end

  step "one client is uninstalling {string}", %{args: [id]} = context do
    ctx = context |> Acp.publish() |> prepare(id)
    assert {:ok, %{"prepared" => true}} = ctx.reply

    # The uninstall waits its turn: this process holds the agent's install lock.
    lock = {{InstallLock, id}, self()}
    true = :global.set_lock(lock, [node()])
    CallTrace.calls({InstallLock, :run, 3}, [[id, :_, :_]])
    uninstall = Task.async(fn -> Catalog.uninstall(%{"agentId" => id}) end)
    pid = uninstall.pid
    assert_receive {:trace, ^pid, :call, _}, Wait.ms()
    Map.merge(ctx, %{uninstall: uninstall, install_lock: lock})
  end

  # From the process that holds the lock, so it runs before the uninstall does.
  step "another client prepares {string} before the uninstall runs", %{args: [id]} = context do
    assert {:ok, %{"prepared" => true}} = Catalog.prepare(%{"agentId" => id})
    :global.del_lock(context.install_lock, [node()])
    context
  end

  step "the files prepared for {string} are kept", %{args: [id]} = context do
    assert {:ok, %{"agentId" => ^id, "removed" => false}} =
             Task.await(context.uninstall, Wait.ms())

    assert File.regular?(installed(context, id))
    context
  end

  step "the user opens a terminal in HAL-C2", context do
    # The scenario's agent runs as a stand-in; its files are what a terminal finds.
    ctx = prepare(context, "acme")
    assert {:ok, %{"prepared" => true}} = ctx.reply
    {_snapshot, ctx} = Terminal.open!(ctx)
    {_snapshot, ctx} = Terminal.attach!(ctx, "default")
    ctx
  end

  step "the command of {string} is found on the terminal's path", %{args: [id]} = context do
    {output, ctx} = Terminal.run(context, "default", "command -v #{id}")
    # A narrow terminal wraps the path.
    assert String.replace(output, ["\r", "\n"], "") =~ installed(ctx, id)
    ctx
  end

  step "the listing of the archive downloaded for {string} is larger than 1 MB",
       %{args: [id]} = context do
    ctx = Acp.serve_registry(context)
    served = Path.join(ctx.acp.served, "#{id}.tar")
    script = Acp.wrapper(ctx, Path.join([ctx.mc.home, "long-src", id]), id)
    folder = Enum.map_join(1..4, "/", fn _ -> String.duplicate("d", 200) end)
    names = for n <- 1..1400, do: "#{folder}/#{n}"
    assert names |> Enum.map(&(byte_size(&1) + 1)) |> Enum.sum() > 1024 * 1024

    entries = [
      {~c"bin/#{id}", to_charlist(script)} | Enum.map(names, &{to_charlist(&1), "x"})
    ]

    :ok = :erl_tar.create(to_charlist(served), entries)
    {_, 0} = System.cmd("bzip2", [served])
    agent = Acp.acme_agent(ctx, id: id)
    Acp.publish(ctx, [archived_at(agent, "#{ctx.acp.base}/#{id}.tar.bz2")])
  end

  step "nothing is unpacked", context do
    assert [context.mc.home, "tools", "**"]
           |> Path.join()
           |> Path.wildcard(match_dot: true)
           |> Enum.filter(&File.regular?/1) == []

    context
  end

  step "a registry instance has no agent chosen", context do
    ctx = Acp.publish(context)
    Acp.add_registry_instance("acme", nil)
    ctx
  end

  step "a thread starts a session on that instance", context do
    ctx = Acp.launch(context, "Unchosen", "acme", "hello")
    thread = ctx.threads["Unchosen"]
    assert [%{"status" => "failed"}] = Acp.await_runs(thread, 1)

    [error] =
      for session <- HalC2.StreamState.list(Acp.stream(thread), "provider-session"),
          error = session["lastError"],
          do: error

    Map.put(ctx, :reply, {:error, error, nil})
  end

  # --- checking ------------------------------------------------------------------------

  step "the ACP Registry agent {string} has added a model since HAL-C2 last read its models",
       %{args: [id]} = context do
    ctx = context |> ops() |> Acp.serve_registry()
    ctx = ctx |> Acp.publish([Acp.acme_agent(ctx, id: id)]) |> Acp.run_as(id, id)
    Acp.control(ctx, id, %{"models" => [["devin/one", "One"]]})
    Acp.add_registry_instance(id, id)
    assert ["devin/one"] = offered(Acp.check(id))

    Acp.control(ctx, id, %{"models" => [["devin/one", "One"], ["devin/two", "Two"]]})
    Map.put(ctx, :auth_instance, id)
  end

  step "the user refreshes the provider", context do
    input = %{"instanceId" => context.auth_instance}

    {{:ok, %{"providers" => providers}}, ctx} =
      World.call(context, "server.refreshProviders", input, "ops")

    Map.put(ctx, :entry, Enum.find(providers, &(&1["instanceId"] == context.auth_instance)))
  end

  step "the new model is offered", context do
    assert "devin/two" in offered(context.entry)
    context
  end

  # The check the scenario made is over. The one here is held while the agent opens its
  # session, which is how a client finds an instance the MC has not read before.
  step "the instance is listed as ready at once with {string}", %{args: [message]} = context do
    ctx = watch_acme(context)
    hold = Path.join(Acp.dir(ctx), "session.hold")
    {_, 0} = System.cmd("mkfifo", [hold])

    Acp.control(ctx, "acme", %{
      "sessionHold" => hold,
      "auth" => "file",
      "methods" => [@terminal],
      "commands" => [%{"name" => "plan", "description" => "Plan it"}],
      "announceCommands" => 0
    })

    File.write!(Path.join(Acp.dir(ctx), "acme.auth"), "signed in")
    check_limits(%{commands_ms: Wait.ms()})
    HalC2.Acp.forget("acme")

    assert %{"status" => "ready", "installed" => true, "message" => ^message} =
             entry = Acp.provider("acme")

    refute entry["availability"] == "unavailable"
    refute entry["auth"]["canLogout"] == true
    assert offered(entry) == [] and entry["slashCommands"] in [nil, []]
    Map.put(ctx, :session_hold, hold)
  end

  step "its sign-in state, models and commands follow when the agent has answered", context do
    # Returns once the agent, at its session, reads the line.
    File.write!(context.session_hold, "go\n")
    # The check before this one found models and no commands, and a frame of it may come late.
    answered? = &(offered(&1) != [] and &1["slashCommands"] not in [nil, []])
    {entry, ctx} = await_acme(context, answered?)
    # That it answers does not say the user signed in, only that signing out is offered.
    assert %{"status" => "ready", "auth" => %{"status" => "unknown", "canLogout" => true}} = entry
    assert entry["setup"]["canAuthenticate"] == true
    assert offered(entry) == ["acme/fast", "acme/smart"]
    assert [%{"name" => "plan"}] = entry["slashCommands"]
    refute entry["message"]
    ctx
  end

  step "the test session the MC opens to read its models fails", context do
    Acp.control(context, "acme", %{
      "sessionError" => "acme is busy",
      "sessionErrorCode" => -32_603
    })

    Map.put(context, :entry, Acp.check("acme"))
  end

  step "the instance stays usable and shows the failure as a warning", context do
    assert %{"status" => "warning", "installed" => true, "message" => message} = context.entry
    assert message =~ "acme is busy"
    refute context.entry["availability"] == "unavailable"
    assert offered(context.entry) == ["acme/fast", "acme/smart"]

    Acp.control(context, "acme", %{"sessionError" => nil})
    ctx = Acp.launch(context, "After the check", "acme", "hello")
    assert [%{"status" => "completed"}] = Acp.await_runs(ctx.threads["After the check"], 1)
    ctx
  end

  # The MC's limit is 60 seconds; the scenario waits out one of its own.
  step "{string} takes more than 60 seconds to start", %{args: [id]} = context do
    assert HalC2.Acp.check_limits().session_ms == 60_000
    check_limits(%{session_ms: 300})
    acme(context, id, %{"silent" => ["initialize"]})
  end

  step "the instance shows {string}", %{args: [message]} = context do
    assert %{"status" => "warning", "message" => ^message} = context.entry
    context
  end

  step "the MC read the models and commands of {string} five minutes ago",
       %{args: [id]} = context do
    now = :atomics.new(1, [])
    World.put_app_env(:acp_check_clock, fn -> :atomics.get(now, 1) end)

    ctx =
      acme(context, id, %{
        "methods" => [@terminal],
        "commands" => [%{"name" => "plan"}],
        "announceCommands" => 0
      })

    check_limits(%{commands_ms: Wait.ms()})
    entry = Acp.check(id)
    assert offered(entry) == ["acme/fast", "acme/smart"]
    assert [%{"name" => "plan"}] = entry["slashCommands"]
    :atomics.add(now, 1, :timer.minutes(5))

    # What only a check made from now on finds.
    Acp.control(ctx, id, %{"models" => [["acme/new", "New"]], "commands" => [%{"name" => "ship"}]})

    ctx
  end

  step "the MC checks the instance again", context do
    ctx = Map.put(context, :launched, length(Acp.launches(context, "acme")))
    automatic_check()
    ctx
  end

  step "{string} is not started for the check", %{args: [id]} = context do
    assert length(Acp.launches(context, id)) == context.launched
    entry = Acp.provider(id)
    assert %{"status" => "ready"} = entry
    assert offered(entry) == ["acme/fast", "acme/smart"]
    assert [%{"name" => "plan"}] = entry["slashCommands"]
    context
  end

  step "a check that failed or found the user signed out is never reused", context do
    for {code, auth} <- [{-32_603, "unknown"}, {-32_000, "unauthenticated"}] do
      Acp.control(context, "acme", %{"sessionError" => "no session", "sessionErrorCode" => code})
      entry = Acp.check("acme")
      refute entry["status"] == "ready"
      assert entry["auth"]["status"] == "unauthenticated" == (auth == "unauthenticated")

      launched = length(Acp.launches(context, "acme"))
      automatic_check()
      assert length(Acp.launches(context, "acme")) == launched + 1
    end

    context
  end

  step "the registry publishes a new version of {string}", %{args: [id]} = context do
    Acp.publish(context, [Acp.acme_agent(context, id: id, version: "2.1.0")])
  end

  step "the user changes a model provider of {string}", %{args: [id]} = context do
    input = %{
      "instanceId" => id,
      "projectId" => World.project(context).id,
      "providerId" => "openai",
      "apiType" => "openai",
      "baseUrl" => "https://p.acme.test/v1"
    }

    {_, ctx} = World.call!(context, "server.setAcpRegistryProvider", input, "ops")
    ctx
  end

  step "the next check starts {string} and reads them again", %{args: [id]} = context do
    ctx = finish_sign_in(context)
    automatic_check()
    entry = Acp.provider(id)
    assert offered(entry) == ["acme/new"]
    assert [%{"name" => "ship"}] = entry["slashCommands"]
    ctx
  end

  # A sign-in waits in the agent's own terminal for what the user types.
  defp finish_sign_in(%{interaction: %{"type" => "terminal"} = interaction} = ctx) do
    {_, ctx} =
      World.call!(
        ctx,
        "provider.auth.respond",
        %{
          "instanceId" => "acme",
          "flowId" => ctx.flow,
          "interactionId" => interaction["id"],
          "response" => %{"type" => "terminal", "data" => "ok\n"}
        },
        "ops"
      )

    done? = &(&1["flowId"] == ctx.flow and &1["phase"] == "succeeded")
    {_, ctx} = Acp.await_auth(ctx, "acme", done?)
    ctx
  end

  defp finish_sign_in(ctx), do: ctx

  # The MC's wait is half a second; the scenario gives an agent that announces its
  # commands as long as this machine needs, and one that does not a wait of its own.
  step "{string} announces its commands shortly after a session starts",
       %{args: [id]} = context do
    limits = Application.get_env(:hal_c2, :acp_check_limits)
    Application.delete_env(:hal_c2, :acp_check_limits)
    assert HalC2.Acp.check_limits().commands_ms == 500
    Application.put_env(:hal_c2, :acp_check_limits, limits)

    check_limits(%{commands_ms: Wait.ms()})
    commands = [%{"name" => "plan", "description" => "Plan it"}]
    acme(context, id, %{"commands" => commands, "announceCommands" => 0.05})
  end

  step "commands announced within half a second of the test session starting are listed",
       context do
    assert [%{"name" => "plan", "description" => "Plan it"}] = context.entry["slashCommands"]
    context
  end

  step "the check does not wait longer than that for an agent that announces none", context do
    check_limits(%{commands_ms: 50})
    Acp.control(context, "acme", %{"announceCommands" => nil})
    check = Task.async(fn -> Acp.check("acme") end)
    entry = Task.await(check, Wait.ms())
    assert %{"status" => "ready", "models" => [_ | _]} = entry
    assert entry["slashCommands"] in [nil, []]
    context
  end

  step "the agent {string} keeps a history of its sessions", %{args: [id]} = context do
    acme(context, id, %{"keepHistory" => true})
  end

  step "the session the check opened is deleted", context do
    assert [%{"pid" => pid}] = Acp.requests(context, "acme", "session/new")
    session = "acme-#{pid}-1"

    assert [%{"pid" => ^pid, "params" => %{"sessionId" => ^session}}] =
             Acp.requests(context, "acme", "session/delete")

    context
  end

  step "{string}'s history holds no session from the check", %{args: [id]} = context do
    input = %{"instanceId" => id, "projectId" => World.project(context).id}
    {reply, ctx} = World.call!(context, "server.listAcpRegistrySessions", input, "ops")
    assert reply["sessions"] == []
    ctx
  end

  # The registry instance `id`, run as the fake agent of that name with `control`.
  defp acme(ctx, id, control) do
    # Connected first: a client connecting reads every message the test process gets.
    ctx = ctx |> ops() |> Acp.publish() |> Acp.run_as(id, id)
    Acp.control(ctx, id, control)
    Acp.add_registry_instance(id, id)
    Map.put(ctx, :auth_instance, id)
  end

  # Put back when the scenario ends, whether the fixture is up yet or not: set before
  # `Acp.ready/1` read what to restore, a plain `Application.put_env/3` outlived it.
  defp check_limits(limits) do
    current = Application.get_env(:hal_c2, :acp_check_limits, %{})
    World.put_app_env(:acp_check_limits, Map.merge(current, limits))
  end

  # The MC's own check of every provider, now rather than when its clock comes round.
  defp automatic_check do
    test = self()
    handler = {__MODULE__, make_ref()}
    event = [:hal_c2, :model_refresh, :read]
    :telemetry.attach(handler, event, fn _, _, read, _ -> send(test, {handler, read}) end, nil)
    options = [interval: :timer.minutes(15), retry: :timer.minutes(15)]
    refresh = ExUnit.Callbacks.start_supervised!({HalC2.ModelRefresh, options})
    :sys.replace_state(refresh, &%{&1 | full_at: System.monotonic_time(:millisecond)})
    send(refresh, :tick)
    assert_receive {^handler, %{action: :full}}, Wait.ms()
    :telemetry.detach(handler)
    :ok = ExUnit.Callbacks.stop_supervised(HalC2.ModelRefresh)
  end

  # Subscribes the default client to its config, so provider changes arrive as frames.
  defp watch_acme(ctx) do
    sub = 3000 + System.unique_integer([:positive])
    config = %{"type" => "config", "mc" => Atom.to_string(node())}
    client = Mc.sub(World.client(ctx, "default"), sub, config)
    {_, client} = Mc.await(client, &(&1["t"] == "config" and &1["id"] == sub))
    ctx |> World.put_client("default", client) |> Map.put(:config_sub, sub)
  end

  defp await_acme(ctx, fun) do
    acme = fn frame -> Enum.find(frame["providers"], &(&1["instanceId"] == "acme")) end

    {frame, client} =
      Mc.await(
        World.client(ctx, "default"),
        &(&1["t"] == "config.providers" and &1["id"] == ctx.config_sub and fun.(acme.(&1)))
      )

    {acme.(frame), World.put_client(ctx, "default", client)}
  end

  # Without the entry that stands for the agent's own choice.
  defp offered(entry), do: for(%{"slug" => slug} <- entry["models"], slug != "default", do: slug)

  # --- an install that cannot be looked up -----------------------------------------------

  # The scenario's reason stands for whatever the lookup said: here the registry answers
  # with something that is no registry.
  step "looking up how {string} is installed fails with the reason {string}",
       %{args: [id, reason]} = context do
    ctx = Acp.publish(context, [])
    File.write!(Path.join(ctx.acp.served, "registry.json"), "<html>not a registry</html>")
    Acp.add_registry_instance(id, id)
    assert {:error, %{"message" => said}} = Catalog.search(%{"query" => id})
    Map.put(ctx, :lookup_failed, {reason, said})
  end

  step "{string} is shown with {string}", %{args: [_, message]} = context do
    {reason, said} = context.lookup_failed
    assert said == "ACP Registry returned invalid JSON."
    assert context.entry["message"] == String.replace(message, reason, said)
    refute context.entry["status"] == "ready"
    context
  end
end
