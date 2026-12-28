defmodule HalC2.Steps.Platform.AgentContainment do
  import HalC2.Test.Shell, only: [sh: 1]

  @moduledoc """
  Steps for agent scope containment scenarios in
  `features/mc/platform/agent-containment.feature` and
  `features/mc/platform/host-integration.feature` (hal-c2/hal-c2#1480).
  """

  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Orchestration.{IdleSessions, Recovery}
  alias HalC2.StreamState
  alias HalC2.Subprocess
  alias HalC2.Subprocess.{Durable, Orphans, Priority, Scopes}
  alias HalC2.Test.{FakeAcp, FakeSystemd, Mc}
  alias HalC2.Test.Mc.World

  @fake_claude Path.expand("../../support/fake_claude.py", __DIR__)
  @thread "Work"

  # --- environment setup ---------------------------------------------------------------

  step "the MC runs on Linux under a systemd user manager", context do
    install_fake_systemd(context, probe: :ok)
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

  # --- agents' priority ----------------------------------------------------------------

  # The MC cannot raise its own priority in a test, so its agents are told they inherited
  # nice −4 (`HalC2.Subprocess.Priority`'s probe) while really inheriting the test
  # runner's. The agent's nice must then come out 14 above what it really inherited.
  step "the MC runs on Linux under a systemd user manager at a raised priority", context do
    context |> install_fake_systemd(probe: :ok) |> raised_priority()
  end

  step "the MC runs on Linux without a systemd user manager at a raised priority", context do
    context
    |> install_fake_systemd(
      probe: {:error, "Failed to connect to bus: No such file or directory"}
    )
    |> raised_priority()
  end

  step "the agent and everything it starts run at a lower priority than the user's applications",
       context do
    {:ok, agent} = Exile.Process.os_pid(context.started_agent.proc)
    child = context.started_agent_child
    # What a program the MC starts inherits, with nothing in front of it.
    {inherited, 0} = System.cmd("sh", ["-c", "ps -o nice= -p $$"])
    inherited = inherited |> String.trim() |> String.to_integer()
    expected = min(inherited + Priority.agent_nice() - context.mc_nice, 19)

    # The user's applications run at nice 0.
    assert expected > 0

    for pid <- [agent, child] do
      assert nice_of(pid) == expected,
             "pid #{pid} runs at nice #{nice_of(pid)}, not #{expected} " <>
               "(it inherited #{inherited} from an MC at #{context.mc_nice})"
    end

    context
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
      ~S"""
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
    {:ok, scopes} = Scopes.list()
    assert scope in scopes
    assert [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, thread)
    assert Process.alive?(pid)
    context
  end

  step "the dev server of {string} has been stopped before any thread resumes",
       %{args: [_thread]} = context do
    %{helper: helper, scope: scope} = context.orphan_agent
    assert await_gone(helper, 200)
    {:ok, scopes} = Scopes.list()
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
        installed_slice,
        []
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
    %{helper: installed_helper, unit: installed_unit} = context.installed_agent

    %{helper: dev_helper} = context.dev_agent

    assert await_gone(dev_helper, 200)
    refute Orphans.gone?(installed_helper)
    assert Scopes.list(context.installed_mc_home) == {:ok, [installed_unit]}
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
    {:ok, scopes} = Scopes.list()
    refute scope in scopes
    context
  end

  # --- process diagnostics -------------------------------------------------------------

  step "the user reads the process diagnostics", context do
    Mc.ensure(HalC2.Diagnostics)
    {result, context} = World.call!(context, "server.getProcessDiagnostics", %{})
    Map.put(context, :process_diagnostics, result)
  end

  step "they say agents run without a scope or limits, and why", context do
    scopes = context.process_diagnostics["agentScopes"]
    assert scopes["active"] == false
    assert scopes["slice"] == %{"_tag" => "None"}
    assert %{"_tag" => "Some", "value" => reason} = scopes["reason"]
    assert is_binary(reason) and byte_size(reason) > 0
    context
  end

  # --- fallback when no user manager ---------------------------------------------------

  step "a thread starts an agent", context do
    # The agent starts one child of its own and says its pid, then waits on stdin.
    {:ok, sub} =
      Subprocess.start(["sh", "-c", ~S(sleep 60 & echo "ready $!"; read -r _; kill $!)])

    reader = sub.reader
    assert_receive {:subprocess_lines, ^reader, ["ready " <> child]}, 5_000
    child = String.to_integer(child)

    ExUnit.Callbacks.on_exit(fn ->
      System.cmd("kill", ["-KILL", "#{child}"], stderr_to_stdout: true)
      cleanup_subprocess(sub, Subprocess.scope(sub))
    end)

    context
    |> Map.put(:started_agent, sub)
    |> Map.put(:started_agent_child, child)
  end

  step "the agent starts directly, with no scope around it", context do
    assert Subprocess.scope(context.started_agent) == nil
    refute Enum.any?(FakeSystemd.events(), &(&1["event"] == "wrap"))
    context
  end

  # hal-c2/hal-c2#3441: the helper stays in the agent's process group and keeps its
  # stdout, the pipe the agent's reader reads; the agent exits when told to.
  step "an agent left a helper that holds its output", context do
    {:ok, sub} =
      Subprocess.start([
        "sh",
        "-c",
        """
        sh -c 'echo $$; exec sleep 60 </dev/null 2>/dev/null' &
        while IFS= read -r line; do
          [ "$line" = "exit" ] && exit 0
        done
        """
      ])

    helper = read_helper_pid!(sub)
    assert Subprocess.scope(sub) == nil

    ExUnit.Callbacks.on_exit(fn ->
      System.cmd("kill", ["-KILL", "#{helper}"], stderr_to_stdout: true)
      cleanup_subprocess(sub, nil)
    end)

    Map.put(context, :unscoped_agent, %{sub: sub, helper: helper})
  end

  # The owner takes the exit as the MC's owners of a program do (`Subprocess.exit_status/2`).
  step "the agent exits on its own while the helper runs", context do
    %{sub: sub, helper: helper} = context.unscoped_agent
    ref = sub.proc.exit_ref
    :ok = Subprocess.write_line(sub, "exit")
    assert_receive {^ref, {:ok, 0}}, 5_000
    refute Orphans.gone?(helper)
    assert {:ok, 0} = Subprocess.exit_status(sub, {ref, {:ok, 0}})
    context
  end

  step "the agent's output ends", context do
    reader = context.unscoped_agent.sub.reader
    assert_receive {:subprocess_eof, ^reader}, 5_000
    context
  end

  step "the helper has ended", context do
    %{sub: sub, helper: helper} = context.unscoped_agent
    assert Subprocess.group_gone?(sub.group, System.monotonic_time(:millisecond) + 5_000)
    assert Orphans.gone?(helper)
    context
  end

  # --- detached helpers end with the agent on Linux -----------------------------------

  step "a {word} agent started a browser that detached from it", %{args: [provider]} = context do
    case provider do
      "Claude" ->
        start_real_claude_with_detached_helper(context)

      "Muse" ->
        start_real_muse_with_detached_helper(context)

      _ ->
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
  end

  step "the agent exits on its own", context do
    %{sub: sub} = context.scoped_agent
    reader = sub.reader
    :ok = Subprocess.write_line(sub, "exit")
    assert_receive {:subprocess_eof, ^reader}, 5_000
    _ = :sys.get_state(Orphans)
    context
  end

  step "the session ends while a helper still holds its pipe", context do
    %{sub: sub} = context.scoped_agent
    {:ok, _} = Subprocess.stop(sub, 500)
    _ = :sys.get_state(Orphans)
    context
  end

  step "the user stops the session of the thread", context do
    %{provider: provider, thread: thread} = context.scoped_agent
    id = World.thread_id(context, thread)
    instance = if provider == "Muse", do: "muse", else: "claudeAgent"

    context =
      World.command(context, %{
        "type" => "provider-session.detach",
        "threadId" => id,
        "providerSessionId" => "provider-session:#{instance}:#{id}"
      })

    assert {:ok, _} = context.reply
    context
  end

  # A model or effort change reaches the running session; turning thinking off does not.
  step "a change that needs a new session restarts the agent", context do
    %{thread: thread, scope: original_scope} = context.scoped_agent
    id = World.thread_id(context, thread)

    context =
      World.command(context, %{
        "type" => "thread.model-selection.set",
        "threadId" => id,
        "modelSelection" => %{
          "instanceId" => "claudeAgent",
          "model" => "claude-haiku-4-5",
          "options" => [%{"id" => "thinking", "value" => false}]
        }
      })

    assert {:ok, _} = context.reply

    context = World.dispatch_message(context, thread, "continue without thinking")
    assert {:ok, _} = context.reply

    World.await_thread(context, thread, fn state ->
      runs = StreamState.list(state, "run")
      length(runs) == 2 and Enum.all?(runs, &(&1["status"] == "completed"))
    end)

    {:ok, scopes} = Scopes.list(context.mc.home)
    assert Enum.any?(scopes, &(&1 != original_scope))
    context
  end

  step "the agent is released after 30 minutes idle", context do
    %{thread: thread} = context.scoped_agent
    id = World.thread_id(context, thread)
    World.backdate_thread(context, thread, 31 * 60_000)
    Mc.ensure(IdleSessions)
    released = IdleSessions.check()
    assert id in released
    context
  end

  step "the browser ends with the agent's scope", context do
    %{helper: helper, scope: scope} = context.scoped_agent
    assert await_gone(helper, 200)
    assert await_scope_gone(scope, 200)
    assert Enum.any?(FakeSystemd.events(), &(&1["event"] == "stop" and &1["unit"] == scope))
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

  defp raised_priority(context) do
    World.put_app_env(:agent_nice_probe, "echo -4")
    Map.put(context, :mc_nice, -4)
  end

  # Field 19 of `/proc/<pid>/stat`, counted after the parenthesised command name.
  defp nice_of(pid) do
    stat = File.read!("/proc/#{pid}/stat")
    [_, after_comm] = String.split(stat, ") ", parts: 2)
    after_comm |> String.split(" ") |> Enum.at(16) |> String.to_integer()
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

  defp start_real_claude_with_detached_helper(context) do
    dir = Mc.tmp_dir(context.mc, "claude-scope")
    pid_file = Path.join(dir, "helper.pid")
    wrapper = Path.join(dir, "claude")

    write_detached_helper_wrapper!(
      wrapper,
      pid_file,
      "exec python3 -u #{sh(@fake_claude)} \"$@\""
    )

    context =
      context
      |> World.create_project("Demo")
      |> World.providers()

    World.put_app_env(:claude_command, [wrapper])
    World.reset_provider_caches()

    context =
      World.create_thread(context, @thread, "Demo", %{
        "modelSelection" => %{
          "instanceId" => "claudeAgent",
          "model" => "claude-sonnet-4-6"
        }
      })

    context = World.dispatch_message(context, @thread, "hello")
    assert {:ok, _} = context.reply

    World.await_thread(context, @thread, fn state ->
      match?([%{"status" => "completed"}], StreamState.list(state, "run"))
    end)

    id = World.thread_id(context, @thread)
    assert [{rt_pid, _}] = Registry.lookup(HalC2.Claude.Registry, id)
    assert Process.alive?(rt_pid)

    record_real_scoped_agent(context, "Claude", pid_file)
  end

  defp start_real_muse_with_detached_helper(context) do
    dir = Mc.tmp_dir(context.mc, "muse-scope")
    pid_file = Path.join(dir, "helper.pid")

    context =
      context
      |> World.create_project("Demo")
      |> FakeAcp.install_muse(%{}, enabled: true)

    fake = FakeAcp.fake(context, "muse")

    write_detached_helper_wrapper!(
      fake.bin,
      pid_file,
      """
      export FAKE_DIR=#{sh(fake.dir)} FAKE_BIN="$0"
      exec python3 -u #{sh(fake.script)} "$@"
      """
    )

    context =
      context
      |> FakeAcp.thread(@thread)
      |> FakeAcp.send_message("hello", @thread)

    FakeAcp.await_run(context, "completed", @thread)

    id = World.thread_id(context, @thread)
    assert [{rt_pid, _}] = Registry.lookup(HalC2.Muse.Registry, id)
    assert Process.alive?(rt_pid)

    record_real_scoped_agent(context, "Muse", pid_file)
  end

  defp record_real_scoped_agent(context, provider, pid_file) do
    helper = await_pid_file!(pid_file, 200)
    refute Orphans.gone?(helper)

    {:ok, scopes} = Scopes.list(context.mc.home)
    scope = Enum.find(scopes, &(helper in FakeSystemd.tagged_pids(&1)))

    assert is_binary(scope),
           "expected detached helper #{helper} in an active scope, got scopes=#{inspect(scopes)}"

    ExUnit.Callbacks.on_exit(fn ->
      FakeSystemd.stop_scope(scope, :kill)
    end)

    context
    |> Map.put(:thread, @thread)
    |> Map.put(:scoped_agent, %{
      provider: provider,
      helper: helper,
      scope: scope,
      thread: @thread
    })
  end

  # --- macOS (hal-c2/hal-c2#1483) ----------------------------------------------------

  # The agent is a real process of the test's own and `ps` reads this machine; only the
  # system's name stands in for macOS (`:os_type`), so no scope or mark is used.
  step "the agent of {string} started a dev server in the background",
       %{args: [thread]} = context do
    context = context |> World.providers() |> World.create_thread(thread)
    dir = Mc.tmp_dir(context.mc, "mac-jobs")
    pid_file = Path.join(dir, "dev-server.pid")
    wrapper = Path.join(dir, "codex-with-dev-server")
    fake = Enum.map_join(Application.get_env(:hal_c2, :codex_command), " ", &sh/1)
    write_detached_helper_wrapper!(wrapper, pid_file, ~s(exec #{fake} "$@"))
    World.put_app_env(:codex_command, [wrapper])

    context =
      HalC2.Steps.Orchestration.Runs.completed_run(context, thread, "Start the dev server")

    server = await_pid_file!(pid_file, 200)
    ExUnit.Callbacks.on_exit(fn -> Exile.Process.Nif.nif_kill(server, :sigkill) end)
    refute Orphans.gone?(server)
    [%{pid: agent}] = HalC2.Subprocess.programs(World.thread_id(context, thread))
    Map.merge(context, %{dev_server: server, agent: agent})
  end

  step "the dev server ends with the agent of {string}", %{args: [thread]} = context do
    assert {:ok, _} = context.reply
    assert await_gone(context.agent, 500), "the agent of #{thread} still runs"
    assert await_gone(context.dev_server, 500), "the dev server outlived the agent of #{thread}"
    context
  end

  # Wraps a fake provider binary so its first real session launch (not `--version` probes
  # and not a subsequent restart) spawns a `setsid` detached helper inside the agent's
  # transient scope before `exec`ing the fake provider CLI.
  defp write_detached_helper_wrapper!(path, pid_file, exec_body) do
    File.mkdir_p!(Path.dirname(path))

    File.write!(path, """
    #!/bin/sh
    case " $* " in
      *" --version "*) ;;
      *)
        if [ ! -f #{sh(pid_file)} ]; then
          setsid sh -c 'echo $$ > "$1.tmp"; mv "$1.tmp" "$1"; exec sleep 60' _ #{sh(pid_file)} </dev/null >/dev/null 2>&1 &
          while [ ! -s #{sh(pid_file)} ]; do sleep 0.05; done
        fi
        ;;
    esac
    #{String.trim(exec_body)}
    """)

    File.chmod!(path, 0o755)
  end

  defp await_scope_gone(scope, 0) do
    {:ok, scopes} = Scopes.list()
    scope not in scopes
  end

  defp await_scope_gone(scope, tries) do
    {:ok, scopes} = Scopes.list()

    if scope in scopes do
      Process.sleep(10)
      await_scope_gone(scope, tries - 1)
    else
      true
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
