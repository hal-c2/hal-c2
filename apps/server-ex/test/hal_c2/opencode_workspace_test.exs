defmodule HalC2.Acp.OpenCodeWorkspaceTest do
  # What OpenCode offers in one folder, read from a session of its own there.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias HalC2.Acp.OpenCodeWorkspace

  @moduletag :tmp_dir
  @id "opencode"
  @script Path.expand("../support/fake_acp_scripted.py", __DIR__)
  @deploy %{"name" => "deploy", "description" => "Deploy the app"}
  @review %{"name" => "review", "description" => "Review the app"}
  @deletes %{"sessionCapabilities" => %{"delete" => %{}}}

  setup %{tmp_dir: dir} do
    fake = Path.join(dir, "fake-opencode")
    app = Path.join(dir, "app")
    for made <- [fake, app], do: File.mkdir_p!(made)
    Application.put_env(:hal_c2, :home, dir)

    Application.put_env(:hal_c2, :acp_commands, %{
      @id => ["env", "FAKE_DIR=#{fake}", "python3", "-u", @script]
    })

    HalC2.Acp.drop(@id)

    on_exit(fn ->
      for key <- [:acp_commands, :opencode_workspace_timeout_ms],
          do: Application.delete_env(:hal_c2, key)

      HalC2.Acp.drop(@id)
    end)

    start_supervised!(HalC2.Settings)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    {:ok, fake: fake, app: app}
  end

  test "a folder's list is read from a session that is deleted after", %{fake: fake, app: app} do
    configure(fake, %{
      "availableCommands" => [@deploy, %{"name" => "$review"}],
      "capabilities" => @deletes
    })

    assert capture_log(fn -> assert refresh(app) == {:ok, :normal} end) == ""

    assert [
             %{
               "cwd" => ^app,
               "checkedAt" => _,
               "slashCommands" => [@deploy],
               "skills" => [%{"name" => "review"}]
             }
           ] = OpenCodeWorkspace.all(@id)

    log = log(fake)
    assert [%{"params" => %{"cwd" => ^app}}] = calls(log, "session/new")

    assert [%{"params" => %{"sessionId" => "fake-session" <> _}}] = calls(log, "session/delete")
  end

  test "a read that fails or lists nothing in time keeps the folder's list", %{
    fake: fake,
    app: app
  } do
    configure(fake, %{"availableCommands" => [@deploy]})
    assert OpenCodeWorkspace.refresh(@id, app) == :ok
    kept = OpenCodeWorkspace.all(@id)
    failure = {:error, "Failed to read OpenCode's skills and commands for '#{app}'"}

    configure(fake, %{"sessionError" => %{"code" => -32603, "message" => "no"}})
    assert OpenCodeWorkspace.refresh(@id, app) == failure
    assert OpenCodeWorkspace.all(@id) == kept

    # It opens the session and never says what it found there.
    configure(fake, %{})
    Application.put_env(:hal_c2, :opencode_workspace_timeout_ms, 1_000)
    assert OpenCodeWorkspace.refresh(@id, app) == failure
    assert OpenCodeWorkspace.all(@id) == kept
  end

  # It refuses the server it is asked for and is started again without one.
  for {deletes, name} <- [{true, "deletes a session"}, {false, "cannot delete a session"}] do
    test "a folder is read on an OpenCode 2 that #{name}", %{fake: fake, app: app} do
      command = ["env", "FAKE_DIR=#{fake}", "python3", "-u", @script, "acp"]
      Application.put_env(:hal_c2, :acp_commands, %{@id => command})
      on_exit(fn -> :persistent_term.erase({HalC2.Acp.OpenCode, command}) end)

      capabilities =
        if unquote(deletes), do: @deletes, else: %{}

      configure(fake, %{
        "version" => "2.4.5",
        "availableCommands" => [@deploy],
        "capabilities" => capabilities
      })

      # The second read knows the version, so it does not ask.
      for starts <- [[true, false], [true, false, false]] do
        assert refresh(app) == {:ok, :normal}
        assert [%{"cwd" => ^app, "slashCommands" => [@deploy]}] = OpenCodeWorkspace.all(@id)
        assert for(%{"start" => %{"argv" => argv}} <- log(fake), do: "--port" in argv) == starts
      end
    end
  end

  # The list is right all the same, so only the log says a session was left behind.
  for {name, config, why} <- [
        {"refuses", %{"deleteError" => %{"code" => -32603, "message" => "database is locked"}},
         "database is locked"},
        {"dies on", %{"die" => ["session/delete"]}, "closed"}
      ] do
    test "an OpenCode that #{name} deleting the session is warned of once", %{
      fake: fake,
      app: app
    } do
      configure(
        fake,
        Map.merge(
          %{"availableCommands" => [@deploy], "capabilities" => @deletes},
          unquote(Macro.escape(config))
        )
      )

      log = capture_log(fn -> assert refresh(app) == {:ok, :normal} end)
      assert [%{"slashCommands" => [@deploy]}] = OpenCodeWorkspace.all(@id)

      # Another test's leftovers can log meanwhile.
      assert [warning] = Enum.filter(String.split(log, "[warning]"), &(&1 =~ "could not delete"))
      assert warning =~ app
      assert warning =~ unquote(why)
    end
  end

  test "a read that started before the one kept does not replace it", %{app: app, tmp_dir: dir} do
    older = held_read(dir, "older", app, [@deploy])
    fake(dir, "newer", [@review])
    assert OpenCodeWorkspace.refresh(@id, app) == :ok

    assert release(older) == :ok
    assert [%{"slashCommands" => [@review]}] = OpenCodeWorkspace.all(@id)

    # The next one started last again.
    fake(dir, "newest", [@deploy])
    assert OpenCodeWorkspace.refresh(@id, app) == :ok
    assert [%{"slashCommands" => [@deploy]}] = OpenCodeWorkspace.all(@id)
  end

  test "a read of a trusted project is not kept once its trust is withdrawn", %{
    app: app,
    tmp_dir: dir
  } do
    project(app)
    trust(true)
    reading = held_read(dir, "trusted", app, [@deploy])
    trust(false)

    assert {:error, "The project is no longer trusted" <> _} = release(reading)
    assert OpenCodeWorkspace.all(@id) == []

    # Read without its configuration, it may be trusted meanwhile.
    reading = held_read(dir, "untrusted", app, [@review])
    trust(true)
    assert release(reading) == :ok
    assert [%{"slashCommands" => [@review]}] = OpenCodeWorkspace.all(@id)
  end

  describe "in a project with an agent sandbox" do
    setup %{app: app, tmp_dir: dir} do
      sockets = Path.join(System.tmp_dir!(), "e#{System.unique_integer([:positive])}")
      HalC2.Test.Env.put_app(:agent_sandbox_socket_dir, sockets)
      on_exit(fn -> File.rm_rf!(sockets) end)
      start_supervised!(HalC2.AgentSandbox.Proxy)
      project(app)
      {settings, version} = HalC2.Settings.get()
      overrides = %{"p1" => %{"agentSandbox" => "os"}}

      {:ok, _} =
        HalC2.Settings.put(Map.put(settings, "projectSettingsOverrides", overrides), version)

      # Stands in for bubblewrap: runs what it is given to run, and says it did.
      bwrap = Path.join(dir, "bwrap")

      File.write!(bwrap, """
      #!/bin/sh
      while [ $# -gt 0 ]; do
        if [ "$1" = --chdir ]; then
          shift 6
          FAKE_CONTAINED=1 exec "$@"
        fi
        shift
      done
      """)

      File.chmod!(bwrap, 0o755)
      HalC2.Test.Env.put_app(:os_type, {:unix, :linux})
      HalC2.Test.Env.put_app(:bwrap_paths, %{"bwrap" => bwrap, "socat" => "/usr/bin/socat"})
    end

    # OpenCode 1 deletes a session through its server only, which a sandbox keeps from the
    # MC: the session is never written down.
    test "OpenCode reads the folder in the sandbox", %{fake: fake, app: app} do
      configure(fake, %{"availableCommands" => [@deploy]})
      assert capture_log(fn -> assert refresh(app) == {:ok, :normal} end) == ""
      assert [%{"slashCommands" => [@deploy]}] = OpenCodeWorkspace.all(@id)

      assert [%{"FAKE_CONTAINED" => "1", "OPENCODE_DB" => ":memory:"}] = starts(fake)
    end

    test "OpenCode 2 reads it there too, and deletes its session", %{fake: fake, app: app} do
      command = ["env", "FAKE_DIR=#{fake}", "python3", "-u", @script, "acp"]
      Application.put_env(:hal_c2, :acp_commands, %{@id => command})
      on_exit(fn -> :persistent_term.erase({HalC2.Acp.OpenCode, command}) end)

      configure(fake, %{
        "version" => "2.4.5",
        "availableCommands" => [@deploy],
        "capabilities" => @deletes
      })

      assert capture_log(fn -> assert refresh(app) == {:ok, :normal} end) == ""
      assert [%{"slashCommands" => [@deploy]}] = OpenCodeWorkspace.all(@id)
      # Its database holds the sign-ins, so it keeps that.
      assert [refused, read] = starts(fake)
      assert %{"FAKE_CONTAINED" => "1"} = refused
      assert %{"FAKE_CONTAINED" => "1"} = read
      refute Map.has_key?(read, "OPENCODE_DB")
      assert [_] = calls(log(fake), "session/delete")
    end

    test "nothing is started when the sandbox cannot be made", %{fake: fake, app: app} do
      Application.put_env(:hal_c2, :bwrap_paths, %{"bwrap" => false})
      configure(fake, %{"availableCommands" => [@deploy]})

      assert OpenCodeWorkspace.refresh(@id, app) ==
               {:error, "The agent sandbox needs bubblewrap (bwrap), which this machine lacks."}

      assert OpenCodeWorkspace.all(@id) == []
      refute File.exists?(Path.join(fake, "log.jsonl"))
    end
  end

  # Opening the thread of a sandboxed review reads its folder's skills. The review's agent
  # wrote that folder, for whoever wrote the pull request, and OpenCode runs what its
  # configuration names.
  test "nothing is started in the folder of a sandboxed review", %{fake: fake, app: app} do
    configure(fake, %{"availableCommands" => [@deploy]})
    inside = Path.join(app, "packages/web")
    File.mkdir_p!(inside)
    input = &%{"instanceId" => @id, "cwd" => &1}

    thread(app, %{"id" => "code-review", "kind" => "review", "sandboxed" => true})

    for folder <- [app, app <> "/", inside],
        do: HalC2.Environment.refresh_providers(input.(folder))

    refute File.exists?(Path.join(fake, "log.jsonl"))
    assert OpenCodeWorkspace.all(@id) == []

    # A review the user runs without a sandbox is an ordinary thread's folder.
    thread(app, %{"id" => "code-review", "kind" => "review"})
    HalC2.Environment.refresh_providers(input.(app))
    assert [%{"slashCommands" => [@deploy]}] = OpenCodeWorkspace.all(@id)
  end

  test "an untrusted project's own configuration is left out", %{fake: fake, app: app} do
    project(app)
    configure(fake, %{"availableCommands" => [@deploy]})

    for {trusted, disabled} <- [{true, nil}, {false, "1"}] do
      trust(trusted)
      assert OpenCodeWorkspace.refresh(@id, app) == :ok
      assert List.last(starts(fake))["OPENCODE_DISABLE_PROJECT_CONFIG"] == disabled
    end
  end

  defp project(root) do
    :ok = HalC2.Shell.subscribe(self())

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "p1",
        "workspaceRoot" => root
      })

    assert_receive {:hal_c2_shell, {:rows, _, [{"p1", _}]}}, 1_000
  end

  # The thread working in `folder`, with the mark of the plugin that started it.
  defp thread(folder, mark) do
    :ok = HalC2.Shell.subscribe(self())
    fields = %{"id" => "t1", "title" => "Review", "worktreePath" => folder, "plugin" => mark}
    {:ok, _} = HalC2.Streams.commit("t1", :thread, [{"thread", "t1", %{"s" => fields}}])
    :ok = HalC2.Streams.flush_shell("t1")
    HalC2.Test.Mc.World.await_row("t1", &(&1 && &1["plugin"] == mark))
  end

  defp trust(trusted) do
    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.update",
        "projectId" => "p1",
        "trusted" => trusted
      })
  end

  # Makes a fake OpenCode of its own, offering `commands`, the instance's. It says when it
  # has started.
  defp fake(dir, name, commands, config \\ %{}) do
    fake = Path.join(dir, name)
    File.mkdir_p!(fake)
    configure(fake, Map.merge(%{"availableCommands" => commands}, config))

    start =
      ~s([ -p "$0/started" ] && echo started > "$0/started"; FAKE_DIR="$0" exec python3 -u "$@")

    Application.put_env(:hal_c2, :acp_commands, %{@id => ["sh", "-c", start, fake, @script]})
    fake
  end

  # A read under way: its OpenCode has started, and opens its session at `release/1`.
  defp held_read(dir, name, app, commands) do
    fake = fake(dir, name, commands, %{"waitForFileOn" => %{"session/new" => "go"}})
    {_, 0} = System.cmd("mkfifo", [Path.join(fake, "started")])
    task = Task.async(fn -> OpenCodeWorkspace.refresh(@id, app) end)
    HalC2.Test.Fifo.read!(Path.join(fake, "started"))
    {fake, task}
  end

  defp release({fake, task}) do
    File.write!(Path.join(fake, "go"), "")
    Task.await(task, 30_000)
  end

  # `OpenCodeWorkspace.refresh/2`, and how the process that read the folder ended: it
  # answers before it deletes its session.
  defp refresh(app) do
    task =
      Task.async(fn ->
        receive do: (:go -> OpenCodeWorkspace.refresh(@id, app))
      end)

    :erlang.trace(task.pid, true, [:procs, :set_on_first_spawn])
    send(task.pid, :go)
    result = Task.await(task, 30_000)
    pid = task.pid
    assert_received {:trace, ^pid, :spawn, reader, _}
    assert_receive {:trace, ^reader, :exit, reason}, 10_000
    {result, reason}
  end

  defp configure(fake, config),
    do: File.write!(Path.join(fake, "config.json"), JSON.encode!(config))

  defp log(fake),
    do: Path.join(fake, "log.jsonl") |> File.stream!() |> Enum.map(&JSON.decode!/1)

  # The environment of each start.
  defp starts(fake), do: for(%{"start" => %{"env" => env}} <- log(fake), do: env)

  defp calls(log, method),
    do: for(%{"recv" => %{"method" => ^method} = call} <- log, do: call)
end
