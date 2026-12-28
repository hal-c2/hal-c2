defmodule HalC2.TurnLifecycleTest do
  import HalC2.Test.Shell, only: [sh: 1]
  # Regressions proof/hal_c2/turns_proof_test.exs found: a run's start and end racing a
  # delete, a start that gave up, a start that could not reach its runtime, and an idle
  # session's release. Codex stands for every runtime there; the runtimes' own handling
  # of a run that ended as its turn started is tested for each.
  use ExUnit.Case, async: false

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Orchestration.{TurnWatch, TurnWriter}
  alias HalC2.Test.Env, as: TestEnv
  alias HalC2.Test.Loaderless

  @moduletag :tmp_dir
  @fake_codex Path.expand("../support/fake_codex.py", __DIR__)
  @fake_claude Path.expand("../support/fake_claude.py", __DIR__)
  @fake_acp Path.expand("../support/fake_acp.py", __DIR__)
  @fake_pi Path.expand("../support/fake_pi_rpc.py", __DIR__)

  setup %{tmp_dir: dir} = context do
    work = Path.join(dir, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :codex_command, ["python3", "-u", @fake_codex])
    # Each fake logs the messages it got under the test's directory.
    Application.put_env(:hal_c2, :claude_command, [
      "env",
      "FAKE_CLAUDE_LOG=#{Path.join(dir, "provider.log")}",
      "python3",
      "-u",
      @fake_claude
    ])

    Application.put_env(:hal_c2, :acp_commands, %{
      "opencode" => [
        "env",
        "FAKE_ACP_TRACE=#{Path.join(dir, "provider.log")}",
        "python3",
        "-u",
        @fake_acp
      ]
    })

    # Pi runs its settings' binary, never the `pi` on PATH.
    pi = Path.join([dir, "bin", "pi"])
    File.mkdir_p!(Path.dirname(pi))
    File.write!(pi, "#!/bin/sh\nFAKE_DIR=#{sh(dir)} exec python3 -u #{sh(@fake_pi)} \"$@\"\n")
    File.chmod!(pi, 0o755)
    File.write!(Path.join(dir, "config.json"), "{}")
    Application.put_env(:hal_c2, :settings_check_ms, nil)
    start_supervised!(HalC2.Settings)
    {settings, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(
        Map.put(settings, "providers", %{"pi" => %{"enabled" => true, "binaryPath" => pi}}),
        version
      )

    for id <- ~w(opencode pi), do: HalC2.Acp.forget(id)

    on_exit(fn ->
      for key <-
            ~w(codex_command claude_command acp_commands settings_check_ms release_timeout_ms)a,
          do: Application.delete_env(:hal_c2, key)

      for id <- ~w(opencode pi), do: HalC2.Acp.forget(id)
    end)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(TurnWatch)
    start_supervised!({Registry, keys: :unique, name: HalC2.Codex.Registry})

    for registry <- [HalC2.Claude.Registry, HalC2.Acp.Registry, HalC2.Pi.Registry],
        do: start_supervised!({Registry, keys: :unique, name: registry}, id: registry)

    start_supervised!(
      {DynamicSupervisor,
       name: HalC2.Codex.Supervisor,
       strategy: :one_for_one,
       max_children: context[:max_children] || :infinity}
    )

    %{thread_id: create_thread(work, "codex", "gpt-5.4"), work: work, dir: dir}
  end

  # A start that raises before it reaches the runtime (here the runtime cannot start)
  # left the run "starting" for good, and every later message queued behind it.
  @tag max_children: 0
  test "a turn whose runtime cannot start fails, and the next message is not stuck behind it",
       %{thread_id: thread_id} do
    {:ok, _} = send_message(thread_id, "m1")
    await_statuses(thread_id, ["failed"])

    {:ok, _} = send_message(thread_id, "m2")
    await_statuses(thread_id, ["failed", "failed"])
  end

  # A `claude` binary that is not there fails the turn before its provider turn
  # begins: the run says the provider could not start, not that it exited after
  # the session opened through the nice prelude.
  test "a Claude turn whose binary is missing fails before its provider turn begins",
       %{work: work, dir: dir} do
    Application.put_env(:hal_c2, :claude_command, [Path.join(dir, "no-such-claude")])
    thread_id = create_thread(work, "claudeAgent", "claude-haiku-4-5")
    {:ok, _} = send_message(thread_id, "m1", "hello")
    [run] = await_statuses(thread_id, ["failed"])

    assert run["failure"] =~ "Claude could not start"
    assert StreamState.list(HalC2.Streams.state(thread_id), "provider-turn") == []
  end

  # A file that is there but cannot be run passes the check above; the spawner says
  # so on stderr (exit 125), and the turn names where to fix the path instead of
  # reporting that Claude exited.
  test "a Claude turn whose binary is not executable says where to fix it", %{
    work: work,
    dir: dir
  } do
    claude = Path.join(dir, "unrunnable-claude")
    File.write!(claude, "#!/bin/sh\n")
    File.chmod!(claude, 0o644)
    Application.put_env(:hal_c2, :claude_command, [claude])
    thread_id = create_thread(work, "claudeAgent", "claude-haiku-4-5")
    {:ok, _} = send_message(thread_id, "m1", "hello")
    [run] = await_statuses(thread_id, ["failed"])

    assert run["failure"] =~ "Claude could not start"
    assert run["failure"] =~ "Settings › Providers › Claude › Binary path"
  end

  # A script whose `#!` interpreter is gone cannot be exec'd either. An MC started
  # from inside a Claude Code session runs `claude` through `env -u` (so it does not
  # join that session), and the check looks past `env` to `claude`: `env` failing to
  # exec it exits 127 with no spawner line (hal-c2/hal-c2#2794).
  test "a Claude turn whose binary's interpreter is missing says where to fix it", %{
    work: work,
    dir: dir
  } do
    inside_claude_session()
    claude = Path.join(dir, "orphaned-claude")
    File.write!(claude, "#!/nonexistent/interp\n")
    File.chmod!(claude, 0o755)
    Application.put_env(:hal_c2, :claude_command, [claude])
    assert ["env" | _] = HalC2.Claude.Provider.scrubbed_command([claude])
    thread_id = create_thread(work, "claudeAgent", "claude-haiku-4-5")
    {:ok, _} = send_message(thread_id, "m1", "hello")
    [run] = await_statuses(thread_id, ["failed"])

    assert run["failure"] =~ "Claude could not start"
    assert run["failure"] =~ "Settings › Providers › Claude › Binary path"
  end

  # In the agent sandbox the nice prelude outside sees only bubblewrap, which starts;
  # the check inside, before the agent, reports the missing interpreter the same way
  # (hal-c2/hal-c2#2887).
  @bwrap (case HalC2.AgentSandbox.Bubblewrap.check() do
            :ok -> false
            {:error, why} -> why
          end)
  @tag skip: @bwrap
  test "a sandboxed Claude turn whose binary's interpreter is missing says where to fix it",
       %{work: work, dir: dir} do
    sockets = Path.join(System.tmp_dir!(), "e#{System.unique_integer([:positive])}")
    HalC2.Test.Env.put_app(:agent_sandbox_socket_dir, sockets)
    on_exit(fn -> File.rm_rf!(sockets) end)

    start_supervised!(HalC2.AgentSandbox.Proxy)
    {settings, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(
        Map.put(settings, "projectSettingsOverrides", %{
          "project-1" => %{"agentSandbox" => "os"}
        }),
        version
      )

    claude = Path.join(dir, "orphaned-claude")
    File.write!(claude, "#!/nonexistent/interp\n")
    File.chmod!(claude, 0o755)
    Application.put_env(:hal_c2, :claude_command, [claude])
    thread_id = create_thread(work, "claudeAgent", "claude-haiku-4-5")
    {:ok, _} = send_message(thread_id, "m1", "hello")
    [run] = await_statuses(thread_id, ["failed"])

    assert run["failure"] =~ "Claude could not start"
    assert run["failure"] =~ "Settings › Providers › Claude › Binary path"
  end

  # `systemd-run` reaching no user manager ends a kept program before it ran, with no
  # exit status: its own words are all there is of why (hal-c2/hal-c2#3631).
  test "a Claude turn whose scope cannot start says why, and so does the log", %{work: work} do
    scope_cannot_start(work)
  end

  # On a busy machine it has ended before the MC read when it started.
  test "a Claude turn whose scope cannot start says why when it is gone at once", %{work: work} do
    test = self()

    HalC2.Test.Env.put_app(:durable_spawned_hook, fn pid ->
      send(test, {:gone_first, await_process_gone(pid, 500)})
    end)

    scope_cannot_start(work)
    assert_received {:gone_first, true}
  end

  defp await_process_gone(_pid, 0), do: false

  defp await_process_gone(pid, tries) do
    if HalC2.Subprocess.Orphans.start_time(pid) == :gone do
      true
    else
      Process.sleep(10)
      await_process_gone(pid, tries - 1)
    end
  end

  defp scope_cannot_start(work) do
    HalC2.Test.Env.put_app(:durable_programs, true)
    start_supervised!(HalC2.Subprocess.Orphans)
    %{wrapper: systemd_run} = HalC2.Test.FakeSystemd.install!()
    on_exit(fn -> HalC2.Test.FakeSystemd.uninstall!() end)

    File.write!(
      systemd_run,
      "#!/bin/sh\necho 'Failed to connect to user scope bus' >&2\nexit 1\n"
    )

    thread_id = create_thread(work, "claudeAgent", "claude-haiku-4-5")

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        {:ok, _} = send_message(thread_id, "m1", "hello")
        [run] = await_statuses(thread_id, ["failed"])

        assert run["failure"] ==
                 "Claude ended without an exit status: Failed to connect to user scope bus"
      end)

    assert log =~ "claude #{thread_id}: "
    assert log =~ "ended without an exit status: Failed to connect to user scope bus"
  end

  # The same for the agents that speak ACP and for Pi: a binary the spawner cannot exec
  # ends the program at once (exit 125), and the run names where to fix the path.
  test "an ACP turn whose binary is not executable says where to fix it", %{work: work, dir: dir} do
    agent = Path.join(dir, "unrunnable-acp")
    File.write!(agent, "#!/bin/sh\n")
    File.chmod!(agent, 0o644)
    Application.put_env(:hal_c2, :acp_commands, %{"opencode" => [agent]})
    thread_id = create_thread(work, "opencode", "fake/one")
    {:ok, _} = send_message(thread_id, "m1", "hello")
    [run] = await_statuses(thread_id, ["failed"])

    assert run["failure"] =~ "could not start"
    assert run["failure"] =~ "Settings › Providers › "
    assert run["failure"] =~ "Binary path"
    refute run["failure"] =~ "exited with code"
  end

  test "a Pi turn whose binary is not executable says where to fix it", %{work: work, dir: dir} do
    pi = Path.join([dir, "bin", "pi"])
    File.chmod!(pi, 0o644)
    thread_id = create_thread(work, "pi", "default")
    {:ok, _} = send_message(thread_id, "m1", "hello")
    [run] = await_statuses(thread_id, ["failed"])

    assert run["failure"] =~ "Pi could not start"
    assert run["failure"] =~ "Settings › Providers › Pi › Binary path"
  end

  # The ACP agents and Pi read the spawner's exit 125, which a script whose
  # interpreter is gone now ends with too.
  test "an ACP turn whose binary's interpreter is missing says where to fix it", %{
    work: work,
    dir: dir
  } do
    agent = Path.join(dir, "orphaned-acp")
    File.write!(agent, "#!/nonexistent/interp\n")
    File.chmod!(agent, 0o755)
    Application.put_env(:hal_c2, :acp_commands, %{"opencode" => [agent]})
    thread_id = create_thread(work, "opencode", "fake/one")
    {:ok, _} = send_message(thread_id, "m1", "hello")
    [run] = await_statuses(thread_id, ["failed"])

    assert run["failure"] =~ "could not start"
    assert run["failure"] =~ "Binary path"
    refute run["failure"] =~ "exited with code"
  end

  test "a Pi turn whose binary's interpreter is missing says where to fix it", %{
    work: work,
    dir: dir
  } do
    File.write!(Path.join([dir, "bin", "pi"]), "#!/nonexistent/interp\n")
    thread_id = create_thread(work, "pi", "default")
    {:ok, _} = send_message(thread_id, "m1", "hello")
    [run] = await_statuses(thread_id, ["failed"])

    assert run["failure"] =~ "Pi could not start"
    assert run["failure"] =~ "Settings › Providers › Pi › Binary path"
  end

  # An ELF file whose loader is missing passes the start check and fails only as it is
  # exec'd, here by the shell behind `nice`, which reports it as the spawner does rather
  # than leaving `nice`'s own exit 127 (hal-c2/hal-c2#2930).
  @loaderless Loaderless.unavailable()

  # An MC started from a Claude Code session runs `claude` behind `env -u`, whose own exit
  # 127 says no more than `nice`'s (hal-c2/hal-c2#3840).
  for {from, inside?} <- [{"on its own", false}, {"from a Claude Code session", true}] do
    @tag skip: @loaderless
    test "a Claude turn whose binary cannot be exec'd says where to fix it, the MC started #{from}",
         %{work: work, dir: dir} do
      claude = loaderless(Path.join(dir, "claude"))
      Application.put_env(:hal_c2, :claude_command, [claude])
      if unquote(inside?), do: inside_claude_session(), else: outside_claude_session()

      assert hd(HalC2.Claude.Provider.scrubbed_command([claude])) ==
               if(unquote(inside?), do: "env", else: claude)

      thread_id = create_thread(work, "claudeAgent", "claude-haiku-4-5")
      {:ok, _} = send_message(thread_id, "m1", "hello")
      [run] = await_statuses(thread_id, ["failed"])

      assert run["failure"] ==
               "Claude could not start: " <> HalC2.Subprocess.Priority.binary_hint("Claude")
    end
  end

  @tag skip: @loaderless
  test "an unsandboxed ACP turn whose binary cannot be exec'd under nice says where to fix it",
       %{work: work, dir: dir} do
    # Behind `env -u`, as Antigravity and Muse take the user's keys away.
    agent = ["env", "-u", "HAL_C2_KEY", loaderless(Path.join(dir, "opencode"))]
    Application.put_env(:hal_c2, :acp_commands, %{"opencode" => agent})
    thread_id = create_thread(work, "opencode", "fake/one")
    {:ok, _} = send_message(thread_id, "m1", "hello")
    [run] = await_statuses(thread_id, ["failed"])

    assert run["failure"] =~ "could not start"
    assert run["failure"] =~ "Binary path"
    refute run["failure"] =~ "exited with code"
  end

  @tag skip: @loaderless
  test "an unsandboxed Pi turn whose binary cannot be exec'd under nice says where to fix it",
       %{work: work, dir: dir} do
    loaderless(Path.join([dir, "bin", "pi"]))
    thread_id = create_thread(work, "pi", "default")
    {:ok, _} = send_message(thread_id, "m1", "hello")
    [run] = await_statuses(thread_id, ["failed"])

    assert run["failure"] =~ "Pi could not start"
    assert run["failure"] =~ "Settings › Providers › Pi › Binary path"
  end

  @tag skip: @loaderless
  test "an unsandboxed Codex turn whose binary cannot be exec'd under nice says where to fix it",
       %{work: work, dir: dir} do
    Application.put_env(:hal_c2, :codex_command, [loaderless(Path.join(dir, "codex"))])
    thread_id = create_thread(work, "codex", "gpt-5.4")
    {:ok, _} = send_message(thread_id, "m1", "hello")
    [run] = await_statuses(thread_id, ["failed"])

    assert run["failure"] =~ "Codex could not start"
    assert run["failure"] =~ "Settings › Providers › Codex › Binary path"
  end

  # A program that cannot be exec'd at `path`, run under `nice` as from an MC at nice 0.
  defp loaderless(path) do
    TestEnv.put_app(:agent_nice_probe, "echo 0")
    Loaderless.copy(path)
  end

  @session_variables ~w(CLAUDECODE CLAUDE_CODE_SESSION_ID CLAUDE_CODE_TOOL_USE_ID CLAUDE_CODE_CHILD_SESSION)

  # The MC as started from a Claude Code session, and as started on its own, whatever
  # started this test run.
  defp inside_claude_session, do: Enum.each(@session_variables, &TestEnv.put_system(&1, "1"))
  defp outside_claude_session, do: Enum.each(@session_variables, &TestEnv.delete_system/1)

  # The check looks for a bare `claude` on the PATH the program starts with, which
  # the turn's environment can change, not on the MC's own.
  test "a Claude turn whose binary is only on the turn's own PATH starts", %{work: work, dir: dir} do
    bin = Path.join(dir, "turn-bin")
    claude = Path.join(bin, "hal-c2-turn-claude")
    File.mkdir_p!(bin)
    File.write!(claude, "#!/bin/sh\nexec python3 -u #{sh(@fake_claude)} \"$@\"\n")
    File.chmod!(claude, 0o755)
    Application.put_env(:hal_c2, :claude_command, ["hal-c2-turn-claude"])
    {settings, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(
        Map.put(settings, "providerInstances", %{
          "claudeAgent" => %{
            "driver" => "claudeAgent",
            "environment" => [
              %{"name" => "PATH", "value" => bin <> ":" <> System.get_env("PATH")}
            ]
          }
        }),
        version
      )

    thread_id = create_thread(work, "claudeAgent", "claude-haiku-4-5")
    {:ok, _} = send_message(thread_id, "m1", "hello")
    await_statuses(thread_id, ["completed"])
  end

  # A command relative to a directory starts from the turn's, as the spawn does.
  test "a Claude turn whose binary is relative to the turn's directory starts", %{work: work} do
    bin = Path.join(work, "rel-bin")
    File.mkdir_p!(bin)
    claude = Path.join(bin, "hal-c2-rel-claude")
    File.write!(claude, "#!/bin/sh\nexec python3 -u #{sh(@fake_claude)} \"$@\"\n")
    File.chmod!(claude, 0o755)
    Application.put_env(:hal_c2, :claude_command, ["./rel-bin/hal-c2-rel-claude"])

    thread_id = create_thread(work, "claudeAgent", "claude-haiku-4-5")
    {:ok, _} = send_message(thread_id, "m1", "hello")
    await_statuses(thread_id, ["completed"])
  end

  # The agent's own way to settle its thread closes its idle terminals as the user's
  # does, once the turn has ended. This process stands for the terminal.
  test "a turn that settles its thread as it ends closes the idle terminals", %{
    thread_id: thread_id,
    dir: dir
  } do
    codex = ["env", "FAKE_CODEX_GATE=#{dir}", "python3", "-u", @fake_codex]
    Application.put_env(:hal_c2, :codex_command, codex)
    start_supervised!({Registry, keys: :unique, name: HalC2.Terminal.Registry})
    {:ok, _} = Registry.register(HalC2.Terminal.Registry, {thread_id, "term-1"}, nil)
    {:ok, _} = send_message(thread_id, "m1", "answer from gate")
    await_statuses(thread_id, ["running"])

    {:ok, %{"settlesWhenTurnEnds" => true}} =
      Orchestration.dispatch(%{
        "type" => "thread.settle",
        "threadId" => thread_id,
        "whenTurnEnds" => true
      })

    refute_received {:close_idle, _}
    File.write!(Path.join(dir, "answer"), "Done.")
    assert_receive {:close_idle, wanted?}, 5_000
    assert wanted?.()
  end

  # An interrupt pinned to a run stops that run's turn only: its caller read the
  # run as active, and a newer turn can have taken the thread's session before
  # the interrupt reaches it (#403).
  test "an interrupt pinned to another run leaves the running turn alone",
       %{thread_id: thread_id} do
    {:ok, _} = send_message(thread_id, "m1")
    [running] = await_statuses(thread_id, ["running"])

    assert {:error, "no running turn"} =
             HalC2.Codex.ThreadRuntime.interrupt(thread_id, "run:some-earlier-run")

    assert ["running"] = statuses(thread_id)
    :ok = HalC2.Codex.ThreadRuntime.interrupt(thread_id, running["id"])
    await_statuses(thread_id, ["interrupted"])
  end

  # A stop pinned to a run that already ended interrupted is refused, as one
  # pinned to any other ended run is: the run did not end under this stop.
  test "an interrupt pinned to an already interrupted run is refused",
       %{thread_id: thread_id} do
    {:ok, _} = send_message(thread_id, "m1")
    [running] = await_statuses(thread_id, ["running"])
    stop = %{"type" => "run.interrupt", "threadId" => thread_id, "runId" => running["id"]}

    assert {:ok, _} = Orchestration.dispatch(stop)
    await_statuses(thread_id, ["interrupted"])

    assert {:error, "no running turn"} = Orchestration.dispatch(stop)
    assert ["interrupted"] = statuses(thread_id)
  end

  # A run id the thread does not have was taken for the active run: the stop was
  # refused, after it had held the queue and marked that run as being stopped (#461).
  test "an interrupt naming a run the thread does not have changes nothing",
       %{thread_id: thread_id} do
    {:ok, _} = send_message(thread_id, "m1")
    await_statuses(thread_id, ["running"])
    {:ok, _} = send_message(thread_id, "m2")
    before = await_statuses(thread_id, ["running", "queued"])

    stop = %{"type" => "run.interrupt", "threadId" => thread_id, "runId" => "run:unknown"}
    assert {:error, "no running turn"} = Orchestration.dispatch(stop)

    assert await_statuses(thread_id, ["running", "queued"]) == before

    refute Enum.any?(
             StreamState.list(current(thread_id), "turn-item"),
             &(&1["type"] == "run_interrupt_request")
           )
  end

  # The interrupt's effect reads the run again, and ended the active one when nothing
  # drove it (#461).
  test "an interrupt effect naming an unknown run leaves an undriven turn alone",
       %{thread_id: thread_id} do
    {:ok, _} = send_message(thread_id, "m1")
    [running] = await_statuses(thread_id, ["running"])
    TurnWatch.release(running["id"])
    refute TurnWatch.driven?(running["id"])

    effect = %{
      "type" => "provider-turn.interrupt",
      "threadId" => thread_id,
      "args" => %{"runId" => "run:unknown"}
    }

    assert {:error, "no running turn"} = Orchestration.execute_effect(effect, nil, false)
    assert ["running"] = statuses(thread_id)
  end

  # The stop is refused at entry: past it, a child that had not started ended its task
  # and the user's Stop ended the thread's tasks, before the caller heard the error (#461).
  test "an interrupt naming an unknown run does not cancel an unstarted child's task",
       %{thread_id: parent} do
    child = delegate_unstarted(parent)

    stop = %{"type" => "run.interrupt", "threadId" => child, "runId" => "run:unknown"}
    assert {:error, "no running turn"} = Orchestration.dispatch(stop)

    assert %{"status" => "running"} = StreamState.get(current(parent), "subagent")["task"]
  end

  test "a user's Stop naming an unknown run does not cancel the thread's delegated tasks",
       %{thread_id: parent} do
    delegate_unstarted(parent)

    stop = %{
      "type" => "run.interrupt",
      "threadId" => parent,
      "runId" => "run:unknown",
      "stopDelegated" => true
    }

    assert {:error, "no running turn"} = dispatch_to_the_end(stop)

    assert %{"status" => "running"} = StreamState.get(current(parent), "subagent")["task"]
  end

  # A runtime stuck on its provider is killed at the MC's shutdown limit. Failing its run
  # then left a steer it held pending for good, since boot recovery skips an ended run.
  test "a runtime killed while the MC stops leaves its turn for boot recovery",
       %{thread_id: thread_id} do
    {:ok, _} = send_message(thread_id, "m1")
    await_statuses(thread_id, ["running"])
    [{runtime, _}] = Registry.lookup(HalC2.Codex.Registry, thread_id)
    gone = Process.monitor(runtime)

    HalC2.Orchestration.Recovery.leaving(true)
    on_exit(fn -> HalC2.Orchestration.Recovery.leaving(false) end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        Process.exit(runtime, :kill)
        assert_receive {:DOWN, ^gone, :process, _, _}, 5_000
        _ = :sys.get_state(TurnWatch)
      end)

    refute log =~ "lost its runtime"

    HalC2.Orchestration.Recovery.settle(thread_id)
    assert ["interrupted"] = statuses(thread_id)
  end

  # A store write that waited past its minute exited the runtime making it, and
  # TurnWatch abandoned the run as one whose session ended (hal-c2/hal-c2#644).
  @tag capture_log: true
  test "a turn whose store is slow finishes once the store catches up",
       %{thread_id: thread_id, dir: dir} do
    gate = Path.join(dir, "gate")
    File.mkdir_p!(gate)

    Application.put_env(:hal_c2, :codex_command, [
      "env",
      "FAKE_CODEX_GATE=#{gate}",
      "python3",
      "-u",
      @fake_codex
    ])

    {:ok, _} = send_message(thread_id, "m1", "answer from gate")
    await_statuses(thread_id, ["running"])
    [{runtime, _}] = Registry.lookup(HalC2.Codex.Registry, thread_id)
    store = suspend_store(thread_id)

    # The agent answers and ends its turn; the runtime's commit waits on the store,
    # and so does a client reading the thread behind it.
    File.write!(Path.join(gate, "answer"), "done")
    assert_receive {:logged, :warning, "a store append has waited" <> _}, 5_000
    test = self()
    spawn(fn -> send(test, {:read, current(thread_id)}) end)

    assert Process.alive?(runtime)
    resume_store(store)

    assert_receive {:read, %StreamState{}}, 5_000
    await_statuses(thread_id, ["completed"])
  end

  @tag capture_log: true
  test "a turn whose store is slow can still be stopped", %{thread_id: thread_id} do
    {:ok, _} = send_message(thread_id, "m1")
    [running] = await_statuses(thread_id, ["running"])
    store = suspend_store(thread_id)
    test = self()

    spawn(fn ->
      stop = %{"type" => "run.interrupt", "threadId" => thread_id, "runId" => running["id"]}
      send(test, {:stopped, Orchestration.dispatch(stop)})
    end)

    assert_receive {:logged, :warning, "a store append has waited" <> _}, 5_000
    resume_store(store)

    assert_receive {:stopped, {:ok, _}}, 5_000
    await_statuses(thread_id, ["interrupted"])
  end

  # The thread's stream writes its sidebar row itself, so while the store holds the row up
  # a stop waits behind it, and lands once the store catches up.
  @tag capture_log: true
  test "a turn whose store holds up the thread's sidebar row can still be stopped",
       %{thread_id: thread_id} do
    {:ok, _} = send_message(thread_id, "m1")
    [running] = await_statuses(thread_id, ["running"])
    stream = HalC2.Streams.ensure(thread_id)
    store = suspend_store(thread_id)
    test = self()

    send(stream, :shell)
    assert_receive {:logged, :warning, "a store put_shell has waited" <> _}, 5_000

    :erlang.trace(stream, true, [:receive])

    stopper =
      spawn(fn ->
        stop = %{"type" => "run.interrupt", "threadId" => thread_id, "runId" => running["id"]}
        send(test, {:stopped, Orchestration.dispatch(stop)})
      end)

    await_call(stream, stopper)
    :erlang.trace(stream, false, [:receive])
    refute_received {:stopped, _}
    resume_store(store)

    assert_receive {:stopped, {:ok, _}}, 5_000
    await_statuses(thread_id, ["interrupted"])
  end

  # The provider's turn ending after a delete cancelled its run wrote the run as
  # interrupted over the cancel.
  test "a turn that ends after its thread was deleted stays cancelled", %{thread_id: thread_id} do
    {:ok, _} = send_message(thread_id, "m1")
    [running] = await_statuses(thread_id, ["running"])
    [{runtime, _}] = Registry.lookup(HalC2.Codex.Registry, thread_id)
    stream = HalC2.Streams.ensure(thread_id)
    test = self()

    :ok = :sys.suspend(stream)
    :erlang.trace(stream, true, [:receive])
    deleter = spawn(fn -> send(test, {:deleted, delete(thread_id)}) end)
    await_call(stream, deleter)
    # Codex ends the turn as interrupted; the runtime writes the end behind the delete.
    :ok = HalC2.Codex.ThreadRuntime.interrupt(thread_id, running["id"])
    await_call(stream, runtime)
    :erlang.trace(stream, false, [:receive])
    :ok = :sys.resume(stream)

    assert_receive {:deleted, {:ok, _}}, 5_000
    assert ["cancelled"] = statuses(thread_id)
  end

  # A delete that cancelled the run while Codex started its turn was undone by the
  # runtime marking the run running once the turn had started.
  test "a turn that starts after its thread was deleted stays cancelled",
       %{thread_id: thread_id} do
    watch = suspend_watch()
    test = self()
    spawn(fn -> send(test, {:sent, send_message(thread_id, "m1")}) end)
    runtime = await_claim(watch)

    spawn(fn -> send(test, {:deleted, delete(thread_id)}) end)
    await_statuses(thread_id, ["cancelled"])
    release_claim(watch, runtime)

    assert_receive {:deleted, {:ok, _}}, 5_000
    assert_receive {:sent, {:ok, _}}, 5_000
    assert ["cancelled"] = statuses(thread_id)
  end

  # A start that gave up waiting on the runtime failed the run and started the next
  # message, then the runtime marked the failed run running: two runs at once, the
  # first never to end.
  test "a turn that starts after its start gave up stays failed, and the next one runs alone",
       %{thread_id: thread_id} do
    watch = suspend_watch()
    test = self()
    spawn(fn -> send(test, {:sent, send_message(thread_id, "m1")}) end)
    runtime = await_claim(watch)
    {:ok, _} = send_message(thread_id, "m2")
    [first, _] = await_statuses(thread_id, ["starting", "queued"])

    # As begin_turn/2 does when its call to the runtime times out. The next run's start
    # waits in the held runtime's queue, behind the turn that gave up.
    await_start(runtime, fn ->
      TurnWriter.abandon(thread_id, first["id"], "failed", TurnWriter.start_failure(nil, :closed))
    end)

    release_claim(watch, runtime)

    await_statuses(thread_id, ["failed", "running"])
    # The first turn's end, which Codex sends as it lets go of it, is not the second's.
    :ok = GenServer.call(runtime, :settle)
    assert ["failed", "running"] = statuses(thread_id)
  end

  # Codex took the prompt of a run that ended while it started the turn, so the agent
  # read the message: it closes the questions it answers, as the boot repair would.
  test "a message whose run ended as Codex took it closes the questions it answers",
       %{thread_id: thread_id} do
    {:ok, _} =
      HalC2.Streams.commit(thread_id, :thread, [
        {"runtime-request", "q1",
         %{
           "s" => %{
             "id" => "q1",
             "status" => "pending",
             "kind" => "user-input",
             "nodeId" => "node:q1",
             "createdAt" => HalC2.Orchestration.Entities.now(),
             "responseCapability" => %{"type" => "message"}
           }
         }}
      ])

    watch = suspend_watch()
    test = self()
    spawn(fn -> send(test, {:sent, send_message(thread_id, "m1")}) end)
    runtime = await_claim(watch)
    [run] = await_statuses(thread_id, ["starting"])
    TurnWriter.abandon(thread_id, run["id"], "failed", TurnWriter.start_failure(nil, :closed))
    release_claim(watch, runtime)
    assert_receive {:sent, {:ok, _}}, 5_000

    assert %{"status" => "cancelled", "closedBy" => "message"} = await_request(thread_id, "q1")
    assert ["failed"] = statuses(thread_id)
  end

  # Before each instance had its own, a run on another instance of the driver named the
  # driver's provider thread, and so the driver's session.
  test "a run from before instances had their own sessions fails into the session it ran in",
       %{thread_id: thread_id} do
    {:ok, _} = send_message(thread_id, "m1", "say done")
    [first] = await_statuses(thread_id, ["completed"])

    legacy = %{
      "id" => "run-legacy",
      "threadId" => thread_id,
      "status" => "running",
      "ordinal" => 2,
      "rootNodeId" => nil,
      "providerInstanceId" => "codex-work",
      "providerThreadId" => first["providerThreadId"]
    }

    {:ok, _} = HalC2.Streams.commit(thread_id, :thread, [{"run", legacy["id"], %{"s" => legacy}}])
    :ok = TurnWriter.abandon(thread_id, legacy["id"], "failed", "codex-work stopped")
    session = HalC2.Orchestration.Entities.provider_session_id("codex", thread_id)

    assert %{"lastError" => "codex-work stopped"} =
             StreamState.get(current(thread_id), "provider-session")[session]
  end

  test "a request from a run before instances had their own sessions answers to the session it ran in",
       %{thread_id: thread_id} do
    {:ok, _} = send_message(thread_id, "m1")
    [run] = await_statuses(thread_id, ["running"])
    [{runtime, _}] = Registry.lookup(HalC2.Codex.Registry, thread_id)
    # The run's ids as a pre-instance turn in flight across the upgrade carries
    # them: its instance is the other one, its provider thread the driver's,
    # which names the driver's session.
    ids = Map.put(:sys.get_state(runtime).turn.ids, :instance, "codex-work")

    {_state, request_id} =
      TurnWriter.open_request(
        %{thread_id: thread_id, turn: %{ids: ids}},
        "legacy-ask",
        "command",
        "run it?"
      )

    session = HalC2.Orchestration.Entities.provider_session_id("codex", thread_id)

    assert %{"responseCapability" => %{"type" => "live", "providerSessionId" => ^session}} =
             StreamState.get(current(thread_id), "runtime-request")[request_id]

    :ok = TurnWriter.abandon(thread_id, run["id"], "failed", "done asking")
  end

  # IdleSessions found the thread idle and released its runtime just as a message
  # started a run there: the runtime stopped under the start, and the run failed.
  test "a turn that starts as its idle runtime is released runs on a new one",
       %{thread_id: thread_id} do
    {:ok, _} = send_message(thread_id, "m1", "say done")
    await_statuses(thread_id, ["completed"])
    [{runtime, _}] = Registry.lookup(HalC2.Codex.Registry, thread_id)
    test = self()

    :ok = :sys.suspend(runtime)
    :erlang.trace(runtime, true, [:receive])
    spawn(fn -> send(test, {:released, Orchestration.release_session(thread_id)}) end)
    assert_receive {:trace, ^runtime, :receive, {:"$gen_call", _, :release}}, 5_000
    spawn(fn -> send(test, {:sent, send_message(thread_id, "m2")}) end)
    assert_receive {:trace, ^runtime, :receive, {:"$gen_call", _, {:start_turn, _}}}, 5_000
    :erlang.trace(runtime, false, [:receive])
    :ok = :sys.resume(runtime)

    assert_receive {:released, :ok}, 5_000
    assert_receive {:sent, {:ok, _}}, 5_000
    await_statuses(thread_id, ["completed", "running"])
    assert [{fresh, _}] = Registry.lookup(HalC2.Codex.Registry, thread_id)
    assert fresh != runtime
  end

  # A runtime that did not answer its release in time was taken for gone: its agent's
  # credential was revoked while it ran on, perhaps driving a turn.
  test "a runtime that does not answer its release in time is kept", %{thread_id: thread_id} do
    start_supervised!(HalC2.Mcp)
    {:ok, _} = send_message(thread_id, "m1", "say done")
    await_statuses(thread_id, ["completed"])
    [{runtime, _}] = Registry.lookup(HalC2.Codex.Registry, thread_id)
    credential = HalC2.Mcp.server(thread_id, "codex")

    :ok = :sys.suspend(runtime)
    Application.put_env(:hal_c2, :release_timeout_ms, 0)
    assert :busy = Orchestration.release_session(thread_id)
    assert [{^runtime, _}] = Registry.lookup(HalC2.Codex.Registry, thread_id)
    assert HalC2.Mcp.server(thread_id, "codex") == credential

    # The release it was asked for is the runtime's to answer: idle, it lets go then.
    ref = Process.monitor(runtime)
    :ok = :sys.resume(runtime)
    assert_receive {:DOWN, ^ref, :process, _, {:shutdown, :released}}, 5_000
  end

  # A session whose sandbox changed is stopped before the turn starts it again in the
  # new one. One that does not stop (busy after all) failed the run with "the provider
  # stopped" instead of saying it was busy.
  test "a turn whose session must change sandbox but stays busy fails saying so",
       %{thread_id: thread_id, dir: dir} do
    HalC2.Test.Env.put_app(:agent_sandbox_socket_dir, Path.join(dir, "sockets"))
    start_supervised!(HalC2.AgentSandbox.Proxy)

    {:ok, _} = send_message(thread_id, "m1", "say done")
    await_statuses(thread_id, ["completed"])
    [{runtime, _}] = Registry.lookup(HalC2.Codex.Registry, thread_id)

    # The session started in a sandbox the project no longer asks for.
    :ok = HalC2.AgentSandbox.Proxy.put_session(thread_id, "an-earlier-sandbox")
    :ok = :sys.suspend(runtime)
    Application.put_env(:hal_c2, :release_timeout_ms, 0)

    {:ok, _} = send_message(thread_id, "m2", "say done")
    [_, failed] = await_statuses(thread_id, ["completed", "failed"])
    assert failed["failure"] == "Codex could not start: the provider's session is busy"

    assert [{^runtime, _}] = Registry.lookup(HalC2.Codex.Registry, thread_id)
    :ok = :sys.resume(runtime)
  end

  # A released runtime leaves its registry before it stops, so a replacement can
  # register (and be handed the thread's MCP credential) while the release is
  # finishing. The credential is the live session's then: the release must not
  # revoke it from under the replacement. The stand-in below registers its
  # replacement in the Codex registry, which the release has already passed, as
  # it answers its own release from the Claude registry. That "already passed"
  # is the load-bearing assumption here, and it is `@session_registries` in
  # Orchestration (Codex before Claude) that provably orders it: reorder that
  # list and the release calls `:release` on the replacement stand-in, which
  # answers `:busy` at once, so this test fails on the `:ok` assertion below
  # instead of stalling on the release timeout.
  test "a release does not revoke the credential a replacement runtime has taken",
       %{thread_id: thread_id} do
    start_supervised!(HalC2.Mcp)
    credential = HalC2.Mcp.server(thread_id, "codex")
    test = self()

    released =
      spawn(fn ->
        {:ok, _} = Registry.register(HalC2.Claude.Registry, thread_id, nil)
        send(test, :registered)

        receive do
          {:"$gen_call", from, :release} ->
            starter = self()

            replacement =
              spawn(fn ->
                {:ok, _} = Registry.register(HalC2.Codex.Registry, thread_id, nil)
                send(starter, :replacement_registered)
                replacement_loop(thread_id, test)
              end)

            send(test, {:replacement, replacement})

            receive do
              :replacement_registered -> :ok
            after
              5_000 -> exit(:replacement_never_registered)
            end

            Registry.unregister(HalC2.Claude.Registry, thread_id)
            GenServer.reply(from, :ok)
        end
      end)

    assert_receive :registered
    on_exit(fn -> Process.exit(released, :kill) end)

    assert :ok = Orchestration.release_session(thread_id)
    assert_receive {:replacement, replacement}
    on_exit(fn -> Process.exit(replacement, :kill) end)
    assert [{^replacement, _}] = Registry.lookup(HalC2.Codex.Registry, thread_id)
    assert HalC2.Mcp.server(thread_id, "codex") == credential

    # With no runtime registered, a release revokes as before.
    send(replacement, :stop)
    assert_receive :replacement_unregistered
    assert :ok = Orchestration.release_session(thread_id)
    assert HalC2.Mcp.server(thread_id, "codex").authorization != credential.authorization
  end

  # A runtime that crashed (never unregistered itself — only `:release` does)
  # can still be in its registry when the release checks, until the Registry
  # handles its own DOWN. That dead entry is not a live replacement: the
  # credential is still revoked. The partitions are suspended, as in
  # `session_release_registry_test.exs`, so the dead entry provably remains.
  test "a release revokes the credential when only a dead session is still registered",
       %{thread_id: thread_id} do
    start_supervised!(HalC2.Mcp)
    credential = HalC2.Mcp.server(thread_id, "codex")
    test = self()

    dead =
      spawn(fn ->
        {:ok, _} = Registry.register(HalC2.Claude.Registry, thread_id, nil)
        send(test, :registered)

        receive do
          :die -> :ok
        end
      end)

    assert_receive :registered

    partitions =
      for {_id, child, :worker, _} <-
            Supervisor.which_children(Process.whereis(HalC2.Claude.Registry)),
          is_pid(child),
          do: child

    assert partitions != []
    Enum.each(partitions, &:sys.suspend/1)

    try do
      ref = Process.monitor(dead)
      send(dead, :die)
      assert_receive {:DOWN, ^ref, :process, _, _}, 5_000
      assert [{^dead, _}] = Registry.lookup(HalC2.Claude.Registry, thread_id)

      assert :ok = Orchestration.release_session(thread_id)
      assert HalC2.Mcp.server(thread_id, "codex").authorization != credential.authorization
    after
      Enum.each(partitions, &:sys.resume/1)
    end
  end

  # The other order: the runtime took a turn after the thread looked idle. Stopping it
  # left the run running with nothing driving it, for IdleSessions to fail.
  test "a runtime asked to release itself keeps the turn it drives", %{thread_id: thread_id} do
    {:ok, _} = send_message(thread_id, "m1")
    [running] = await_statuses(thread_id, ["running"])
    [{runtime, _}] = Registry.lookup(HalC2.Codex.Registry, thread_id)

    assert :busy = GenServer.call(runtime, :release)
    :ok = HalC2.Codex.ThreadRuntime.interrupt(thread_id, running["id"])
    await_statuses(thread_id, ["interrupted"])
    ref = Process.monitor(runtime)
    assert :ok = Orchestration.release_session(thread_id)
    assert_receive {:DOWN, ^ref, :process, _, {:shutdown, :released}}, 5_000
  end

  # A run that ended while the runtime started its turn (here its start gave up) never
  # reached the provider, and the next message's turn runs alone. Codex lets go of a
  # native turn it had started (see the test above); these start theirs after.
  for {instance, model} <- [
        {"claudeAgent", "claude-haiku-4-5"},
        {"opencode", "fake/one"},
        {"pi", "default"}
      ] do
    test "a #{instance} turn whose run ended as it started never reaches the provider",
         %{work: work, dir: dir} do
      thread_id = create_thread(work, unquote(instance), unquote(model))
      watch = suspend_watch()
      test = self()
      spawn(fn -> send(test, {:sent, send_message(thread_id, "m1", "first message")}) end)
      runtime = await_claim(watch)
      [first] = await_statuses(thread_id, ["starting"])
      TurnWriter.abandon(thread_id, first["id"], "failed", TurnWriter.start_failure(nil, :closed))
      release_claim(watch, runtime)
      assert_receive {:sent, {:ok, _}}, 5_000

      {:ok, _} = send_message(thread_id, "m2", "second message")
      await_statuses(thread_id, ["failed", "completed"])
      # The second turn's prompt carries the thread's history, the first message included.
      assert [prompt] = provider_prompts(dir, unquote(instance))
      assert prompt =~ "second message"
    end
  end

  # A turn Claude began by itself (a wake) whose run ended as it started: Claude is told
  # to stop it, and what it says goes on as between turns.
  test "a Claude wake whose run ended as it started is interrupted", %{work: work, dir: dir} do
    trace = Path.join(dir, "claude-trace.log")
    command = Application.get_env(:hal_c2, :claude_command)
    Application.put_env(:hal_c2, :claude_command, ["env", "FAKE_CLAUDE_TRACE=#{trace}" | command])
    thread_id = create_thread(work, "claudeAgent", "claude-haiku-4-5")
    {:ok, _} = send_message(thread_id, "m1", "hello")
    await_statuses(thread_id, ["completed"])
    [{runtime, _}] = Registry.lookup(HalC2.Claude.Registry, thread_id)
    session = :sys.get_state(runtime).session

    watch = suspend_watch()
    send(runtime, {:claude, session, {:message, claude_text("m-wake", "The build passed")}})
    ^runtime = await_claim(watch)
    [_, wake] = await_statuses(thread_id, ["completed", "starting"])
    TurnWriter.abandon(thread_id, wake["id"], "failed", TurnWriter.start_failure(nil, :closed))
    release_claim(watch, runtime)

    send(runtime, {:claude, session, {:message, %{"type" => "result", "subtype" => "success"}}})
    assert %{wake: nil, turn: nil} = :sys.get_state(runtime)
    assert File.read!(trace) =~ ~s("subtype": "interrupt")

    assert [] =
             for(
               %{"runId" => run} = m <- StreamState.list(current(thread_id), "message"),
               run == wake["id"] and m["role"] == "assistant",
               do: m
             )

    {:ok, _} = send_message(thread_id, "m2", "hello again")
    await_statuses(thread_id, ["completed", "failed", "completed"])
  end

  # Upstream #28173: a wake Claude ended before the user's turn started waits for a run
  # of its own through that turn. The thread refusing that run while the turn runs
  # must not leave the wake waiting for good, swallowing every later wake.
  test "a Claude wake refused while a user turn runs leaves the next wake a run of its own",
       %{work: work, dir: dir} do
    gate = Path.join(dir, "gate")
    File.mkdir_p!(gate)
    command = Application.get_env(:hal_c2, :claude_command)
    Application.put_env(:hal_c2, :claude_command, ["env", "FAKE_CLAUDE_GATE=#{gate}" | command])
    thread_id = create_thread(work, "claudeAgent", "claude-haiku-4-5")
    {:ok, _} = send_message(thread_id, "m1", "hello")
    await_statuses(thread_id, ["completed"])
    [{runtime, _}] = Registry.lookup(HalC2.Claude.Registry, thread_id)
    session = :sys.get_state(runtime).session

    refuse_wakes(hold: true)
    send(runtime, {:claude, session, {:message, claude_text("m-wake", "The build passed")}})
    send(runtime, {:claude, session, {:message, %{"type" => "result", "subtype" => "success"}}})
    assert_receive {:wake_held, task}, 5_000
    {:ok, _} = send_message(thread_id, "m2", "hold the turn")
    await_statuses(thread_id, ["completed", "running"])
    await_refused(task)
    File.write!(Path.join(gate, "turn-released"), "")
    await_statuses(thread_id, ["completed", "completed"])
    assert %{turn: nil, wake: nil} = :sys.get_state(runtime)

    Application.delete_env(:hal_c2, :wake_hook)
    send(runtime, {:claude, session, {:message, claude_text("m-wake-2", "The tests passed")}})
    send(runtime, {:claude, session, {:message, %{"type" => "result", "subtype" => "success"}}})
    await_statuses(thread_id, ["completed", "completed", "completed"])
    assert %{turn: nil, wake: nil} = :sys.get_state(runtime)
  end

  # Upstream #30114: a wake Claude ended between turns queued its run behind the user's
  # turn, and the user cancelled that run before it started. The runtime must let the
  # wake go, or it waits for good, every later wake joining it.
  test "a Claude wake whose queued run is cancelled leaves the next wake a run of its own",
       %{work: work, dir: dir} do
    gate = Path.join(dir, "gate")
    File.mkdir_p!(gate)
    command = Application.get_env(:hal_c2, :claude_command)
    Application.put_env(:hal_c2, :claude_command, ["env", "FAKE_CLAUDE_GATE=#{gate}" | command])
    thread_id = create_thread(work, "claudeAgent", "claude-haiku-4-5")
    {:ok, _} = send_message(thread_id, "m1", "hello")
    await_statuses(thread_id, ["completed"])
    [{runtime, _}] = Registry.lookup(HalC2.Claude.Registry, thread_id)
    session = :sys.get_state(runtime).session

    hold_wakes()
    send(runtime, {:claude, session, {:message, claude_text("m-wake", "The build passed")}})
    send(runtime, {:claude, session, {:message, %{"type" => "result", "subtype" => "success"}}})
    assert_receive {:wake_held, task}, 5_000
    {:ok, _} = send_message(thread_id, "m2", "hold the turn")
    await_statuses(thread_id, ["completed", "running"])
    send(task, {:go, :ok})
    [_, _, %{"id" => run_id}] = await_statuses(thread_id, ["completed", "running", "queued"])
    Application.delete_env(:hal_c2, :wake_hook)

    cancel = %{"type" => "queued-run.cancel", "threadId" => thread_id, "runId" => run_id}
    assert {:ok, _} = Orchestration.dispatch(cancel)
    File.write!(Path.join(gate, "turn-released"), "")
    await_statuses(thread_id, ["completed", "completed", "cancelled"])
    assert %{turn: nil, wake: nil} = :sys.get_state(runtime)

    send(runtime, {:claude, session, {:message, claude_text("m-wake-2", "The tests passed")}})
    send(runtime, {:claude, session, {:message, %{"type" => "result", "subtype" => "success"}}})
    await_statuses(thread_id, ["completed", "completed", "cancelled", "completed"])
    assert %{turn: nil, wake: nil} = :sys.get_state(runtime)
  end

  # #3108: a wake waiting for its run when the MC stopped lost its delivery with that
  # MC, while the wake itself went on with Claude's program. The MC that adopts the
  # program delivers it again, and later wakes get runs of their own.
  test "a Claude wake waiting for its run when the MC stopped is delivered once adopted",
       %{work: work} do
    durable_programs()

    thread_id = create_thread(work, "claudeAgent", "claude-haiku-4-5")
    {:ok, _} = send_message(thread_id, "m1", "hello")
    await_statuses(thread_id, ["completed"])
    [{runtime, _}] = Registry.lookup(HalC2.Claude.Registry, thread_id)
    session = :sys.get_state(runtime).session

    hold_wakes()
    send(runtime, {:claude, session, {:message, claude_text("m-wake", "The build passed")}})
    send(runtime, {:claude, session, {:message, %{"type" => "result", "subtype" => "success"}}})
    assert_receive {:wake_held, task}, 5_000

    # The MC stops: the runtime and the delivery go, Claude's program stays.
    ref = Process.monitor(session)
    HalC2.Orchestration.Recovery.leaving(true)
    GenServer.stop(runtime, :shutdown)
    assert_receive {:DOWN, ^ref, _, _, _}, 5_000
    Process.exit(task, :kill)
    HalC2.Orchestration.Recovery.leaving(false)
    Application.delete_env(:hal_c2, :wake_hook)

    survivor = HalC2.Subprocess.Durable.survivors_peek()[thread_id]
    assert :ok = HalC2.Claude.ThreadRuntime.adopt(thread_id, survivor)
    await_statuses(thread_id, ["completed", "completed"])
    [{runtime, _}] = Registry.lookup(HalC2.Claude.Registry, thread_id)
    assert %{turn: nil, wake: nil, session: session} = :sys.get_state(runtime)

    send(runtime, {:claude, session, {:message, claude_text("m-wake-2", "The tests passed")}})
    send(runtime, {:claude, session, {:message, %{"type" => "result", "subtype" => "success"}}})
    await_statuses(thread_id, ["completed", "completed", "completed"])
    assert %{turn: nil, wake: nil} = :sys.get_state(runtime)
    stop_durable(runtime)
  end

  # The mode can change between the last save and the end of the MC, so a grant in the
  # save may be one the user has taken back.
  test "what the user always allowed Codex this session is asked again after a restart",
       %{thread_id: thread_id} do
    durable_programs()
    {:ok, _} = send_message(thread_id, "m1", "wait")
    await_statuses(thread_id, ["running"])
    runtime = codex_asks(thread_id, "one")
    id = "runtime-request:codex:one"

    :ok =
      HalC2.Codex.ThreadRuntime.respond(thread_id, id, %{"decision" => "acceptForSession"})

    ^runtime = codex_asks(thread_id, "two")
    assert ["resolved"] = codex_requests(thread_id)

    conn = :sys.get_state(runtime).conn
    ref = Process.monitor(conn)
    HalC2.Orchestration.Recovery.leaving(true)
    GenServer.stop(runtime, :shutdown)
    assert_receive {:DOWN, ^ref, _, _, _}, 5_000
    HalC2.Orchestration.Recovery.leaving(false)

    survivor = HalC2.Subprocess.Durable.survivors_peek()[thread_id]
    assert [_] = survivor.snapshot.state.allowances.kinds
    assert :ok = HalC2.Codex.ThreadRuntime.adopt(thread_id, survivor)
    runtime = codex_asks(thread_id, "three")
    assert ["pending", "resolved"] = codex_requests(thread_id)
    stop_durable(runtime)
  end

  # Codex asks to run a command, as the thread's runtime hears it.
  defp codex_asks(thread_id, id) do
    [{runtime, _}] = Registry.lookup(HalC2.Codex.Registry, thread_id)
    %{conn: conn, native_thread_id: native} = :sys.get_state(runtime)
    params = %{"threadId" => native, "itemId" => id, "command" => "run #{id}"}
    request = {:request, "ask-#{id}", "item/commandExecution/requestApproval", params}
    send(runtime, {:json_rpc, conn, request})
    :sys.get_state(runtime)
    runtime
  end

  defp codex_requests(thread_id) do
    HalC2.Streams.state(thread_id)
    |> StreamState.list("runtime-request")
    |> Enum.map(& &1["status"])
    |> Enum.sort()
  end

  # #3108, the other side: the wake's delivery had landed, its run queued behind the
  # user's turn, when the MC stopped. The next boot adopts Claude's program, so the
  # queued wake run stays (a settle would cancel it as a lost wake), and the adopted
  # runtime's second delivery of the wake, under the same message id, is the one the
  # thread already has: one wake run, started once the user's turn ends.
  test "a Claude wake whose run was queued when the MC stopped runs once after adopt",
       %{work: work} do
    alias HalC2.Orchestration.{Recovery, Wake}

    durable_programs()
    start_supervised!(Wake)
    thread_id = create_thread(work, "claudeAgent", "claude-haiku-4-5")
    {:ok, _} = send_message(thread_id, "m1", "hello")
    await_statuses(thread_id, ["completed"])
    [{runtime, _}] = Registry.lookup(HalC2.Claude.Registry, thread_id)
    session = :sys.get_state(runtime).session

    hold_wakes()
    send(runtime, {:claude, session, {:message, claude_text("m-wake", "The build passed")}})
    send(runtime, {:claude, session, {:message, %{"type" => "result", "subtype" => "success"}}})
    assert_receive {:wake_held, task}, 5_000
    {:ok, _} = send_message(thread_id, "m2", "start and wait")
    await_statuses(thread_id, ["completed", "running"])
    send(task, {:go, :ok})
    await_statuses(thread_id, ["completed", "running", "queued"])
    Application.delete_env(:hal_c2, :wake_hook)
    :ok = Wake.drain()

    # The MC stops: the runtime goes, Claude's program stays in the user's turn.
    ref = Process.monitor(session)
    Recovery.leaving(true)
    GenServer.stop(runtime, :shutdown)
    assert_receive {:DOWN, ^ref, _, _, _}, 5_000

    # The next boot adopts the program rather than settling the thread, which would
    # cancel the wake's run (`Recovery`'s lost wakes); the runtime delivers the wake again.
    settled = Recovery.run()
    Recovery.start_reattach()
    :ok = Wake.drain()
    [_, _, wake_run] = await_statuses(thread_id, ["completed", "running", "queued"])
    assert settled == []
    [{runtime, _}] = Registry.lookup(HalC2.Claude.Registry, thread_id)
    assert %{wake: %{message_id: wake_id}} = :sys.get_state(runtime)
    assert wake_run["userMessageId"] == wake_id

    # Claude answers the user's turn; the wake's run starts after it.
    session = :sys.get_state(runtime).session
    send(runtime, {:claude, session, {:message, claude_text("m-answer", "Done")}})
    send(runtime, {:claude, session, {:message, %{"type" => "result", "subtype" => "success"}}})
    await_statuses(thread_id, ["completed", "completed", "completed"])
    assert %{turn: nil, wake: nil} = :sys.get_state(runtime)

    wakes =
      for %{"providerWake" => true} = m <- StreamState.list(current(thread_id), "message"),
          do: m

    assert [%{"id" => ^wake_id}] = wakes

    send(runtime, {:claude, session, {:message, claude_text("m-wake-2", "The tests passed")}})
    send(runtime, {:claude, session, {:message, %{"type" => "result", "subtype" => "success"}}})
    await_statuses(thread_id, ["completed", "completed", "completed", "completed"])
    assert %{turn: nil, wake: nil} = :sys.get_state(runtime)
    stop_durable(runtime)
  end

  # Regressions prop/hal_c2/pi_steer_prop_test.exs found: a Pi wake whose own run never
  # came stuck in the runtime, so Pi's next wake got no run and the idle runtime would
  # not let Pi go. Here the thread refuses the wake's run outright, which is the same
  # to the runtime as a run cancelled from the queue.
  test "a Pi wake a turn took over leaves the next wake a run of its own", %{work: work} do
    thread_id = create_thread(work, "pi", "default")
    {:ok, _} = send_message(thread_id, "m1", "hello")
    await_statuses(thread_id, ["completed"])
    {runtime, conn} = pi_runtime(thread_id)

    refuse_wakes(hold: true)
    send(runtime, {:json_rpc, conn, {:notification, "agent_start", %{}}})
    assert_receive {:wake_held, task}, 5_000
    {:ok, _} = send_message(thread_id, "m2", "take it over")
    await_statuses(thread_id, ["completed", "completed"])
    await_refused(task)

    assert_wakes_again(thread_id, runtime, conn, ["completed", "completed"])
  end

  test "a refused Pi wake that Pi exited at leaves the next wake a run of its own",
       %{work: work} do
    thread_id = create_thread(work, "pi", "default")
    {:ok, _} = send_message(thread_id, "m1", "hello")
    await_statuses(thread_id, ["completed"])
    {runtime, conn} = pi_runtime(thread_id)

    refuse_wakes(hold: false)
    send(runtime, {:json_rpc, conn, {:notification, "agent_start", %{}}})
    assert_receive {:wake_held, task}, 5_000
    await_refused(task)
    assert %{wake: %{open: true, buffer: nil}} = :sys.get_state(runtime)
    ref = Process.monitor(conn)
    Process.exit(conn, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}, 5_000
    assert %{conn: nil} = :sys.get_state(runtime)

    {:ok, _} = send_message(thread_id, "m2", "hello again")
    await_statuses(thread_id, ["completed", "completed"])
    {^runtime, conn} = pi_runtime(thread_id)
    assert_wakes_again(thread_id, runtime, conn, ["completed", "completed"])
  end

  # A wake Pi settled before its run came, whose run then never comes: the thread takes
  # the wake's message (the hook stands in for the engine) and the user cancels the run
  # from the queue, which the runtime never hears of. A turn in between leaves the
  # settled wake for its own run.
  test "a settled Pi wake whose run never came leaves the next wake a run of its own",
       %{work: work} do
    thread_id = create_thread(work, "pi", "default")
    {:ok, _} = send_message(thread_id, "m1", "hello")
    await_statuses(thread_id, ["completed"])
    {runtime, conn} = pi_runtime(thread_id)

    Application.put_env(:hal_c2, :wake_hook, {__MODULE__, :take_wake, [self()]})
    on_exit(fn -> Application.delete_env(:hal_c2, :wake_hook) end)
    send(runtime, {:json_rpc, conn, {:notification, "agent_start", %{}}})
    assert_receive {:wake_taken, task}, 5_000
    ref = Process.monitor(task)
    assert_receive {:DOWN, ^ref, _, _, _}, 5_000
    send(runtime, {:json_rpc, conn, {:notification, "agent_settled", %{}}})
    assert %{wake: %{open: false, buffer: [_, _]}} = :sys.get_state(runtime)

    {:ok, _} = send_message(thread_id, "m2", "hello again")
    await_statuses(thread_id, ["completed", "completed"])
    assert_wakes_again(thread_id, runtime, conn, ["completed", "completed"])
  end

  def take_wake(test, _command) do
    send(test, {:wake_taken, self()})
    {:ok, :cancelled}
  end

  # A wake's delivery still trying when Pi settles that wake and starts another: the new
  # wake's delivery is under way too, and the old one's refusal is not the new wake's.
  test "a Pi wake keeps its work when the delivery of an earlier wake is refused",
       %{work: work} do
    thread_id = create_thread(work, "pi", "default")
    {:ok, _} = send_message(thread_id, "m1", "hello")
    await_statuses(thread_id, ["completed"])
    {runtime, conn} = pi_runtime(thread_id)
    answer_wakes()

    send(runtime, {:json_rpc, conn, {:notification, "agent_start", %{}}})
    assert_receive {:wake_try, first}, 5_000
    send(runtime, {:json_rpc, conn, {:notification, "agent_settled", %{}}})
    send(runtime, {:json_rpc, conn, {:notification, "agent_start", %{}}})
    assert_receive {:wake_try, second}, 5_000
    refuse_every_try(first)
    assert %{wake: %{open: true, buffer: [_, _]}} = :sys.get_state(runtime)

    send(second, {:answer, :ok})
    await_statuses(thread_id, ["completed", "running"])
    send(runtime, {:json_rpc, conn, {:notification, "agent_settled", %{}}})
    await_statuses(thread_id, ["completed", "completed"])
    assert Orchestration.release_session(thread_id) == :ok
  end

  # Pi exits at a wake whose run has not come, and the next Pi starts work by itself:
  # the first wake's run still ends failed, and the new work gets a run of its own.
  test "a Pi wake cut short by Pi exiting still fails after Pi wakes again", %{work: work} do
    thread_id = create_thread(work, "pi", "default")
    {:ok, _} = send_message(thread_id, "m1", "hello")
    await_statuses(thread_id, ["completed"])
    {runtime, conn} = pi_runtime(thread_id)
    answer_wakes()

    send(runtime, {:json_rpc, conn, {:notification, "agent_start", %{}}})
    assert_receive {:wake_try, first}, 5_000
    ref = Process.monitor(conn)
    Process.exit(conn, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}, 5_000
    assert %{conn: nil} = :sys.get_state(runtime)

    {:ok, _} = send_message(thread_id, "m2", "hello again")
    await_statuses(thread_id, ["completed", "completed"])
    {^runtime, conn} = pi_runtime(thread_id)
    send(runtime, {:json_rpc, conn, {:notification, "agent_start", %{}}})
    assert_receive {:wake_try, second}, 5_000

    send(first, {:answer, :ok})
    await_statuses(thread_id, ["completed", "completed", "failed"])
    send(second, {:answer, :ok})
    await_statuses(thread_id, ["completed", "completed", "failed", "running"])
    send(runtime, {:json_rpc, conn, {:notification, "agent_settled", %{}}})
    await_statuses(thread_id, ["completed", "completed", "failed", "completed"])
  end

  # A Pi exit at wake A, then the new Pi's wake B joins it: A's run takes the cut part,
  # and B's delivery is refused. Nothing is left that could show B's work, so it shows
  # in no turn, and Pi's next wake is a wake of its own.
  test "a Pi wake refused after its earlier part ran shows in no turn", %{work: work} do
    {thread_id, runtime, first, second} = cut_and_woken(work)

    send(first, {:answer, :ok})
    await_statuses(thread_id, ["completed", "completed", "failed"])
    refuse_every_try(second)
    assert %{wake: %{open: true, buffer: nil, ids: []}} = :sys.get_state(runtime)

    {^runtime, conn} = pi_runtime(thread_id)
    send(runtime, {:json_rpc, conn, {:notification, "agent_settled", %{}}})
    assert %{wake: nil} = :sys.get_state(runtime)
    assert_wakes_again(thread_id, runtime, conn, ["completed", "completed", "failed"])
  end

  # As above, with A's delivery refused and B's run taking the cut part: the new Pi's
  # work, which no delivery is left for, asks for a run of its own.
  test "a Pi wake whose run took an earlier cut part asks for a run for the rest",
       %{work: work} do
    {thread_id, runtime, first, second} = cut_and_woken(work)

    refuse_every_try(first)
    send(second, {:answer, :ok})
    assert_receive {:wake_try, third}, 5_000
    send(third, {:answer, :ok})
    await_statuses(thread_id, ["completed", "completed", "failed", "running"])

    {^runtime, conn} = pi_runtime(thread_id)
    send(runtime, {:json_rpc, conn, {:notification, "agent_settled", %{}}})
    await_statuses(thread_id, ["completed", "completed", "failed", "completed"])
    assert Orchestration.release_session(thread_id) == :ok
  end

  # A settled wake's delivery refused while a turn runs: the wake is gone, and Pi's next
  # wake is a wake of its own (hal-c2/hal-c2#1371).
  test "a Pi wake refused while a turn runs shows in no turn", %{work: work, dir: dir} do
    thread_id = create_thread(work, "pi", "default")
    {:ok, _} = send_message(thread_id, "m1", "hello")
    await_statuses(thread_id, ["completed"])
    {runtime, conn} = pi_runtime(thread_id)
    answer_wakes()

    send(runtime, {:json_rpc, conn, {:notification, "agent_start", %{}}})
    assert_receive {:wake_try, first}, 5_000
    send(runtime, {:json_rpc, conn, {:notification, "agent_settled", %{}}})
    assert %{wake: %{open: false}} = :sys.get_state(runtime)

    hold = %{"match" => "hold", "steps" => [%{"text" => "Working."}, %{"waitAbort" => true}]}
    File.write!(Path.join(dir, "config.json"), Jason.encode!(%{"turns" => [hold]}))
    {:ok, _} = send_message(thread_id, "m2", "hold m2")
    await_statuses(thread_id, ["completed", "running"])
    assert %{turn: %{}} = :sys.get_state(runtime)

    refuse_every_try(first)
    assert %{wake: nil} = :sys.get_state(runtime)

    {:ok, _} = Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => thread_id})
    await_statuses(thread_id, ["completed", "interrupted"])
    assert_wakes_again(thread_id, runtime, conn, ["completed", "interrupted"])
  end

  # Pi exits at a wake whose delivery is held, a turn runs on a new Pi, and that Pi
  # starts work by itself: the second wake joins the cut first one, its delivery held too.
  defp cut_and_woken(work) do
    thread_id = create_thread(work, "pi", "default")
    {:ok, _} = send_message(thread_id, "m1", "hello")
    await_statuses(thread_id, ["completed"])
    {runtime, conn} = pi_runtime(thread_id)
    answer_wakes()

    send(runtime, {:json_rpc, conn, {:notification, "agent_start", %{}}})
    assert_receive {:wake_try, first}, 5_000
    ref = Process.monitor(conn)
    Process.exit(conn, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}, 5_000
    assert %{conn: nil} = :sys.get_state(runtime)

    {:ok, _} = send_message(thread_id, "m2", "hello again")
    await_statuses(thread_id, ["completed", "completed"])
    {^runtime, conn} = pi_runtime(thread_id)
    send(runtime, {:json_rpc, conn, {:notification, "agent_start", %{}}})
    assert_receive {:wake_try, second}, 5_000
    {thread_id, runtime, first, second}
  end

  # Every try of a wake's run waits for the test's answer (`{:answer, result}`), with no
  # pause between tries.
  defp answer_wakes do
    Application.put_env(:hal_c2, :wake_hook, {__MODULE__, :answer_wake, [self()]})
    Application.put_env(:hal_c2, :wake_pause, {__MODULE__, :no_pause, []})

    on_exit(fn ->
      Application.delete_env(:hal_c2, :wake_hook)
      Application.delete_env(:hal_c2, :wake_pause)
    end)
  end

  def answer_wake(test, _command) do
    send(test, {:wake_try, self()})
    await_test(test, :answer)
  end

  # Waits for the test's `{tag, result}`, or for the test to end. Not for a time: a try
  # that gave up on a slow test would be tried again, and the test take that try for
  # the next wake's (#1745).
  defp await_test(test, tag) do
    ref = Process.monitor(test)

    receive do
      {^tag, result} ->
        Process.demonitor(ref, [:flush])
        result

      {:DOWN, ^ref, _, _, _} ->
        {:error, "no answer"}
    end
  end

  # Refuses the delivery's every try; the runtime has heard (`on_dropped`) once it ends.
  defp refuse_every_try(task) do
    ref = Process.monitor(task)
    refuse_tries(task, ref)
  end

  defp refuse_tries(task, ref) do
    send(task, {:answer, {:error, "refused"}})

    receive do
      {:wake_try, ^task} -> refuse_tries(task, ref)
      {:DOWN, ^ref, _, _, _} -> :ok
    after
      5_000 -> flunk("the wake's delivery never gave up")
    end
  end

  # Pi wakes once more, and settles: the wake runs as a turn of its own, after which the
  # idle runtime lets Pi go.
  defp assert_wakes_again(thread_id, runtime, conn, before) do
    Application.delete_env(:hal_c2, :wake_hook)
    send(runtime, {:json_rpc, conn, {:notification, "agent_start", %{}}})
    await_statuses(thread_id, before ++ ["running"])
    send(runtime, {:json_rpc, conn, {:notification, "agent_settled", %{}}})
    await_statuses(thread_id, before ++ ["completed"])
    assert Orchestration.release_session(thread_id) == :ok
  end

  defp pi_runtime(thread_id) do
    [{runtime, _}] = Registry.lookup(HalC2.Pi.Registry, thread_id)
    {runtime, :sys.get_state(runtime).conn}
  end

  # The thread refuses every try of a wake's run, the first held until the test's turn
  # has taken the wake over (`hold: true`).
  defp refuse_wakes(hold: hold) do
    Application.put_env(:hal_c2, :wake_hook, {__MODULE__, :refuse_wake, [self(), hold]})
    Application.put_env(:hal_c2, :wake_pause, {__MODULE__, :no_pause, []})

    on_exit(fn ->
      Application.delete_env(:hal_c2, :wake_hook)
      Application.delete_env(:hal_c2, :wake_pause)
    end)
  end

  def refuse_wake(test, hold, _command) do
    if Process.put(:wake_tried, true) == nil do
      send(test, {:wake_held, self()})

      if hold, do: await_test(test, :go)
    end

    {:error, "refused"}
  end

  def no_pause(_attempt), do: 0

  # Claude's program outlives its runtime, as across an MC restart, and its watcher looks
  # once a second, so it does not outlive the test by long (`stop_durable/1`).
  defp durable_programs do
    Application.put_env(:hal_c2, :durable_programs, true)
    Application.put_env(:hal_c2, :durable_look_seconds, 1)

    on_exit(fn ->
      Application.put_env(:hal_c2, :durable_programs, false)
      Application.delete_env(:hal_c2, :durable_look_seconds)
      HalC2.Orchestration.Recovery.leaving(false)
    end)
  end

  # Stops a runtime, as the MC does when it is not leaving: its durable program goes too.
  defp stop_durable(runtime) do
    state = :sys.get_state(runtime)
    session = Process.monitor(Map.get(state, :session) || state.conn)
    GenServer.stop(runtime, :shutdown)
    assert_receive {:DOWN, ^session, _, _, _}, 5_000
  end

  # The thread takes a wake's run once the test lets its first try go (`{:go, _}`).
  defp hold_wakes do
    Application.put_env(:hal_c2, :wake_hook, {__MODULE__, :hold_wake, [self()]})
    on_exit(fn -> Application.delete_env(:hal_c2, :wake_hook) end)
  end

  def hold_wake(test, _command) do
    if Process.put(:wake_tried, true) == nil do
      send(test, {:wake_held, self()})
      await_test(test, :go)
    end

    :ok
  end

  # Every try refused, the runtime has heard (`on_dropped`) by the time the task ends.
  defp await_refused(task) do
    ref = Process.monitor(task)
    send(task, {:go, :ok})
    assert_receive {:DOWN, ^ref, _, _, _}, 5_000
  end

  # A turn Claude only compacts in has no assistant message, so its compact boundary
  # is where a rollback to it resumes. The boundary is on the provider turn by the
  # time anything sees the run end: a resume read on that end would otherwise miss it.
  # (A thread's first `/compact` has nothing to compact and is refused, so it talks first.)
  test "a compact-only Claude turn records its boundary as the head before its run ends",
       %{work: work} do
    thread_id = create_thread(work, "claudeAgent", "claude-haiku-4-5")
    {:ok, _} = send_message(thread_id, "m1", "hello")
    [%{"id" => first}] = await_statuses(thread_id, ["completed"])

    {:ok, _} = send_message(thread_id, "m2", "/compact")
    {ended, head} = await_end(thread_id, first, nil)

    assert %{"s" => %{"status" => "completed"}} = ended.patch
    assert %{patch: %{"s" => %{"nativeTurnRef" => %{"nativeId" => "compact-2"}}}} = head
    assert head.seq < ended.seq
  end

  # The event that ended a run other than `done`, and the event before it that
  # recorded that run's provider turn head (nil if none had), as the stream published them.
  defp await_end(thread_id, done, head) do
    receive do
      {:hal_c2_stream, ^thread_id, {:events, events}} ->
        head =
          Enum.find(
            events,
            head,
            &(&1.kind == "provider-turn" and &1.entity != "provider-turn:claudeAgent:#{done}" and
                is_map(&1.patch["s"]["nativeTurnRef"]))
          )

        ended =
          Enum.find(
            events,
            &(&1.kind == "run" and &1.entity != done and
                &1.patch["s"]["status"] in ["completed", "failed", "interrupted"])
          )

        if ended, do: {ended, head}, else: await_end(thread_id, done, head)

      {:hal_c2_stream, ^thread_id, _} ->
        await_end(thread_id, done, head)
    after
      5_000 -> flunk("the run never ended")
    end
  end

  # The replacement stand-in in the credential test above: answers a release
  # `:busy` at once (see that test's ordering note) and keeps waiting for `:stop`.
  defp replacement_loop(thread_id, test) do
    receive do
      :stop ->
        Registry.unregister(HalC2.Codex.Registry, thread_id)
        send(test, :replacement_unregistered)

      {:"$gen_call", from, :release} ->
        GenServer.reply(from, :busy)
        replacement_loop(thread_id, test)
    end
  end

  defp create_thread(work, instance, model) do
    thread_id = "thread-#{System.unique_integer([:positive])}"
    :ok = HalC2.Streams.subscribe(thread_id, self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => thread_id,
        "projectId" => "project-1",
        "title" => "Turns",
        "modelSelection" => %{"instanceId" => instance, "model" => model},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    thread_id
  end

  # The prompts a fake provider got, one per turn it ran.
  defp provider_prompts(dir, instance) do
    {file, prompt?} =
      case instance do
        "claudeAgent" -> {"provider.log", &Map.has_key?(&1, "text")}
        "opencode" -> {"provider.log", &match?(%{"in" => %{"method" => "session/prompt"}}, &1)}
        "pi" -> {"log.jsonl", &match?(%{"recv" => %{"type" => "prompt"}}, &1)}
      end

    # The fake is still running, so a line it is still writing is left out.
    for line <- File.read!(Path.join(dir, file)) |> HalC2.Test.Jsonl.lines(),
        entry = JSON.decode!(line),
        prompt?.(entry),
        do: line
  end

  defp claude_text(id, text),
    do: %{
      "type" => "assistant",
      "message" => %{"id" => id, "content" => [%{"type" => "text", "text" => text}]}
    }

  defp current(thread_id), do: HalC2.Streams.Server.state(HalC2.Streams.ensure(thread_id))

  # Suspends the store, and has every write it holds up log at once. The sidebar row the
  # turn's start scheduled is written first, once the runtime is done with that start, so
  # the next write held up is the one the test makes.
  defp suspend_store(thread_id) do
    [{runtime, _}] = Registry.lookup(HalC2.Codex.Registry, thread_id)
    :sys.get_state(runtime)
    :ok = HalC2.Streams.flush_shell(thread_id)
    Application.put_env(:hal_c2, :store_slow_write_ms, 0)
    on_exit(fn -> Application.delete_env(:hal_c2, :store_slow_write_ms) end)
    HalC2.Test.LogTap.attach()
    store = Process.whereis(HalC2.Store)
    :ok = :sys.suspend(store)
    store
  end

  defp resume_store(store) do
    Application.delete_env(:hal_c2, :store_slow_write_ms)
    :ok = :sys.resume(store)
  end

  defp suspend_watch do
    watch = Process.whereis(TurnWatch)
    :ok = :sys.suspend(watch)
    :erlang.trace(watch, true, [:receive])
    watch
  end

  # The runtime claiming a run from the suspended TurnWatch, once the turn started,
  # held there until `release_claim/2`. The claim's call gives up after 5 s and the
  # runtime goes on with the turn, so the runtime is suspended too: held however long
  # the test takes.
  defp await_claim(watch) do
    assert_receive {:trace, ^watch, :receive,
                    {:"$gen_call", {runtime, _}, {:posted, _, {:claim, _, _, _}}}},
                   5_000

    :erlang.trace(watch, false, [:receive])
    true = :erlang.suspend_process(runtime)
    runtime
  end

  # Lets the held runtime go on. The watch has answered the claim once it answers
  # `get_state` (the claim was queued first), so the runtime finds the answer when it
  # resumes, even though its call's 5 s may be long gone.
  defp release_claim(watch, runtime) do
    :ok = :sys.resume(watch)
    _ = :sys.get_state(watch)
    true = :erlang.resume_process(runtime)
  end

  # Runs `fun`, then waits for a `start_turn` sent to `runtime`, which is in its queue
  # once heard. Heard as it is sent: a suspended runtime traces nothing it receives.
  # The start comes from behind git (its checkpoint baseline may take its own 5 s).
  defp await_start(runtime, fun) do
    1 =
      :erlang.trace_pattern(
        :send,
        [{[runtime, {:"$gen_call", :_, {:start_turn, :_}}], [], []}],
        []
      )

    :erlang.trace(:all, true, [:send])

    try do
      fun.()

      assert_receive {:trace, _, :send, {:"$gen_call", _, {:start_turn, _}}, ^runtime},
                     HalC2.Test.Wait.ms()
    after
      :erlang.trace(:all, false, [:send])
      :erlang.trace_pattern(:send, true, [])
    end
  end

  # A running task of `parent` whose child thread has started no run.
  defp delegate_unstarted(parent) do
    child = parent <> "-child"
    lineage = %{"relationshipToParent" => "subagent", "parentThreadId" => parent}

    task = %{
      "id" => "task",
      "origin" => "app_owned",
      "childThreadId" => child,
      "status" => "running"
    }

    {:ok, _} =
      HalC2.Streams.commit(child, :thread, [
        {"thread", child, %{"s" => %{"id" => child, "lineage" => lineage}}}
      ])

    {:ok, _} =
      HalC2.Streams.commit(parent, :thread, [
        {"subagent", "task", %{"s" => task}},
        {"node", "task", %{"s" => %{"id" => "task", "status" => "running"}}}
      ])

    child
  end

  # Returns the reply once the processes the command spawned are gone too: a Stop
  # cancels tasks in processes of its own.
  defp dispatch_to_the_end(command) do
    caller =
      Task.async(fn ->
        receive do: (:go -> Orchestration.dispatch(command))
      end)

    :erlang.trace(caller.pid, true, [:procs])
    send(caller.pid, :go)
    reply = Task.await(caller)

    delivered = :erlang.trace_delivered(:all)
    assert_receive {:trace_delivered, :all, ^delivered}, 5_000
    await_spawned(caller.pid)
    reply
  end

  defp await_spawned(caller) do
    receive do
      {:trace, ^caller, :spawn, pid, _} ->
        gone = Process.monitor(pid)
        assert_receive {:DOWN, ^gone, :process, _, _}, 5_000
        await_spawned(caller)
    after
      0 -> :ok
    end
  end

  defp send_message(thread_id, message_id, text \\ nil) do
    Orchestration.dispatch(%{
      "type" => "message.dispatch",
      "threadId" => thread_id,
      "messageId" => message_id,
      "text" => text || "wait #{message_id}",
      "attachments" => [],
      "dispatchMode" => %{"type" => "queue_after_active"}
    })
  end

  defp delete(thread_id),
    do: Orchestration.dispatch(%{"type" => "thread.delete", "threadId" => thread_id})

  defp await_call(stream, from),
    do: assert_receive({:trace, ^stream, :receive, {:"$gen_call", {^from, _}, _}}, 5_000)

  defp statuses(thread_id) do
    HalC2.Streams.ensure(thread_id)
    |> HalC2.Streams.Server.state()
    |> StreamState.list("run")
    |> Enum.sort_by(& &1["ordinal"])
    |> Enum.map(& &1["status"])
  end

  # Waits until the thread's request `id` is no longer pending; returns it.
  defp await_request(thread_id, id) do
    case StreamState.get(current(thread_id), "runtime-request")[id] do
      %{"status" => "pending"} ->
        receive do
          {:hal_c2_stream, ^thread_id, _} -> await_request(thread_id, id)
        after
          5_000 -> flunk("request #{id} stayed pending")
        end

      request ->
        request
    end
  end

  # Waits until the thread's runs, in order, have these statuses; returns the runs.
  defp await_statuses(thread_id, statuses) do
    runs =
      HalC2.Streams.ensure(thread_id)
      |> HalC2.Streams.Server.state()
      |> StreamState.list("run")
      |> Enum.sort_by(& &1["ordinal"])

    if Enum.map(runs, & &1["status"]) == statuses do
      runs
    else
      receive do
        {:hal_c2_stream, ^thread_id, _} -> await_statuses(thread_id, statuses)
      after
        HalC2.Test.Wait.ms() ->
          flunk("runs never reached #{inspect(statuses)}, at #{inspect(statuses(thread_id))}")
      end
    end
  end
end
