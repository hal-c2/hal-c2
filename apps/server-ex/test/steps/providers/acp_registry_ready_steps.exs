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
    Application.put_env(:hal_c2, :acp_commands, Map.delete(commands, id))
    ctx
  end

  defp installed(ctx, id \\ "acme"),
    do: Path.join([ctx.mc.home, "tools", id, "2.0.0", Catalog.platform(), "bin", id])

  # The registry entry of `id` with its archive somewhere else, and no checksum.
  defp archived_at(agent, url) do
    target = ["distribution", "binary", Catalog.platform()]
    agent |> put_in(target ++ ["archive"], url) |> update_in(target, &Map.delete(&1, "sha256"))
  end

  defp lower_limits(limits), do: Application.put_env(:hal_c2, :acp_install_limits, limits)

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

  # Without the entry that stands for the agent's own choice.
  defp offered(entry), do: for(%{"slug" => slug} <- entry["models"], slug != "default", do: slug)
end
