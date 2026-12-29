defmodule HalC2.Acp.OpencodeShellsTest do
  # OpenCode 2 says over ACP that it left a shell command running, and never that it ended.
  # The MC follows the command's process, which is one of a machine made of data here.
  use ExUnit.Case, async: false

  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.Acp.OpenCode.Shells
  alias HalC2.Acp.ThreadRuntime
  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Test.{Env, FakeHost}

  @script Path.expand("../support/fake_acp_scripted.py", __DIR__)
  @tid "opencode-shells-thread"

  setup do
    FakeHost.start()
    on_exit(&FakeHost.stop/0)
  end

  describe "Shells" do
    setup do
      agent = FakeHost.add(FakeHost.process(:stranger))
      server = FakeHost.add(FakeHost.process(:stranger, parent: agent))
      shell = FakeHost.add(FakeHost.process(:stranger, parent: server))
      {:ok, agent: agent, shell: shell}
    end

    test "a command is one OpenCode's result says still runs, with its ids" do
      call = left_running("sh_1", 1_234)
      assert Shells.launched(call) == {"sh_1", 1_234}

      for {path, value} <- [
            {["status"], "in_progress"},
            {["rawOutput", "metadata", "status"], "exited"},
            {["rawOutput", "metadata", "shellID"], nil},
            {["rawOutput", "metadata", "pid"], nil},
            {["rawOutput", "metadata", "pid"], "1234"},
            {["rawOutput", "metadata", "pid"], 1},
            {["rawOutput"], "text"}
          ],
          do: assert(Shells.launched(put_in(call, path, value)) == nil)
    end

    test "only a running process of this OpenCode's own is followed", %{agent: agent, shell: pid} do
      assert {:ok, %{running: %{"sh_1" => %{pid: ^pid, awaited: false}}}} =
               Shells.follow(%Shells{}, {"sh_1", pid}, agent)

      other = FakeHost.add(FakeHost.process(:stranger))
      assert Shells.follow(%Shells{}, {"sh_1", pid}, other) == :error
      assert Shells.follow(%Shells{}, {"sh_1", other}, agent) == :error
      assert Shells.follow(%Shells{}, {"sh_1", pid}, nil) == :error

      FakeHost.change(&FakeHost.drop(&1, pid))
      assert Shells.follow(%Shells{}, {"sh_1", pid}, agent) == :error
    end

    test "marks name running commands, and can be taken back", %{agent: agent, shell: pid} do
      {:ok, shells} = Shells.follow(%Shells{}, {"sh_1", pid}, agent)
      assert {["sh_1"], marked} = Shells.await(shells, ["sh_1", "sh_2", "sh_1"], true)
      assert marked.running["sh_1"].awaited
      assert Shells.await(marked, ["sh_1"], false) == {["sh_1"], shells}
    end

    test "an ended command is told once, with its mark, though its id goes to another process",
         %{agent: agent, shell: pid} do
      {:ok, shells} = Shells.follow(%Shells{}, {"sh_1", pid}, agent)
      {_, shells} = Shells.await(shells, ["sh_1"], true)
      assert Shells.look(shells) == {[], shells}

      FakeHost.change(&FakeHost.put(&1, pid, FakeHost.process(:stranger, parent: agent)))
      assert {[{"sh_1", true}], left} = Shells.look(shells)
      assert Shells.look(left) == {[], left}
    end

    test "a look that could not see the machine ends nothing", %{agent: agent, shell: pid} do
      {:ok, shells} = Shells.follow(%Shells{}, {"sh_1", pid}, agent)
      FakeHost.change(&%{&1 | processes: %{}})
      assert Shells.look(shells) == {[], shells}
    end
  end

  # A runtime of the version before this one, upgraded in place, follows no command.
  test "a runtime from before follows no command" do
    {:ok, state} = ThreadRuntime.init(@tid)
    old = state |> Map.drop([:shells]) |> Map.put(:v, 29)
    assert ThreadRuntime.code_change(nil, old, nil) == {:ok, state}
  end

  describe "a thread" do
    @describetag :tmp_dir
    setup :thread

    test "a command that is no process of OpenCode's ends with its call", %{fake: fake} do
      configure(fake, [shell("sh_1", FakeHost.add(FakeHost.process(:stranger)))])
      prompt("m1", "go")
      assert ended(1) == "completed"
      assert [%{"status" => "completed", "output" => "Command moved" <> _}] = commands()
      assert ThreadRuntime.await_background(@tid, ["sh_1"], true) == {:ok, []}
    end

    test "one that ends in its turn ends its call and wakes nothing", %{fake: fake} do
      pid = running(fake, [%{"waitFile" => "go on"}])
      await(fn -> match?([%{"status" => "running"}], commands()) and followed() == ["sh_1"] end)
      assert ThreadRuntime.await_background(@tid, ["sh_1"], true) == {:ok, ["sh_1"]}

      FakeHost.change(&FakeHost.drop(&1, pid))
      look()
      assert [%{"status" => "completed", "output" => output}] = commands()
      assert output =~ "does not report its exit code"

      File.write!(Path.join(fake, "go on"), "")
      assert ended(1) == "completed"
      look()
      assert length(runs()) == 2
    end

    test "the end of one nobody waits on wakes nothing", %{fake: fake} do
      pid = running(fake, [])
      assert ended(1) == "completed"
      assert ThreadRuntime.await_background(@tid, ["sh_1"], true) == {:ok, ["sh_1"]}
      assert ThreadRuntime.await_background(@tid, ["sh_1"], false) == {:ok, ["sh_1"]}
      assert [%{"awaited" => false}] = commands()

      FakeHost.change(&FakeHost.drop(&1, pid))
      look()
      assert [%{"status" => "completed"}] = commands()
      assert length(runs()) == 2
    end

    test "marking one that has just ended marks nothing and says so", %{fake: fake} do
      pid = running(fake, [])
      assert ended(1) == "completed"
      FakeHost.change(&FakeHost.drop(&1, pid))
      assert ThreadRuntime.await_background(@tid, ["sh_1"], true) == {:ok, []}
      assert [%{"status" => "completed"}] = commands()
    end

    test "stopping the thread ends it, and its process is looked at no more", %{fake: fake} do
      running(fake, [])
      assert ended(1) == "completed"
      {:ok, _} = Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => @tid})
      await(fn -> match?([%{"status" => "interrupted"}], commands()) end)
      assert :sys.get_state(runtime()).shells == %Shells{}
    end
  end

  # --- the thread ----------------------------------------------------------------

  # A turn that leaves "sh_1" running, a process of the OpenCode a first turn started.
  defp running(fake, steps) do
    configure(fake, [%{"text" => "Hello."}])
    prompt("m0", "hello")
    assert ended(0) == "completed"
    agent = HalC2.JsonRpc.Connection.os_pid(:sys.get_state(runtime()).conn)
    pid = FakeHost.add(FakeHost.process(:stranger, parent: agent))
    configure(fake, [shell("sh_1", pid) | steps])
    prompt("m1", "go")
    pid
  end

  defp thread(%{tmp_dir: dir}) do
    work = Path.join(dir, "work")
    File.mkdir_p!(work)

    {_, 0} =
      System.cmd("git", ~w(init -q -b main), cd: work, env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}])

    Env.put_app(:home, dir)
    Env.put_app(:settings_check_ms, nil)
    # The test looks itself (`look/0`).
    Env.put_app(:opencode_shells_ms, 3_600_000)

    start_supervised!(HalC2.Settings)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(Orchestration.TurnWatch)
    start_supervised!(Orchestration.Wake)
    start_supervised!(HalC2.Mcp)

    for registry <- [HalC2.Codex, HalC2.Claude, HalC2.Acp, HalC2.Pi] do
      name = Module.concat(registry, Registry)
      start_supervised!({Registry, keys: :unique, name: name}, id: name)
    end

    start_supervised!({DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one})
    start_supervised!(HalC2.Acp.UrlAuth)

    HalC2.Acp.forget("opencode")
    on_exit(fn -> HalC2.Acp.forget("opencode") end)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "OpenCode",
        "modelSelection" => %{"instanceId" => "opencode", "model" => "fake/one"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)
    {:ok, fake: install(dir)}
  end

  defp install(dir) do
    fake = Path.join(dir, "fake-opencode")
    File.mkdir_p!(fake)
    bin = Path.join(fake, "opencode")
    script = "#!/bin/sh\nexport FAKE_DIR=#{sh(fake)}\nexec python3 -u #{sh(@script)} \"$@\"\n"
    File.write!(bin, script)
    File.chmod!(bin, 0o755)
    HalC2.PersistentTerm.put({HalC2.Acp, "opencode", :loading}, true)

    {:ok, _} =
      HalC2.Settings.put(
        %{"providers" => %{"opencode" => %{"enabled" => true, "binaryPath" => bin}}},
        elem(HalC2.Settings.get(), 1)
      )

    fake
  end

  defp configure(fake, steps) do
    config = %{"version" => "2.2.0", "turns" => [%{"steps" => steps}]}
    File.write!(Path.join(fake, "config.json"), JSON.encode!(config))
  end

  defp shell(id, pid),
    do: %{
      "shell" => %{"id" => "call-#{id}", "command" => "sleep 9", "shell" => id, "pid" => pid}
    }

  # What the fake sends for `shell/2`, as far as it says the command still runs.
  defp left_running(id, pid),
    do: %{
      "status" => "completed",
      "rawOutput" => %{"metadata" => %{"status" => "running", "shellID" => id, "pid" => pid}}
    }

  defp prompt(id, text) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => id,
        "text" => text,
        "attachments" => [],
        "dispatchMode" => %{"type" => "start_immediately"}
      })
  end

  # Looks at the machine as the runtime's timer would have it.
  defp look do
    send(runtime(), :opencode_shells)
    :sys.get_state(runtime())
  end

  defp followed, do: Map.keys(:sys.get_state(runtime()).shells.running)
  defp runtime, do: HalC2.Acp.Registry |> Registry.lookup(@tid) |> hd() |> elem(0)
  defp runs, do: "run" |> list() |> Enum.sort_by(& &1["ordinal"])
  defp commands, do: Enum.filter(list("turn-item"), &(&1["type"] == "command_execution"))
  defp list(kind), do: @tid |> HalC2.Streams.state() |> StreamState.list(kind)

  # How the run of the message "m<n>" ended.
  defp ended(n) do
    await(fn ->
      run = Enum.find(runs(), &(&1["userMessageId"] == "m#{n}"))
      if run["status"] in ~w(completed interrupted failed), do: run["status"]
    end)
  end

  defp await(fun, deadline \\ System.monotonic_time(:millisecond) + 30_000) do
    fun.() ||
      receive do
        {:hal_c2_stream, @tid, _} -> await(fun, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> flunk("it never came")
      end
  end
end
