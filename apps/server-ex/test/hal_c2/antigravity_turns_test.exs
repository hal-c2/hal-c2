defmodule HalC2.Acp.AntigravityTurnsTest do
  # What happens within one Antigravity turn, which the scripted agent leaves running
  # while the test sends the runtime what Antigravity would.
  use ExUnit.Case, async: false

  alias HalC2.{Orchestration, StreamState}

  @moduletag :tmp_dir
  @script Path.expand("../support/fake_acp_scripted.py", __DIR__)
  @model %{"instanceId" => "antigravity", "model" => "antigravity-default"}
  @tid "antigravity-turns-thread"

  setup %{tmp_dir: dir} do
    work = Path.join(dir, "work")
    home = Path.join(dir, "home")
    for path <- [work, home], do: File.mkdir_p!(path)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    # Where `python3` is a version manager's, it is found by the real home.
    {python, 0} = System.cmd("python3", ["-c", "import sys; print(sys.executable)"])
    user_home = System.get_env("HOME")
    System.put_env("HOME", home)
    Application.put_env(:hal_c2, :home, dir)
    File.write!(Path.join(dir, "config.json"), "{}")
    Application.put_env(:hal_c2, :settings_check_ms, nil)

    fake = Path.join(dir, "fake")
    bin = Path.join([fake, "bin", "agy_acp_server.par"])
    File.mkdir_p!(Path.dirname(bin))

    File.write!(
      Path.join(fake, "config.json"),
      JSON.encode!(%{
        "googleAuth" => true,
        "turns" => [%{"match" => "work", "steps" => [%{"waitFile" => "release"}]}]
      })
    )

    File.write!(bin, """
    #!/bin/sh
    export FAKE_DIR='#{fake}' FAKE_BIN="$0"
    exec '#{String.trim(python)}' -u '#{@script}' "$@"
    """)

    File.chmod!(bin, 0o755)
    harness = Path.join(Path.dirname(bin), "localharness_external")
    File.write!(harness, "#!/bin/sh\n")
    File.chmod!(harness, 0o755)

    start_supervised!(HalC2.Settings)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(HalC2.Orchestration.TurnWatch)
    start_supervised!(HalC2.Mcp)
    start_supervised!({Registry, keys: :unique, name: HalC2.Codex.Registry})

    for registry <- [HalC2.Claude.Registry, HalC2.Acp.Registry, HalC2.Pi.Registry],
        do: start_supervised!({Registry, keys: :unique, name: registry}, id: registry)

    start_supervised!({DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one})
    start_supervised!(HalC2.Acp.UrlAuth)

    token = HalC2.Acp.Antigravity.token_path("antigravity")
    File.mkdir_p!(Path.dirname(token))
    File.write!(token, JSON.encode!(%{"account" => "user@example.com"}))
    HalC2.Acp.forget("antigravity")

    on_exit(fn ->
      System.put_env("HOME", user_home)
      Application.delete_env(:hal_c2, :settings_check_ms)
      HalC2.Acp.forget("antigravity")
    end)

    {settings, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(
        put_in(settings, [Access.key("providers", %{}), Access.key("antigravity", %{})], %{
          "enabled" => true,
          "binaryPath" => bin
        }),
        version
      )

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "Antigravity turns",
        "modelSelection" => @model,
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)
    %{work: work, home: home, fake: fake}
  end

  describe "a file HAL-C2 serves" do
    test "completes its read, whatever Antigravity says of it later", %{work: work} do
      File.write!(Path.join(work, "a.ts"), "one\n")
      start_turn()
      read("r1", Path.join(work, "a.ts"))
      assert status("r1") == "running"

      # Asked for by another spelling of the same file.
      ask("a.ts")
      assert status("r1") == "completed"

      report("r1", "failed")
      assert status("r1") == "completed"
    end

    test "completes one read of it at a time, first come first served", %{work: work} do
      File.write!(Path.join(work, "a.ts"), "one\n")
      start_turn()
      for id <- ~w(r1 r2), do: read(id, Path.join(work, "a.ts"))

      ask("a.ts")
      assert {status("r1"), status("r2")} == {"completed", "running"}

      report("r2", "failed")
      assert {status("r1"), status("r2")} == {"completed", "failed"}
    end

    test "completes the read Antigravity asked for again, not the one that failed", ctx do
      file = Path.join(ctx.work, "a.ts")
      start_turn()

      for {id, status} <- [{"r1", "completed"}, {"r2", "failed"}] do
        read(id, file)
        report(id, status)
      end

      read("r3", file)
      File.write!(file, "one\n")
      ask("a.ts")
      assert Enum.map(~w(r1 r2 r3), &status/1) == ~w(completed failed completed)

      # With no other waiting, the served read was the one reported failed.
      ask("a.ts")
      assert Enum.map(~w(r1 r2 r3), &status/1) == ~w(completed completed completed)
    end

    test "leaves a read HAL-C2 refused to what Antigravity reports", %{work: work} do
      start_turn()
      read("r1", Path.join(work, "missing.ts"))
      ask("missing.ts")
      assert status("r1") == "running"
      report("r1", "failed")
      assert status("r1") == "failed"
    end
  end

  # Upstream #27153: a link to a folder that is not there kept Antigravity from starting.
  test "skill folders of the user are linked while they are there", %{home: home} do
    skills = Path.join([home, ".gemini", "config", "skills"])
    link = Path.join([HalC2.Acp.Antigravity.profile("antigravity"), "config", "skills"])

    start_turn()
    assert {:error, :enoent} = File.lstat(link)

    File.mkdir_p!(skills)
    restart("m2")
    assert File.read_link(link) == {:ok, skills}

    File.rm_rf!(skills)
    restart("m3")
    assert {:error, :enoent} = File.lstat(link)
  end

  # Upstream #26876: threads and settings hold ids of a model and its level in one.
  test "text is generated on the model and level a saved id names", %{work: work, fake: fake} do
    levels = for level <- ~w(low high), do: %{"value" => level, "name" => level}

    options = [
      %{
        "id" => "model",
        "category" => "model",
        "currentValue" => "gemini-pro",
        "options" => for(id <- ~w(gemini-pro gemini-flash), do: %{"value" => id, "name" => id})
      },
      %{
        "id" => "level",
        "category" => "thought_level",
        "currentValue" => "high",
        "options" => levels
      }
    ]

    answer = %{"text" => ~s({"title": "Fix the parser", "needsRefinement": false})}

    config = %{
      "googleAuth" => true,
      "configOptions" => options,
      "turns" => [%{"match" => "", "steps" => [answer]}]
    }

    File.write!(Path.join(fake, "config.json"), JSON.encode!(config))
    {settings, version} = HalC2.Settings.get()
    saved = %{"instanceId" => "antigravity", "model" => "gemini-flash-low"}

    {:ok, _} =
      HalC2.Settings.put(Map.put(settings, "textGenerationModelSelection", saved), version)

    assert {:ok, _} = HalC2.TextGeneration.thread_title(work, "Fix the parser")

    set =
      for line <- File.stream!(Path.join(fake, "log.jsonl")),
          %{"recv" => %{"method" => "session/set_config_option", "params" => params}} <-
            [JSON.decode!(line)],
          do: {params["configId"], params["value"]}

    assert set == [{"model", "gemini-flash"}, {"level", "low"}]
  end

  defp start_turn(message \\ "m1") do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => message,
        "text" => "work",
        "attachments" => [],
        "modelSelection" => @model,
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    await(fn -> match?({_, %{prompt: true}}, runtime()) end)
  end

  defp restart(message) do
    {pid, _} = runtime()
    :ok = GenServer.call(pid, :close)
    await(fn -> Enum.all?(entities("run"), &(&1["status"] not in ~w(starting running))) end)
    start_turn(message)
  end

  defp read(id, path) do
    update(%{
      "sessionUpdate" => "tool_call",
      "toolCallId" => id,
      "title" => "Read #{id}",
      "kind" => "read",
      "status" => "in_progress",
      "locations" => [%{"path" => path}]
    })
  end

  defp report(id, status),
    do: update(%{"sessionUpdate" => "tool_call_update", "toolCallId" => id, "status" => status})

  defp ask(path), do: agent({:request, "ask-#{path}", "fs/read_text_file", %{"path" => path}})

  defp update(update) do
    {_, state} = runtime()

    agent(
      {:notification, "session/update", %{"sessionId" => state.session_id, "update" => update}}
    )
  end

  # Hands the runtime what its connection would, and waits until it has taken it.
  defp agent(message) do
    {pid, state} = runtime()
    send(pid, {:json_rpc, state.conn, message})
    :sys.get_state(pid)
  end

  defp status(id) do
    {_, state} = runtime()
    item = state.items[id].id
    Enum.find_value(entities("turn-item"), &(&1["id"] == item && &1["status"]))
  end

  defp entities(kind),
    do: @tid |> HalC2.Streams.ensure() |> HalC2.Streams.Server.state() |> StreamState.list(kind)

  defp runtime do
    case Registry.lookup(HalC2.Acp.Registry, @tid) do
      [{pid, _}] -> {pid, :sys.get_state(pid)}
      [] -> nil
    end
  end

  # Waits on the thread's own events for `fun` to hold.
  defp await(fun) do
    if fun.() do
      :ok
    else
      receive do
        {:hal_c2_stream, @tid, _} -> await(fun)
      after
        10_000 -> flunk("timed out")
      end
    end
  end
end
