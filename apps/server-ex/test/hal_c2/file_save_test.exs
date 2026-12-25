defmodule HalC2.FileSaveTest do
  use ExUnit.Case, async: false

  import HalC2.Test.Env
  import HalC2.Test.Shell

  alias HalC2.FileSave

  @moduletag :tmp_dir

  @old "the old text, all of it\n"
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

      for text <- @texts, text != "", nth <- 1..2 do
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
    full_from(1)
    assert {:error, :enospc} = FileSave.write(path, "new\n")
    assert File.ls!(dir) == ["notes.txt"]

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
        send(parent, {:beside, mode(beside), mode(Path.join(beside, "text"))})
        :file.write(file, text)
      end)

      assert :ok = FileSave.write(path, "new\n")
      assert_received {:beside, 0o700, unquote(mode)}
      assert mode(path) == unquote(mode)
      refute inode(path) == before
    end
  end

  if :os.type() == {:unix, :linux} do
    test "extended attributes and an access list are carried", %{path: path} do
      set!("setfattr", ["-n", "user.note", "-v", "mine", path])
      set!("setfacl", ["-m", "u:65534:r", path])
      before = {inode(path), listed(path)}

      assert :ok = FileSave.write(path, "new\n")
      assert File.read!(path) == "new\n"
      assert listed(path) == elem(before, 1)
      assert listed(path) =~ ~s(user.note="mine")
      assert listed(path) =~ "65534"
      refute inode(path) == elem(before, 0)
    end

    test "an access list the folder gives new files is not given to one without it",
         %{dir: dir, path: path} do
      set!("setfacl", ["-d", "-m", "u:65534:rw", dir])
      before = {inode(path), listed(path)}

      assert :ok = FileSave.write(path, "new\n")
      assert File.read!(path) == "new\n"
      assert {inode(path), listed(path)} == before

      # A new file has it, as one made there by anything else does.
      assert :ok = FileSave.write(Path.join(dir, "new.txt"), "new\n")
      assert listed(Path.join(dir, "new.txt")) =~ "65534"
    end

    defp set!(program, args), do: assert({_, 0} = System.cmd(program, args))

    defp listed(path) do
      {attributes, 0} = System.cmd("getfattr", ["-d", "--absolute-names", path])
      {access, 0} = System.cmd("getfacl", ["-cnp", path])
      attributes <> access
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
    # A save stuck half way through its text, in a process of its own.
    defp stuck(path) do
      parent = self()

      put_app(:file_write, fn file, text ->
        :ok = :file.write(file, binary_part(text, 0, div(byte_size(text), 2)))
        send(parent, {:half, self()})
        Process.sleep(:infinity)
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
      for {file, text} <- [{path, @old}, {Path.join(dir, "new.txt"), nil}] do
        # A name like it that no note names, as a repository could hold.
        theirs = Path.join(dir, ".hal-c2-save.0123456789abcdef")
        File.write!(theirs, "theirs")
        kill = stuck(file)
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
        System.cmd("kill", ["-9", System.pid()])
        Process.sleep(:infinity)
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
