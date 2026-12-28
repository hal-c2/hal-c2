defmodule HalC2.ExecutableTest do
  # Holds the VM's file server, which everything else uses.
  use ExUnit.Case, async: false

  alias HalC2.Executable

  @moduletag :tmp_dir

  setup do
    start_supervised!(Executable)
    :ok
  end

  defp program(dir, name, mode \\ 0o755) do
    File.mkdir_p!(dir)
    path = Path.join(dir, name)
    File.write!(path, "#!/bin/sh\n")
    File.chmod!(path, mode)
    path
  end

  def held(test, stalled, file) do
    if String.starts_with?(file, stalled) do
      send(test, {:looking, self(), file})

      receive do
        :mount_answered -> :ok
      end
    end
  end

  test "finds what System.find_executable/1 finds", %{tmp_dir: dir} do
    [first, second] = for name <- ~w(first second), do: Path.join(dir, name)
    path = Enum.join([Path.join(dir, "gone"), first, second], ":")
    program(first, "tool", 0o644)
    File.mkdir_p!(Path.join(first, "folder"))
    tool = program(second, "tool")
    program(second, "folder")
    inner = program(Path.join(second, "sub"), "inner")

    for name <- ["tool", "folder", "sub/inner", "nothing", tool, Path.join(first, "tool")] do
      expected =
        case :os.find_executable(String.to_charlist(name), String.to_charlist(path)) do
          false -> nil
          found -> to_string(found)
        end

      assert Executable.find(name, path) == expected
    end

    assert Executable.find("tool", path) == tool
    assert Executable.find("sub/inner", path) == inner
    assert Executable.find("sh") == System.find_executable("sh")
  end

  # The file server is one process: a look at a mount that stopped answering through it
  # held every `File` call of the MC.
  test "never looks through the file server" do
    :ok = :sys.suspend(:file_server_2)

    try do
      assert sh = Executable.find("sh")
      assert Executable.regular?(sh)
      assert {"said\n", 0} = Executable.cmd("sh", ["-c", "echo said"])
    after
      :sys.resume(:file_server_2)
    end
  end

  test "a command that is not installed raises as System.cmd/3 does" do
    assert_raise ErlangError, ~r/enoent/, fn -> Executable.cmd("hal-c2-no-such-command", []) end
  end

  test "lookups behind a stalled directory hold one look between them", %{tmp_dir: dir} do
    stalled = Path.join(dir, "mount")
    tool = program(Path.join(dir, "bin"), "tool")
    path = stalled <> ":" <> Path.dirname(tool)
    HalC2.Test.Env.put_app(:executable_hook, {__MODULE__, :held, [self(), stalled]})

    lookups = for _ <- 1..3, do: Task.async(fn -> Executable.find("tool", path) end)
    assert_receive {:looking, looker, _}
    refute_received {:looking, _, _}
    assert File.exists?(tool)

    send(looker, :mount_answered)

    for _ <- 1..2,
        do:
          (
            assert_receive {:looking, ^looker, _}
            send(looker, :mount_answered)
          )

    assert Task.await_many(lookups) == [tool, tool, tool]
  end

  test "every lookup of the MC goes through it" do
    for file <- Path.wildcard("lib/hal_c2/**/*.ex"),
        file not in ["lib/hal_c2/executable.ex", "lib/hal_c2/plugins/compile_check.ex"] do
      code = File.read!(file)
      refute code =~ ~r/(System|:os)\.find_executable/, "#{file} looks a command up itself"
      # `System.cmd/3` looks up a command named without its folder.
      refute code =~ ~r/(?<!`)System\.cmd\("[^\/]/, "#{file} leaves a lookup to System.cmd"
    end
  end
end
