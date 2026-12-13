defmodule HalC2.Acp.AntigravityBackgroundTest do
  # Regressions from the review of hal-c2/hal-c2#2528: a command Antigravity left
  # running lost the output and exit code its own end reported, and a new process
  # for the thread (another runtime mode) left it running for good.
  use ExUnit.Case, async: false

  alias HalC2.{Orchestration, StreamState}

  @moduletag :tmp_dir
  @script Path.expand("../support/fake_acp_scripted.py", __DIR__)
  @model %{"instanceId" => "antigravity", "model" => "antigravity-default"}
  @tid "antigravity-background-thread"

  setup %{tmp_dir: dir} do
    work = Path.join(dir, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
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
        "turns" => [turn("leave", true), turn("finish", false)]
      })
    )

    File.write!(bin, """
    #!/bin/sh
    export FAKE_DIR='#{fake}' FAKE_BIN="$0"
    exec python3 -u '#{@script}' "$@"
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
        "title" => "Antigravity commands",
        "modelSelection" => @model,
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)
    :ok
  end

  test "a command left running shows the output and exit code its end reports" do
    prompt("m1", "leave it please")
    assert %{"status" => "running"} = command("cmd-leave")

    report(%{
      "toolCallId" => "cmd-leave",
      "status" => "completed",
      "rawOutput" => %{"combinedOutput" => "all done", "exitCode" => 3}
    })

    # Antigravity's non-zero exit is shown, and is not a failed command by itself.
    assert %{"status" => "completed", "output" => "all done", "exitCode" => 3} =
             command("cmd-leave")
  end

  test "a command left running ends with its process when a new mode starts another" do
    prompt("m1", "leave it please")
    assert %{"status" => "running"} = command("cmd-leave")

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.runtime-mode.set",
        "threadId" => @tid,
        "runtimeMode" => "approval-required"
      })

    prompt("m2", "finish it please")
    assert %{"status" => "interrupted"} = command("cmd-leave")
    assert %{"status" => "completed"} = command("cmd-finish")
    assert {_, %{tasks: tasks}} = runtime()
    assert tasks == %{}
  end

  defp turn(word, leave?) do
    call = %{
      "sessionUpdate" => "tool_call",
      "toolCallId" => "cmd-#{word}",
      "title" => "cmd-#{word}",
      "kind" => "execute",
      "status" => "in_progress",
      "rawInput" => %{"command" => "cmd-#{word}"}
    }

    finish = %{
      "sessionUpdate" => "tool_call_update",
      "toolCallId" => "cmd-#{word}",
      "status" => "completed"
    }

    steps =
      if leave?, do: [%{"update" => call}], else: [%{"update" => call}, %{"update" => finish}]

    %{"match" => "#{word} it please", "steps" => steps ++ [%{"text" => "done"}]}
  end

  defp prompt(id, text) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => id,
        "text" => text,
        "attachments" => [],
        "modelSelection" => @model,
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    n = String.trim_leading(id, "m") |> String.to_integer()
    await(fn -> settled?(n) end)
  end

  # Antigravity reports the command ended, between turns, as its connection would.
  defp report(update) do
    {pid, state} = runtime()

    params = %{
      "sessionId" => state.session_id,
      "update" => Map.put(update, "sessionUpdate", "tool_call_update")
    }

    send(pid, {:json_rpc, state.conn, {:notification, "session/update", params}})
    :sys.get_state(pid)
    await(fn -> command(update["toolCallId"])["status"] != "running" end)
  end

  defp command(id) do
    stream()
    |> StreamState.list("turn-item")
    |> Enum.find(&(&1["type"] == "command_execution" and &1["input"] == id))
  end

  defp settled?(n) do
    runs = StreamState.list(stream(), "run")

    length(runs) >= n and Enum.all?(runs, &(&1["status"] in ~w(completed interrupted failed))) and
      match?({_, %{turn: nil}}, runtime())
  end

  defp stream, do: HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))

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
