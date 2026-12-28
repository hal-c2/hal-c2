defmodule HalC2.Acp.OpencodeRelaunchTest do
  # A background subagent is its session's child, not its process's: relaunching
  # OpenCode for another runtime mode loads the session it runs in, so it keeps
  # running, and its live end still lands matched by session id.
  use ExUnit.Case, async: false

  alias HalC2.{Orchestration, StreamState}

  @moduletag :tmp_dir
  @script Path.expand("../support/fake_acp_scripted.py", __DIR__)
  @model %{"instanceId" => "opencode", "model" => "fake/one"}
  @tid "opencode-relaunch-thread"
  @child "ses_child1"

  setup %{tmp_dir: dir} do
    work = Path.join(dir, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    Application.put_env(:hal_c2, :home, dir)
    File.write!(Path.join(dir, "config.json"), "{}")
    Application.put_env(:hal_c2, :settings_check_ms, nil)

    fake = Path.join(dir, "fake-opencode")
    File.mkdir_p!(fake)
    File.write!(Path.join(fake, "config.json"), JSON.encode!(%{"version" => "2.2.0"}))
    bin = Path.join([fake, "bin", "opencode"])
    File.mkdir_p!(Path.dirname(bin))

    File.write!(bin, """
    #!/bin/sh
    export FAKE_DIR='#{fake}'
    exec python3 -u '#{@script}' "$@"
    """)

    File.chmod!(bin, 0o755)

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

    HalC2.Acp.forget("opencode")

    on_exit(fn ->
      Application.delete_env(:hal_c2, :settings_check_ms)
      HalC2.Acp.forget("opencode")
    end)

    {:ok, _} =
      HalC2.Settings.put(
        %{"providers" => %{"opencode" => %{"enabled" => true, "binaryPath" => bin}}},
        elem(HalC2.Settings.get(), 1)
      )

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "OpenCode",
        "modelSelection" => @model,
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)
    {:ok, fake: fake}
  end

  test "a background subagent goes on when a new mode starts another process", %{fake: fake} do
    configure(fake, subagent("call-1"))
    prompt("m1", "go")
    assert %{"status" => "running"} = call("call-1")

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.runtime-mode.set",
        "threadId" => @tid,
        "runtimeMode" => "approval-required"
      })

    configure(fake, [])
    prompt("m2", "go on")
    assert %{"status" => "running"} = call("call-1")

    report(@child, "completed")
    assert %{"status" => "completed"} = call("call-1")
  end

  test "a relaunch that cannot load the session ends its subagents as interrupted", %{
    fake: fake
  } do
    configure(fake, subagent("call-1"))
    prompt("m1", "go")
    assert %{"status" => "running"} = call("call-1")

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.runtime-mode.set",
        "threadId" => @tid,
        "runtimeMode" => "approval-required"
      })

    # The new process cannot open the child's session and starts a new one, whose
    # reports never name the child's parent.
    configure(fake, [], %{"resumeError" => %{"code" => -32603, "message" => "gone"}})
    prompt("m2", "go on")
    assert %{"status" => "interrupted", "completedAt" => at} = call("call-1")
    assert is_binary(at)
  end

  # hal-c2#4285: what a subagent streams is gathered between flushes, and the next turn
  # lets go of one that ended.
  test "what an ended subagent still said is in its thread once the next turn starts", %{
    fake: fake
  } do
    configure(fake, subagent("call-1"))
    prompt("m1", "go")
    report(@child, "completed")

    # The flush timer never comes: only the next turn can write what was gathered.
    {pid, _} = runtime()
    :sys.replace_state(pid, &%{&1 | flush_timer: make_ref()})
    for text <- ["One ", "two ", "three"], do: child_says(text)
    assert said("call-1") == ["One "]

    configure(fake, [])
    prompt("m2", "go on")
    assert said("call-1") == ["One two three"]
  end

  # The `subagent` tool as `opencode acp` 2.2 sends it: opened with no input, the
  # input streamed after, and the child's session in `rawOutput.metadata`.
  defp subagent(call) do
    tool = %{"toolCallId" => call, "title" => "subagent", "kind" => "think"}

    input = %{
      "agent" => "general",
      "description" => "Explore",
      "prompt" => "Explore the codebase",
      "background" => true
    }

    [
      %{
        "update" =>
          Map.merge(tool, %{
            "sessionUpdate" => "tool_call",
            "status" => "pending",
            "rawInput" => %{}
          })
      },
      %{
        "update" =>
          Map.merge(tool, %{
            "sessionUpdate" => "tool_call_update",
            "status" => "in_progress",
            "rawInput" => input
          })
      },
      %{
        "update" =>
          Map.merge(tool, %{
            "sessionUpdate" => "tool_call_update",
            "status" => "completed",
            "rawInput" => input,
            "content" => [
              %{
                "type" => "content",
                "content" => %{
                  "type" => "text",
                  "text" =>
                    "The subagent is working in the background (sessionID: #{@child}). " <>
                      "You will be notified automatically when it finishes."
                }
              }
            ],
            "rawOutput" => %{"metadata" => %{"sessionID" => @child, "status" => "running"}}
          })
      }
    ]
  end

  defp configure(fake, steps, extra \\ %{}) do
    config =
      Map.merge(extra, %{
        "version" => "2.2.0",
        "turns" => [%{"match" => "", "steps" => steps ++ [%{"text" => "Started."}]}]
      })

    File.write!(Path.join(fake, "config.json"), JSON.encode!(config))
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

  # OpenCode's live report that the child's run ended, as its connection delivers it.
  defp report(child, status) do
    notify(child, %{"type" => "status", "status" => status})
    await(fn -> call("call-1")["status"] != "running" end)
  end

  # A chunk of what the child says, as it streams it.
  defp child_says(text) do
    notify(@child, %{
      "type" => "update",
      "update" => %{
        "sessionUpdate" => "agent_message_chunk",
        "messageId" => "msg-1",
        "content" => %{"type" => "text", "text" => text}
      }
    })
  end

  defp notify(child, fields) do
    {pid, %{conn: conn, session_id: root}} = runtime()

    params =
      Map.merge(fields, %{
        "rootSessionId" => root,
        "childSessionId" => child,
        "parentSessionId" => root,
        "depth" => 1,
        "title" => "Explore"
      })

    send(pid, {:json_rpc, conn, {:notification, "opencode/session/child_update", params}})
    :sys.get_state(pid)
  end

  # The messages in the child thread of the call `id`.
  defp said(id) do
    HalC2.Streams.state(call(id)["childThreadId"])
    |> StreamState.list("turn-item")
    |> Enum.filter(&(&1["type"] == "assistant_message"))
    |> Enum.map(& &1["text"])
  end

  defp call(id) do
    stream()
    |> StreamState.list("subagent")
    |> Enum.find(&(get_in(&1, ["nativeTaskRef", "nativeId"]) == id))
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
