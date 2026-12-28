defmodule HalC2.SubprocessScopesTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog, only: [capture_log: 1]
  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.Diagnostics
  alias HalC2.Orchestration.Recovery
  alias HalC2.Subprocess
  alias HalC2.Subprocess.Durable
  alias HalC2.Subprocess.Orphans
  alias HalC2.Subprocess.Scopes
  alias HalC2.Test.FakeSystemd

  @moduletag capture_log: true
  @moduletag :tmp_dir

  setup %{tmp_dir: home} do
    prev_home = Application.get_env(:hal_c2, :home)
    prev_durable = Application.get_env(:hal_c2, :durable_programs)
    Application.put_env(:hal_c2, :home, home)
    Application.put_env(:hal_c2, :durable_programs, true)
    Scopes.reset()

    on_exit(fn ->
      Recovery.leaving(false)
      FakeSystemd.uninstall!()
      stop_orphans()
      restore_env(:home, prev_home)
      restore_env(:durable_programs, prev_durable)
      Scopes.reset()
    end)

    %{home: home}
  end

  defp restore_env(key, nil), do: Application.delete_env(:hal_c2, key)
  defp restore_env(key, value), do: Application.put_env(:hal_c2, key, value)

  defp stop_orphans do
    if pid = Process.whereis(Orphans) do
      Process.unlink(pid)
      ref = Process.monitor(pid)
      Process.exit(pid, :shutdown)

      receive do
        {:DOWN, ^ref, :process, ^pid, _} -> :ok
      after
        2_000 -> :ok
      end
    end
  end

  defp start_orphans!(opts \\ []) do
    stop_orphans()
    {:ok, pid} = Orphans.start_link(opts)
    pid
  end

  defp await_gone(pid, tries \\ 150)
  defp await_gone(pid, 0), do: Orphans.gone?(pid)

  defp await_gone(pid, tries) do
    if Orphans.gone?(pid) do
      true
    else
      Process.sleep(20)
      await_gone(pid, tries - 1)
    end
  end

  defp await_no_scopes(home, 0), do: Scopes.list(home) == {:ok, []}

  defp await_no_scopes(home, tries) do
    if Scopes.list(home) == {:ok, []} do
      true
    else
      Process.sleep(20)
      await_no_scopes(home, tries - 1)
    end
  end

  # A helper that has left the agent's session, as `setsid` makes one: it writes its pid
  # to "$1" from inside the new session, and the agent goes on only once it has.
  @detached_helper ~S"""
  setsid sh -c 'echo $$ > "$1.tmp"; mv "$1.tmp" "$1"; exec sleep 60' _ "$1" >/dev/null 2>&1 &
  while [ ! -s "$1" ]; do sleep 0.05; done
  """

  defp await_file(path, tries \\ 150)
  defp await_file(path, 0), do: File.read(path)

  defp await_file(path, tries) do
    case File.read(path) do
      {:ok, content} when byte_size(content) > 0 ->
        {:ok, content}

      _ ->
        Process.sleep(20)
        await_file(path, tries - 1)
    end
  end

  # --- naming, wrapping & parsing -----------------------------------------------------

  describe "slice and unit naming" do
    test "slice name uses home hash and carries no dashes", %{home: home} do
      slice = Scopes.slice(home)
      assert slice =~ ~r/^halc2_agents_[0-9a-f]{12}\.slice$/
      refute String.contains?(slice, "-")
    end

    test "two MC homes get distinct slices and matching unit prefixes", %{home: home} do
      other = home <> "-other"
      slice_a = Scopes.slice(home)
      slice_b = Scopes.slice(other)
      assert slice_a != slice_b

      unit_a = Scopes.new_unit(home)
      unit_a2 = Scopes.new_unit(home)
      assert unit_a =~ ~r/^halc2-agent-[0-9a-f]{12}-[0-9a-f]{16}\.scope$/
      assert unit_a != unit_a2

      [_, hash] = Regex.run(~r/^halc2_agents_([0-9a-f]{12})\.slice$/, slice_a)
      assert String.starts_with?(unit_a, "halc2-agent-#{hash}-")
    end

    test "argv builds systemd-run flags with --expand-environment=no and verbatim args" do
      cmd = ["agent", "--prompt", "$HOME $(id) %u", "-x"]

      argv =
        Scopes.argv(
          "/usr/bin/systemd-run",
          cmd,
          "halc2-agent-aaaaaaaaaaaa-bbbbbbbbbbbbbbbb.scope",
          "halc2_agents_aaaaaaaaaaaa.slice",
          true,
          true
        )

      assert argv == [
               "/usr/bin/systemd-run",
               "--user",
               "--scope",
               "--quiet",
               "--expand-environment=no",
               "--unit=halc2-agent-aaaaaaaaaaaa-bbbbbbbbbbbbbbbb.scope",
               "--slice=halc2_agents_aaaaaaaaaaaa.slice",
               "--property=TimeoutStopSec=1s",
               "--property=Delegate=yes",
               "--",
               "agent",
               "--prompt",
               "$HOME $(id) %u",
               "-x"
             ]

      without_delegate =
        Scopes.argv(
          "/usr/bin/systemd-run",
          cmd,
          "halc2-agent-aaaaaaaaaaaa-bbbbbbbbbbbbbbbb.scope",
          "halc2_agents_aaaaaaaaaaaa.slice",
          false,
          true
        )

      refute "--property=Delegate=yes" in without_delegate

      # Before systemd 254 the option is unknown and systemd-run expands nothing.
      old_systemd =
        Scopes.argv(
          "/usr/bin/systemd-run",
          cmd,
          "halc2-agent-aaaaaaaaaaaa-bbbbbbbbbbbbbbbb.scope",
          "halc2_agents_aaaaaaaaaaaa.slice",
          true,
          false
        )

      assert old_systemd == List.delete(argv, "--expand-environment=no")

      # Nothing reads a terminal's result, so its scope unloads even when it fails.
      terminal =
        Scopes.argv(
          "/usr/bin/systemd-run",
          cmd,
          "halc2-term-aaaaaaaaaaaa-bbbbbbbbbbbbbbbb.scope",
          "halc2_agents_aaaaaaaaaaaa.slice",
          true,
          true
        )

      assert "--property=CollectMode=inactive-or-failed" in terminal
      refute "--property=CollectMode=inactive-or-failed" in argv
    end

    test "the agents' slice is held below the machine's memory, CPU and tasks" do
      gib = 1024 * 1024 * 1024

      # A large machine keeps 6 GiB clear of throttling and 4 GiB clear of the kill.
      assert Scopes.slice_properties(32 * gib) == [
               "MemoryHigh=#{26 * gib}",
               "MemoryMax=#{28 * gib}",
               "CPUWeight=10",
               "TasksMax=25%"
             ]

      # A small one keeps half and a quarter of itself instead.
      assert Scopes.slice_properties(8 * gib) == [
               "MemoryHigh=#{4 * gib}",
               "MemoryMax=#{6 * gib}",
               "CPUWeight=10",
               "TasksMax=25%"
             ]

      # Memory unknown: no memory limits, the rest still holds.
      assert Scopes.slice_properties(nil) == ["CPUWeight=10", "TasksMax=25%"]
    end

    test "the expand-environment flag follows systemd-run's version" do
      refute Scopes.expand_environment_flag?("systemd 249 (249.11-0ubuntu3)\n+PAM +AUDIT")
      refute Scopes.expand_environment_flag?("systemd 253 (253.5-1)\n")
      assert Scopes.expand_environment_flag?("systemd 254 (254.1)\n")
      assert Scopes.expand_environment_flag?("systemd 262 (262.3-1-arch)\n")
      # Unreadable: keep the flag, so `$` in arguments is never expanded silently.
      assert Scopes.expand_environment_flag?("")
      assert Scopes.expand_environment_flag?("something else 300")
    end
  end

  # --- boot probe & diagnostics -------------------------------------------------------

  describe "probe and diagnostics" do
    test "reports inactive on non-Linux OS" do
      FakeSystemd.install!(os_type: {:unix, :darwin}, probe: :ok)
      assert {:inactive, reason} = Scopes.probe!()
      assert reason =~ "Linux"
      refute Scopes.available?()

      {:ok, diag} = Diagnostics.processes()

      assert %{
               "active" => false,
               "slice" => %{"_tag" => "None"},
               "reason" => %{"_tag" => "Some", "value" => ^reason}
             } = diag["agentScopes"]
    end

    # A job in a session of its own, the program ending when its stdin closes; says its
    # pid once it is there.
    @moved_job "setsid sh -c 'echo $$; exec sleep 600 </dev/null >/dev/null 2>&1' & read _"

    # Upstream #34505: with no scope to hold it, only the program's mark reaches it.
    @tag skip: not File.dir?("/proc/self")
    test "without a user manager, a job that left the agent's group ends with the agent" do
      FakeSystemd.install!(probe: {:error, "no bus"})
      start_orphans!()

      stopped = fn sub -> Subprocess.stop(sub) end

      exits = fn sub ->
        Exile.Process.close_stdin(sub.proc)
        assert {:ok, _} = Subprocess.exited(sub, 5_000)
      end

      for {ends, opts} <- [{stopped, []}, {exits, []}, {stopped, [durable: "t1"]}] do
        {sub, job} = start_moved(opts)
        ends.(sub)
        # The job leads its own group. An exit ends it without waiting.
        assert Subprocess.group_gone?(job, System.monotonic_time(:millisecond) + 5_000)
        assert Orphans.gone?(job)
      end
    end

    # As a scope's stop does (`TimeoutStopSec=1s`): the job hears SIGTERM first, and what
    # ignores it is killed.
    @tag skip: not File.dir?("/proc/self")
    test "without a user manager, a job that left the agent's group is asked before it is killed",
         %{home: home} do
      FakeSystemd.install!(probe: {:error, "no bus"})
      start_orphans!()

      for {opts, name} <- [{[], "owned"}, {[durable: "t1"], "durable"}] do
        asked = Path.join(home, name)
        {sub, job} = start_moved(opts, asking_job(asked, "exit"))
        Subprocess.stop(sub)
        assert File.exists?(asked)
        assert Orphans.gone?(job)

        deaf = Path.join(home, name <> "-deaf")
        {sub, job} = start_moved(opts, asking_job(deaf, ":"))
        Subprocess.stop(sub)
        assert File.exists?(deaf)
        assert Orphans.gone?(job)
      end
    end

    # A process nothing can kill cannot be made here, so the kill is one that only says it
    # was delivered.
    @tag skip: not File.dir?("/proc/self")
    test "without a user manager, what survives a stop is named in the log", %{home: home} do
      FakeSystemd.install!(probe: {:error, "no bus"})
      start_orphans!()
      kill = Path.join(home, "kill")
      File.write!(kill, "#!/bin/sh\nexit 0\n")
      File.chmod!(kill, 0o755)
      Application.put_env(:hal_c2, :pid_kill_helper, kill)
      on_exit(fn -> Application.delete_env(:hal_c2, :pid_kill_helper) end)

      for {opts, name} <- [{[], "owned-alive"}, {[durable: "t1"], "durable-alive"}] do
        {sub, job} = start_moved(opts, asking_job(Path.join(home, name), ":"))
        log = capture_log(fn -> Subprocess.stop(sub) end)

        assert log =~ "processes of a stopped program are still running after a kill:"
        assert log =~ "#{job} (sh)"
        # By name only: an argument may be a secret.
        refute log =~ name
        refute Orphans.gone?(job)
      end
    end

    # hal-c2/hal-c2#1483: no mark can be read there, so what the agent started is found
    # through its parents, a job without the mark too. `:os_type` stands in for macOS.
    @tag skip: is_nil(System.find_executable("ps"))
    test "on macOS, a job that left the agent's group is asked, then ends with the agent",
         %{home: home} do
      FakeSystemd.install!(os_type: {:unix, :darwin})
      start_orphans!()

      for {opts, name} <- [{[], "owned"}, {[durable: "t1"], "durable"}],
          {on_term, how} <- [{"exit", ""}, {":", "-deaf"}] do
        asked = Path.join(home, name <> how)

        {sub, job} = start_moved(opts, "env -u HAL_C2_PROGRAM_ID " <> asking_job(asked, on_term))
        Subprocess.stop(sub)
        assert File.exists?(asked)
        assert Orphans.gone?(job)
      end
    end

    @tag skip: is_nil(System.find_executable("ps"))
    test "on macOS, Force stop ends a job that left the agent's group" do
      FakeSystemd.install!(os_type: {:unix, :darwin})
      start_orphans!()

      for opts <- [[], [durable: "t1"]] do
        {sub, job} = start_moved(opts)
        owned = if opts == [], do: [%{pid: Subprocess.os_pid(sub), scope: nil}], else: []
        programs = Subprocess.with_started(owned)
        # Its owner's end may end the agent first, after which no parent names the job.
        for %{pid: pid} <- owned do
          Exile.Process.kill(sub.proc, :sigkill)
          assert Subprocess.group_gone?(pid, System.monotonic_time(:millisecond) + 5_000)
        end

        Subprocess.kill_thread("t1", programs)
        assert Subprocess.group_gone?(job, System.monotonic_time(:millisecond) + 5_000)
        assert Orphans.gone?(job)
      end
    end

    @tag skip: is_nil(System.find_executable("ps"))
    test "on macOS, a job of a program that is no agent stays once it leaves its group" do
      FakeSystemd.install!(os_type: {:unix, :darwin})
      start_orphans!()
      {sub, job} = start_moved(scope: false)
      Subprocess.stop(sub)
      refute Orphans.gone?(job)
    end

    @tag skip: is_nil(System.find_executable("ps"))
    test "a pid that is another process by now is not ended with an agent" do
      {_sub, job} = start_moved(scope: false)
      Orphans.end_started([{job, "Mon Dec 21 10:00:00 2026"}], :sigkill)
      refute Orphans.gone?(job)
    end

    # As `@moved_job`, a job that notes a SIGTERM in `file`, then runs `on_term`.
    defp asking_job(file, on_term) do
      trap = ~s(trap 'touch "$0"; #{on_term}' TERM; echo $$; exec >/dev/null 2>&1 </dev/null; )
      "setsid sh -c #{sh(trap <> "while :; do sleep 0.05; done")} #{sh(file)} & read _"
    end

    # Such a program may detach something on purpose (a browser, the update's script).
    @tag skip: not File.dir?("/proc/self")
    test "without a user manager, a job of a program that is no agent stays once it leaves its group" do
      FakeSystemd.install!(probe: {:error, "no bus"})
      start_orphans!()
      {sub, job} = start_moved(scope: false)
      Subprocess.stop(sub)
      refute Orphans.gone?(job)
    end

    defp start_moved(opts, job \\ @moved_job) do
      {:ok, %{reader: reader} = sub} = Subprocess.start(["sh", "-c", job], opts)
      assert_receive {:subprocess_lines, ^reader, [line]}, 5_000
      Subprocess.ack(sub)
      job = String.to_integer(line)
      on_exit(fn -> Exile.Process.Nif.nif_kill(job, :sigkill) end)
      {sub, job}
    end

    test "falls back cleanly and reports reason when systemd user manager is unreachable" do
      FakeSystemd.install!(
        probe: {:error, "systemd user manager is not reachable: Failed to connect to bus"}
      )

      start_orphans!()

      assert {:inactive, reason} = Scopes.status()
      assert reason =~ "not reachable"
      refute Scopes.available?()

      {:ok, sub} = Subprocess.start(["sh", "-c", "echo ok; read _"])
      assert Subprocess.scope(sub) == nil
      assert FakeSystemd.events() == []
      {:ok, _} = Subprocess.stop(sub)

      {:ok, diag} = Diagnostics.processes()

      assert %{
               "active" => false,
               "slice" => %{"_tag" => "None"},
               "reason" => %{"_tag" => "Some", "value" => ^reason}
             } = diag["agentScopes"]
    end

    test "reports active and slice in process diagnostics when user manager is reachable", %{
      home: home
    } do
      FakeSystemd.install!(probe: :ok)
      start_orphans!()

      expected_slice = Scopes.slice(home)
      assert {:active, ^expected_slice} = Scopes.status()
      assert Scopes.available?()

      {:ok, diag} = Diagnostics.processes()

      assert %{
               "active" => true,
               "slice" => %{"_tag" => "Some", "value" => ^expected_slice},
               "reason" => %{"_tag" => "None"}
             } = diag["agentScopes"]
    end
  end

  # --- owned & durable containment (with FakeSystemd) ---------------------------------

  describe "owned programs with scopes" do
    test "stopping an owned agent stops its detached setsid helper and passes verbatim args", %{
      home: home
    } do
      FakeSystemd.install!(probe: :ok)
      start_orphans!()

      helper_pid_file = Path.join(home, "helper.pid")
      args_file = Path.join(home, "args.txt")

      script = """
      printf '%s|%s\\n' "$1" "$2" > "$3"
      setsid sleep 60 >/dev/null 2>&1 &
      echo $! > "$4"
      echo ready
      read _
      """

      {:ok, sub} =
        Subprocess.start(["sh", "-c", script, "_", "$HOME", "$(id)", args_file, helper_pid_file])

      scope = Subprocess.scope(sub)
      assert is_binary(scope)
      assert String.ends_with?(scope, ".scope")

      assert_receive {:subprocess_lines, _, ["ready"]}, 3_000
      {:ok, helper_pid_str} = await_file(helper_pid_file)
      helper_pid = helper_pid_str |> String.trim() |> String.to_integer()
      refute Orphans.gone?(helper_pid)

      assert File.read!(args_file) == "$HOME|$(id)\n"

      {:ok, _} = Subprocess.stop(sub)
      assert await_gone(helper_pid)
      assert {:ok, []} = Scopes.list()
    end

    test "stopping an owned agent ends a detached helper that still holds stdout open", %{
      home: home
    } do
      FakeSystemd.install!(probe: :ok)
      start_orphans!()

      helper_pid_file = Path.join(home, "pipe-helper.pid")

      script = """
      setsid sleep 60 &
      echo $! > "$1"
      echo ready
      read _
      """

      {:ok, sub} = Subprocess.start(["sh", "-c", script, "_", helper_pid_file])
      assert_receive {:subprocess_lines, _, ["ready"]}, 3_000
      {:ok, helper_pid_str} = await_file(helper_pid_file)
      helper_pid = helper_pid_str |> String.trim() |> String.to_integer()
      refute Orphans.gone?(helper_pid)

      {:ok, _} = Subprocess.stop(sub, 100)
      assert await_gone(helper_pid)
      assert {:ok, []} = Scopes.list()
    end

    test "an owned agent exiting on its own ends its detached setsid helper", %{home: home} do
      FakeSystemd.install!(probe: :ok)
      start_orphans!()

      helper_pid_file = Path.join(home, "self-exit-helper.pid")

      script = @detached_helper <> "echo ready\nexit 0\n"

      {:ok, sub} = Subprocess.start(["sh", "-c", script, "_", helper_pid_file])
      assert is_binary(Subprocess.scope(sub))

      {:ok, helper_pid_str} = await_file(helper_pid_file)
      helper_pid = helper_pid_str |> String.trim() |> String.to_integer()

      assert_receive {:subprocess_lines, _, ["ready"]}, 3_000
      Subprocess.ack(sub)
      assert_receive {:subprocess_eof, _}, 3_000
      assert await_gone(helper_pid)
      assert {:ok, []} = Scopes.list()
    end

    test "an owned agent exiting while its detached helper holds stdout ends the helper", %{
      home: home
    } do
      FakeSystemd.install!(probe: :ok)
      start_orphans!()

      helper_pid_file = Path.join(home, "stdout-exit-helper.pid")

      # The helper keeps the agent's stdout: its output never ends while the helper runs.
      script = ~S"""
      setsid sh -c 'echo $$ > "$1.tmp"; mv "$1.tmp" "$1"; exec sleep 60' _ "$1" &
      while [ ! -s "$1" ]; do sleep 0.05; done
      echo ready
      exit 0
      """

      {:ok, sub} = Subprocess.start(["sh", "-c", script, "_", helper_pid_file])
      {:ok, helper_pid_str} = await_file(helper_pid_file)
      helper_pid = helper_pid_str |> String.trim() |> String.to_integer()
      assert_receive {:subprocess_lines, _, ["ready"]}, 3_000
      Subprocess.ack(sub)

      exit_ref = sub.proc.exit_ref
      assert_receive {^exit_ref, {:ok, 0}} = exited, 3_000
      refute Orphans.gone?(helper_pid)

      assert {:ok, 0} = Subprocess.exit_status(sub, exited)
      assert await_gone(helper_pid)
      assert_receive {:subprocess_eof, _}, 3_000
      assert {:ok, []} = Scopes.list()
    end

    test "non-agent programs opting out with scope: false stay outside scopes" do
      FakeSystemd.install!(probe: :ok)
      start_orphans!()

      {:ok, sub} = Subprocess.start(["sh", "-c", "echo ok; read _"], scope: false)
      assert Subprocess.scope(sub) == nil
      refute Enum.any?(FakeSystemd.events(), &(&1["event"] == "wrap"))
      {:ok, _} = Subprocess.stop(sub)
    end

    test "the probe holds the agents' slice below the machine", %{home: home} do
      FakeSystemd.install!(probe: :ok)
      start_orphans!()

      slice = Scopes.slice(home)

      assert [%{"slice" => ^slice, "properties" => properties}] =
               Enum.filter(FakeSystemd.events(), &(&1["event"] == "slice_properties"))

      assert "CPUWeight=10" in properties
      assert "TasksMax=25%" in properties
      assert Enum.any?(properties, &String.starts_with?(&1, "MemoryMax="))
    end

    test "an agent's scope may delegate its cgroups where there is cgroup v2" do
      FakeSystemd.install!(probe: :ok)
      Application.put_env(:hal_c2, :cgroup_v2, true)
      on_exit(fn -> Application.delete_env(:hal_c2, :cgroup_v2) end)
      start_orphans!()

      {:ok, sub} = Subprocess.start(["sh", "-c", "echo ok; read _"])
      scope = Subprocess.scope(sub)

      assert [%{"properties" => properties}] =
               Enum.filter(FakeSystemd.events(), &(&1["event"] == "wrap" and &1["unit"] == scope))

      assert "Delegate=yes" in properties
      {:ok, _} = Subprocess.stop(sub)
    end

    test "an out-of-memory kill is told of the program it ended, until its scope is stopped" do
      FakeSystemd.install!(probe: :ok)
      start_orphans!()

      {:ok, killed} = Subprocess.start(["sh", "-c", "echo ready; read _"])
      {:ok, other} = Subprocess.start(["sh", "-c", "echo ready; read _"])
      assert_receive {:subprocess_lines, _, ["ready"]}, 3_000
      assert_receive {:subprocess_lines, _, ["ready"]}, 3_000

      :ok = FakeSystemd.oom_kill(Subprocess.scope(killed))
      exit_ref = killed.proc.exit_ref
      assert_receive {^exit_ref, {:ok, status}} = exited, 3_000
      assert status != 0
      assert {:ok, ^status} = Subprocess.exit_status(killed, exited)

      assert Subprocess.oom_killed?(killed)
      refute Subprocess.oom_killed?(other)
      assert Subprocess.exited(other, 0) == :running

      # The next program has a scope of its own, which no kill touched.
      {:ok, next} = Subprocess.start(["sh", "-c", "echo ready; read _"])
      refute Subprocess.oom_killed?(next)

      # Its owner's waiting stop of the scope (after `exit_status/2` took the exit).
      :ok = Scopes.stop(Subprocess.scope(killed))
      refute Subprocess.oom_killed?(killed)
      {:ok, _} = Subprocess.stop(other)
      {:ok, _} = Subprocess.stop(next)
    end
  end

  describe "durable programs with scopes" do
    test "stopping a durable agent ends its detached setsid helper and attach stays outside scopes",
         %{home: home} do
      FakeSystemd.install!(probe: :ok)
      start_orphans!()

      helper_pid_file = Path.join(home, "durable-helper.pid")

      script = """
      setsid sleep 60 >/dev/null 2>&1 &
      echo $! > "$1"
      echo ready
      read _
      """

      {:ok, sub} = Subprocess.start(["sh", "-c", script, "_", helper_pid_file], durable: "t1")
      scope = Subprocess.scope(sub)
      assert is_binary(scope)
      assert_receive {:subprocess_lines, _, ["ready"]}, 3_000

      meta = JSON.decode!(File.read!(Path.join(sub.durable.dir, "meta")))
      assert meta["scope"] == scope

      # Only the durable program itself was wrapped — attach was not wrapped in a scope.
      wraps = Enum.filter(FakeSystemd.events(), &(&1["event"] == "wrap"))
      assert length(wraps) == 1
      assert hd(wraps)["unit"] == scope

      {:ok, helper_pid_str} = await_file(helper_pid_file)
      helper_pid = helper_pid_str |> String.trim() |> String.to_integer()
      refute Orphans.gone?(helper_pid)

      {:ok, _} = Subprocess.stop(sub)
      assert await_gone(helper_pid)
      assert {:ok, []} = Scopes.list()
    end

    test "a durable agent exiting on its own ends its detached setsid helper", %{home: home} do
      FakeSystemd.install!(probe: :ok)
      start_orphans!()

      helper_pid_file = Path.join(home, "durable-exit-helper.pid")

      script = @detached_helper <> "echo ready\nexit 0\n"

      {:ok, sub} = Subprocess.start(["sh", "-c", script, "_", helper_pid_file], durable: "t1")
      {:ok, helper_pid_str} = await_file(helper_pid_file)
      helper_pid = helper_pid_str |> String.trim() |> String.to_integer()

      assert_receive {:subprocess_lines, _, ["ready"]}, 3_000
      Subprocess.ack(sub)
      assert_receive {:subprocess_eof, _}, 3_000
      assert await_gone(helper_pid)
      assert {:ok, []} = Scopes.list()
    end

    # Held between the program's start and the read of its start time until it is gone.
    test "a durable agent gone before its start time was read still has its helper ended", %{
      home: home
    } do
      FakeSystemd.install!(probe: :ok)
      start_orphans!()
      HalC2.Test.Env.put_app(:durable_spawned_hook, fn pid -> true = await_gone(pid) end)
      helper_pid_file = Path.join(home, "durable-early-helper.pid")
      script = @detached_helper <> "echo ready\nexit 4\n"

      {:ok, sub} = Subprocess.start(["sh", "-c", script, "_", helper_pid_file], durable: "t1")
      {:ok, helper_pid_str} = await_file(helper_pid_file)
      helper_pid = helper_pid_str |> String.trim() |> String.to_integer()

      assert is_binary(Subprocess.scope(sub))
      assert_receive {:subprocess_lines, _, ["ready"]}, 3_000
      Subprocess.ack(sub)
      assert_receive {:subprocess_eof, _}, 3_000
      assert {:ok, 4} = Subprocess.stop(sub)
      assert await_gone(helper_pid)
      assert {:ok, []} = Scopes.list()
      refute File.exists?(sub.durable.dir)
    end

    # No start time names it, so its scope is what stops it and what it started.
    test "a durable agent whose start time cannot be read is refused, and its scope ended", %{
      home: home
    } do
      FakeSystemd.install!(probe: :ok)
      start_orphans!()
      helper_pid_file = Path.join(home, "durable-refused-helper.pid")
      test = self()
      boot = :persistent_term.get({Orphans, :boot_id})
      on_exit(fn -> HalC2.PersistentTerm.put({Orphans, :boot_id}, boot) end)

      HalC2.Test.Env.put_app(:durable_spawned_hook, fn pid ->
        send(test, {:spawned, pid, await_file(helper_pid_file)})
        HalC2.PersistentTerm.put({Orphans, :boot_id}, "")
      end)

      script = @detached_helper <> "read _\n"

      assert {:error, _reason} =
               Subprocess.start(["sh", "-c", script, "_", helper_pid_file], durable: "t1")

      HalC2.PersistentTerm.put({Orphans, :boot_id}, boot)
      assert_received {:spawned, pid, {:ok, helper_pid}}
      assert await_gone(pid)
      assert await_gone(helper_pid |> String.trim() |> String.to_integer())
      assert {:ok, []} = Scopes.list()
      assert Path.wildcard(Path.join(HalC2.Subprocess.Durable.root(), "*")) == []
    end

    test "a durable agent whose MC never comes back ends with its detached setsid helper", %{
      home: home
    } do
      FakeSystemd.install!(probe: :ok)
      start_orphans!()

      Application.put_env(:hal_c2, :durable_look_seconds, 1)
      on_exit(fn -> Application.delete_env(:hal_c2, :durable_look_seconds) end)

      helper_pid_file = Path.join(home, "watcher-helper.pid")

      script = """
      setsid sleep 60 >/dev/null 2>&1 &
      echo $! > "$1"
      echo ready
      trap '' TERM
      while :; do sleep 1; done
      """

      {:ok, sub} = Subprocess.start(["sh", "-c", script, "_", helper_pid_file], durable: "t1")
      assert_receive {:subprocess_lines, _, ["ready"]}, 3_000
      {:ok, helper_pid_str} = await_file(helper_pid_file)
      helper_pid = helper_pid_str |> String.trim() |> String.to_integer()
      %{"pid" => agent_pid} = JSON.decode!(File.read!(Path.join(sub.durable.dir, "meta")))

      # Simulate MC leaving so the helper detaches without stopping the agent.
      Recovery.leaving(true)
      :detached = Subprocess.stop(sub)
      # Orphans goes while the MC is still leaving, so its own word of the detach can
      # never reach it after `leaving` is cleared and remove the dir.
      stop_orphans()
      Recovery.leaving(false)

      Process.sleep(500)
      long_ago = :calendar.system_time_to_universal_time(System.os_time(:second) - 3600, :second)
      File.touch!(Path.join(sub.durable.dir, "alive"), long_ago)

      assert await_gone(agent_pid, 600)
      assert await_gone(helper_pid, 600)
      assert {:ok, []} = Scopes.list()
    end
  end

  describe "a durable agent that ends on its watcher's TERM" do
    test "still has its scope ended by the watcher", %{home: home} do
      FakeSystemd.install!(probe: :ok)
      start_orphans!()

      Application.put_env(:hal_c2, :durable_look_seconds, 1)
      on_exit(fn -> Application.delete_env(:hal_c2, :durable_look_seconds) end)

      helper_pid_file = Path.join(home, "term-helper.pid")
      # Unlike the test above, the agent itself ends on TERM, and the shim goes on.
      script = @detached_helper <> "echo ready\nwhile :; do sleep 1; done\n"

      {:ok, sub} = Subprocess.start(["sh", "-c", script, "_", helper_pid_file], durable: "t1")
      assert_receive {:subprocess_lines, _, ["ready"]}, 3_000
      {:ok, helper_pid_str} = await_file(helper_pid_file)
      helper_pid = helper_pid_str |> String.trim() |> String.to_integer()
      %{"pid" => agent_pid} = JSON.decode!(File.read!(Path.join(sub.durable.dir, "meta")))

      Recovery.leaving(true)
      :detached = Subprocess.stop(sub)
      stop_orphans()
      Recovery.leaving(false)

      long_ago = :calendar.system_time_to_universal_time(System.os_time(:second) - 3600, :second)
      File.touch!(Path.join(sub.durable.dir, "alive"), long_ago)

      assert await_gone(agent_pid, 600)
      assert await_gone(helper_pid, 600)
      assert {:ok, []} = Scopes.list()
    end
  end

  describe "a durable scope that cannot be stopped" do
    test "keeps its dir and refuses starts until a reap ends it", %{home: home} do
      FakeSystemd.install!(probe: :ok)
      start_orphans!()

      helper_pid_file = Path.join(home, "unstopped-helper.pid")
      script = @detached_helper <> "echo ready\nread _\n"

      {:ok, sub} = Subprocess.start(["sh", "-c", script, "_", helper_pid_file], durable: "t1")
      assert_receive {:subprocess_lines, _, ["ready"]}, 3_000
      {:ok, helper_pid_str} = await_file(helper_pid_file)
      helper_pid = helper_pid_str |> String.trim() |> String.to_integer()
      scope = Subprocess.scope(sub)
      dir = sub.durable.dir

      FakeSystemd.set_stop({:error, :bus_gone})
      assert {:error, {:scope_not_stopped, ^scope, :bus_gone}} = Durable.kill_dir(dir)

      # The dir still names the scope, and Recovery is not offered it.
      assert Durable.scope(dir) == scope
      assert Durable.survivors_peek() |> Map.has_key?("t1")
      assert Durable.survivors() == %{}
      refute Orphans.gone?(helper_pid)

      assert {:error, {:untracked, :scopes_unreaped}} =
               Subprocess.start(["sh", "-c", "echo ready; read _"])

      FakeSystemd.set_stop(:ok)
      assert {:ok, sub2} = Subprocess.start(["sh", "-c", "echo ready; read _"])
      assert await_gone(helper_pid)
      refute File.exists?(dir)
      assert {:ok, _} = Subprocess.stop(sub2, 100)
    end

    test "whose dir cannot be marked refuses starts even after stops work again",
         %{home: home} do
      FakeSystemd.install!(probe: :ok)
      start_orphans!()

      helper_pid_file = Path.join(home, "unmarked-helper.pid")
      script = @detached_helper <> "echo ready\nread _\n"

      {:ok, sub} = Subprocess.start(["sh", "-c", script, "_", helper_pid_file], durable: "t1")
      assert_receive {:subprocess_lines, _, ["ready"]}, 3_000
      {:ok, helper_pid_str} = await_file(helper_pid_file)
      helper_pid = helper_pid_str |> String.trim() |> String.to_integer()
      scope = Subprocess.scope(sub)
      dir = sub.durable.dir

      on_exit(fn ->
        File.chmod(dir, 0o700)
        System.cmd("kill", ["-KILL", Integer.to_string(helper_pid)], stderr_to_stdout: true)
      end)

      FakeSystemd.set_stop({:error, :bus_gone})
      File.chmod!(dir, 0o500)
      assert {:error, {:scope_not_stopped, ^scope, :bus_gone}} = Durable.kill_dir(dir)
      refute File.exists?(Path.join(dir, "unstopped"))

      # No reap could find the scope again, so neither a working stop nor a retried reap
      # reopens starts.
      FakeSystemd.set_stop(:ok)

      assert {:error, {:untracked, :scope_unmarked}} =
               Subprocess.start(["sh", "-c", "echo ready; read _"])

      Orphans.scopes_unreaped(:again)

      assert {:error, {:untracked, :scope_unmarked}} =
               Subprocess.start(["sh", "-c", "echo ready; read _"])

      refute Orphans.gone?(helper_pid)
    end
  end

  # --- boot reap & two-MC isolation ---------------------------------------------------

  describe "boot reap and slice isolation" do
    test "boot kills orphaned scopes and spares durable survivors, while a second MC home is untouched",
         %{home: home} do
      FakeSystemd.install!(probe: :ok)
      start_orphans!()

      # Start an owned program in an unlinked owner (simulating a previous MC)
      orphan_helper_file = Path.join(home, "orphan-helper.pid")
      parent = self()

      orphan_owner =
        spawn(fn ->
          {:ok, sub} =
            Subprocess.start([
              "sh",
              "-c",
              "setsid sleep 60 >/dev/null 2>&1 & echo $! > \"$1\"; echo ready; read _",
              "_",
              orphan_helper_file
            ])

          receive do
            {:subprocess_lines, _, ["ready"]} -> send(parent, {:orphan_ready, sub})
          end

          Process.sleep(:infinity)
        end)

      on_exit(fn -> Process.exit(orphan_owner, :kill) end)
      assert_receive {:orphan_ready, _orphan_sub}, 3_000
      {:ok, orphan_helper_str} = await_file(orphan_helper_file)
      orphan_helper = orphan_helper_str |> String.trim() |> String.to_integer()

      # Start a durable survivor (should be spared by boot reap)
      survivor_helper_file = Path.join(home, "survivor-helper.pid")

      {:ok, durable_sub} =
        Subprocess.start(
          [
            "sh",
            "-c",
            "setsid sleep 60 >/dev/null 2>&1 & echo $! > \"$1\"; echo ready; read _",
            "_",
            survivor_helper_file
          ],
          durable: "t-survive"
        )

      assert_receive {:subprocess_lines, _, ["ready"]}, 3_000
      {:ok, survivor_helper_str} = await_file(survivor_helper_file)
      survivor_helper = survivor_helper_str |> String.trim() |> String.to_integer()
      survivor_scope = Subprocess.scope(durable_sub)

      File.write!(
        Path.join(durable_sub.durable.dir, "snapshot"),
        :erlang.term_to_binary(%{format: 1, runtime: HalC2.Codex.ThreadRuntime, state: %{}})
      )

      # Start a scoped program in a SECOND MC home (installed MC)
      other_home = Path.join(home, "installed-mc")
      File.mkdir_p!(other_home)
      other_helper_file = Path.join(other_home, "other-helper.pid")
      other_unit = Scopes.new_unit(other_home)
      other_slice = Scopes.slice(other_home)

      other_argv =
        FakeSystemd.wrap_argv(
          [
            "sh",
            "-c",
            "setsid sh -c 'echo $$ > \"$1\"; exec sleep 60' _ \"$1\" >/dev/null 2>&1 & sleep 60",
            "_",
            other_helper_file
          ],
          other_unit,
          other_slice,
          []
        )

      {:ok, other_exile} = Exile.Process.start_link(other_argv)
      {:ok, other_helper_str} = await_file(other_helper_file)
      other_helper = other_helper_str |> String.trim() |> String.to_integer()

      on_exit(fn ->
        FakeSystemd.stop_scope(other_unit, :kill)
        if Process.alive?(other_exile.pid), do: Process.exit(other_exile.pid, :kill)
      end)

      # Detach the durable program as an MC restart does, and leave the owned program's
      # scope behind without stopping it (simulating a dead MC).
      Recovery.leaving(true)
      :detached = Subprocess.stop(durable_sub)
      # Stop Orphans while still leaving (just as an MC shutdown does).
      stop_orphans()
      Recovery.leaving(false)

      # Keep orphan_sub's process alive? Its Exile.Process is linked to this test, so leave
      # orphan_sub running while a fresh Orphans boots with a distinct mc identity.
      # Rewrite orphan's record mc pid to a dead pid (999_999_999) so live_record_scopes does
      # not spare it — simulating a dead previous MC.
      records_dir = Path.join(home, "subprocesses")

      for file <- File.ls!(records_dir), String.ends_with?(file, ".json") do
        path = Path.join(records_dir, file)
        rec = JSON.decode!(File.read!(path))
        File.write!(path, JSON.encode!(%{rec | "mc" => %{"pid" => 999_999_999, "started" => 1}}))
      end

      start_orphans!()

      # Orphaned scope & its detached helper are gone!
      assert await_gone(orphan_helper)
      # Durable survivor & its detached helper are STILL alive!
      refute Orphans.gone?(survivor_helper)
      assert {:ok, [^survivor_scope]} = Scopes.list(home)
      # Second MC's agent & detached helper are completely untouched!
      refute Orphans.gone?(other_helper)
      assert {:ok, [^other_unit]} = Scopes.list(other_home)

      # Clean up the spared survivor via Durable.kill_dir (as Recovery does on rejection)
      Durable.kill_dir(durable_sub.durable.dir)
      assert await_gone(survivor_helper)
      assert {:ok, []} = Scopes.list(home)
    end
  end

  describe "a boot that cannot reap its scopes" do
    test "refuses every start until a retry reaps them", %{home: home} do
      %{dir: dir} = FakeSystemd.install!(probe: :ok)
      # The slice cannot be listed: what an earlier MC left there cannot be found.
      unlistable = Path.join([dir, "slices", Scopes.slice(home)])
      File.write!(unlistable, "")
      start_orphans!()

      assert {:error, {:untracked, :scopes_unreaped}} =
               Subprocess.start(["sh", "-c", "echo ready; sleep 60"])

      File.rm!(unlistable)
      assert {:ok, sub} = Subprocess.start(["sh", "-c", "echo ready; sleep 60"])
      assert is_binary(Subprocess.scope(sub))
      assert {:ok, _} = Subprocess.stop(sub, 100)
    end
  end

  describe "a reap still owed" do
    test "is not settled by a retry that finds no user manager", %{home: home} do
      %{dir: dir} = FakeSystemd.install!(probe: :ok)
      unlistable = Path.join([dir, "slices", Scopes.slice(home)])
      File.write!(unlistable, "")
      start_orphans!()

      # The user manager is gone too: nothing says the unlisted scopes have ended.
      FakeSystemd.set_probe({:error, "no bus"})

      assert {:error, {:untracked, :scopes_unreaped}} =
               Subprocess.start(["sh", "-c", "echo ready; read _"])

      assert {:error, {:untracked, :scopes_unreaped}} =
               Subprocess.start(["sh", "-c", "echo ready; read _"])

      FakeSystemd.set_probe(:ok)
      File.rm!(unlistable)
      assert {:ok, sub} = Subprocess.start(["sh", "-c", "echo ready; read _"])
      assert {:ok, _} = Subprocess.stop(sub, 100)
    end

    test "is not settled by a retry whose records dir cannot be made", %{home: home} do
      %{dir: dir} = FakeSystemd.install!(probe: :ok)
      unlistable = Path.join([dir, "slices", Scopes.slice(home)])
      File.write!(unlistable, "")
      start_orphans!()

      # A file where the records dir's parent goes: the retry fails before any reap runs.
      parent = Path.dirname(Orphans.dir())
      aside = parent <> ".aside"
      File.rm_rf!(aside)
      File.rename!(parent, aside)
      File.write!(parent, "")

      on_exit(fn ->
        if File.regular?(parent), do: File.rm!(parent)
        if File.dir?(aside), do: File.rename!(aside, parent)
      end)

      assert {:error, {:untracked, :scopes_unreaped}} =
               Subprocess.start(["sh", "-c", "echo ready; read _"])

      # With the dir back but no user manager, the reap is still owed.
      File.rm!(parent)
      File.rename!(aside, parent)
      FakeSystemd.set_probe({:error, "no bus"})

      assert {:error, {:untracked, :scopes_unreaped}} =
               Subprocess.start(["sh", "-c", "echo ready; read _"])

      FakeSystemd.set_probe(:ok)
      File.rm!(unlistable)
      assert {:ok, sub} = Subprocess.start(["sh", "-c", "echo ready; read _"])
      assert {:ok, _} = Subprocess.stop(sub, 100)
    end
  end

  describe "a refusal" do
    test "keeps a durable program from ever launching", %{home: home} do
      %{dir: dir} = FakeSystemd.install!(probe: :ok)
      File.write!(Path.join([dir, "slices", Scopes.slice(home)]), "")
      start_orphans!()
      FakeSystemd.set_probe({:error, "no bus"})
      test = self()

      # Launch hands a one-argument command its dir just before the program starts.
      cmd = fn durable_dir ->
        send(test, {:launching, durable_dir})
        ["sh", "-c", "echo ready; read _"]
      end

      assert {:error, {:untracked, :scopes_unreaped}} = Subprocess.start(cmd, durable: "t1")
      refute_received {:launching, _}
      assert Durable.survivors() == %{}
    end

    test "made while a retry sets up outlasts what the retry finds", %{home: home} do
      %{dir: dir} = FakeSystemd.install!(probe: :ok)
      unlistable = Path.join([dir, "slices", Scopes.slice(home)])
      File.write!(unlistable, "")
      orphans = start_orphans!()

      # The retry's probe waits, once, with the reap and its publish still ahead of it.
      test = self()

      FakeSystemd.set_probe(fn ->
        FakeSystemd.set_probe(:ok)
        send(test, :probing)
        receive do: (:go -> :ok)
      end)

      # The gate itself: a start's own later retry would rightly settle the refusal
      # again, as no scope is really left running here.
      retrying = Task.async(&Orphans.available?/0)
      assert_receive :probing, 5_000
      File.rm!(unlistable)

      # Seen on its way in, or done already where nothing waits for the setup.
      :erlang.trace(orphans, true, [:receive])
      refusing = Task.async(fn -> Orphans.scopes_unreaped(:left_running) end)

      receive do
        {:trace, ^orphans, :receive, {:"$gen_call", _, {:refuse, _, _}}} -> :ok
        {ref, :ok} when ref == refusing.ref -> Process.demonitor(ref, [:flush])
      end

      :erlang.trace(orphans, false, [:receive])
      send(orphans, :go)

      assert Task.await(retrying, 5_000) == :ok
      if Process.alive?(refusing.pid), do: assert(Task.await(refusing, 5_000) == :ok)
      assert :persistent_term.get(Orphans) == {:unavailable, :scopes_unreaped}
    end
  end

  describe "systemctl and systemd-run" do
    test "run where a caller trapping exits hears nothing of them" do
      Process.flag(:trap_exit, true)
      assert {:ok, {_, 0}} = Scopes.isolated(fn -> System.cmd("true", []) end, 5_000)
      assert {:error, :timeout} = Scopes.isolated(fn -> Process.sleep(:infinity) end, 50)
      refute_receive {:EXIT, _, _}, 100
    end
  end

  # --- opt-in real Linux systemd user manager integration test ------------------------

  describe "real Linux systemd user scopes" do
    @tag :systemd_scope
    test "owned and durable agents run in real systemd scopes and clean up detached setsid helpers",
         %{home: home} do
      prev_runner = Application.get_env(:hal_c2, :scope_runner)
      Application.put_env(:hal_c2, :scope_runner, :real)
      Scopes.reset()

      slice = Scopes.slice(home)

      on_exit(fn ->
        case Scopes.list(home) do
          {:ok, units} -> for u <- units, do: Scopes.stop(u, :kill)
          _ -> :ok
        end

        restore_env(:scope_runner, prev_runner)
        Scopes.reset()
      end)

      start_orphans!()
      assert {:active, ^slice} = Scopes.status()

      # 1. Owned agent: verify real cgroup membership, verbatim args, and setsid helper cleanup.
      helper_pid_file = Path.join(home, "real-owned-helper.pid")
      args_file = Path.join(home, "real-owned-args.txt")
      cgroup_file = Path.join(home, "real-owned-cgroup.txt")

      script = """
      printf '%s|%s\\n' "$1" "$2" > "$3"
      cat /proc/self/cgroup > "$4"
      setsid sleep 60 >/dev/null 2>&1 &
      echo $! > "$5"
      echo ready
      read _
      """

      {:ok, sub} =
        Subprocess.start([
          "sh",
          "-c",
          script,
          "_",
          "$HOME",
          "$(id)",
          args_file,
          cgroup_file,
          helper_pid_file
        ])

      unit = Subprocess.scope(sub)
      assert is_binary(unit)
      assert_receive {:subprocess_lines, _, ["ready"]}, 5_000

      assert File.read!(args_file) == "$HOME|$(id)\n"
      assert File.read!(cgroup_file) =~ "/#{slice}/#{unit}"
      assert {:ok, units} = Scopes.list(home)
      assert unit in units

      {:ok, helper_pid_str} = await_file(helper_pid_file)
      helper_pid = helper_pid_str |> String.trim() |> String.to_integer()
      refute Orphans.gone?(helper_pid)

      {:ok, _} = Subprocess.stop(sub)
      assert await_gone(helper_pid, 250)
      assert {:ok, []} = Scopes.list(home)

      # 2. Durable agent: verify watcher cgroup.kill ends both agent and detached setsid helper.
      Application.put_env(:hal_c2, :durable_look_seconds, 1)
      on_exit(fn -> Application.delete_env(:hal_c2, :durable_look_seconds) end)

      durable_helper_file = Path.join(home, "real-durable-helper.pid")

      durable_script = """
      setsid sleep 60 >/dev/null 2>&1 &
      echo $! > "$1"
      echo ready
      trap '' TERM
      while :; do sleep 1; done
      """

      {:ok, dsub} =
        Subprocess.start(["sh", "-c", durable_script, "_", durable_helper_file],
          durable: "t-real"
        )

      assert_receive {:subprocess_lines, _, ["ready"]}, 5_000
      {:ok, dhelper_str} = await_file(durable_helper_file)
      dhelper_pid = dhelper_str |> String.trim() |> String.to_integer()
      %{"pid" => dagent_pid} = JSON.decode!(File.read!(Path.join(dsub.durable.dir, "meta")))

      Recovery.leaving(true)
      :detached = Subprocess.stop(dsub)
      # Orphans goes while the MC is still leaving, so its own word of the detach can
      # never reach it after `leaving` is cleared and remove the dir.
      stop_orphans()
      Recovery.leaving(false)

      Process.sleep(500)
      long_ago = :calendar.system_time_to_universal_time(System.os_time(:second) - 3600, :second)
      File.touch!(Path.join(dsub.durable.dir, "alive"), long_ago)

      assert await_gone(dagent_pid, 600)
      assert await_gone(dhelper_pid, 600)
      # The user manager unloads the emptied scope on its own time.
      assert await_no_scopes(home, 250)
    end
  end
end
