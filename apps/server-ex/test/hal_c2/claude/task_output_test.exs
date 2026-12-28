defmodule HalC2.Claude.TaskOutputTest do
  use ExUnit.Case, async: false

  alias HalC2.Claude.TaskOutput
  alias HalC2.Orchestration.CommandTail
  alias HalC2.StreamState
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @linux {:unix, :linux}

  describe "root/3" do
    setup do
      for name <- ~w(CLAUDE_CODE_TMPDIR TMPDIR TMP TEMP), do: World.put_os_env(name, nil)
      {:ok, claude: "claude-#{File.stat!("/proc/self").uid}"}
    end

    test "is Claude Code's own temp folder first, then the system's", %{claude: claude} do
      assert TaskOutput.root([], "/work", @linux) == "/tmp/#{claude}"

      env = [{"TEMP", "/c"}, {"TMP", "/b"}, {"TMPDIR", "/a"}]
      assert TaskOutput.root(Enum.take(env, 1), "/work", @linux) == "/c/#{claude}"
      assert TaskOutput.root(Enum.take(env, 2), "/work", @linux) == "/b/#{claude}"
      assert TaskOutput.root(env, "/work", @linux) == "/a/#{claude}"

      env = [{"CLAUDE_CODE_TMPDIR", " /own "} | env]
      assert TaskOutput.root(env, "/work", @linux) == "/own/#{claude}"
    end

    test "takes the launch's variables over the MC's, an unset one too", %{claude: claude} do
      World.put_os_env("TMPDIR", "/mc")
      assert TaskOutput.root(nil, "/work", @linux) == "/mc/#{claude}"
      assert TaskOutput.root(%{"TMPDIR" => "/launch"}, "/work", @linux) == "/launch/#{claude}"
      assert TaskOutput.root([{"TMPDIR", nil}], "/work", @linux) == "/tmp/#{claude}"

      assert TaskOutput.root([{"TMPDIR", "scratch"}], "/work", @linux) ==
               "/work/scratch/#{claude}"
    end

    test "on macOS falls back to /tmp, and is nothing on Windows", %{claude: claude} do
      env = [{"TMPDIR", "/var/folders/x"}]
      assert TaskOutput.root(env, "/work", {:unix, :darwin}) == "/tmp/#{claude}"

      assert TaskOutput.root([{"CLAUDE_CODE_TMPDIR", "/own"}], "/work", {:unix, :darwin}) ==
               "/own/#{claude}"

      assert TaskOutput.root(env, "/work", {:win32, :nt}) == nil
    end
  end

  describe "a command's output" do
    setup %{tmp_dir: dir} do
      start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
      start_supervised!(HalC2.Streams)
      start_supervised!(CommandTail)
      # Reads come when the test asks for one.
      World.put_app_env(:claude_output_poll_ms, 3_600_000)
      root = Path.join(dir, "claude-#{File.stat!(dir).uid}")
      tasks = Path.join([root, "-work-shop", "session-1", "tasks"])
      File.mkdir_p!(tasks)
      put_item("running")
      {:ok, root: root, tasks: tasks, output: Path.join(tasks, "task-1.output")}
    end

    test "is the file's, and its last words are read as it stops", %{root: root, output: file} do
      File.write!(file, "one\n")
      {:ok, pid} = start(root)
      look(pid)
      assert {"one\n", 4} = shown()

      File.write!(file, "two\n", [:append])
      assert :ok = TaskOutput.stop(pid)
      assert {"one\ntwo\n", 8} = shown()
      refute Process.alive?(pid)
      assert :ok = TaskOutput.stop(pid)
    end

    test "is not touched once the command ended", %{root: root, output: file} do
      File.write!(file, "one\n")
      {:ok, pid} = start(root)
      look(pid)
      ref = Process.monitor(pid)
      put_item("completed")
      CommandTail.delete("t1", "i1")
      File.write!(file, "two\n", [:append])
      send(pid, :read)
      assert_receive {:DOWN, ^ref, :process, _, :normal}
      assert {nil, 4} = shown()
    end

    test "is looked for until the file is there, and then given up", %{root: root, output: file} do
      {:ok, pid} = start(root)
      look(pid)
      assert {nil, nil} = shown()
      File.write!(file, "late\n")
      look(pid)
      assert {"late\n", 5} = shown()
      TaskOutput.stop(pid)

      File.rm!(file)
      {:ok, pid} = start(root)
      ref = Process.monitor(pid)
      for _ <- 1..60, do: send(pid, :read)
      assert_receive {:DOWN, ^ref, :process, _, :normal}
    end

    test "goes with the runtime that follows it", %{root: root} do
      test = self()
      {:ok, owner} = Task.start(fn -> send(test, start(root)) && Process.sleep(:infinity) end)
      assert_receive {:ok, pid}
      ref = Process.monitor(pid)
      Process.exit(owner, :kill)
      assert_receive {:DOWN, ^ref, :process, _, :normal}
    end

    # In a temp folder others share, any of them could make these.
    test "is not read through a link, or from a folder that is not the user's",
         %{root: root, tasks: tasks, output: file, tmp_dir: dir} do
      secret = Path.join(dir, "secret")
      File.write!(secret, "secret\n")
      File.ln_s!(secret, file)
      {:ok, pid} = start(root)
      look(pid)
      TaskOutput.stop(pid)

      File.rm!(file)
      File.write!(Path.join(tasks, "task-1.output"), "theirs\n")
      other = Path.join(dir, "claude-#{File.stat!(dir).uid + 1}")
      File.rename!(root, other)
      {:ok, pid} = start(other)
      look(pid)
      TaskOutput.stop(pid)

      File.ln_s!(other, root)
      {:ok, pid} = start(root)
      look(pid)
      TaskOutput.stop(pid)
      assert {nil, nil} = shown()
    end

    test "is not followed for an id that is no file name", %{root: root} do
      for {session, task} <- [{"../up", "task-1"}, {"session-1", "a/b"}, {nil, "task-1"}],
          do: assert(:error = TaskOutput.start(root, session, task, {"t1", "i1"}))

      assert :error = TaskOutput.start(nil, "session-1", "task-1", {"t1", "i1"})
    end
  end

  defp start(root), do: TaskOutput.start(root, "session-1", "task-1", {"t1", "i1"})

  # One more read, done once this returns.
  defp look(pid) do
    send(pid, :read)
    :sys.get_state(pid)
  end

  defp put_item(status) do
    item = %{"id" => "i1", "type" => "command_execution", "status" => status}
    {:ok, _} = HalC2.Streams.commit("t1", :thread, [{"turn-item", "i1", %{"s" => item}}])
  end

  defp shown do
    item = StreamState.get(HalC2.Streams.state("t1"), "turn-item")["i1"]
    {CommandTail.get("t1", "i1"), item["outputSize"]}
  end
end
