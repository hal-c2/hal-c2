defmodule HalC2.CheckpointLookTimeoutTest do
  # Not async: the limit is the whole node's, and a restore in another test would hit it.
  use ExUnit.Case, async: false

  alias HalC2.Checkpoint

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    git!(dir, ~w(init -q -b main))
    File.write!(Path.join(dir, "a.txt"), "one\n")
    git!(dir, ~w(add a.txt))
    git!(dir, ~w(-c user.name=t -c user.email=t@t commit -q -m init))
    %{dir: dir}
  end

  # Only the folders it went through were timed: a checkpoint of many files with none in the
  # way had no limit.
  describe "a look for repositories past its time" do
    setup do
      Application.put_env(:hal_c2, :checkpoint_look_timeout_ms, 0)
      on_exit(fn -> Application.delete_env(:hal_c2, :checkpoint_look_timeout_ms) end)
    end

    for {title, change} <- [
          {"a file", :none},
          {"nothing", :gone},
          {"a folder", :folder}
        ] do
      @change change
      test "refuses the restore where the checkpoint's file is #{title} now", %{dir: dir} do
        :ok = Checkpoint.capture(dir, "refs/hal-c2/cp")
        if @change != :none, do: File.rm!(Path.join(dir, "a.txt"))
        if @change == :folder, do: write!(dir, "a.txt/b.txt", "b\n")
        write!(dir, "loose.txt", "loose\n")
        before = everything(dir)

        assert {:error, message} = Checkpoint.restore(dir, "refs/hal-c2/cp")
        name = if @change == :folder, do: "a.txt", else: "the workspace"
        assert message =~ "looking for git repositories in #{name} took longer than 0 ms. "
        assert message =~ ~r/try again, or rewind the conversation without restoring files\.\z/i
        assert message =~ "Move a.txt out" == (@change == :folder)
        assert everything(dir) == before
      end
    end

    test "refuses the restore of a checkpoint without files", %{dir: dir} do
      File.rm!(Path.join(dir, "a.txt"))
      :ok = Checkpoint.capture(dir, "refs/hal-c2/cp")
      write!(dir, "loose.txt", "loose\n")

      assert {:error, message} = Checkpoint.restore(dir, "refs/hal-c2/cp")
      assert message =~ "looking for git repositories in the workspace took longer than 0 ms. "
      assert File.exists?(Path.join(dir, "loose.txt"))
    end
  end

  defp everything(dir) do
    for path <- Path.wildcard(Path.join(dir, "**"), match_dot: true),
        name = Path.relative_to(path, dir),
        not String.starts_with?(name, ".git/"),
        {:ok, %{type: type}} = File.lstat(path),
        type != :directory,
        into: %{},
        do: {name, if(type == :symlink, do: File.read_link!(path), else: File.read!(path))}
  end

  defp write!(dir, path, text) do
    full = Path.join(dir, path)
    File.mkdir_p!(Path.dirname(full))
    File.write!(full, text)
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir)
    out
  end
end
