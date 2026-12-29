defmodule HalC2.GitTest do
  import HalC2.Test.Shell, only: [sh: 1]
  # `:git_command` is application-wide.
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  describe "repository variables the MC inherited" do
    setup %{tmp_dir: dir} do
      other = Path.join(dir, "other")
      mine = Path.join(dir, "mine")
      for repo <- [other, mine], do: {_, 0} = System.cmd("git", ["init", "-q", repo])

      previous = for n <- ~w(GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE), do: {n, System.get_env(n)}
      System.put_env("GIT_DIR", Path.join(other, ".git"))
      System.put_env("GIT_WORK_TREE", other)
      System.put_env("GIT_INDEX_FILE", Path.join(other, "idx"))

      on_exit(fn ->
        for {n, v} <- previous, do: if(v, do: System.put_env(n, v), else: System.delete_env(n))
      end)

      %{other: other, mine: mine}
    end

    test "git runs in the checkout it is given", %{mine: mine} do
      assert {:ok, %{status: 0, out: out}} = HalC2.Git.run(mine, ~w(rev-parse --absolute-git-dir))
      assert Path.basename(Path.dirname(String.trim(out))) == "mine"
      # Subsets: the runner may itself have inherited another repository variable.
      set = ~w(GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE)
      assert set -- HalC2.Git.inherited_overrides() == []
      assert ["env" | unset] = HalC2.Git.env_prefix()
      assert set -- for(["-u", n] <- Enum.chunk_every(unset, 2), do: n) == []
    end

    test "a variable the call names is kept", %{other: other, mine: mine} do
      git_dir = Path.join(other, ".git")

      assert {:ok, %{status: 0, out: out}} =
               HalC2.Git.run(mine, ~w(rev-parse --absolute-git-dir), env: [{"GIT_DIR", git_dir}])

      assert String.trim(out) == git_dir
      overrides = HalC2.Git.inherited_overrides(GIT_DIR: git_dir)
      refute "GIT_DIR" in overrides
      assert ~w(GIT_WORK_TREE GIT_INDEX_FILE) -- overrides == []
    end
  end

  # Upstream #35589: a run past its limit lost what the other side had said.
  @tag :tmp_dir
  test "a fetch past its limit says what it had printed, and any other git only that it is late",
       %{tmp_dir: dir} do
    git = Path.join(dir, "fake-git")

    File.write!(git, """
    #!/bin/sh
    echo "refs so far"
    printf '%03000d\\n' 0 >&2
    echo "remote: down for maintenance" >&2
    exec sleep 60
    """)

    install_fake_git(dir, git)
    HalC2.Test.OverdueGit.after_printing(["refs so far", "maintenance"])

    assert {:error, "git fetch timed out after 60000 ms. It had printed:\n" <> said} =
             HalC2.Git.run(dir, ["fetch"], timeout: 60_000)

    # The end of each output, stderr first.
    assert said =~ ~r/\A0+\nremote: down for maintenance\nrefs so far\z/
    assert byte_size(said) < 2_100

    assert HalC2.Git.run(dir, ["status"], timeout: 50) ==
             {:error, "git status timed out after 50 ms"}
  end

  # `:git_command` is the whole VM's, so a git the MC runs in the background meanwhile
  # (a pull request sweep, a storage cleanup) would run the fake too: a `yes` one spins
  # until the VM exits. The installed command runs `fake` only for a git whose working
  # directory is this test's `dir`, which only the test's own calls use, and any other
  # run goes to the real git.
  defp install_fake_git(dir, fake) do
    File.chmod!(fake, 0o755)
    previous = Application.fetch_env(:hal_c2, :git_command)
    real = with {:ok, value} <- previous, do: value, else: (_ -> "git")
    guard = Path.join(dir, "git-guard")

    File.write!(guard, """
    #!/bin/sh
    if [ "$(pwd -P)" = "$(cd #{sh(dir)} && pwd -P)" ]; then exec #{sh(fake)} "$@"; fi
    exec #{sh(real)} "$@"
    """)

    File.chmod!(guard, 0o755)
    Application.put_env(:hal_c2, :git_command, guard)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:hal_c2, :git_command, value)
        :error -> Application.delete_env(:hal_c2, :git_command)
      end
    end)
  end

  # What `key`'s runs left under `state/git` (`<os pid>-<key hash>.<run>`). Only this key's:
  # a network git the MC runs in the background meanwhile has a run file there too.
  defp runs_left(key) do
    prefix = "#{System.pid()}-#{:erlang.phash2(key)}."
    dir = Path.join(HalC2.Paths.state_dir(), "git")
    for name <- File.ls!(dir), String.starts_with?(name, prefix), do: name
  end

  test "stderr past max_bytes keeps its tail, where a push's refusal is", %{tmp_dir: dir} do
    # A chatty git: 300 KB of progress on stderr, then the line callers act on.
    git = Path.join(dir, "git")

    File.write!(git, """
    #!/bin/sh
    head -c 307200 /dev/zero | tr '\\0' 'x' >&2
    echo >&2
    echo 'refusing to allow an OAuth App to create or update workflow without `workflow` scope' >&2
    exit 1
    """)

    install_fake_git(dir, git)

    max = 64 * 1024

    assert {:ok, %{status: 1, err: err, truncated: false}} =
             HalC2.Git.run(dir, ["push"], max_bytes: max)

    assert byte_size(err) <= max
    assert String.ends_with?(err, "without `workflow` scope\n")
  end

  # #2101: stderr keeps its own rolling tail and must not count against stdout's
  # `max_bytes` or mark a small stdout as truncated.
  test "chatty stderr past max_bytes does not drop stdout or mark it truncated", %{tmp_dir: dir} do
    git = Path.join(dir, "git")

    File.write!(git, """
    #!/bin/sh
    head -c 204800 /dev/zero | tr '\\0' 'e' >&2
    printf 'kept-stdout\n'
    """)

    install_fake_git(dir, git)

    max = 64 * 1024

    assert {:ok, %{status: 0, out: "kept-stdout\n", err: err, truncated: false}} =
             HalC2.Git.run(dir, ["status"], max_bytes: max)

    assert byte_size(err) <= max
  end

  test "chatty stderr past max_bytes does not stop an on_stdout caller early", %{tmp_dir: dir} do
    git = Path.join(dir, "git")

    File.write!(git, """
    #!/bin/sh
    head -c 204800 /dev/zero | tr '\\0' 'e' >&2
    printf 'first\n'
    printf 'second\n'
    """)

    install_fake_git(dir, git)

    max = 64 * 1024
    {:ok, taken} = Agent.start_link(fn -> [] end)

    assert {:ok, %{status: 0, out: "", truncated: false}} =
             HalC2.Git.run(dir, ["diff"],
               max_bytes: max,
               on_stdout: fn chunk -> Agent.update(taken, &[chunk | &1]) end
             )

    assert taken |> Agent.get(& &1) |> Enum.reverse() |> IO.iodata_to_binary() ==
             "first\nsecond\n"
  end

  test "write_baseline lets multiple watched runs share one byte budget", %{tmp_dir: dir} do
    watched = Path.join(dir, "watched")
    File.mkdir_p!(watched)
    git = Path.join(dir, "git")
    marker = Path.join(dir, "ran")

    File.write!(git, """
    #!/bin/sh
    touch #{sh(marker)}
    head -c 600000 /dev/zero > #{sh(watched)}/"$PART"
    """)

    install_fake_git(dir, git)

    opts = [
      watch: watched,
      write_baseline: 0,
      max_write_bytes: 1_000_000,
      stop_children: {__MODULE__, dir}
    ]

    assert {:ok, %{status: 0}} = HalC2.Git.run(dir, ["part1"], [{:env, [{"PART", "1"}]} | opts])

    assert {:error, "git part2 to " <> rest} =
             HalC2.Git.run(dir, ["part2"], [{:env, [{"PART", "2"}]} | opts])

    assert String.ends_with?(rest, "wrote more than 1000000 bytes")

    # Already over the shared budget: a further step fails without spawning git.
    File.rm!(marker)

    assert {:error, "git part3 to " <> rest} =
             HalC2.Git.run(dir, ["part3"], [{:env, [{"PART", "3"}]} | opts])

    assert String.ends_with?(rest, "wrote more than 1000000 bytes")
    refute File.exists?(marker)

    # An explicit `write_baseline: nil` falls back to measuring growth from the current size.
    assert {:error, "git part4 to " <> rest} =
             HalC2.Git.run(dir, ["part4"],
               env: [{"PART", "4"}],
               watch: watched,
               write_baseline: nil,
               max_write_bytes: 500_000,
               stop_children: {__MODULE__, dir}
             )

    assert String.ends_with?(rest, "wrote more than 500000 bytes")
  end

  # A plugin's run, linked to the plugin, is stopped with it mid-fetch: it must not go
  # on to the next step once git is gone.
  test "a caller stopped while git runs stops there, and what git started with it",
       %{tmp_dir: dir} do
    git = Path.join(dir, "git")

    File.write!(git, """
    #!/bin/sh
    sleep 60 &
    echo $! > #{sh(dir <> "/child")}
    wait
    """)

    install_fake_git(dir, git)

    test = self()

    {caller, ref} =
      spawn_monitor(fn ->
        HalC2.Git.run(dir, ["fetch"], timeout: 60_000, stop_children: {__MODULE__, dir})
        send(test, :went_on)
      end)

    child = Path.join(dir, "child")

    {_, 0} =
      System.cmd("timeout", ["5", "sh", "-c", "until [ -s #{sh(child)} ]; do sleep 0.05; done"])

    Process.exit(caller, :shutdown)

    assert_receive {:DOWN, ^ref, :process, ^caller, :shutdown}, 5_000
    refute_received :went_on

    pid = child |> File.read!() |> String.trim()
    assert {_, 1} = System.cmd("kill", ["-0", pid], stderr_to_stdout: true)
  end

  # Code review stops runs under `make_ref()` keys, which never come back: a stop that
  # found no run once left a mark under `state/git` for good.
  test "a stop with no run in progress leaves nothing behind", %{tmp_dir: dir} do
    previous = Application.fetch_env(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, dir)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:hal_c2, :home, value)
        :error -> Application.delete_env(:hal_c2, :home)
      end
    end)

    # As any earlier run under a key leaves it.
    git_dir = Path.join(HalC2.Paths.state_dir(), "git")
    File.mkdir_p!(git_dir)

    key = make_ref()
    assert :ok = HalC2.Git.stop_children(key)
    assert runs_left(key) == []
  end

  # hal-c2/hal-c2#3399: a stop killed the group a run's claim named by its id alone, which
  # once git was reaped could be another program's. The claim here names a stranger's
  # group, as a run's would once the stranger took git's id: nothing in it has the run's
  # mark, so it is left alone.
  @tag skip: if(File.dir?("/proc/self"), do: false, else: "marks are read from /proc")
  test "a stop leaves alone a group its run's claim names that is not the run's",
       %{tmp_dir: dir} do
    previous = Application.fetch_env(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, dir)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:hal_c2, :home, value)
        :error -> Application.delete_env(:hal_c2, :home)
      end
    end)

    {:ok, stranger} =
      HalC2.Subprocess.start(["sh", "-c", "echo $$; while read l; do :; done"], scope: false)

    reader = stranger.reader
    assert_receive {:subprocess_lines, ^reader, [line]}, 5_000
    pid = line |> String.trim() |> String.to_integer()

    key = {__MODULE__, make_ref()}
    {mark, _} = HalC2.Subprocess.Orphans.new_mark()
    git_dir = Path.join(HalC2.Paths.state_dir(), "git")
    File.mkdir_p!(git_dir)
    claim = Path.join(git_dir, "#{System.pid()}-#{:erlang.phash2(key)}.#{mark}.#{pid}")
    File.write!(claim, "")

    assert :ok = HalC2.Git.stop_children(key)
    refute HalC2.Subprocess.Orphans.gone?(pid)
    assert runs_left(key) == []
    assert {:ok, _} = HalC2.Subprocess.stop(stranger)
  end

  test "a claim reads as the group it names, with the leader's start where it has one" do
    assert %{id: 12, leader: nil, mark: "m", seen: nil} = HalC2.Git.claimed_group("12", "m")

    assert %{id: 12, leader: "Tue Dec  1 09:00:00 2026", mark: "m"} =
             HalC2.Git.claimed_group("12._Tue_Dec__1_09:00:00_2026", "m")

    assert HalC2.Git.claimed_group("x", "m") == nil
    assert HalC2.Git.claimed_group("0", "m") == nil
  end

  # A stop that lands before the program has claimed its run's file (a caller killed
  # while Exile is still starting it) must keep it from becoming git at all. A `mv`
  # first on the program's `PATH` holds the claim until the stop is done.
  test "a run stopped before git starts never starts git", %{tmp_dir: dir} do
    previous = Application.fetch_env(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, Path.join(dir, "home"))

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:hal_c2, :home, value)
        :error -> Application.delete_env(:hal_c2, :home)
      end
    end)

    git = Path.join(dir, "git")
    File.write!(git, "#!/bin/sh\ntouch '#{dir}/git-ran'\n")
    install_fake_git(dir, git)

    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)
    {_, 0} = System.cmd("mkfifo", [Path.join(dir, "go")])

    File.write!(Path.join(bin, "mv"), """
    #!/bin/sh
    touch '#{dir}/claiming'
    read l < '#{dir}/go'
    exec '#{System.find_executable("mv")}' "$@"
    """)

    File.chmod!(Path.join(bin, "mv"), 0o755)
    test = self()
    key = {__MODULE__, make_ref()}

    spawn_link(fn ->
      result =
        HalC2.Git.run(dir, ["fetch"],
          env: [{"PATH", bin <> ":" <> System.get_env("PATH")}],
          timeout: 30_000,
          stop_children: key
        )

      send(test, {:result, result})
    end)

    {_, 0} =
      System.cmd("timeout", [
        "5",
        "sh",
        "-c",
        "until [ -e '#{dir}/claiming' ]; do sleep 0.05; done"
      ])

    assert :ok = HalC2.Git.stop_children(key)
    {_, 0} = System.cmd("sh", ["-c", ~s(echo > "$1"), "sh", Path.join(dir, "go")])

    assert_receive {:result, {:ok, %{status: status}}}, 10_000
    assert status != 0
    refute File.exists?(Path.join(dir, "git-ran"))
    assert runs_left(key) == []
  end

  # A caller that stops waiting on a guard still making the run file (a slow disk) tells
  # it to abort; the guard reads that only once the file exists, so it never outlives
  # the guard. The abort is in the guard's mailbox before it makes the file.
  test "a guard told to abort while it makes the run file removes it", %{tmp_dir: dir} do
    file = Path.join([dir, "git", "run"])
    reply = Process.alias([:reply])

    guard =
      HalC2.Pump.spawn(HalC2.Git, %{guard: file, caller: self(), reply: reply, ref: nil})

    ref = Process.monitor(guard)
    send(guard, :abort)

    assert_receive {:DOWN, ^ref, :process, ^guard, :normal}, 5_000
    assert_received {HalC2.Git, :guarding, ^guard, :ok}
    refute File.exists?(file)
  end

  # A caller killed outright runs none of its own cleanup: what git started must not
  # outlive it all the same (hal-c2/hal-c2#1714).
  test "a caller killed while git runs takes what git started with it", %{tmp_dir: dir} do
    git = Path.join(dir, "git")

    File.write!(git, """
    #!/bin/sh
    sleep 60 &
    echo $! > '#{dir}/child'
    wait
    """)

    install_fake_git(dir, git)

    {caller, ref} =
      spawn_monitor(fn ->
        HalC2.Git.run(dir, ["fetch"], timeout: 60_000, stop_children: {__MODULE__, dir})
      end)

    child = Path.join(dir, "child")

    {_, 0} =
      System.cmd("timeout", ["5", "sh", "-c", "until [ -s '#{child}' ]; do sleep 0.05; done"])

    pid = child |> File.read!() |> String.trim()
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^ref, :process, ^caller, :killed}, 5_000

    # Waits on the child's exit; `timeout` fails it (124) if it lives on.
    assert {_, 0} =
             System.cmd("timeout", ["10", "tail", "--pid=#{pid}", "-s", "0.05", "-f", "/dev/null"])
  end

  # A network git that names no key still stops its children: a caller killed mid-fetch
  # takes git and its ssh along, not git alone (hal-c2/hal-c2#2319). The remote is
  # an ssh that records its pid and its parent's and then hangs.
  test "a caller killed mid-fetch that named no key leaves no git or ssh running",
       %{tmp_dir: dir} do
    repo = Path.join(dir, "repo")
    File.mkdir_p!(repo)
    {_, 0} = System.cmd("git", ["init", "--quiet", repo])

    killed_mid_run_leaves_nothing(dir, repo, ["fetch", "ssh://remote.invalid/repo"])
  end

  # Worktree setup fills submodules with no key; their clones go over ssh too.
  test "a caller killed mid-submodule-update that named no key leaves no git or ssh running",
       %{tmp_dir: dir} do
    repo = Path.join(dir, "repo")
    File.mkdir_p!(repo)
    {_, 0} = System.cmd("git", ["init", "--quiet", repo])

    File.write!(Path.join(repo, ".gitmodules"), """
    [submodule "sub"]
    \tpath = sub
    \turl = ssh://remote.invalid/sub
    """)

    sha = String.duplicate("1", 40)

    {_, 0} =
      System.cmd("git", ["-C", repo, "update-index", "--add", "--cacheinfo", "160000,#{sha},sub"])

    killed_mid_run_leaves_nothing(dir, repo, ["submodule", "update", "--init"])
  end

  defp killed_mid_run_leaves_nothing(dir, repo, args) do
    ssh = Path.join(dir, "ssh")
    pids = Path.join(dir, "pids")

    File.write!(ssh, """
    #!/bin/sh
    echo "$$ $PPID" > #{sh(pids)}.tmp
    mv #{sh(pids)}.tmp #{sh(pids)}
    exec sleep 60
    """)

    File.chmod!(ssh, 0o755)

    {caller, ref} =
      spawn_monitor(fn ->
        HalC2.Git.run(repo, args,
          env: [
            {"GIT_SSH_COMMAND", ssh},
            {"GIT_CONFIG_GLOBAL", "/dev/null"},
            {"GIT_CONFIG_NOSYSTEM", "1"},
            {"GIT_ALLOW_PROTOCOL", "ssh:file"}
          ]
        )
      end)

    {_, 0} =
      System.cmd("timeout", ["10", "sh", "-c", "until [ -s #{sh(pids)} ]; do sleep 0.05; done"])

    spawned = pids |> File.read!() |> String.split()
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^ref, :process, ^caller, :killed}, 5_000

    # Waits on each one's exit; `timeout` fails it (124) if it lives on.
    for pid <- spawned do
      wait = ["10", "tail", "--pid=#{pid}", "-s", "0.05", "-f", "/dev/null"]
      assert {_, 0} = System.cmd("timeout", wait)
    end
  end

  # Exile stops its process with `:kill_timeout` when git is gone but its exit status
  # never arrives; a worktree setup's fetch took the setup down with it.
  test "git's Exile process stopping abnormally is an error, not the caller's exit",
       %{tmp_dir: dir} do
    git = Path.join(dir, "git")

    File.write!(git, """
    #!/bin/sh
    echo started >&2
    exec sleep 60
    """)

    install_fake_git(dir, git)

    # The streaming process is linked to Exile's; stopping that one is what
    # `:kill_timeout` does.
    stop_exile = fn _data ->
      {:links, links} = Process.info(self(), :links)

      for pid <- links,
          is_pid(pid),
          match?({Exile.Process, _, _}, initial_call(pid)),
          do: Process.exit(pid, :kill)
    end

    test = self()

    {caller, ref} =
      spawn_monitor(fn ->
        send(test, {:result, HalC2.Git.run(dir, ["fetch"], on_stderr: stop_exile)})
      end)

    assert_receive {:result, {:error, "git fetch exited: " <> _}}, 5_000
    assert_receive {:DOWN, ^ref, :process, ^caller, :normal}
  end

  test "a shutdown that comes after the task's result still stops a caller" do
    test = self()

    {caller, ref} =
      spawn_monitor(fn ->
        caller = self()

        HalC2.Git.within(:infinity, fn ->
          # The caller is held until the result waits for it, so the shutdown comes after.
          task = self()

          spawn(fn ->
            :erlang.suspend_process(caller)
            send(task, :suspended)
            await_message(caller, &match?({ref, :done} when is_reference(ref), &1))
            Process.exit(caller, :shutdown)
            :erlang.resume_process(caller)
          end)

          receive do: (:suspended -> :done)
        end)

        send(test, :went_on)
      end)

    assert_receive {:DOWN, ^ref, :process, ^caller, :shutdown}, 5_000
    refute_received :went_on
  end

  # main-check #2579: an effect process whose Effects worker shut down while it waited
  # on git caught the stop as git's failure, went on, and opened a stream after its MC
  # was gone. A stopped caller unwinds, so the cleanups around the call run (a review's
  # fetch removes its repository), and a catch-all that checks ends it.
  test "a stopped caller runs its cleanups, and a catch-all's check ends it" do
    test = self()

    {caller, ref} =
      spawn_monitor(fn ->
        try do
          HalC2.Git.within(:infinity, fn ->
            send(test, {:waiting, self()})
            Process.sleep(:infinity)
          end)
        catch
          kind, reason ->
            HalC2.Git.exit_if_stopped()
            send(test, {:caught, kind, reason})
        after
          send(test, :cleaned)
        end

        send(test, :went_on)
      end)

    assert_receive {:waiting, task}, 5_000
    task_ref = Process.monitor(task)
    Process.exit(caller, :shutdown)

    assert_receive {:DOWN, ^ref, :process, ^caller, :shutdown}, 5_000
    assert_receive {:DOWN, ^task_ref, :process, ^task, _}, 5_000
    assert_received :cleaned
    refute_received {:caught, _, _}
    refute_received :went_on
  end

  test "a catch-all's check ends a caller stopped after the task's result" do
    test = self()

    {caller, ref} =
      spawn_monitor(fn ->
        caller = self()

        try do
          HalC2.Git.within(:infinity, fn ->
            task = self()

            spawn(fn ->
              :erlang.suspend_process(caller)
              send(task, :suspended)
              await_message(caller, &match?({ref, :done} when is_reference(ref), &1))
              Process.exit(caller, :shutdown)
              :erlang.resume_process(caller)
            end)

            receive do: (:suspended -> :done)
          end)
        catch
          kind, reason ->
            HalC2.Git.exit_if_stopped()
            send(test, {:caught, kind, reason})
        after
          send(test, :cleaned)
        end

        send(test, :went_on)
      end)

    assert_receive {:DOWN, ^ref, :process, ^caller, :shutdown}, 5_000
    assert_received :cleaned
    refute_received {:caught, _, _}
    refute_received :went_on
  end

  # A git that ends, even by a shutdown of its own, is not a stop of the caller: the
  # catch-all around it goes on.
  test "a catch-all's check lets a caller whose git failed go on" do
    test = self()

    {caller, ref} =
      spawn_monitor(fn ->
        assert {:exit, :shutdown} = HalC2.Git.within(:infinity, fn -> exit(:shutdown) end)
        send(test, {:checked, HalC2.Git.exit_if_stopped()})
      end)

    assert_receive {:checked, :ok}, 5_000
    assert_receive {:DOWN, ^ref, :process, ^caller, :normal}
  end

  test "within/2 leaves no exit of a process that ended well meanwhile" do
    caller = self()
    ended = spawn(fn -> :ok end)

    assert {:ok, _} =
             HalC2.Git.within(:infinity, fn -> send(caller, {:EXIT, ended, :normal}) end)

    refute_received {:EXIT, _, _}
  end

  defp await_message(pid, match) do
    {:messages, messages} = Process.info(pid, :messages)

    unless Enum.any?(messages, match) do
      Process.sleep(1)
      await_message(pid, match)
    end
  end

  defp initial_call(pid) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dictionary} -> dictionary[:"$initial_call"]
      nil -> nil
    end
  end

  test "a variable named in unset is not in git's environment", %{tmp_dir: dir} do
    vars = ~w(GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0)
    previous = Map.new(vars, &{&1, System.get_env(&1)})

    on_exit(fn ->
      for {var, value} <- previous,
          do: if(value, do: System.put_env(var, value), else: System.delete_env(var))
    end)

    System.put_env(%{
      "GIT_CONFIG_COUNT" => "1",
      "GIT_CONFIG_KEY_0" => "hal.probe",
      "GIT_CONFIG_VALUE_0" => "seen"
    })

    args = ["config", "--get", "hal.probe"]
    assert {:ok, %{status: 0, out: "seen\n"}} = HalC2.Git.run(dir, args)
    assert {:ok, %{status: 1}} = HalC2.Git.run(dir, args, unset: ["GIT_CONFIG_COUNT"])
  end

  # #1774: a port leaves out a variable set to "", and git refuses the key without it.
  test "a variable set to an empty value reaches git, and the last value of a name wins",
       %{tmp_dir: dir} do
    env = [
      {"GIT_CONFIG_COUNT", "2"},
      {"GIT_CONFIG_KEY_0", "hal.probe"},
      {"GIT_CONFIG_VALUE_0", ""},
      {"GIT_CONFIG_KEY_1", "hal.probe"},
      {"GIT_CONFIG_VALUE_1", ""},
      {"GIT_CONFIG_VALUE_1", "seen"}
    ]

    assert {:ok, %{status: 0, out: "\nseen\n"}} =
             HalC2.Git.run(dir, ["config", "--get-all", "hal.probe"], env: env)
  end

  test "a variable both unset and set to an empty value stays unset", %{tmp_dir: dir} do
    env = [
      {"GIT_CONFIG_COUNT", "1"},
      {"GIT_CONFIG_KEY_0", "hal.probe"},
      {"GIT_CONFIG_VALUE_0", ""}
    ]

    args = ["config", "--get", "hal.probe"]
    assert {:ok, %{status: 0, out: "\n"}} = HalC2.Git.run(dir, args, env: env)

    # Unset, the value is missing and git refuses the key.
    assert {:ok, %{status: 128}} =
             HalC2.Git.run(dir, args, env: env, unset: ["GIT_CONFIG_VALUE_0"])
  end

  describe "include_env/2 (#1814)" do
    @file_path "/state/github.gitconfig"

    test "adds the include after the entries already there, the count last" do
      env = %{
        "GIT_CONFIG_COUNT" => "1",
        "GIT_CONFIG_KEY_0" => "hal.probe",
        "GIT_CONFIG_VALUE_0" => ""
      }

      assert HalC2.Git.include_env(env, @file_path) ==
               {[
                  {"GIT_CONFIG_KEY_0", "hal.probe"},
                  {"GIT_CONFIG_VALUE_0", ""},
                  {"GIT_CONFIG_KEY_1", "include.path"},
                  {"GIT_CONFIG_VALUE_1", @file_path},
                  {"GIT_CONFIG_COUNT", "2"}
                ], []}
    end

    test "changes nothing when the include is there and the entries are whole" do
      env = %{
        "GIT_CONFIG_COUNT" => "1",
        "GIT_CONFIG_KEY_0" => "include.path",
        "GIT_CONFIG_VALUE_0" => @file_path
      }

      assert HalC2.Git.include_env(env, @file_path) == {[], []}
    end

    test "an inherited key without its value, or a count that is not a number, is dropped" do
      broken = %{"GIT_CONFIG_COUNT" => "2", "GIT_CONFIG_KEY_0" => "include.path"}

      assert HalC2.Git.include_env(broken, @file_path) ==
               {[
                  {"GIT_CONFIG_KEY_0", "include.path"},
                  {"GIT_CONFIG_VALUE_0", @file_path},
                  {"GIT_CONFIG_COUNT", "1"}
                ], []}

      shifted =
        Map.merge(broken, %{"GIT_CONFIG_KEY_1" => "hal.probe", "GIT_CONFIG_VALUE_1" => "seen"})

      assert HalC2.Git.include_env(shifted, @file_path) ==
               {[
                  {"GIT_CONFIG_KEY_0", "hal.probe"},
                  {"GIT_CONFIG_VALUE_0", "seen"},
                  {"GIT_CONFIG_KEY_1", "include.path"},
                  {"GIT_CONFIG_VALUE_1", @file_path},
                  {"GIT_CONFIG_COUNT", "2"}
                ], []}

      # A value left over past the new count goes with its key.
      dangling = %{"GIT_CONFIG_COUNT" => "2", "GIT_CONFIG_VALUE_1" => "x"}

      assert {_, ["GIT_CONFIG_VALUE_1"]} = HalC2.Git.include_env(dangling, @file_path)

      assert {[_, _, {"GIT_CONFIG_COUNT", "1"}], []} =
               HalC2.Git.include_env(%{"GIT_CONFIG_COUNT" => "x"}, @file_path)
    end

    test "git takes the repaired entries", %{tmp_dir: dir} do
      config = Path.join(dir, "included.gitconfig")
      File.write!(config, "[hal]\n\tprobe = included\n")
      broken = %{"GIT_CONFIG_COUNT" => "1", "GIT_CONFIG_KEY_0" => "include.path"}
      args = ["config", "--get", "hal.probe"]

      assert {:ok, %{status: 128}} =
               HalC2.Git.run(dir, args, env: Enum.to_list(broken), unset: ["GIT_CONFIG_VALUE_0"])

      {set, unset} = HalC2.Git.include_env(broken, config)

      assert {:ok, %{status: 0, out: "included\n"}} =
               HalC2.Git.run(dir, args, env: set, unset: unset)
    end
  end

  # Review of #1837: a branch named after its upstream under a remote's prefix is that
  # branch, so it is based on the default branch, not on its own remote counterpart
  # (a pull request from it would have the same head and base).
  test "an alias of its upstream is based on the default branch", %{tmp_dir: dir} do
    git = fn cwd, args ->
      {out, 0} =
        System.cmd("git", ["-c", "user.name=t", "-c", "user.email=t@t" | args],
          cd: cwd,
          stderr_to_stdout: true,
          env: [{"GIT_CONFIG_COUNT", nil}, {"GIT_CONFIG_GLOBAL", "/dev/null"}]
        )

      out
    end

    bare = Path.join(dir, "origin.git")
    work = Path.join(dir, "work")
    File.mkdir_p!(bare)
    File.mkdir_p!(work)
    git.(bare, ~w(init -q --bare -b main))
    git.(work, ~w(init -q -b main))
    git.(work, ~w(commit -q --allow-empty -m init))
    git.(work, ["remote", "add", "origin", bare])
    git.(work, ["remote", "add", "upstream", bare])
    git.(work, ~w(push -q -u origin main))
    git.(work, ~w(push -q origin main:effect-atom))
    git.(work, ~w(fetch -q origin))
    git.(work, ~w(remote set-head origin main))
    git.(work, ~w(checkout -q -b upstream/effect-atom origin/effect-atom))

    assert HalC2.Git.base_branch(work, "upstream/effect-atom") == "origin/main"

    # A prefix that is not a remote names a branch of its own, cut from its upstream.
    git.(work, ~w(checkout -q -b fix/effect-atom origin/effect-atom))
    assert HalC2.Git.base_branch(work, "fix/effect-atom") == "origin/effect-atom"
  end

  # Review of #1837: a branch cut from a non-primary remote's branch keeps that
  # remote as its base, even when the primary remote has a branch of the same name.
  test "a branch cut from a non-primary remote keeps that remote as its base", %{tmp_dir: dir} do
    git = fn cwd, args ->
      {out, 0} =
        System.cmd("git", ["-c", "user.name=t", "-c", "user.email=t@t" | args],
          cd: cwd,
          stderr_to_stdout: true,
          env: [{"GIT_CONFIG_COUNT", nil}, {"GIT_CONFIG_GLOBAL", "/dev/null"}]
        )

      out
    end

    origin = Path.join(dir, "origin.git")
    upstream = Path.join(dir, "upstream.git")
    work = Path.join(dir, "work")
    File.mkdir_p!(origin)
    File.mkdir_p!(upstream)
    File.mkdir_p!(work)
    git.(origin, ~w(init -q --bare -b main))
    git.(upstream, ~w(init -q --bare -b main))
    git.(work, ~w(init -q -b main))
    git.(work, ~w(commit -q --allow-empty -m init))
    git.(work, ["remote", "add", "origin", origin])
    git.(work, ["remote", "add", "upstream", upstream])
    git.(work, ~w(push -q -u origin main))
    # Both remotes have a "develop"; the branch tracks upstream's.
    git.(work, ~w(push -q origin main:develop))
    git.(work, ~w(push -q upstream main:develop))
    git.(work, ~w(fetch -q --all))
    git.(work, ~w(remote set-head origin main))
    git.(work, ~w(checkout -q -b feature/tax upstream/develop))

    assert HalC2.Git.base_branch(work, "feature/tax") == "upstream/develop"
  end

  # Upstream #15393: beside a fork that lags, the base was the fork's branch.
  test "a branch is compared with what the default branch tracks, and merges into the fork's",
       %{tmp_dir: dir} do
    git = fn cwd, args ->
      {out, 0} =
        System.cmd("git", ["-c", "user.name=t", "-c", "user.email=t@t" | args],
          cd: cwd,
          stderr_to_stdout: true,
          env: [{"GIT_CONFIG_COUNT", nil}, {"GIT_CONFIG_GLOBAL", "/dev/null"}]
        )

      out
    end

    work = Path.join(dir, "work")
    File.mkdir_p!(work)
    git.(work, ~w(init -q -b main))
    git.(work, ~w(commit -q --allow-empty -m init))

    for remote <- ~w(origin upstream) do
      bare = Path.join(dir, "#{remote}.git")
      File.mkdir_p!(bare)
      git.(bare, ~w(init -q --bare -b main))
      git.(work, ["remote", "add", remote, bare])
      git.(work, ["push", "-q", remote, "main", "main:develop", "main:trunk"])
    end

    git.(work, ~w(branch -q --set-upstream-to=upstream/main main))
    git.(work, ~w(checkout -q -b feature))

    bases = fn ->
      {HalC2.Git.compared_base(work, "feature"), HalC2.Git.base_branch(work, "feature")}
    end

    # Whether the default branch is known, or guessed.
    assert bases.() == {"upstream/main", "origin/main"}
    git.(work, ~w(remote set-head origin main))
    assert bases.() == {"upstream/main", "origin/main"}

    # A base remembered by its bare name is still the default branch; any other base stands.
    for {configured, compared, merged} <- [
          {"main", "upstream/main", "origin/main"},
          {"origin/main", "origin/main", "origin/main"},
          {"develop", "origin/develop", "origin/develop"}
        ] do
      git.(work, ["config", "branch.feature.gh-merge-base", configured])
      assert {configured, bases.()} == {configured, {compared, merged}}
    end

    git.(work, ~w(config --unset branch.feature.gh-merge-base))

    # So does the branch it was cut from.
    git.(work, ~w(branch -q --set-upstream-to=origin/main feature))
    assert bases.() == {"origin/main", "origin/main"}
    git.(work, ~w(branch -q --unset-upstream feature))

    # Under another name there, a pull request still targets this remote's own.
    git.(work, ~w(branch -q --set-upstream-to=upstream/trunk main))
    assert bases.() == {"upstream/trunk", "origin/main"}

    # Tracking a branch that is gone, a local one, or none says nothing.
    git.(work, ~w(update-ref -d refs/remotes/upstream/trunk))
    assert bases.() == {"origin/main", "origin/main"}
    git.(work, ~w(branch -q --set-upstream-to=feature main))
    assert bases.() == {"origin/main", "origin/main"}
    git.(work, ~w(branch -q --unset-upstream main))
    assert bases.() == {"origin/main", "origin/main"}
  end

  # Review of #1837: `color.ui=false` does not win over a checkout's
  # per-command colour settings, so their output reached the MC coloured.
  test "per-command colour settings never colour git's output", %{tmp_dir: dir} do
    git = fn args ->
      {out, 0} =
        System.cmd("git", args,
          cd: dir,
          stderr_to_stdout: true,
          env: [{"GIT_CONFIG_COUNT", nil}, {"GIT_CONFIG_GLOBAL", "/dev/null"}]
        )

      out
    end

    git.(~w(init -q -b main))
    git.(~w(config user.name t))
    git.(~w(config user.email t@t))

    for key <- ~w(color.diff color.status color.branch color.grep),
        do: git.(["config", key, "always"])

    File.write!(Path.join(dir, "a.txt"), "one\n")
    git.(~w(add a.txt))
    git.(~w(commit -q -m init))
    File.write!(Path.join(dir, "a.txt"), "two\n")

    for args <- [
          ["diff"],
          ["status", "--short", "--branch"],
          ["branch"],
          ["grep", "-n", "one", "HEAD"]
        ] do
      assert {:ok, %{status: 0, out: out}} = HalC2.Git.run(dir, args)
      refute out =~ "\e[", "git #{hd(args)} output holds colour codes: #{inspect(out)}"
    end
  end

  # Upstream #29579 and #29852: every reader of a patch, and the clients', takes it in git's
  # default form, whatever form the user reads diffs in.
  test "git's diffs do not follow a checkout's diff settings", %{tmp_dir: dir} do
    git = fn dir, args ->
      {out, 0} =
        System.cmd("git", ~w(-c user.name=t -c user.email=t@t) ++ args,
          cd: dir,
          stderr_to_stdout: true,
          env: [{"GIT_CONFIG_COUNT", nil}, {"GIT_CONFIG_GLOBAL", "/dev/null"}]
        )

      String.trim(out)
    end

    sub = Path.join(dir, "sub")
    File.mkdir_p!(sub)
    for repo <- [dir, sub], do: git.(repo, ~w(init -q -b main))
    git.(sub, ~w(commit -q --allow-empty -m one))
    old = git.(sub, ~w(rev-parse HEAD))
    File.write!(Path.join(dir, "a.txt"), "one\n\nthree\n")
    git.(dir, ~w(add a.txt sub))
    git.(dir, ~w(commit -q -m init))
    File.write!(Path.join(dir, "a.txt"), "one\n\n3\n")
    git.(sub, ~w(commit -q --allow-empty -m two))
    new = git.(sub, ~w(rev-parse HEAD))

    for {key, value} <- [
          {"diff.suppressBlankEmpty", "true"},
          {"diff.submodule", "log"},
          {"diff.relative", "true"},
          {"diff.noprefix", "true"},
          {"diff.mnemonicPrefix", "true"},
          {"diff.srcPrefix", "x/"},
          {"diff.dstPrefix", "y/"}
        ] do
      git.(dir, ["config", key, value])

      for cwd <- [dir, Path.join(dir, "folder")] do
        File.mkdir_p!(cwd)
        assert {:ok, %{status: 0, out: out}} = HalC2.Git.run(cwd, ~w(diff HEAD))
        assert out =~ "--- a/a.txt\n+++ b/a.txt\n@@ -1,3 +1,3 @@\n one\n \n-three\n+3\n", key
        assert out =~ "--- a/sub\n+++ b/sub\n", key
        assert out =~ "-Subproject commit #{old}\n+Subproject commit #{new}\n", key
      end

      git.(dir, ["config", "--unset", key])
    end
  end

  # #1800: a fetch or checkout a pull request drives may not fill the disk while
  # it runs inside its deadline.
  test "a git that writes past its bound is stopped, with what it started", %{tmp_dir: dir} do
    watched = Path.join(dir, "watched")
    File.mkdir_p!(watched)
    git = Path.join(dir, "git")

    # Only this run's call reaches the fake (see `install_fake_git/2`), so no other one
    # leaves its own `sleep` in `child` to outlive this run.
    File.write!(git, """
    #!/bin/sh
    sleep 60 &
    echo $! > #{sh(dir <> "/child")}
    head -c 2097152 /dev/zero > #{sh(watched <> "/big")}
    wait
    """)

    install_fake_git(dir, git)

    {us, result} =
      :timer.tc(fn ->
        HalC2.Git.run(dir, ["fetch"],
          timeout: 60_000,
          watch: watched,
          max_write_bytes: 1_048_576,
          stop_children: {__MODULE__, dir}
        )
      end)

    assert {:error, "git fetch to " <> rest} = result
    assert String.ends_with?(rest, "wrote more than 1048576 bytes")
    # The bound, not the deadline, ended it.
    assert us < 30_000_000

    pid = dir |> Path.join("child") |> File.read!() |> String.trim()
    assert {_, 1} = System.cmd("kill", ["-0", pid], stderr_to_stdout: true)
  end

  # #1800: a diff read for a report is taken as it arrives, and another git's
  # stdin may be streamed from a file: neither is held whole.
  test "stdout taken as it arrives is not held, and input may be streamed", %{tmp_dir: dir} do
    git = Path.join(dir, "git")
    File.write!(git, "#!/bin/sh\nexec cat\n")
    install_fake_git(dir, git)

    source = Path.join(dir, "input")
    File.write!(source, String.duplicate("x", 200_000))
    {:ok, taken} = Agent.start_link(fn -> [] end)

    assert {:ok, %{status: 0, out: "", truncated: false}} =
             HalC2.Git.run(dir, ["cat-file"],
               max_bytes: 1_000_000,
               input: File.stream!(source, 65_536, []),
               on_stdout: fn chunk -> Agent.update(taken, &[chunk | &1]) end
             )

    assert taken |> Agent.get(& &1) |> Enum.reverse() |> IO.iodata_length() == 200_000
  end

  # Exile raises on an empty write: a checkpoint prune with no refs to read failed
  # its `cat-file --batch-check` this way.
  test "empty input runs git with its stdin closed", %{tmp_dir: dir} do
    git = Path.join(dir, "git")
    File.write!(git, "#!/bin/sh\nexec cat\n")
    install_fake_git(dir, git)

    assert {:ok, %{status: 0, out: ""}} = HalC2.Git.run(dir, ["cat-file"], input: "")
  end

  # A git whose output is taken as it arrives is stopped once it passes `max_bytes`:
  # the caller is handed no more than the chunk that crossed it, however much git
  # would go on to write, rather than all of it until the deadline.
  test "stdout taken as it arrives stops git past max_bytes", %{tmp_dir: dir} do
    git = Path.join(dir, "git")
    File.write!(git, "#!/bin/sh\nexec yes 'a line of a diff that never ends'\n")
    install_fake_git(dir, git)

    max = 65_536
    {:ok, taken} = Agent.start_link(fn -> [] end)

    assert {:ok, %{status: :stopped, out: "", truncated: true}} =
             HalC2.Git.run(dir, ["diff"],
               max_bytes: max,
               timeout: 120_000,
               on_stdout: fn chunk -> Agent.update(taken, &[chunk | &1]) end
             )

    [last | before] = Agent.get(taken, & &1)
    assert IO.iodata_length(before) <= max
    assert byte_size(last) <= 65_535
  end

  # Its failures are read in English (a held lock is retried by its words), whatever
  # language the system speaks; the caller's own `LANGUAGE` wins.
  test "git prints its messages in English unless the caller names a language",
       %{tmp_dir: dir} do
    git = Path.join(dir, "git")
    File.write!(git, "#!/bin/sh\nprintf '%s' \"$LANGUAGE\"\n")
    install_fake_git(dir, git)

    assert {:ok, %{out: "C"}} = HalC2.Git.run(dir, ["status"])
    assert {:ok, %{out: "de"}} = HalC2.Git.run(dir, ["status"], env: [{"LANGUAGE", "de"}])
  end

  # Upstream #29625: `git remote set-url --add` gives a remote a push mirror after the URL
  # git fetches from, and `git config --get` answers the mirror.
  test "a remote's URL is the first it lists, the one git fetches from", %{tmp_dir: dir} do
    {_, 0} = System.cmd("git", ~w(init -q), cd: dir)
    {_, 0} = System.cmd("git", ~w(remote add origin https://github.com/acme/shop.git), cd: dir)

    {_, 0} =
      System.cmd("git", ~w(remote set-url --add origin git@gitlab.com:mirror/shop.git), cd: dir)

    assert HalC2.Git.remote_url(dir, "origin") == "https://github.com/acme/shop.git"
    assert HalC2.Git.remote_url(dir, "upstream") == nil
  end

  # What `git remote -v` prints after the address of a partial clone, or in its place for a
  # rewritten one, is no part of it (upstream #16316).
  test "every remote is listed with the address it is configured with", %{tmp_dir: dir} do
    git = fn args -> {_, 0} = System.cmd("git", args, cd: dir) end
    git.(~w(init -q))
    assert HalC2.Git.remote_urls(dir) == []

    git.(~w(remote add origin https://github.com/acme/shop.git))
    git.(~w(remote set-url --add origin https://mirror.example/shop.git))
    git.(~w(config remote.origin.partialclonefilter blob:none))
    git.(~w(remote add a.b gh:acme/shop))
    git.(~w(config url.https://github.com/.insteadOf gh:))
    git.(~w(config remote.zed.prune true))
    git.(~w(config remote.pushDefault origin))

    assert HalC2.Git.remote_urls(dir) == [
             {"a.b", "gh:acme/shop"},
             {"origin", "https://github.com/acme/shop.git"},
             {"zed", nil}
           ]

    assert Enum.map(HalC2.Git.remote_urls(dir), &elem(&1, 0)) == HalC2.Git.remotes(dir)
  end

  # Upstream #34324: the address was cut at its first space.
  test "a remote's address is listed whole, spaces and all", %{tmp_dir: dir} do
    git = fn args -> {_, 0} = System.cmd("git", args, cd: dir) end
    git.(~w(init -q))
    assert HalC2.Git.listed_remotes(dir) == []

    git.(["remote", "add", "origin", "/srv/my repos/shop (old).git"])
    git.(["remote", "set-url", "--push", "origin", "gh:acme/my shop"])
    git.(~w(config url.git@github.com:.insteadOf gh:))
    git.(~w(remote add partial https://git.test/acme/shop.git))
    git.(~w(config remote.partial.partialclonefilter blob:none))

    assert HalC2.Git.listed_remotes(dir) == [
             {"origin", "/srv/my repos/shop (old).git", "fetch"},
             {"origin", "git@github.com:acme/my shop", "push"},
             {"partial", "https://git.test/acme/shop.git", "fetch"},
             {"partial", "https://git.test/acme/shop.git", "push"}
           ]
  end

  # A background fetch (upstream #36603): nobody is there to answer a question.
  describe "an unattended git" do
    setup %{tmp_dir: dir} do
      repo = Path.join(dir, "repo")
      {_, 0} = System.cmd("git", ["init", "-q", repo])
      asked = Path.join(dir, "asked")
      askpass = Path.join(dir, "askpass")
      File.write!(askpass, "#!/bin/sh\necho asked >#{sh(asked)}\necho secret\n")
      File.chmod!(askpass, 0o755)
      {_, 0} = System.cmd("git", ["-C", repo, "config", "core.askPass", askpass])

      # Nothing of this machine's git settings decides what these see.
      env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]

      fill = fn config ->
        script = "printf 'protocol=https\\nhost=example.test\\n\\n' | git credential fill"

        HalC2.Git.run(repo, config ++ ["-c", "alias.fill=!" <> script, "fill"],
          env: env,
          unattended: true
        )
      end

      %{repo: repo, asked: asked, env: env, fill: fill}
    end

    test "asks through no askpass program", %{asked: asked, fill: fill} do
      assert {:ok, %{status: status}} = fill.([])
      assert status != 0
      refute File.exists?(asked)
    end

    test "still takes the answer of a credential helper that asks nothing", %{fill: fill} do
      helper = "credential.helper=!f() { echo username=u; echo password=p; }; f"
      assert {:ok, %{status: 0, out: out}} = fill.(["-c", helper])
      assert out =~ "password=p"
    end

    # ssh asks its own questions (a passphrase, a host key), and picks the program by these.
    test "gives ssh an askpass that answers nothing, and no display", %{repo: repo, env: env} do
      assert {:ok, %{status: 0, out: out}} =
               HalC2.Git.run(repo, ["-c", "alias.environment=!env", "environment"],
                 env: [{"DISPLAY", ":0"}, {"WAYLAND_DISPLAY", "wayland-0"} | env],
                 unattended: true
               )

      lines = String.split(out, "\n")
      assert "SSH_ASKPASS=false" in lines
      assert "SSH_ASKPASS_REQUIRE=force" in lines
      assert "GIT_TERMINAL_PROMPT=0" in lines
      refute Enum.any?(lines, &String.starts_with?(&1, "DISPLAY="))
      refute Enum.any?(lines, &String.starts_with?(&1, "WAYLAND_DISPLAY="))
    end
  end
end
