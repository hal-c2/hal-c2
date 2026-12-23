defmodule HalC2.Acp.OpenCodeWorkspaceTest do
  # What OpenCode offers in one folder, read from a session of its own there.
  use ExUnit.Case, async: false

  alias HalC2.Acp.OpenCodeWorkspace

  @moduletag :tmp_dir
  @id "opencode"
  @script Path.expand("../support/fake_acp_scripted.py", __DIR__)
  @deploy %{"name" => "deploy", "description" => "Deploy the app"}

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
      "capabilities" => %{"sessionCapabilities" => %{"delete" => %{}}}
    })

    assert refresh(app) == {:ok, :normal}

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
        if unquote(deletes), do: %{"sessionCapabilities" => %{"delete" => %{}}}, else: %{}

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

  test "an untrusted project's own configuration is left out", %{fake: fake, app: app} do
    :ok = HalC2.Shell.subscribe(self())

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "p1",
        "workspaceRoot" => app
      })

    assert_receive {:hal_c2_shell, {:rows, _, [{"p1", _}]}}, 1_000
    configure(fake, %{"availableCommands" => [@deploy]})

    for {trusted, disabled} <- [{true, nil}, {false, "1"}] do
      {:ok, _} =
        HalC2.Projects.mutate(%{
          "type" => "project.update",
          "projectId" => "p1",
          "trusted" => trusted
        })

      assert OpenCodeWorkspace.refresh(@id, app) == :ok

      %{"env" => env} =
        fake |> log() |> Enum.filter(& &1["start"]) |> List.last() |> Map.get("start")

      assert env["OPENCODE_DISABLE_PROJECT_CONFIG"] == disabled
    end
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

  defp calls(log, method),
    do: for(%{"recv" => %{"method" => ^method} = call} <- log, do: call)
end
