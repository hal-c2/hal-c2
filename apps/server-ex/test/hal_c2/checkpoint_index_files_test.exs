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

  # hal-c2#3119, hal-c2#3826: a SIGKILL ends the guard with the MC, so the private index
  # and the private object folder stayed.
  test "what a killed MC's capture left is removed by the next capture, a live one's never",
       %{dir: dir, git: git, tmp_dir: tmp} do
    objects = Path.join(git, "objects")
    killed = OtherMc.capturing(dir, tmp)
    assert [left] = left(git)
    assert [left_objects] = left(objects)
    live = OtherMc.capturing(dir, tmp)
    assert [kept] = left(git) -- [left]
    assert [kept_objects] = left(objects) -- [left_objects]

    :ok = OtherMc.kill(killed)
    assert left(git) == Enum.sort([left, kept])
    assert left(objects) == Enum.sort([left_objects, kept_objects])

    start_supervised!(IndexFiles)
    assert :ok = Checkpoint.capture(dir, "refs/hal-c2/test/next")
    assert_receive {:swept, %{removed: removed}}, 15_000
    assert Enum.map(removed, &Path.basename/1) == [left, left_objects]
    assert left(git) == [kept]
    assert left(objects) == [kept_objects]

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
    assert left(objects) == []
  end

  test "an owner that cannot be looked up keeps its files, whatever their age",
       %{git: git} do
    [machine, boot, space, _pid, start, uuid] = String.split(IndexFiles.id(), "-", parts: 6)
    gone = gone_pid()
    named = &Enum.join([&1, &2, &3, &4, start, uuid], "-")

    ids = [
      # This MC, and another process running here.
      IndexFiles.id(),
      IndexFiles.id(live_pid()),
      # The same process id in a container here, whatever machine id it was given.
      named.(machine, boot, "0123456789ab", gone),
      named.("0123456789ab", boot, "0123456789ab", gone),
      # Another machine, its first process id space numbered as ours is.
      named.("0123456789ab", "0123456789ab", space, gone),
      # Another boot of a machine that has no id.
      named.("none", "0123456789ab", space, gone)
    ]

    kept = for id <- ids, do: leave(git, id)
    kept_objects = for id <- ids, do: leave_objects(git, id)

    # Nothing is too young here, so only the owner can save a file.
    start_supervised!({IndexFiles, stale_s: 0})
    assert swept(git) == []
    assert left(git) == Enum.sort(kept)
    assert left(Path.join(git, "objects")) == Enum.sort(kept_objects)
  end

  test "a process id taken by another process does not keep a file", %{git: git} do
    [machine, boot, space, _pid, _start, uuid] = String.split(IndexFiles.id(), "-", parts: 6)
    reused = Enum.join([machine, boot, space, live_pid(), "0123456789ab", uuid], "-")
    names = [leave(git, reused), leave(git, reused, ".lock"), leave_objects(git, reused)]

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

  # A folder's own time says when a name in it last changed, not what was written in it.
  test "an object folder of an older version or an earlier boot goes by the newest thing in it",
       %{git: git} do
    objects = Path.join(git, "objects")
    [machine, _boot, space, pid, start, uuid] = String.split(IndexFiles.id(), "-", parts: 6)

    names =
      Enum.sort([
        leave_objects(git, "i:#{uuid}"),
        leave_objects(git, uuid),
        leave_objects(git, Enum.join([machine, "0123456789ab", space, pid, start, uuid], "-"))
      ])

    packs = for name <- names, do: Path.join([objects, name, "pack/tmp_pack_1"])

    start_supervised!(IndexFiles)
    assert swept(git) == []
    assert left(objects) == names

    # Only the pack in each is young now.
    stop_supervised!(IndexFiles)
    for pack <- packs, do: File.touch!(pack, System.os_time(:second) + 3600)
    start_supervised!({IndexFiles, stale_s: 0})
    assert swept(git) == []
    assert left(objects) == names

    stop_supervised!(IndexFiles)
    for pack <- packs, do: File.touch!(pack)
    start_supervised!({IndexFiles, stale_s: 0})
    assert swept(git) == names
    assert left(objects) == []
  end

  # A system can hide the processes of other users, whose MCs then look gone.
  test "what another user's MC left goes only once it is old", %{git: git} do
    id = gone_id()
    names = Enum.sort([leave(git, id), leave_objects(git, id)])
    other = File.stat!(git).uid + 1

    start_supervised!({IndexFiles, uid: other})
    assert swept(git) == []

    stop_supervised!(IndexFiles)
    start_supervised!({IndexFiles, uid: other, stale_s: 0})
    assert swept(git) == names
  end

  test "only regular files with our names are removed, and no link is followed",
       %{git: git, tmp_dir: tmp} do
    gone = gone_id()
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

  test "only object folders with our names go: no link is followed, no object store touched",
       %{dir: dir, git: git, tmp_dir: tmp} do
    objects = Path.join(git, "objects")
    gone = gone_id()
    folder = "hal-c2-checkpoint-objects-#{gone}"

    # A store the repository borrows from, with a folder of its own that looks like ours.
    store = Path.join(tmp, "store")
    git!(tmp, ["clone", "-q", "--bare", dir, store])
    leave_objects(store, gone)
    File.write!(Path.join(objects, "info/alternates"), Path.join(store, "objects") <> "\n")

    # What the removed folder names or links to stays.
    outside = Path.join(tmp, "outside")
    File.mkdir_p!(outside)
    File.write!(Path.join(outside, "kept"), "kept")
    left = leave_objects(git, gone_id())
    File.mkdir!(Path.join([objects, left, "info"]))
    File.write!(Path.join([objects, left, "info/alternates"]), Path.join(store, "objects"))
    File.ln_s!(outside, Path.join([objects, left, "linked"]))
    File.ln_s!(Path.join(outside, "kept"), Path.join([objects, left, "linked-file"]))

    File.ln_s!(outside, Path.join(objects, folder))
    File.write!(Path.join(objects, "hal-c2-checkpoint-objects-#{uuid()}"), "a file")

    for name <- ["#{folder}.lock", "#{folder}.bak", "x#{folder}", "hal-c2-checkpoint-objects-"],
        do: File.mkdir!(Path.join(objects, name))

    File.mkdir!(Path.join(objects, "hal-c2-restore-objects-#{gone}"))
    # In the wrong place: beside the indexes, and further down.
    File.mkdir!(Path.join(git, folder))
    File.mkdir_p!(Path.join([objects, "pack", folder]))
    tree = &(Path.join(&1, "**") |> Path.wildcard(match_dot: true) |> Enum.sort())
    before = tree.(git)
    stored = tree.(store)

    start_supervised!({IndexFiles, stale_s: 0})
    assert swept(git) == [left]
    assert tree.(git) == Enum.reject(before, &String.contains?(&1, left))
    assert tree.(store) == stored
    assert File.read!(Path.join(outside, "kept")) == "kept"
    git!(dir, ~w(fsck --full --strict))
  end

  # The object directory may be a link to one elsewhere. An object directory set in the
  # MC's own environment is not the repository's: the git the MC runs never sees it.
  test "object folders are found where git keeps the repository's objects",
       %{dir: dir, git: git, tmp_dir: tmp} do
    objects = Path.join(git, "objects")
    File.rename!(objects, Path.join(tmp, "objects"))
    File.ln_s!(Path.join(tmp, "objects"), objects)
    gone = gone_id()
    left = leave_objects(git, gone)

    set = Path.join(tmp, "set")
    kept = leave_objects(set, gone)
    before = System.get_env("GIT_OBJECT_DIRECTORY")
    on_exit(fn -> restore_env("GIT_OBJECT_DIRECTORY", before) end)
    System.put_env("GIT_OBJECT_DIRECTORY", Path.join(set, "objects"))

    start_supervised!(IndexFiles)
    assert :ok = Checkpoint.capture(dir, "refs/hal-c2/test/elsewhere")
    assert_receive {:swept, %{removed: [removed]}}, 15_000
    assert Path.basename(removed) == left
    assert left(Path.join(tmp, "objects")) == []
    assert left(Path.join(set, "objects")) == [kept]

    restore_env("GIT_OBJECT_DIRECTORY", before)
    git!(dir, ~w(fsck --full --strict))
  end

  # A restore stages beside its own worktree's index, a capture in the shared directory.
  test "a restore in one worktree sweeps the whole repository", %{dir: dir, git: git} do
    for name <- ~w(one two), do: git!(dir, ~w(worktree add -q --detach ../#{name}))
    gone = gone_id()

    names = [
      leave(git, gone),
      leave(Path.join(git, "worktrees/two"), gone),
      leave_objects(git, gone)
    ]

    start_supervised!(IndexFiles)
    assert :ok = Checkpoint.restore(Path.join(dir, "../one"), "HEAD")
    assert_receive {:swept, %{removed: removed}}, 15_000
    assert Enum.sort(Enum.map(removed, &Path.basename/1)) == Enum.sort(names)

    # The other worktree is of the repository already looked through.
    assert :ok = Checkpoint.capture(Path.join(dir, "../two"), "refs/hal-c2/test/two")
    _ = :sys.get_state(IndexFiles)
    refute_received {:swept, _}
  end

  test "a worktree whose git file ends its line as Windows does is of its repository", %{
    dir: dir,
    git: git
  } do
    git!(dir, ~w(worktree add -q --detach ../crlf))
    File.write!(Path.join(git, "worktrees/crlf/commondir"), "../..\r\n")
    name = leave(git, gone_id())

    start_supervised!(IndexFiles)
    assert :ok = Checkpoint.restore(Path.join(dir, "../crlf"), "HEAD")
    assert_receive {:swept, %{removed: removed}}, 15_000
    assert Enum.map(removed, &Path.basename/1) == [Path.basename(name)]
  end

  test "a sweep that fails, or none running, never fails the capture", %{dir: dir, git: git} do
    assert :ok = Checkpoint.capture(dir, "refs/hal-c2/test/none")

    locked = Path.join(git, "worktrees/locked")
    File.mkdir_p!(locked)
    name = leave(locked, gone_id())
    lock(locked, 0o500)
    server = start_supervised!(IndexFiles)

    assert [warning] =
             warnings(fn ->
               assert :ok = Checkpoint.capture(dir, "refs/hal-c2/test/locked")
               assert_receive {:swept, %{removed: []}}, 15_000
             end)

    assert warning =~ "could not remove #{Path.join(locked, name)}, sweeping left checkpoint"
    assert Process.whereis(IndexFiles) == server
  end

  test "a folder that could not be read is swept by a later capture, and logged once",
       %{dir: dir, git: git} do
    objects = Path.join(git, "objects")
    old = leave_objects(git, uuid())
    gone = leave_objects(git, gone_id())
    # Its age is that of what is in it, which cannot be read.
    pack = Path.join([objects, old, "pack"])
    lock(pack, 0o000)
    start_supervised!({IndexFiles, stale_s: 0})

    assert [warning] =
             warnings(fn ->
               assert :ok = Checkpoint.capture(dir, "refs/hal-c2/test/one")
               assert_receive {:swept, %{removed: [removed]}}, 15_000
               assert Path.basename(removed) == gone

               for ref <- ~w(two three) do
                 assert :ok = Checkpoint.capture(dir, "refs/hal-c2/test/#{ref}")
                 assert_receive {:swept, %{removed: []}}, 15_000
               end
             end)

    assert warning =~ "could not read #{pack}, sweeping left checkpoint files"
    assert left(objects) == [old]

    File.chmod!(pack, 0o700)
    assert :ok = Checkpoint.capture(dir, "refs/hal-c2/test/four")
    assert_receive {:swept, %{removed: [removed]}}, 15_000
    assert Path.basename(removed) == old

    assert :ok = Checkpoint.capture(dir, "refs/hal-c2/test/five")
    _ = :sys.get_state(IndexFiles)
    refute_received {:swept, _}
  end

  # What a removal took from a folder before it failed makes the rest look just used.
  test "an old folder that could be removed only in part goes later, however young it looks",
       %{git: git} do
    objects = Path.join(git, "objects")
    name = leave_objects(git, uuid())
    pack = Path.join([objects, name, "pack"])
    lock(pack, 0o500)
    start_supervised!({IndexFiles, stale_s: 0})

    assert [warning] =
             warnings(fn ->
               assert swept(git) == []
               # From here on everything on this disk is young.
               :sys.replace_state(IndexFiles, &%{&1 | stale_s: 3600})
               assert swept(git) == []
             end)

    assert warning =~ "could not remove #{Path.join(objects, name)}, sweeping left checkpoint"
    young = leave_objects(git, uuid())

    File.chmod!(pack, 0o700)
    assert swept(git) == [name]
    assert left(objects) == [young]

    :ok = IndexFiles.sweep(git, objects)
    _ = :sys.get_state(IndexFiles)
    refute_received {:swept, _}
  end

  # A release upgrade hands the server the state of the version that swept only indexes.
  test "after an upgrade the repositories it was done with are swept again", %{git: git} do
    left = leave_objects(git, gone_id())
    start_supervised!(IndexFiles)
    :ok = :sys.suspend(IndexFiles)
    :sys.replace_state(IndexFiles, fn _ -> %{stale_s: 3600, swept: MapSet.new([git])} end)
    # What a capture asked before the upgrade.
    GenServer.cast(IndexFiles, {:sweep, git})
    :ok = :sys.change_code(IndexFiles, IndexFiles, nil, [])
    :ok = :sys.resume(IndexFiles)
    assert swept(git) == [left]
    # What a capture still in the old code asks.
    assert :ok = IndexFiles.sweep(git)
  end

  # Sweeps `git` and answers the names removed.
  defp swept(git) do
    :ok = IndexFiles.sweep(git, Path.join(git, "objects"))
    assert_receive {:swept, %{removed: removed}}, 15_000
    removed |> Enum.map(&Path.basename/1) |> Enum.sort()
  end

  # Leaves a private index with the id `id` in `git`: its name.
  defp leave(git, id, suffix \\ "") do
    name = "hal-c2-checkpoint-index-#{id}#{suffix}"
    File.write!(Path.join(git, name), "")
    name
  end

  # Leaves an object folder with the id `id` in the objects of `git`, part of a pack and
  # an object in it: its name.
  defp leave_objects(git, id) do
    name = "hal-c2-checkpoint-objects-#{id}"
    dir = Path.join([git, "objects", name])
    for sub <- ~w(pack ab), do: File.mkdir_p!(Path.join(dir, sub))
    File.write!(Path.join(dir, "pack/tmp_pack_1"), "PACK")
    object = Path.join(dir, "ab/#{String.duplicate("c", 38)}")
    File.write!(object, "object")
    # As git leaves them.
    File.chmod!(object, 0o444)
    name
  end

  defp uuid, do: HalC2.Environment.uuid4()

  # Takes `mode` from a directory until the test ends.
  defp lock(dir, mode) do
    File.chmod!(dir, mode)
    on_exit(fn -> if File.dir?(dir), do: File.chmod!(dir, 0o700) end)
  end

  # What the sweeps of `fun` said in the log.
  defp warnings(fun) do
    ExUnit.CaptureLog.capture_log(fun)
    |> String.split("\n")
    |> Enum.filter(&(&1 =~ "sweeping left checkpoint files"))
  end

  defp restore_env(name, nil), do: System.delete_env(name)
  defp restore_env(name, value), do: System.put_env(name, value)

  # The id of a process that runs until the test ends, or `kill/1`.
  defp live_pid do
    port = Port.open({:spawn_executable, System.find_executable("cat")}, [:binary, :exit_status])
    # Once it answers it runs: killed while it still starts, its port exits with `:epipe`
    # and takes the test along.
    Port.command(port, "up\n")
    assert_receive {^port, {:data, "up\n"}}, 15_000
    {:os_pid, pid} = Port.info(port, :os_pid)
    Process.put({:port, "#{pid}"}, port)
    "#{pid}"
  end

  defp kill(pid) do
    port = Process.get({:port, pid})
    {_, 0} = System.cmd("kill", ["-KILL", pid])
    assert_receive {^port, {:exit_status, _}}, 15_000
  end

  # An id whose owner, a process of this MC's user, is gone.
  defp gone_id do
    id = IndexFiles.id(pid = live_pid())
    kill(pid)
    id
  end

  defp gone_pid do
    pid = live_pid()
    kill(pid)
    pid
  end

  # What a git directory holds with a name like ours.
  defp left(git),
    do: git |> File.ls!() |> Enum.filter(&String.starts_with?(&1, "hal-c2-")) |> Enum.sort()

  # The machine's own git settings are not the test's.
  defp git!(dir, args) do
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}]
    {out, 0} = System.cmd("git", args, cd: dir, env: env)
    out
  end
end
