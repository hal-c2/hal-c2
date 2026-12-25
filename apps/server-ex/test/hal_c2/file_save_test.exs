defmodule HalC2.FileSaveTest do
  use ExUnit.Case, async: false

  import HalC2.Test.Env
  import HalC2.Test.Shell

  alias HalC2.{Checkpoint, FileSave}

  @moduletag :tmp_dir

  @old "the old text, all of it\n"
  # What is written before the text, to a file of its own, when the text is not in place.
  @ignore "*\n"
  # Longer and shorter than the old text, and as long.
  @texts [String.duplicate("new ", 20), "new\n", String.duplicate("n", byte_size(@old)), ""]

  setup %{tmp_dir: tmp} do
    home = Path.join(tmp, "home")
    dir = Path.join(tmp, "project")
    File.mkdir_p!(home)
    File.mkdir_p!(dir)
    put_app(:home, home)
    put_app(:file_save_notes, true)
    path = Path.join(dir, "notes.txt")
    File.write!(path, @old)

    # What a save killed at its `.gitignore` leaves cannot be listed, and so not removed
    # with the rest of `tmp`.
    on_exit(fn ->
      for left <- Path.wildcard(Path.join(dir, ".hal-c2-save.*"), match_dot: true),
          do: File.chmod!(left, 0o700)
    end)

    %{dir: dir, path: path, home: home, notes: Path.join(home, "saves")}
  end

  # What a save can find the file to be. The first is renamed over, the others are written
  # in place.
  @kinds [:plain, :linked, :closed_folder, :windows, :held]
  @in_place @kinds -- [:plain]

  defp made(:plain, _path), do: :ok
  defp made(:linked, path), do: File.ln!(path, path <> ".other")
  defp made(:windows, _path), do: put_app(:os_type, {:win32, :nt})
  defp made(:held, _path), do: put_app(:file_rename, fn _, _ -> {:error, :ebusy} end)

  defp made(:closed_folder, path) do
    dir = Path.dirname(path)
    File.chmod!(dir, 0o555)
    on_exit(fn -> File.chmod!(dir, 0o755) end)
  end

  # The disk is full from the `nth` write on, half way through it, for `count` writes.
  defp full_from(nth, count \\ 1, reason \\ :enospc) do
    writes = :counters.new(1, [])

    put_app(:file_write, fn file, text ->
      :counters.add(writes, 1, 1)

      if :counters.get(writes, 1) in nth..(nth + count - 1)//1 do
        :ok = :file.write(file, binary_part(text, 0, div(byte_size(text), 2)))
        {:error, reason}
      else
        :file.write(file, text)
      end
    end)

    writes
  end

  defp inode(path), do: File.stat!(path).inode
  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o7777)

  for kind <- @kinds do
    test "a save that works leaves the new text and nothing beside it (#{kind})",
         %{dir: dir, path: path, notes: notes} do
      made(unquote(kind), path)
      beside = File.ls!(dir)
      before = inode(path)

      for text <- @texts do
        assert :ok = FileSave.write(path, text)
        assert File.read!(path) == text
        assert File.ls!(dir) == beside
        assert File.ls(notes) in [{:ok, []}, {:error, :enoent}]
      end

      assert inode(path) == before == unquote(kind in @in_place)
    end

    test "a save the disk fills up in leaves the old text (#{kind})", %{dir: dir, path: path} do
      made(unquote(kind), path)
      beside = File.ls!(dir)

      for text <- @texts, text != "", nth <- 1..3 do
        writes = full_from(nth)

        case FileSave.write(path, text) do
          :ok ->
            # It never wrote that often.
            assert :counters.get(writes, 1) < nth
            assert File.read!(path) == text
            File.write!(path, @old)

          {:error, :enospc} ->
            assert File.read!(path) == @old
        end

        assert File.ls!(dir) == beside
      end
    end
  end

  test "the second write of a save in place is one that fails too", %{path: path} do
    made(:linked, path)
    writes = full_from(2)
    assert {:error, :enospc} = FileSave.write(path, hd(@texts))
    # The end, half the start, and the start put back.
    assert :counters.get(writes, 1) == 3
    assert File.read!(path) == @old
  end

  test "a save that could not put the old text back says so", %{path: path} do
    made(:linked, path)
    full_from(2, 9, :eio)
    assert {:error, reason} = FileSave.write(path, hd(@texts))

    assert FileSave.format_error(reason) =~
             "I/O error, and its old text could not all be put back"

    assert FileSave.format_error(:enospc) == "no space left on device"
  end

  test "a new file is made whole or not at all", %{dir: dir} do
    path = Path.join(dir, "new.txt")

    for nth <- 1..2 do
      full_from(nth)
      assert {:error, :enospc} = FileSave.write(path, "new\n")
      assert File.ls!(dir) == ["notes.txt"]
    end

    full_from(3)
    assert :ok = FileSave.write(path, "new\n")
    File.write!(Path.join(dir, "plain.txt"), "")
    assert File.read!(path) == "new\n"
    assert mode(path) == mode(Path.join(dir, "plain.txt"))
    assert Enum.sort(File.ls!(dir)) == ["new.txt", "notes.txt", "plain.txt"]
  end

  test "a new file in a folder that cannot be written in is refused", %{dir: dir, path: path} do
    made(:closed_folder, path)
    assert {:error, :eacces} = FileSave.write(Path.join(dir, "new.txt"), "new\n")
    assert {:error, :enoent} = FileSave.write(Path.join(dir, "none/new.txt"), "new\n")
    assert {:error, :eisdir} = FileSave.write(dir, "new\n")
    assert File.ls!(dir) == ["notes.txt"]
  end

  test "a read-only file is not written, though it could be renamed over", %{path: path} do
    File.chmod!(path, 0o444)
    assert {:error, :eacces} = FileSave.write(path, "new\n")
    assert File.read!(path) == @old
  end

  test "a link is refused, not replaced", %{dir: dir, path: path} do
    link = Path.join(dir, "link")
    File.ln_s!(path, link)
    assert {:error, :eloop} = FileSave.write(link, "new\n")
    assert File.read!(path) == @old
  end

  test "a file with nothing allowed beside it is written in place", %{path: path, dir: dir} do
    before = inode(path)
    parent = self()

    refuse = fn beside ->
      send(parent, {:asked, beside})
      false
    end

    assert :ok = FileSave.write(path, "new\n", refuse)
    assert {File.read!(path), inode(path)} == {"new\n", before}
    assert_received {:asked, beside}
    assert Path.dirname(beside) == dir
    assert {:error, :eacces} = FileSave.write(Path.join(dir, "new.txt"), "new\n", refuse)
  end

  for mode <- [0o600, 0o640, 0o755] do
    test "the text is never open to more people than the file, of mode #{inspect(mode, base: :octal)}",
         %{dir: dir, path: path} do
      File.chmod!(path, unquote(mode))
      before = inode(path)
      parent = self()

      put_app(:file_write, fn file, text ->
        [name] = File.ls!(dir) -- ["notes.txt"]
        beside = Path.join(dir, name)

        if text != @ignore,
          do: send(parent, {:beside, mode(beside), mode(Path.join(beside, "text"))})

        :file.write(file, text)
      end)

      assert :ok = FileSave.write(path, "new\n")
      assert_received {:beside, 0o700, unquote(mode)}
      assert mode(path) == unquote(mode)
      refute inode(path) == before
    end
  end

  if :os.type() == {:unix, :linux} do
    # Python sets and reads them, an access list being an attribute too: `setfattr` and
    # `setfacl` are on few machines. CI has it, and fails without it.
    @no_python if !System.find_executable("python3") and !System.get_env("CI"),
                 do: "needs python3 to set extended attributes",
                 else: false

    # User 65534 may read, and may read and write.
    @readable_by <<2::little-16, 4::little-16, 65_534::little-32>>
    @writable_by <<2::little-16, 6::little-16, 65_534::little-32>>

    @tag skip: @no_python
    test "extended attributes and an access list are carried", %{path: path} do
      set!(path, "user.note", "mine")
      set!(path, "system.posix_acl_access", access_list(6, @readable_by, 4))
      before = {inode(path), listed(path)}

      assert :ok = FileSave.write(path, "new\n")
      assert File.read!(path) == "new\n"
      assert listed(path) == elem(before, 1)
      assert %{"user.note" => "mine"} = listed(path)
      assert access(path) =~ @readable_by
      refute inode(path) == elem(before, 0)
    end

    @tag skip: @no_python
    test "an access list the folder gives new files is not given to one without it",
         %{dir: dir, path: path} do
      set!(dir, "system.posix_acl_default", access_list(7, @writable_by, 5))
      before = {inode(path), listed(path)}

      assert :ok = FileSave.write(path, "new\n")
      assert File.read!(path) == "new\n"
      assert {inode(path), listed(path)} == before

      # A new file has it, as one made there by anything else does.
      File.write!(Path.join(dir, "plain.txt"), "")
      assert access(Path.join(dir, "plain.txt")) =~ @writable_by

      for {os, in_folder?} <- [{:os.type(), true}, {{:unix, :darwin}, false}] do
        put_app(:os_type, os)
        assert %{in_folder?: ^in_folder?, path: made} = new_file_in(dir)
        assert listed(made) == listed(Path.join(dir, "plain.txt"))
        File.rm!(made)
      end

      # Without one, a new file waits in a folder there too.
      python!("os.removexattr(sys.argv[1], 'system.posix_acl_default')", [dir])
      assert %{in_folder?: true} = new_file_in(dir)
    end

    # As Linux keeps one (`linux/posix_acl_xattr.h`): the owner may `owner`, the group and
    # everyone else `others`, and nobody named more than reading, writing and entering.
    defp access_list(owner, named, others) do
      entry = fn tag, may -> <<tag::little-16, may::little-16, 0xFFFFFFFF::little-32>> end

      <<2::little-32>> <>
        entry.(1, owner) <>
        named <>
        entry.(4, others) <>
        entry.(16, 7) <>
        entry.(32, others)
    end

    defp set!(path, name, value) do
      python!(
        "os.setxattr(sys.argv[1], sys.argv[2], bytes.fromhex(sys.argv[3]))",
        [path, name, Base.encode16(value)]
      )
    end

    defp access(path), do: Map.fetch!(listed(path), "system.posix_acl_access")

    # The mode, and every attribute but those the system gives a file by itself.
    defp listed(path) do
      said =
        python!(
          "[print(n, os.getxattr(sys.argv[1], n).hex()) for n in os.listxattr(sys.argv[1])]",
          [path]
        )

      for line <- String.split(said, "\n", trim: true),
          [name, value] = String.split(line, " "),
          String.starts_with?(name, ["user.", "system.posix_acl_"]),
          into: %{mode: mode(path)},
          do: {name, Base.decode16!(value, case: :lower)}
    end

    defp python!(code, args) do
      {said, 0} = System.cmd("python3", ["-c", "import os, sys; " <> code | args])
      said
    end
  end

  test "a file whose attributes cannot be carried is written in place", %{dir: dir, path: path} do
    bin = Path.join(dir, "../bin")
    File.mkdir_p!(bin)
    File.write!(Path.join(bin, "cp"), "#!/bin/sh\nexit 1\n")
    File.chmod!(Path.join(bin, "cp"), 0o755)
    put_system("PATH", Path.expand(bin) <> ":" <> System.get_env("PATH"))
    before = inode(path)

    assert :ok = FileSave.write(path, "new\n")
    assert {File.read!(path), inode(path)} == {"new\n", before}
    assert File.ls!(dir) == ["notes.txt"]
  end

  describe "git, while a file is saved," do
    setup %{dir: dir} do
      git!(dir, ~w(init -q))
      git!(dir, ~w(add -A))
      git!(dir, ~w(-c user.name=t -c user.email=t@t commit -q -m init))
      :ok
    end

    defp git!(dir, args, env \\ []) do
      env = [{"GIT_CONFIG_GLOBAL", "/dev/null"} | env]
      {out, 0} = System.cmd("git", args, cd: dir, env: env, stderr_to_stdout: true)
      out
    end

    # What `git add -A`, as an agent would run it, and a checkpoint have in them.
    defp taken(dir) do
      id = System.unique_integer([:positive])
      index = [{"GIT_INDEX_FILE", Path.join(dir, ".git/index-#{id}")}]
      git!(dir, ~w(add -A), index)
      assert :ok = Checkpoint.capture(dir, "refs/hal-c2-test/#{id}")
      checkpoint = git!(dir, ~w(ls-tree -r --name-only refs/hal-c2-test/#{id}))
      {String.split(git!(dir, ["ls-files"], index)), String.split(checkpoint)}
    end

    # The save of `path` with what git takes in before and half way through each write.
    defp taken_in_save(path) do
      parent = self()

      put_app(:file_write, fn file, text ->
        half = div(byte_size(text), 2)
        before = taken(Path.dirname(path))
        :ok = :file.write(file, binary_part(text, 0, half))
        send(parent, {:taken, before, taken(Path.dirname(path))})
        :file.write(file, binary_part(text, half, byte_size(text) - half))
      end)

      assert :ok = FileSave.write(path, "new text\n")
      assert File.read!(path) == "new text\n"
      seen()
    end

    defp seen do
      receive do
        {:taken, before, half} -> [before, half | seen()]
      after
        0 -> []
      end
    end

    @only_the_users {["notes.txt"], ["notes.txt"]}

    test "takes in nothing of the save of a file that is there", %{dir: dir, path: path} do
      # Not even in a repository that ignores nothing.
      File.write!(Path.join(dir, ".git/info/exclude"), "!*\n")
      assert Enum.uniq(taken_in_save(path)) == [@only_the_users]
      assert File.ls!(dir) -- [".git"] == ["notes.txt"]
    end

    test "takes in nothing of the save of a new file", %{dir: dir} do
      assert Enum.uniq(taken_in_save(Path.join(dir, "new.txt"))) == [@only_the_users]
      assert Enum.sort(File.ls!(dir) -- [".git"]) == ["new.txt", "notes.txt"]
    end

    test "takes in nothing a killed save left", %{dir: dir, path: path} do
      for file <- [path, Path.join(dir, "new.txt")], at <- [:text, :ignore] do
        stuck(file, at).()
        assert length(File.ls!(dir)) == 3
        assert taken(dir) == @only_the_users
        assert :ok = FileSave.sweep()
        assert File.ls!(dir) -- [".git"] == ["notes.txt"]
      end
    end

    # The one it does see: `HalC2.FileSave` says why.
    test "sees a new file on Windows", %{dir: dir} do
      put_app(:os_type, {:win32, :nt})
      seen = taken_in_save(Path.join(dir, "new.txt"))

      assert [{[".hal-c2-save." <> _, "notes.txt"], [".hal-c2-save." <> _, "notes.txt"]}] =
               Enum.uniq(seen)

      assert Enum.sort(File.ls!(dir) -- [".git"]) == ["new.txt", "notes.txt"]
    end
  end

  test "a save in a folder with no repository leaves nothing but the file" do
    dir = Path.join(System.tmp_dir!(), "file-save-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    assert {_, 128} = System.cmd("git", ["rev-parse"], cd: dir, stderr_to_stdout: true)

    for text <- @texts do
      assert :ok = FileSave.write(Path.join(dir, "new.txt"), text)
      assert {File.read!(Path.join(dir, "new.txt")), File.ls!(dir)} == {text, ["new.txt"]}
    end
  end

  # Whether the text of a new file waits in a folder, and what the file is once saved.
  defp new_file_in(dir) do
    parent = self()

    put_app(:file_write, fn file, text ->
      [name] = for ".hal-c2-save." <> _ = name <- File.ls!(dir), do: name
      send(parent, {:in_folder, File.dir?(Path.join(dir, name))})
      :file.write(file, text)
    end)

    path = Path.join(dir, "new.txt")
    assert :ok = FileSave.write(path, "new\n")
    assert_received {:in_folder, first?}
    # The last write is the text's.
    in_folder? = last_in_folder(first?)
    %{in_folder?: in_folder?, path: path}
  end

  defp last_in_folder(last?) do
    receive do
      {:in_folder, next?} -> last_in_folder(next?)
    after
      0 -> last?
    end
  end

  test "a new file in a setgid folder gets the folder's group", %{dir: dir} do
    {groups, 0} = System.cmd("id", ["-G"])
    groups = groups |> String.split() |> Enum.map(&String.to_integer/1)
    # A user of one group has only that one to give the folder.
    group = List.last(groups)
    File.chgrp!(dir, group)
    File.chmod!(dir, 0o2775)

    assert %{in_folder?: true, path: path} = new_file_in(dir)
    File.write!(Path.join(dir, "plain.txt"), "")
    assert %{gid: ^group} = File.stat!(path)
    assert {File.stat!(path).gid, mode(path)} == plain(dir)
  end

  defp plain(dir) do
    path = Path.join(dir, "plain.txt")
    {File.stat!(path).gid, mode(path)}
  end

  describe "on Windows, a program holding the new file" do
    setup do
      put_app(:os_type, {:win32, :nt})
      put_app(:hold_wait_ms, 0)
    end

    defp hold(count) do
      holds = :counters.new(1, [])

      put_app(:file_rename, fn from, to ->
        :counters.add(holds, 1, 1)
        if :counters.get(holds, 1) <= count, do: {:error, :eacces}, else: File.rename(from, to)
      end)
    end

    test "is waited out", %{dir: dir} do
      hold(20)
      assert :ok = FileSave.write(Path.join(dir, "new.txt"), "new\n")
      assert File.read!(Path.join(dir, "new.txt")) == "new\n"
    end

    test "for a bounded time, and nothing is left", %{dir: dir} do
      hold(21)
      assert {:error, :eacces} = FileSave.write(Path.join(dir, "new.txt"), "new\n")
      assert File.ls!(dir) == ["notes.txt"]
    end
  end

  test "saves of one file wait for each other", %{path: path} do
    made(:linked, path)
    parent = self()

    put_app(:file_write, fn file, text ->
      unless Process.put(:held, true) do
        send(parent, {:writing, self()})
        receive do: (:go -> :ok)
      end

      :file.write(file, text)
    end)

    first = Task.async(fn -> FileSave.write(path, "1\n") end)
    assert_receive {:writing, pid} when pid == first.pid
    second = Task.async(fn -> FileSave.write(path, "two\n") end)
    refute_receive {:writing, _}, 100
    send(first.pid, :go)
    assert :ok = Task.await(first)
    assert_receive {:writing, pid} when pid == second.pid, 5_000
    send(second.pid, :go)
    assert :ok = Task.await(second)
    assert File.read!(path) == "two\n"
  end

  describe "sweep/0" do
    # A save stuck half way through its text, or what it writes before, in a process of
    # its own.
    defp stuck(path, at \\ :text) do
      parent = self()

      put_app(:file_write, fn file, text ->
        :ok = :file.write(file, binary_part(text, 0, div(byte_size(text), 2)))

        if text == @ignore == (at == :ignore) do
          send(parent, {:half, self()})
          Process.sleep(60_000)
        end

        :file.write(file, binary_part(text, div(byte_size(text), 2), ceil(byte_size(text) / 2)))
      end)

      {pid, ref} = spawn_monitor(fn -> FileSave.write(path, "new text\n") end)
      assert_receive {:half, ^pid}, 5_000

      fn ->
        Process.exit(pid, :kill)
        assert_receive {:DOWN, ^ref, _, _, :killed}
      end
    end

    test "removes what a killed save left, and nothing of a running one",
         %{dir: dir, path: path, notes: notes} do
      for {file, text} <- [{path, @old}, {Path.join(dir, "new.txt"), nil}],
          at <- [:text, :ignore] do
        # A name like it that no note names, as a repository could hold.
        theirs = Path.join(dir, ".hal-c2-save.0123456789abcdef")
        File.write!(theirs, "theirs")
        kill = stuck(file, at)
        assert length(File.ls!(dir)) == 3

        assert :ok = FileSave.sweep()
        assert length(File.ls!(dir)) == 3

        kill.()
        assert length(File.ls!(dir)) == 3
        assert :ok = FileSave.sweep()
        assert Enum.sort(File.ls!(dir)) == [".hal-c2-save.0123456789abcdef", "notes.txt"]
        assert File.read!(theirs) == "theirs"
        assert File.ls!(notes) == []
        if text, do: assert(File.read!(file) == text)
      end
    end

    test "leaves a folder it finds something else in, and a file no note is named after",
         %{dir: dir, path: path, notes: notes} do
      stuck(path).()
      [name] = File.ls!(dir) -- ["notes.txt"]
      File.write!(Path.join([dir, name, "theirs"]), "theirs")
      # One naming another file than its own, and one cut off itself.
      [note] = File.ls!(notes)
      os_pid = note |> String.split("-") |> hd()
      File.write!(Path.join(notes, "#{os_pid}-0.9999.9-aaaaaaaaaaaaaaaa"), path)
      File.write!(Path.join(notes, "#{os_pid}-0.9999.9-bbbbbbbbbbbbbbbb"), "")
      File.write!(Path.join(notes, "not a note"), path)

      assert :ok = FileSave.sweep()
      assert File.read!(path) == @old
      assert File.ls!(Path.join(dir, name)) == ["theirs"]
      assert File.read!(Path.join([dir, name, "theirs"])) == "theirs"
      assert Enum.sort(File.ls!(notes)) == Enum.sort([note, "not a note"])

      File.rm!(Path.join([dir, name, "theirs"]))
      assert :ok = FileSave.sweep()
      assert File.ls!(dir) == ["notes.txt"]
    end
  end

  describe "in an MC of its own" do
    # Runs `code` with `path` bound in another Erlang VM on this home, under `limits`.
    defp child(path, home, limits, code) do
      script = """
      Logger.configure(level: :error)
      Application.put_env(:hal_c2, :home, #{inspect(home)})
      {:ok, _} = Application.ensure_all_started(:exile)
      path = #{inspect(path)}
      #{code}
      """

      libs = Path.join(Mix.Project.build_path(), "lib")
      elixir = System.find_executable("elixir")

      System.cmd("bash", ["-c", "#{limits}; exec #{sh(elixir)} -e #{sh(script)}"],
        env: [{"ERL_LIBS", libs}],
        stderr_to_stdout: true
      )
    end

    # A write the system itself cuts short: no file may pass 4 KiB.
    @limit "trap '' XFSZ; ulimit -f 4"

    test "a save past the size a file may have leaves the old text",
         %{dir: dir, path: path, home: home} do
      save = ~S|IO.inspect(HalC2.FileSave.write(path, String.duplicate("n", 20_000)))|
      assert {"{:error, :efbig}\n", 0} = child(path, home, @limit, save)
      assert File.read!(path) == @old

      # Not even the `.gitignore` can be written.
      nothing = "trap '' XFSZ; ulimit -f 0"
      assert {"{:error, :efbig}\n", 0} = child(path, home, nothing, save)
      assert {"{:error, :efbig}\n", 0} = child(Path.join(dir, "new.txt"), home, nothing, save)
      assert File.read!(path) == @old
      assert File.ls!(dir) == ["notes.txt"]

      File.ln!(path, path <> ".other")
      assert {"{:error, :efbig}\n", 0} = child(path, home, @limit, save)
      assert File.read!(path) == @old
      assert {"{:error, :efbig}\n", 0} = child(Path.join(dir, "new.txt"), home, @limit, save)
      assert Enum.sort(File.ls!(dir)) == ["notes.txt", "notes.txt.other"]
    end

    test "killed half way through a save, it leaves the old text and what the next one sweeps",
         %{dir: dir, path: path, home: home, notes: notes} do
      die = """
      Application.put_env(:hal_c2, :file_write, fn file, text ->
        :ok = :file.write(file, binary_part(text, 0, 2))

        if text == "*\\n" do
          :ok
        else
          System.cmd("kill", ["-9", System.pid()])
          Process.sleep(60_000)
        end
      end)
      HalC2.FileSave.write(path, "new text\\n")
      """

      assert {_, 137} = child(path, home, ":", die)
      assert File.read!(path) == @old
      assert [_leftover] = File.ls!(dir) -- ["notes.txt"]
      assert [_note] = File.ls!(notes)

      assert :ok = FileSave.sweep()
      assert File.ls!(dir) == ["notes.txt"]
      assert File.ls!(notes) == []
    end
  end
end
