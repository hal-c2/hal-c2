defmodule HalC2.CheckpointStopTest do
  # Not async: the held git is the app's `:git_command` for the whole node.
  use ExUnit.Case, async: false

  alias HalC2.Checkpoint

  @moduletag :tmp_dir

  @doc false
  def relay(_event, _measurements, metadata, pid), do: send(pid, {:stopped, metadata})

  # hal-c2#3110: a capture whose worker was killed left its private index in `.git`.
  test "a capture killed while it stages leaves no private index behind", %{tmp_dir: tmp} do
    dir = Path.join(tmp, "repo")
    hold = Path.join(tmp, "hold")
    File.mkdir_p!(dir)
    File.mkdir_p!(hold)
    git!(dir, ~w(init -q -b main))
    File.write!(Path.join(dir, "a.txt"), "one\n")
    git!(dir, ~w(add a.txt))
    git!(dir, ~w(-c user.name=t -c user.email=t@t commit -q -m init))
    File.write!(Path.join(dir, "staged.txt"), "staged\n")
    git!(dir, ~w(add staged.txt))
    File.write!(Path.join(dir, "new.txt"), "new\n")

    index = Path.join(dir, ".git/index")
    index_before = File.read!(index)
    head_before = git!(dir, ~w(rev-parse HEAD))

    # The capture's `git add` into its private index says it is there and waits for
    # a stop that never lets it go on.
    notify = Path.join(hold, "notify")
    gate = Path.join(hold, "gate")
    for fifo <- [notify, gate], do: {_, 0} = System.cmd("mkfifo", [fifo])
    script = Path.join(hold, "git")

    File.write!(script, """
    #!/bin/sh
    case "$GIT_INDEX_FILE" in *hal-c2-checkpoint-index-*)
      case " $* " in *" add "*) echo held > '#{notify}'; read _ < '#{gate}'; exit 1;; esac;;
    esac
    exec #{System.find_executable("git")} "$@"
    """)

    File.chmod!(script, 0o755)
    command = Application.get_env(:hal_c2, :git_command)
    Application.put_env(:hal_c2, :git_command, script)
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:hal_c2, :checkpoint, :capture_stopped],
        &__MODULE__.relay/4,
        self()
      )

    on_exit(fn ->
      :telemetry.detach(handler)

      if command,
        do: Application.put_env(:hal_c2, :git_command, command),
        else: Application.delete_env(:hal_c2, :git_command)
    end)

    worker = spawn(fn -> Checkpoint.capture(dir, "refs/hal-c2/test/stopped") end)

    # `cat` hears the held git as soon as it speaks: a receipt, not a poll.
    cat = System.find_executable("cat")
    port = Port.open({:spawn_executable, cat}, [:binary, :exit_status, args: [notify]])
    assert_receive {^port, {:data, "held\n"}}, 15_000
    Process.exit(worker, :kill)

    assert_receive {:stopped, %{operation: :capture, index: private}}, 15_000
    assert Path.basename(private) =~ ~r/^hal-c2-checkpoint-index-/
    refute File.exists?(private)
    refute File.exists?(private <> ".lock")
    assert Path.wildcard(Path.join(dir, ".git/hal-c2-checkpoint-index-*")) == []

    assert File.read!(index) == index_before
    assert git!(dir, ~w(rev-parse HEAD)) == head_before

    assert {_, 1} =
             System.cmd("git", ~w(rev-parse --verify --quiet refs/hal-c2/test/stopped), cd: dir)
  end

  # A rollback killed mid-restore released the turns waiting on its checkout at once,
  # while the guard was still stopping the git writing files there.
  test "a turn waiting on a killed restore starts only once its git is stopped",
       %{tmp_dir: tmp} do
    start_supervised!(HalC2.Checkpoint.Restores)
    dir = Path.join(tmp, "repo")
    hold = Path.join(tmp, "hold")
    File.mkdir_p!(dir)
    File.mkdir_p!(hold)
    git!(dir, ~w(init -q -b main))
    File.write!(Path.join(dir, "a.txt"), "one\n")
    git!(dir, ~w(add a.txt))
    git!(dir, ~w(-c user.name=t -c user.email=t@t commit -q -m init))
    commit = String.trim(git!(dir, ~w(rev-parse HEAD)))
    git!(dir, ["update-ref", "refs/hal-c2/test/restore", commit])
    File.write!(Path.join(dir, "a.txt"), "two\n")

    # The restore's `git restore` says it is there and waits for a stop.
    notify = Path.join(hold, "notify")
    gate = Path.join(hold, "gate")
    for fifo <- [notify, gate], do: {_, 0} = System.cmd("mkfifo", [fifo])
    script = Path.join(hold, "git")

    File.write!(script, """
    #!/bin/sh
    case "$GIT_INDEX_FILE" in *hal-c2-restore-index-*)
      case " $* " in *" restore "*) echo held > '#{notify}'; read _ < '#{gate}'; exit 1;; esac;;
    esac
    exec #{System.find_executable("git")} "$@"
    """)

    File.chmod!(script, 0o755)
    command = Application.get_env(:hal_c2, :git_command)
    Application.put_env(:hal_c2, :git_command, script)
    test = self()
    handler = {__MODULE__, make_ref()}

    # The guard says it stopped the git and then waits, so a turn let go before the
    # guard is done shows here.
    :ok =
      :telemetry.attach_many(
        handler,
        [[:hal_c2, :checkpoint, :restore_stopped], [:hal_c2, :checkpoint, :restore_wait]],
        fn
          [_, _, :restore_stopped], _, _, _ ->
            send(test, {:stopped, self()})

            receive do
              :go -> :ok
            end

          [_, _, :restore_wait], _, _, _ ->
            send(test, :waiting)
        end,
        nil
      )

    on_exit(fn ->
      :telemetry.detach(handler)

      if command,
        do: Application.put_env(:hal_c2, :git_command, command),
        else: Application.delete_env(:hal_c2, :git_command)
    end)

    # A rollback's worker: the checkout held from the restore on, as `Rollback` does.
    worker =
      spawn(fn ->
        HalC2.Checkpoint.Restores.hold(dir, fn ->
          Checkpoint.restore(dir, "refs/hal-c2/test/restore")
        end)
      end)

    cat = System.find_executable("cat")
    port = Port.open({:spawn_executable, cat}, [:binary, :exit_status, args: [notify]])
    assert_receive {^port, {:data, "held\n"}}, 15_000

    spawn(fn ->
      :ok = HalC2.Checkpoint.Restores.await(dir)
      send(test, :awaited)
    end)

    assert_receive :waiting
    Process.exit(worker, :kill)
    assert_receive {:stopped, guard}, 15_000
    refute_received :awaited
    send(guard, :go)
    assert_receive :awaited, 15_000
  end

  # A submodule's restore held nothing of its own, so a rollback killed while it ran
  # let a turn in the workspace start once the workspace's guard was done, while the
  # submodule's guard was still stopping the git writing the submodule's files.
  test "a turn waiting on a killed restore starts only once the submodule git is stopped",
       %{tmp_dir: tmp} do
    start_supervised!(HalC2.Checkpoint.Restores)
    dir = Path.join(tmp, "repo")
    source = Path.join(tmp, "lib")
    hold = Path.join(tmp, "hold")
    for folder <- [dir, source, hold], do: File.mkdir_p!(folder)

    for repo <- [dir, source] do
      git!(repo, ~w(init -q -b main))
      File.write!(Path.join(repo, "a.txt"), "one\n")
      git!(repo, ~w(add a.txt))
      git!(repo, ~w(-c user.name=t -c user.email=t@t commit -q -m init))
    end

    git!(dir, ~w(-c protocol.file.allow=always submodule add -q) ++ [source, "vendor/lib"])
    git!(dir, ~w(-c user.name=t -c user.email=t@t commit -q -m lib))
    sub = Path.join(dir, "vendor/lib")
    :ok = Checkpoint.capture(dir, "refs/hal-c2/test/restore")
    File.write!(Path.join(sub, "a.txt"), "two\n")

    # The submodule's `git restore` (its private index sits in the workspace's
    # `.git/modules`) says it is there and waits for a stop.
    notify = Path.join(hold, "notify")
    gate = Path.join(hold, "gate")
    for fifo <- [notify, gate], do: {_, 0} = System.cmd("mkfifo", [fifo])
    script = Path.join(hold, "git")

    File.write!(script, """
    #!/bin/sh
    case "$GIT_INDEX_FILE" in */modules/*hal-c2-restore-index-*)
      case " $* " in *" restore "*) echo held > '#{notify}'; read _ < '#{gate}'; exit 1;; esac;;
    esac
    exec #{System.find_executable("git")} "$@"
    """)

    File.chmod!(script, 0o755)
    command = Application.get_env(:hal_c2, :git_command)
    Application.put_env(:hal_c2, :git_command, script)
    test = self()
    handler = {__MODULE__, make_ref()}

    # The submodule's guard says it stopped the git and then waits, so a turn let go
    # before it is done shows here.
    :ok =
      :telemetry.attach_many(
        handler,
        [
          [:hal_c2, :checkpoint, :restore_stopped],
          [:hal_c2, :checkpoint, :restore_wait],
          [:hal_c2, :checkpoint, :restore_released]
        ],
        fn
          [_, _, :restore_stopped], _, %{index: index}, _ ->
            if index =~ "/modules/" do
              send(test, {:stopped, self()})

              receive do
                :go -> :ok
              end
            end

          [_, _, :restore_wait], _, _, _ ->
            send(test, :waiting)

          [_, _, :restore_released], _, %{path: path}, _ ->
            send(test, {:released, path})
        end,
        nil
      )

    on_exit(fn ->
      :telemetry.detach(handler)

      if command,
        do: Application.put_env(:hal_c2, :git_command, command),
        else: Application.delete_env(:hal_c2, :git_command)
    end)

    worker = spawn(fn -> Checkpoint.restore(dir, "refs/hal-c2/test/restore") end)
    cat = System.find_executable("cat")
    port = Port.open({:spawn_executable, cat}, [:binary, :exit_status, args: [notify]])
    assert_receive {^port, {:data, "held\n"}}, 15_000

    spawn(fn ->
      :ok = HalC2.Checkpoint.Restores.await(dir)
      send(test, :awaited)
    end)

    assert_receive :waiting
    Process.exit(worker, :kill)
    assert_receive {:stopped, guard}, 15_000

    # The workspace's own guard is done and its hold gone; the turn still waits.
    real = HalC2.Checkpoint.Restores.real(dir)
    assert_receive {:released, ^real}, 15_000
    assert [_waiting] = :sys.get_state(HalC2.Checkpoint.Restores).waiters
    refute_received :awaited
    send(guard, :go)
    assert_receive :awaited, 15_000
  end

  # A restore's guard started by the release before the guard was shared carries
  # `restore_index`, and must still clean up after a hot upgrade.
  test "a restore guard from before the upgrade still removes its index", %{tmp_dir: tmp} do
    index = Path.join(tmp, "hal-c2-checkpoint-index-old")
    File.write!(index, "index")
    File.write!(index <> ".lock", "lock")
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:hal_c2, :checkpoint, :restore_stopped],
        &__MODULE__.relay/4,
        self()
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    caller = spawn(fn -> receive do: (:never -> :ok) end)
    HalC2.Pump.spawn(Checkpoint, %{restore_index: index, caller: caller, ref: nil})
    Process.exit(caller, :kill)

    assert_receive {:stopped, %{operation: :restore, index: ^index}}, 15_000
    refute File.exists?(index)
    refute File.exists?(index <> ".lock")
  end

  # hal-c2#3525: a turn's capture whose git hangs past a checkout's limit fails the
  # checkpoint, naming the git, and leaves no private index behind.
  @tag timeout: 20_000
  test "a capture whose git hangs fails, naming it", %{tmp_dir: tmp} do
    dir = Path.join(tmp, "repo")
    hold = Path.join(tmp, "hold")
    File.mkdir_p!(dir)
    File.mkdir_p!(hold)
    git!(dir, ~w(init -q -b main))
    File.write!(Path.join(dir, "a.txt"), "one\n")
    git!(dir, ~w(add a.txt))
    git!(dir, ~w(-c user.name=t -c user.email=t@t commit -q -m init))
    File.write!(Path.join(dir, "new.txt"), "new\n")

    gate = Path.join(hold, "gate")
    {_, 0} = System.cmd("mkfifo", [gate])
    script = Path.join(hold, "git")

    File.write!(script, """
    #!/bin/sh
    case "$GIT_INDEX_FILE" in *hal-c2-checkpoint-index-*)
      case " $* " in *" add "*) read _ < '#{gate}'; exit 1;; esac;;
    esac
    exec #{System.find_executable("git")} "$@"
    """)

    File.chmod!(script, 0o755)
    command = Application.get_env(:hal_c2, :git_command)
    Application.put_env(:hal_c2, :git_command, script)
    Application.put_env(:hal_c2, :worktree_timeout, 500)

    on_exit(fn ->
      System.cmd("sh", ["-c", ~s(: 3<>"$1"), "sh", gate])
      Application.delete_env(:hal_c2, :worktree_timeout)

      if command,
        do: Application.put_env(:hal_c2, :git_command, command),
        else: Application.delete_env(:hal_c2, :git_command)
    end)

    checkpoint = Checkpoint.capture_run(dir, "scope", 1, "run-1", "n", "t", nil)

    assert %{"status" => "error", "failure" => failure} = checkpoint
    assert failure =~ "git add timed out after 500 ms"
    assert Path.wildcard(Path.join(dir, ".git/hal-c2-checkpoint-index-*")) == []
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir)
    out
  end
end
