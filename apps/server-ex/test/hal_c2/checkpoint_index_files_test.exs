defmodule HalC2.Checkpoint.IndexFilesTest do
  # Not async: the receipts are telemetry of the whole node.
  use ExUnit.Case, async: false

  alias HalC2.Checkpoint
  alias HalC2.Checkpoint.IndexFiles
  alias HalC2.Test.OtherMc

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    dir = Path.join(tmp, "repo")
    File.mkdir_p!(dir)
    git!(dir, ~w(init -q -b main))
    File.write!(Path.join(dir, "a.txt"), "one\n")
    git!(dir, ~w(add a.txt))
    git!(dir, ~w(-c user.name=t -c user.email=t@t commit -q -m init))
    handler = {__MODULE__, make_ref()}
    event = [:hal_c2, :checkpoint, :swept]
    :ok = :telemetry.attach(handler, event, &__MODULE__.relay/4, self())
    on_exit(fn -> :telemetry.detach(handler) end)
    %{dir: dir, git: Path.join(dir, ".git")}
  end

  @doc false
  def relay(_event, _measurements, metadata, pid), do: send(pid, {:swept, metadata})

  # hal-c2#3119: a SIGKILL ends the guard with the MC, so the private index stayed.
  test "the private index of a killed MC is removed by the next capture, a live one's never",
       %{dir: dir, git: git, tmp_dir: tmp} do
    killed = OtherMc.capturing(dir, tmp)
    assert [left] = left(git)
    live = OtherMc.capturing(dir, tmp)
    assert [kept] = left(git) -- [left]

    :ok = OtherMc.kill(killed)
    assert left(git) == Enum.sort([left, kept])

    start_supervised!(IndexFiles)
    assert :ok = Checkpoint.capture(dir, "refs/hal-c2/test/next")
    assert_receive {:swept, %{removed: [removed]}}, 15_000
    assert Path.basename(removed) == left
    assert left(git) == [kept]

    # Each MC start looks through a repository once.
    :ok = OtherMc.kill(live)
    assert :ok = Checkpoint.capture(dir, "refs/hal-c2/test/again")
    _ = :sys.get_state(IndexFiles)
    refute_received {:swept, _}
    assert left(git) == [kept]

    stop_supervised!(IndexFiles)
    start_supervised!(IndexFiles)
    assert :ok = Checkpoint.capture(dir, "refs/hal-c2/test/restarted")
    assert_receive {:swept, _}, 15_000
    assert left(git) == []
  end

  test "an owner that cannot be looked up keeps its files, whatever their age",
       %{git: git} do
    [machine, boot, space, _pid, start, uuid] = String.split(IndexFiles.id(), "-", parts: 6)
    gone = gone_pid()
    named = &Enum.join([&1, &2, &3, &4, start, uuid], "-")

    kept = [
      # This MC, and another process running here.
      leave(git, IndexFiles.id()),
      leave(git, IndexFiles.id(live_pid())),
      # The same process id in a container here, whatever machine id it was given.
      leave(git, named.(machine, boot, "0123456789ab", gone)),
      leave(git, named.("0123456789ab", boot, "0123456789ab", gone)),
      # Another machine, its first process id space numbered as ours is.
      leave(git, named.("0123456789ab", "0123456789ab", space, gone)),
      # Another boot of a machine that has no id.
      leave(git, named.("none", "0123456789ab", space, gone))
    ]

    # Nothing is too young here, so only the owner can save a file.
    start_supervised!({IndexFiles, stale_s: 0})
    assert swept(git) == []
    assert left(git) == Enum.sort(kept)
  end

  test "a process id taken by another process does not keep a file", %{git: git} do
    [machine, boot, space, _pid, _start, uuid] = String.split(IndexFiles.id(), "-", parts: 6)
    reused = Enum.join([machine, boot, space, live_pid(), "0123456789ab", uuid], "-")
    names = [leave(git, reused), leave(git, reused, ".lock")]

    start_supervised!(IndexFiles)
    assert swept(git) == Enum.sort(names)
  end

  # Older versions named no owner; a machine that lost power comes back in another boot.
  test "a file of an older version or an earlier boot goes only once it is old", %{git: git} do
    [machine, _boot, space, pid, start, uuid] = String.split(IndexFiles.id(), "-", parts: 6)

    names =
      Enum.sort([
        leave(git, "i:#{uuid}"),
        leave(git, "i:#{uuid}", ".lock"),
        leave(git, uuid),
        leave(git, Enum.join([machine, "0123456789ab", space, pid, start, uuid], "-"))
      ])

    # A private index is given the time of the index it copies, so that says nothing.
    for name <- names, do: File.touch!(Path.join(git, name), {{2001, 1, 1}, {0, 0, 0}})

    start_supervised!(IndexFiles)
    assert swept(git) == []
    assert left(git) == names

    stop_supervised!(IndexFiles)
    start_supervised!({IndexFiles, stale_s: 0})
    assert swept(git) == names
  end

  test "only regular files with our names are removed, and no link is followed",
       %{git: git, tmp_dir: tmp} do
    gone = IndexFiles.id(pid = live_pid())
    kill(pid)
    outside = Path.join(tmp, "outside")
    File.mkdir_p!(outside)
    theirs = leave(outside, gone)

    File.ln_s!(Path.join(outside, theirs), Path.join(git, "hal-c2-restore-index-#{gone}"))
    File.mkdir!(Path.join(git, "hal-c2-checkpoint-index-#{gone}"))
    File.write!(Path.join(git, "hal-c2-checkpoint-index-#{gone}.bak"), "")
    File.write!(Path.join(git, "hal-c2-checkpoint-index-"), "")
    File.write!(Path.join(git, "hal-c2-other-index-#{gone}"), "")
    File.mkdir!(Path.join(git, "worktrees"))
    File.ln_s!(outside, Path.join(git, "worktrees/linked"))
    before = left(git)

    start_supervised!({IndexFiles, stale_s: 0})
    assert swept(git) == []
    assert left(git) == before
    assert left(outside) == [theirs]
  end

  # A restore stages beside its own worktree's index, a capture in the shared directory.
  test "a restore in one worktree sweeps the whole repository", %{dir: dir, git: git} do
    for name <- ~w(one two), do: git!(dir, ~w(worktree add -q --detach ../#{name}))
    gone = IndexFiles.id(pid = live_pid())
    kill(pid)

    names = [leave(git, gone), leave(Path.join(git, "worktrees/two"), gone)]
    start_supervised!(IndexFiles)
    assert :ok = Checkpoint.restore(Path.join(dir, "../one"), "HEAD")
    assert_receive {:swept, %{removed: removed}}, 15_000
    assert Enum.sort(Enum.map(removed, &Path.basename/1)) == Enum.sort(names)

    # The other worktree is of the repository already looked through.
    assert :ok = Checkpoint.capture(Path.join(dir, "../two"), "refs/hal-c2/test/two")
    _ = :sys.get_state(IndexFiles)
    refute_received {:swept, _}
  end

  test "a sweep that fails, or none running, never fails the capture", %{dir: dir, git: git} do
    assert :ok = Checkpoint.capture(dir, "refs/hal-c2/test/none")

    gone = IndexFiles.id(pid = live_pid())
    kill(pid)
    locked = Path.join(git, "worktrees/locked")
    File.mkdir_p!(locked)
    leave(locked, gone)
    File.chmod!(locked, 0o500)
    on_exit(fn -> File.chmod!(locked, 0o700) end)
    server = start_supervised!(IndexFiles)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert :ok = Checkpoint.capture(dir, "refs/hal-c2/test/locked")
        assert_receive {:swept, %{removed: []}}, 15_000
      end)

    assert log =~ "could not remove the left private index"
    assert Process.whereis(IndexFiles) == server
  end

  # Sweeps `git` and answers the names removed.
  defp swept(git) do
    :ok = IndexFiles.sweep(git)
    assert_receive {:swept, %{removed: removed}}, 15_000
    removed |> Enum.map(&Path.basename/1) |> Enum.sort()
  end

  # Leaves a private index with the id `id` in `git`: its name.
  defp leave(git, id, suffix \\ "") do
    name = "hal-c2-checkpoint-index-#{id}#{suffix}"
    File.write!(Path.join(git, name), "")
    name
  end

  # The id of a process that runs until the test ends, or `kill/1`.
  defp live_pid do
    port = Port.open({:spawn_executable, System.find_executable("cat")}, [:binary, :exit_status])
    {:os_pid, pid} = Port.info(port, :os_pid)
    Process.put({:port, "#{pid}"}, port)
    "#{pid}"
  end

  defp kill(pid) do
    port = Process.get({:port, pid})
    {_, 0} = System.cmd("kill", ["-KILL", pid])
    assert_receive {^port, {:exit_status, _}}, 15_000
  end

  defp gone_pid do
    pid = live_pid()
    kill(pid)
    pid
  end

  # What a git directory holds with a name like ours.
  defp left(git),
    do: git |> File.ls!() |> Enum.filter(&String.starts_with?(&1, "hal-c2-")) |> Enum.sort()

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir)
    out
  end
end
