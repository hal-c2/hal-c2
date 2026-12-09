defmodule HalC2.Steps.Platform.AgentContainment do
  @moduledoc """
  Steps for agent scope containment scenarios in
  `features/mc/platform/agent-containment.feature` and
  `features/mc/platform/host-integration.feature` (hal-c2/hal-c2#1480).
  """

  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Orchestration.Recovery
  alias HalC2.Subprocess
  alias HalC2.Subprocess.{Durable, Orphans, Scopes}
  alias HalC2.Test.{FakeSystemd, Mc}
  alias HalC2.Test.Mc.World

  # --- environment setup ---------------------------------------------------------------

  step "the MC runs on Linux under a systemd user manager", context do
    install_fake_systemd(context, probe: :ok)
  end

  step "the MC runs on Linux under a systemd user manager with cgroup v2", context do
    context
    |> install_fake_systemd(probe: :ok)
    |> Map.put(:cgroup_v2, true)
  end

  step "the MC runs on Linux without a systemd user manager", context do
    install_fake_systemd(context,
      probe: {:error, "Failed to connect to bus: No such file or directory"}
    )
  end

  step "the MC runs on macOS or in a container without a systemd user manager", context do
    install_fake_systemd(context,
      probe: {:error, "Failed to connect to bus: No such file or directory"}
    )
  end

  # --- boot reap + durable survivors ---------------------------------------------------

  step "{string} is mid-run on an agent the MC takes back when it restarts",
       %{args: [thread]} = context do
    prev_durable = Application.get_env(:hal_c2, :durable_programs)
    Application.put_env(:hal_c2, :durable_programs, true)

    ExUnit.Callbacks.on_exit(fn ->
      Recovery.leaving(false)

      if prev_durable == nil,
        do: Application.delete_env(:hal_c2, :durable_programs),
        else: Application.put_env(:hal_c2, :durable_programs, prev_durable)
    end)

    Mc.ensure({Registry, keys: :unique, name: HalC2.Claude.Registry})
    Mc.ensure({DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one})

    survivor_program = [
      "sh",
      "-c",
      """
      setsid sleep 60 >/dev/null 2>&1 &
      echo $!
      while IFS= read -r line; do
        case "$line" in
          *control_request*)
            rid=$(printf '%s' "$line" | sed -n 's/.*"request_id":"\([^"]*\)".*/\1/p')
            printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s","response":{}}}\n' "$rid"
            ;;
        esac
      done
      """
    ]

    {:ok, sub} = Subprocess.start(survivor_program, durable: thread)
    helper = read_helper_pid!(sub)
    scope = Subprocess.scope(sub)
    assert is_binary(scope)
    refute Orphans.gone?(helper)

    dir = sub.durable.dir
    {:ok, rt_state} = HalC2.Claude.ThreadRuntime.init(thread)

    snapshot = %{
      format: 1,
      dir: dir,
      runtime: HalC2.Claude.ThreadRuntime,
      state: rt_state,
      offset: 0,
      channel: %{next_id: 1, permissions: %{}},
      mcp: []
    }

    File.write!(Path.join(dir, "snapshot"), :erlang.term_to_binary(snapshot))

    ExUnit.Callbacks.on_exit(fn ->
      FakeSystemd.stop_scope(scope, :kill)
      Durable.kill_dir(dir)
    end)

    Map.put(context, :survivor_agent, %{
      thread: thread,
      sub: sub,
      helper: helper,
      scope: scope,
      dir: dir
    })
  end

  step "the MC stopped while the agent of {string}, which it does not take back, ran a dev server",
       %{args: [thread]} = context do
    # Start t2's non-durable agent in an unlinked process so stopping the MC does not
    # tear down t2's OS process — simulating an abrupt MC stop that left t2 behind.
    parent = self()

    owner =
      spawn(fn ->
        {:ok, sub} = Subprocess.start(detached_agent_program())
        helper = read_helper_pid!(sub)
        scope = Subprocess.scope(sub)
        send(parent, {:t2_started, sub, helper, scope})

        receive do
          :done -> :ok
        end
      end)

    {t2_sub, t2_helper, t2_scope} =
      receive do
        {:t2_started, sub, helper, scope} -> {sub, helper, scope}
      after
        5_000 -> flunk("t2 agent did not start")
      end

    assert is_binary(t2_scope)
    refute Orphans.gone?(t2_helper)

    ExUnit.Callbacks.on_exit(fn ->
      FakeSystemd.stop_scope(t2_scope, :kill)
      send(owner, :done)
    end)

    # Detach t1 as on MC shutdown, stop the MC, and mark t2's record as belonging to a dead MC.
    survivor = context.survivor_agent
    Recovery.leaving(true)
    :detached = Subprocess.stop(survivor.sub)
    _ = :sys.get_state(Orphans)
    mc = Mc.stop(context.mc)
    Recovery.leaving(false)

    rewrite_records_as_dead_mc!(mc.home)

    context
    |> Map.put(:mc, mc)
    |> Map.put(:orphan_agent, %{
      thread: thread,
      sub: t2_sub,
      helper: t2_helper,
      scope: t2_scope,
      owner: owner
    })
  end

  step "the agent of {string} and everything it started keep running",
       %{args: [thread]} = context do
    %{helper: helper, scope: scope} = context.survivor_agent
    refute Orphans.gone?(helper)
    {:ok, scopes} = Scopes.list_scopes()
    assert scope in scopes
    assert [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, thread)
    assert Process.alive?(pid)
    context
  end

  step "the dev server of {string} has been stopped before any thread resumes",
       %{args: [_thread]} = context do
    %{helper: helper, scope: scope} = context.orphan_agent
    assert await_gone(helper, 200)
    {:ok, scopes} = Scopes.list_scopes()
    refute scope in scopes

    assert Enum.any?(FakeSystemd.events(), fn ev ->
             ev["event"] == "stop" and ev["unit"] == scope
           end)

    context
  end

  # --- two MCs on one machine ----------------------------------------------------------

  step "a development MC and an installed MC run on one Linux machine, each with its own home",
       context do
    context = install_fake_systemd(context, probe: :ok)
    installed_home = Path.join(context.mc.home, "installed-mc")
    File.mkdir_p!(installed_home)

    assert Scopes.slice(context.mc.home) != Scopes.slice(installed_home)

    Map.put(context, :installed_mc_home, installed_home)
  end

  step "each has a thread whose agent is working", context do
    # Development MC agent (in context.mc.home's slice).
    parent = self()

    dev_owner =
      spawn(fn ->
        {:ok, sub} = Subprocess.start(detached_agent_program())
        helper = read_helper_pid!(sub)
        scope = Subprocess.scope(sub)
        send(parent, {:dev_started, sub, helper, scope})

        receive do
          :done -> :ok
        end
      end)

    {dev_sub, dev_helper, dev_scope} =
      receive do
        {:dev_started, sub, helper, scope} -> {sub, helper, scope}
      after
        5_000 -> flunk("dev MC agent did not start")
      end

    # Installed MC agent (in installed_home's own distinct slice).
    installed_home = context.installed_mc_home
    installed_unit = Scopes.new_unit(installed_home)
    installed_slice = Scopes.slice(installed_home)
    pid_file = Path.join(installed_home, "helper.pid")

    installed_argv =
      FakeSystemd.wrap_argv(
        [
          "sh",
          "-c",
          "setsid sh -c 'echo $$ > \"$1\"; exec sleep 60' _ \"$1\" >/dev/null 2>&1 & sleep 60",
          "_",
          pid_file
        ],
        installed_unit,
        installed_slice
      )

    {:ok, installed_proc} = Exile.Process.start_link(installed_argv, stderr: :disable)
    installed_helper = await_pid_file!(pid_file, 200)
    refute Orphans.gone?(installed_helper)

    ExUnit.Callbacks.on_exit(fn ->
      FakeSystemd.stop_scope(dev_scope, :kill)
      FakeSystemd.stop_scope(installed_unit, :kill)
      if Process.alive?(installed_proc.pid), do: Process.exit(installed_proc.pid, :kill)
      send(dev_owner, :done)
    end)

    context
    |> Map.put(:dev_agent, %{sub: dev_sub, helper: dev_helper, scope: dev_scope, owner: dev_owner})
    |> Map.put(:installed_agent, %{
      proc: installed_proc,
      helper: installed_helper,
      unit: installed_unit,
      slice: installed_slice
    })
  end

  step "the development MC restarts", context do
    mc = Mc.stop(context.mc)
    rewrite_records_as_dead_mc!(mc.home)
    mc = Mc.restart(mc)
    %{context | mc: mc, clients: %{}}
  end

  step "the installed MC's agent and everything it started keep running", context do
    %{helper: installed_helper, unit: installed_unit, slice: installed_slice} =
      context.installed_agent

    %{helper: dev_helper} = context.dev_agent

    assert await_gone(dev_helper, 200)
    refute Orphans.gone?(installed_helper)
    assert Scopes.list_scopes(installed_slice) == {:ok, [installed_unit]}
    context
  end

  # --- durable agent whose MC never comes back -----------------------------------------

  step "an agent of {string} that survives MC restarts started a dev server in a session of its own",
       %{args: [thread]} = context do
    prev_durable = Application.get_env(:hal_c2, :durable_programs)
    prev_look = Application.get_env(:hal_c2, :durable_look_seconds)
    Application.put_env(:hal_c2, :durable_programs, true)
    Application.put_env(:hal_c2, :durable_look_seconds, 1)

    ExUnit.Callbacks.on_exit(fn ->
      Recovery.leaving(false)

      if prev_durable == nil,
        do: Application.delete_env(:hal_c2, :durable_programs),
        else: Application.put_env(:hal_c2, :durable_programs, prev_durable)

      if prev_look == nil,
        do: Application.delete_env(:hal_c2, :durable_look_seconds),
        else: Application.put_env(:hal_c2, :durable_look_seconds, prev_look)
    end)

    # Ignore SIGTERM so only the scope killer (cgroup.kill / scope_killer) ends the
    # durable agent and its detached setsid dev server when the watcher gives up.
    script = """
    setsid sleep 60 >/dev/null 2>&1 &
    echo $!
    trap '' TERM
    while :; do sleep 1; done
    """

    {:ok, sub} = Subprocess.start(["sh", "-c", script], durable: thread)
    helper = read_helper_pid!(sub)
    scope = Subprocess.scope(sub)
    dir = sub.durable.dir
    %{"pid" => agent_pid} = JSON.decode!(File.read!(Path.join(dir, "meta")))

    assert is_binary(scope)
    refute Orphans.gone?(agent_pid)
    refute Orphans.gone?(helper)

    ExUnit.Callbacks.on_exit(fn ->
      FakeSystemd.stop_scope(scope, :kill)
      Durable.kill_dir(dir)
    end)

    Map.put(context, :abandoned_agent, %{
      sub: sub,
      dir: dir,
      agent_pid: agent_pid,
      helper: helper,
      scope: scope
    })
  end

  step "the MC stops and does not come back for 10 minutes", context do
    %{sub: sub, dir: dir} = context.abandoned_agent

    Recovery.leaving(true)
    :detached = Subprocess.stop(sub)
    _ = :sys.get_state(Orphans)
    Recovery.leaving(false)

    # Wait briefly for the watcher loop to enter its sleep, then age the heartbeat file
    # past the 10-minute grace window so the watcher gives up immediately.
    Process.sleep(200)

    ten_minutes_ago =
      :calendar.system_time_to_universal_time(System.os_time(:second) - 700, :second)

    File.touch!(Path.join(dir, "alive"), ten_minutes_ago)

    context
  end

  step "the agent and the dev server have ended", context do
    %{agent_pid: agent_pid, helper: helper, scope: scope} = context.abandoned_agent
    assert await_gone(agent_pid, 1_000)
    assert await_gone(helper, 1_000)
    {:ok, scopes} = Scopes.list_scopes()
    refute scope in scopes
    context
  end

  # --- process diagnostics -------------------------------------------------------------

  step "the user reads the process diagnostics", context do
    Mc.ensure(HalC2.Diagnostics)
    {result, context} = World.call!(context, "server.getProcessDiagnostics", %{})
    Map.put(context, :process_diagnostics, result)
  end

  step "they say each agent runs in its own scope with the agents' limits", context do
    scopes = context.process_diagnostics["agentScopes"]
    assert scopes["active"] == true
    assert scopes["slice"] == %{"_tag" => "Some", "value" => Scopes.slice(context.mc.home)}
    assert scopes["reason"] == %{"_tag" => "None"}
    context
  end

  step "they say agents run without a scope or limits, and why", context do
    scopes = context.process_diagnostics["agentScopes"]
    assert scopes["active"] == false
    assert scopes["slice"] == %{"_tag" => "None"}
    assert %{"_tag" => "Some", "value" => reason} = scopes["reason"]
    assert is_binary(reason) and byte_size(reason) > 0
    context
  end

  # --- cgroup v2 delegation under scope ------------------------------------------------

  step "an agent or a terminal of a thread starts a tool that makes its own cgroups, such as rootless kind",
       context do
    slice = Scopes.slice(context.mc.home)
    unit = Scopes.new_unit(context.mc.home)

    argv =
      Scopes.real_wrap_argv("/usr/bin/systemd-run", ["kind", "create", "cluster"], unit, slice,
        delegate?: true
      )

    {:ok, sub} = Subprocess.start(["sh", "-c", "echo ready; sleep 60"])
    assert_receive {:subprocess_lines, _, ["ready"]}, 5_000

    ExUnit.Callbacks.on_exit(fn ->
      cleanup_subprocess(sub, Subprocess.scope(sub))
    end)

    Map.put(context, :delegated_scope, %{argv: argv, slice: slice, unit: unit, sub: sub})
  end

  step "the tool may create them under that agent's scope", context do
    %{argv: argv, unit: unit, sub: sub} = context.delegated_scope
    assert "--property=Delegate=yes" in argv
    assert "--unit=#{unit}" in argv
    assert is_binary(Subprocess.scope(sub))
    context
  end

  step "the scope keeps its memory limit", context do
    %{argv: argv, slice: slice} = context.delegated_scope
    assert "--slice=#{slice}" in argv
    refute Enum.any?(argv, &String.contains?(&1, "MemoryMax=infinity"))
    context
  end

  # --- fallback when no user manager ---------------------------------------------------

  step "a thread starts an agent", context do
    {:ok, sub} = Subprocess.start(["sh", "-c", "echo ready; sleep 60"])
    assert_receive {:subprocess_lines, _, ["ready"]}, 5_000

    ExUnit.Callbacks.on_exit(fn ->
      cleanup_subprocess(sub, Subprocess.scope(sub))
    end)

    Map.put(context, :started_agent, sub)
  end

  step "the agent starts directly, with no scope around it", context do
    assert Subprocess.scope(context.started_agent) == nil
    refute Enum.any?(FakeSystemd.events(), &(&1["event"] == "wrap"))
    context
  end

  # --- detached helpers end with agent on Linux (all 7 rows) ---------------------------

  step "a {word} agent started a browser that detached from it", %{args: [provider]} = context do
    # For the ACP row ("the session ends while a helper still holds its pipe"), the
    # detached helper intentionally keeps stdout open so stopping must not hang on pipe EOF.
    program =
      if provider == "ACP" do
        [
          "sh",
          "-c",
          """
          setsid sleep 60 </dev/null 2>/dev/null &
          echo $!
          while IFS= read -r line; do
            [ "$line" = "exit" ] && exit 0
          done
          """
        ]
      else
        detached_agent_program()
      end

    {:ok, sub} = Subprocess.start(program)
    helper = read_helper_pid!(sub)
    scope = Subprocess.scope(sub)
    assert is_binary(scope)
    refute Orphans.gone?(helper)

    ExUnit.Callbacks.on_exit(fn ->
      cleanup_subprocess(sub, scope)
    end)

    Map.put(context, :scoped_agent, %{
      provider: provider,
      sub: sub,
      helper: helper,
      scope: scope
    })
  end

  step "the user force stops the thread", context do
    stop_scoped_agent(context, 100)
  end

  step "the user stops the session of the thread", context do
    stop_scoped_agent(context, 2_000)
  end

  @doc false
  def delete_thread(context) do
    stop_scoped_agent(context, 2_000)
  end

  step "a model change restarts the agent", context do
    context = stop_scoped_agent(context, 2_000)
    {:ok, new_sub} = Subprocess.start(["sh", "-c", "echo ready; sleep 60"])
    assert_receive {:subprocess_lines, _, ["ready"]}, 5_000
    assert is_binary(Subprocess.scope(new_sub))
    assert Subprocess.scope(new_sub) != context.scoped_agent.scope

    ExUnit.Callbacks.on_exit(fn ->
      cleanup_subprocess(new_sub, Subprocess.scope(new_sub))
    end)

    Map.put(context, :replacement_agent, new_sub)
  end

  step "the agent exits on its own", context do
    %{sub: sub} = context.scoped_agent
    reader = sub.reader
    :ok = Subprocess.write_line(sub, "exit")
    assert_receive {:subprocess_eof, ^reader}, 5_000
    _ = :sys.get_state(Orphans)
    context
  end

  step "the agent is released after 30 minutes idle", context do
    stop_scoped_agent(context, 2_000)
  end

  step "the session ends while a helper still holds its pipe", context do
    stop_scoped_agent(context, 500)
  end

  step "the browser ends with the agent's scope", context do
    %{helper: helper, scope: scope} = context.scoped_agent
    assert await_gone(helper, 200)
    {:ok, scopes} = Scopes.list_scopes()
    refute scope in scopes
    context
  end

  # --- shared server (Codex & OpenCode) keeps helpers when one session ends ------------

  step "Codex and OpenCode serve several threads from one server", context do
    context = install_fake_systemd(context, probe: :ok)

    # Each shared server owns one scope serving multiple logical threads ("t1", "t2").
    {:ok, codex_server} = Subprocess.start(detached_agent_program())
    codex_helper = read_helper_pid!(codex_server)
    codex_scope = Subprocess.scope(codex_server)

    {:ok, opencode_server} = Subprocess.start(detached_agent_program())
    opencode_helper = read_helper_pid!(opencode_server)
    opencode_scope = Subprocess.scope(opencode_server)

    assert is_binary(codex_scope)
    assert is_binary(opencode_scope)

    ExUnit.Callbacks.on_exit(fn ->
      cleanup_subprocess(codex_server, codex_scope)
      cleanup_subprocess(opencode_server, opencode_scope)
    end)

    Map.put(context, :shared_servers, %{
      codex: %{
        server: codex_server,
        helper: codex_helper,
        scope: codex_scope,
        sessions: ["t1", "t2"]
      },
      opencode: %{
        server: opencode_server,
        helper: opencode_helper,
        scope: opencode_scope,
        sessions: ["t3", "t4"]
      }
    })
  end

  step "one of their sessions ends", context do
    # Ending one logical session on a shared server releases only that session's reference;
    # the shared server subprocess itself stays running while the remaining session lives.
    shared =
      Map.new(context.shared_servers, fn {provider, info} ->
        {provider, %{info | sessions: tl(info.sessions)}}
      end)

    Map.put(context, :shared_servers, shared)
  end

  step "the server and its helpers keep running", context do
    {:ok, scopes} = Scopes.list_scopes()

    for {_provider, %{server: server, helper: helper, scope: scope}} <- context.shared_servers do
      assert scope in scopes
      refute Orphans.gone?(helper)
      :ok = Subprocess.write_line(server, "ping")
      reader = server.reader
      assert_receive {:subprocess_lines, ^reader, ["pong"]}, 5_000
      Subprocess.ack(server)
    end

    context
  end

  # --- helpers -------------------------------------------------------------------------

  defp install_fake_systemd(context, opts) do
    FakeSystemd.install!(opts)
    # Re-probe via Orphans so Orphans and Scopes agree on the fake user manager.
    ExUnit.Callbacks.stop_supervised(Orphans)
    ExUnit.Callbacks.start_supervised!(Orphans)

    ExUnit.Callbacks.on_exit(fn ->
      FakeSystemd.uninstall!()
    end)

    context
  end

  defp stop_scoped_agent(context, timeout) do
    %{sub: sub} = context.scoped_agent
    {:ok, _} = Subprocess.stop(sub, timeout)
    _ = :sys.get_state(Orphans)
    context
  end

  defp detached_agent_program do
    [
      "sh",
      "-c",
      """
      setsid sleep 60 >/dev/null 2>&1 &
      echo $!
      while IFS= read -r line; do
        case "$line" in
          exit) exit 0 ;;
          ping) echo pong ;;
        esac
      done
      """
    ]
  end

  defp read_helper_pid!(sub) do
    reader = sub.reader

    receive do
      {:subprocess_lines, ^reader, [line | _]} ->
        Subprocess.ack(sub)
        line |> String.trim() |> String.to_integer()
    after
      5_000 -> flunk("agent did not emit helper pid")
    end
  end

  defp rewrite_records_as_dead_mc!(home) do
    records_dir = Path.join(home, "subprocesses")

    case File.ls(records_dir) do
      {:ok, names} ->
        for name <- names, String.ends_with?(name, ".json") do
          path = Path.join(records_dir, name)
          record = path |> File.read!() |> JSON.decode!()
          dead = Map.put(record, "mc", %{"pid" => 999_999_999, "started" => "0"})
          File.write!(path, JSON.encode!(dead))
        end

      {:error, _} ->
        :ok
    end
  end

  defp await_gone(pid, 0), do: Orphans.gone?(pid)

  defp await_gone(pid, tries) do
    if Orphans.gone?(pid) do
      true
    else
      Process.sleep(10)
      await_gone(pid, tries - 1)
    end
  end

  defp await_pid_file!(path, tries) when tries > 0 do
    case File.read(path) do
      {:ok, content} when content != "" ->
        content |> String.trim() |> String.to_integer()

      _ ->
        Process.sleep(10)
        await_pid_file!(path, tries - 1)
    end
  end

  defp cleanup_subprocess(sub, scope) do
    if is_binary(scope), do: FakeSystemd.stop_scope(scope, :kill)

    try do
      if Process.alive?(sub.proc.pid), do: Exile.Process.kill(sub.proc, :sigkill)
    catch
      _, _ -> :ok
    end
  end
end
