defmodule HalC2.Acp.OpencodeTurnsTest do
  # What OpenCode 2 does around a turn: it waits to send a model request again, and it goes
  # on by itself between turns, where it can ask the user something. Whatever ends either,
  # nothing is left open in the thread, and nothing it was waiting for shows afterwards.
  use ExUnit.Case, async: false

  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.{Orchestration, StreamState}

  @moduletag :tmp_dir
  @script Path.expand("../support/fake_acp_scripted.py", __DIR__)
  @model %{"instanceId" => "opencode", "model" => "fake/one"}
  @tid "opencode-turns-thread"
  @child "ses_child1"
  @ended ~w(completed interrupted failed)

  setup %{tmp_dir: dir} do
    work = Path.join(dir, "work")
    File.mkdir_p!(work)

    {_, 0} =
      System.cmd("git", ~w(init -q -b main), cd: work, env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}])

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
    export FAKE_DIR=#{sh(fake)}
    exec python3 -u #{sh(@script)} "$@"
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
    {:ok, fake: fake, bin: bin}
  end

  describe "a turn waiting to send its model request again" do
    setup %{fake: fake} do
      configure(fake, [%{"update" => retrying(1)}, %{"waitCancel" => true}])
      send_message("m1")
      await(fn -> entry()["retry"]["attempt"] == 1 end)
    end

    test "can be stopped, and nothing it waited for shows afterwards" do
      {pid, %{conn: conn, session_id: session}} = runtime()
      :ok = GenServer.call(pid, :interrupt)
      deliver(pid, conn, session, retrying(2))
      await(fn -> ended?(1) end)
      deliver(pid, conn, session, retrying(3))
      deliver(pid, conn, session, text("Back again."))

      assert [%{"status" => "interrupted"}] = runs()
      assert %{"status" => "interrupted", "title" => "Provider retry stopped"} = entry()
      assert entry()["retry"]["attempt"] == 1
      refute Enum.any?(items(), &(&1["text"] == "Back again."))
    end

    test "fails with the request's own error once it has waited long enough" do
      {pid, %{turn: %{retry_window: %{token: token}}}} = runtime()
      send(pid, {:retry_deadline, token})
      await(fn -> ended?(1) end)

      assert [%{"status" => "failed"}] = runs()

      assert %{
               "status" => "failed",
               "failure" => %{"class" => "usage_limit", "retryable" => false}
             } =
               entry()
    end
  end

  test "a retry's text goes on in the same turn, which recovers", %{fake: fake} do
    configure(fake, [%{"update" => retrying(1)}, %{"update" => retrying(2)}, %{"text" => "Done."}])

    send_message("m1")
    await(fn -> ended?(1) end)

    assert [%{"status" => "completed"}] = runs()
    assert %{"status" => "completed", "title" => "Provider recovered"} = entry()
    assert entry()["retry"]["attempt"] == 2
  end

  describe "a question OpenCode asks between turns" do
    setup %{fake: fake} do
      configure(fake, [%{"text" => "Started."}])
      send_message("m1")
      await(fn -> ended?(1) end)
      {pid, %{conn: conn}} = runtime()
      send(pid, {:json_rpc, conn, {:request, 71, "elicitation/create", form()}})
      :sys.get_state(pid)
      assert %{"status" => "pending", "kind" => "user_input"} = request()
      :ok
    end

    test "is answered to OpenCode itself, and a wrong answer leaves it open", %{fake: fake} do
      assert {:error, _} = respond(%{"answers" => %{"q0" => ["Oracle"]}})
      assert request()["status"] == "pending"

      assert {:ok, _} = respond(%{"answers" => %{"q0" => ["Postgres"]}})
      assert request()["status"] == "resolved"

      assert [%{"id" => 71, "result" => %{"action" => "accept", "content" => %{"q0" => "pg"}}}] =
               answers(fake)
    end

    test "is not closed by an answer without answers, or one for another request", %{fake: fake} do
      id = request()["id"]
      message = "OpenCode question request #{id} requires answers"
      assert {:error, ^message} = respond(%{"decision" => "accept"})

      assert {:error, "No pending OpenCode request r9"} =
               respond(%{"answers" => %{"q0" => ["SQLite"]}}, "r9")

      assert %{"id" => ^id, "status" => "pending"} = request()
      assert {:ok, _} = respond(%{"answers" => %{"q0" => ["SQLite"]}})
      assert [%{"result" => %{"content" => %{"q0" => "sq"}}}] = answers(fake)
    end

    test "ends when the user stops what is left running" do
      {pid, _} = runtime()
      :ok = GenServer.call(pid, :interrupt)
      assert request()["status"] == "cancelled"
      assert %{"status" => "cancelled"} = question_item()
    end

    test "ends when OpenCode dies", %{fake: fake} do
      [%{"start" => %{"pid" => os_pid}} | _] = Enum.reverse(log(fake, "start"))
      {_, 0} = System.cmd("kill", ["-9", to_string(os_pid)])
      await(fn -> request()["status"] == "expired" end)
      assert [%{"status" => "completed"}] = runs()
    end

    test "ends with the next turn, if the user wrote on instead", %{fake: fake} do
      send_message("m2")
      await(fn -> ended?(2) end)
      assert request()["status"] == "cancelled"
      assert [%{"id" => 71, "result" => %{"action" => "cancel"}}] = answers(fake)
    end

    test "is answered with a message once the MC that OpenCode ran under is gone" do
      # The next MC's boot finds the thread by its sidebar row.
      HalC2.Streams.flush_shell(@tid)
      {pid, _} = runtime()
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, _, _}

      assert @tid in HalC2.Orchestration.Recovery.run()
      assert %{"status" => "pending", "responseCapability" => %{"type" => "message"}} = request()
      assert [%{"status" => "completed"}] = runs()
    end
  end

  test "a form HAL-C2 cannot show is declined, one with no turn behind it cancelled",
       %{fake: fake} do
    configure(fake, [%{"text" => "Started."}])
    send_message("m1")
    await(fn -> ended?(1) end)
    {pid, %{conn: conn}} = runtime()
    odd = put_in(form(), ["requestedSchema", "properties", "q1"], %{"type" => "object"})
    send(pid, {:json_rpc, conn, {:request, 71, "elicitation/create", odd}})
    :sys.replace_state(pid, &%{&1 | last_ids: nil})
    send(pid, {:json_rpc, conn, {:request, 72, "elicitation/create", form()}})
    :sys.get_state(pid)

    assert request() == nil

    assert [
             %{"id" => 71, "result" => %{"action" => "decline"}},
             %{"id" => 72, "result" => %{"action" => "cancel"}}
           ] = answers(fake)
  end

  # The order calls were made in came from a counter that starts over with each MC, so
  # after a restart a new call on a child ranked behind an old one.
  test "what a child says goes to its newest call, also after an MC restart", %{fake: fake} do
    configure(fake, subagent("call-1"))
    send_message("m1")
    await(fn -> ended?(1) end)
    says("child-1", "First answer.")
    {pid, _} = runtime()

    # As an MC that had run for long left it.
    :sys.replace_state(pid, fn state ->
      %{state | subagents: Map.new(state.subagents, fn {id, e} -> {id, %{e | seq: 1.0e12}} end)}
    end)

    configure(fake, subagent("call-2"))
    send_message("m2")
    await(fn -> ended?(2) end)

    says("child-2", "Second answer.")
    child(%{"type" => "status", "status" => "completed"})
    assert %{"status" => "completed", "result" => "First answer."} = call("call-1")
    assert %{"status" => "completed", "result" => "Second answer."} = call("call-2")
  end

  # The usage counts the main agent alone, so a turn that had subagents says so.
  test "a turn's token usage says whether subagents worked beside it", %{fake: fake} do
    configure(fake, subagent("call-1"))
    send_message("m1")
    await(fn -> ended?(1) end)
    send_message("m2")
    await(fn -> ended?(2) end)
    child(%{"type" => "status", "status" => "completed"})
    configure(fake, [%{"text" => "Alone."}])
    send_message("m3")
    await(fn -> ended?(3) end)

    usage = for turn <- StreamState.list(stream(), "provider-turn"), do: turn["turnTokenUsage"]
    assert [true, true, false] == Enum.map(usage, & &1["hasSubagents"])
  end

  # Resume, with nothing new to say, on a turn OpenCode had taken.
  describe "resuming a turn the user stopped" do
    test "sends OpenCode 1 an empty prompt, once however often it is asked", %{fake: fake} do
      stopped_turn(fake, "1.18.0")
      stopped = List.first(runs())["id"]

      asked =
        ["r1", "r2", "r3"]
        |> Enum.map(&Task.async(fn -> resume(&1, stopped) end))
        |> Task.await_many()

      # The one taken has yet to end (`waitFile`).
      assert [{:ok, _}] = Enum.filter(asked, &match?({:ok, _}, &1))
      gone = {:error, "This thread can no longer be resumed from that run."}
      assert Enum.count(asked, &(&1 == gone)) == 2
      assert {:error, "Run " <> _} = resume("r4", List.last(runs())["id"])
      File.write!(Path.join(fake, "go-on"), "")
      await(fn -> ended?(2) end)

      assert ["interrupted", "completed"] = Enum.map(runs(), & &1["status"])
      assert [[_ | _], []] = prompts(fake)
      assert Enum.any?(items(), &(&1["text"] == "Carried on."))
    end

    test "is refused once the thread went on without it", %{fake: fake} do
      stopped_turn(fake, "1.18.0")
      File.write!(Path.join(fake, "go-on"), "")
      send_message("m2", "something else")
      await(fn -> ended?(2) end)

      assert {:error, "This thread can no longer be resumed from that run."} = resume("r1")
      assert length(runs()) == 2
    end

    test "is refused while OpenCode waits for an answer", %{fake: fake} do
      stopped_turn(fake, "1.18.0")
      {pid, %{conn: conn}} = runtime()
      send(pid, {:json_rpc, conn, {:request, 71, "elicitation/create", form()}})
      :sys.get_state(pid)
      assert request()["status"] == "pending"

      assert {:error, "This thread can no longer be resumed from that run."} = resume("r1")
      assert request()["status"] == "pending"
    end

    # The MC learns an instance's version from its own look at it, which can still be to come.
    test "sends an OpenCode 2 the MC had not looked at yet nothing", %{fake: fake} do
      stopped_turn(fake, "2.2.0")
      HalC2.Acp.forget("opencode")
      assert HalC2.Acp.version("opencode") == nil
      assert {:ok, _} = resume("r1")
      await(fn -> ended?(2) end)

      assert ["interrupted", "failed"] = Enum.map(runs(), & &1["status"])
      assert [[_ | _]] = prompts(fake)

      assert Enum.any?(
               items(),
               &(get_in(&1, ["failure", "message"]) ==
                   "This provider cannot resume without a new message. Send a message to continue.")
             )
    end
  end

  describe "a goal OpenCode reports" do
    setup %{fake: fake} do
      configure(fake, [%{"update" => goal("active")}, %{"text" => "On it."}])
      send_message("m1", "/goal Ship it")
      await(fn -> ended?(1) end)
    end

    test "shows in the thread, and changes and goes with OpenCode's between turns" do
      assert shown_goal() == %{"objective" => "Ship it", "status" => "active"}
      {pid, %{conn: conn, session_id: session}} = runtime()

      for {reported, shown} <- [
            {"paused", "paused"},
            {"complete", "complete"},
            # A state this MC has no name for is no work under way.
            {"a later state", "paused"}
          ] do
        deliver(pid, conn, session, goal(reported))
        assert shown_goal()["status"] == shown
      end

      deliver(pid, conn, session, goal(nil))
      assert shown_goal() == nil
    end

    # OpenCode reports its goal each round, with what its reviewer counted.
    test "is written only when what shows of it changes" do
      {pid, %{conn: conn, session_id: session}} = runtime()
      before = HalC2.Streams.state(@tid)
      deliver(pid, conn, session, put_in(goal("active"), ["_meta", "opencode/goal", "rounds"], 7))
      assert HalC2.Streams.state(@tid) == before
    end

    test "is not a child session's" do
      child(%{"type" => "update", "update" => goal("paused")})
      assert shown_goal()["status"] == "active"
    end

    test "stays with its session: a new one in its place has none", %{fake: fake} do
      {pid, _} = runtime()
      GenServer.stop(pid)

      File.write!(
        Path.join(fake, "config.json"),
        JSON.encode!(%{
          "version" => "2.4.5",
          "resumeError" => %{"code" => -32603, "message" => "gone"},
          "turns" => [%{"match" => "", "steps" => [%{"text" => "Afresh."}]}]
        })
      )

      send_message("m2")
      await(fn -> ended?(2) end)
      assert shown_goal() == nil
    end
  end

  defp shown_goal do
    [%{} = thread] =
      @tid
      |> HalC2.Streams.state()
      |> StreamState.list("provider-thread")
      |> Enum.filter(&(&1["ownerNodeId"] == nil))

    thread["goal"]
  end

  defp stopped_turn(fake, version) do
    turns = [
      %{"match" => "go", "steps" => [%{"update" => retrying(1)}, %{"waitCancel" => true}]},
      %{"match" => "", "steps" => [%{"waitFile" => "go-on"}, %{"text" => "Carried on."}]}
    ]

    File.write!(
      Path.join(fake, "config.json"),
      JSON.encode!(%{"version" => version, "turns" => turns})
    )

    send_message("m1")
    await(fn -> entry()["retry"]["attempt"] == 1 end)
    {pid, _} = runtime()
    :ok = GenServer.call(pid, :interrupt)
    await(fn -> ended?(1) end)
  end

  defp resume(id, run \\ List.first(runs())["id"]) do
    Orchestration.dispatch(%{
      "type" => "message.dispatch",
      "threadId" => @tid,
      "messageId" => id,
      "text" => "",
      "attachments" => [],
      "manualContinuationOfRunId" => run
    })
  end

  defp prompts(fake) do
    for %{"recv" => %{"method" => "session/prompt", "params" => params}} <- log(fake, "recv"),
        do: params["prompt"]
  end

  # --- what OpenCode sends --------------------------------------------------------

  defp retrying(attempt),
    do: %{
      "sessionUpdate" => "session_info_update",
      "_meta" => %{
        "opencode/retry" => %{
          "attempt" => attempt,
          "nextRetryAt" => "2030-01-01T00:00:00.000Z",
          "error" => %{
            "type" => "provider.rate-limit",
            "status" => 429,
            "message" => "Rate limited."
          }
        }
      }
    }

  defp goal(nil), do: goal_update(nil)

  defp goal(status) do
    goal_update(%{
      "id" => "goal-1",
      "objective" => "Ship it",
      "status" => status,
      "rounds" => 0,
      "maxRounds" => 50,
      "boot" => "boot-1",
      "updatedAt" => 1_790_000_000_000
    })
  end

  defp goal_update(goal),
    do: %{"sessionUpdate" => "session_info_update", "_meta" => %{"opencode/goal" => goal}}

  defp text(text),
    do: %{
      "sessionUpdate" => "agent_message_chunk",
      "content" => %{"type" => "text", "text" => text}
    }

  defp form,
    do: %{
      "mode" => "form",
      "message" => "Which database?",
      "requestedSchema" => %{
        "type" => "object",
        "properties" => %{
          "q0" => %{
            "type" => "string",
            "title" => "Database",
            "oneOf" => [
              %{"const" => "pg", "title" => "Postgres"},
              %{"const" => "sq", "title" => "SQLite"}
            ]
          }
        }
      }
    }

  defp deliver(pid, conn, session, update) do
    params = %{"sessionId" => session, "update" => update}
    send(pid, {:json_rpc, conn, {:notification, "session/update", params}})
    :sys.get_state(pid)
  end

  defp child(params) do
    {pid, %{conn: conn, session_id: root}} = runtime()

    params =
      Map.merge(
        %{
          "rootSessionId" => root,
          "childSessionId" => @child,
          "parentSessionId" => root,
          "depth" => 1
        },
        params
      )

    send(pid, {:json_rpc, conn, {:notification, "opencode/session/child_update", params}})
    :sys.get_state(pid)
  end

  defp says(message, text),
    do: child(%{"type" => "update", "update" => Map.put(text(text), "messageId", message)})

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

  # --- the thread -----------------------------------------------------------------

  defp configure(fake, steps) do
    config = %{"version" => "2.4.5", "turns" => [%{"match" => "", "steps" => steps}]}
    File.write!(Path.join(fake, "config.json"), JSON.encode!(config))
  end

  defp send_message(id, text \\ "go") do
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
  end

  defp respond(answer, request \\ request()["id"]) do
    Orchestration.dispatch(
      Map.merge(answer, %{
        "type" => "runtime-request.respond",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => @tid,
        "requestId" => request
      })
    )
  end

  defp log(fake, key) do
    for line <- File.stream!(Path.join(fake, "log.jsonl")),
        %{^key => _} = entry <- [JSON.decode!(line)],
        do: entry
  end

  # The answers OpenCode got to what it asked: it read them all before another turn.
  defp answers(fake) do
    n = length(runs()) + 1
    send_message("m#{n}")
    await(fn -> ended?(n) end)
    for %{"recv" => %{"result" => _} = answer} <- log(fake, "recv"), do: answer
  end

  defp runs, do: StreamState.list(stream(), "run")
  defp items, do: StreamState.list(stream(), "turn-item")
  defp entry, do: Enum.find(items(), &is_map(&1["retry"]))
  defp request, do: List.first(StreamState.list(stream(), "runtime-request"))
  defp question_item, do: Enum.find(items(), &(&1["requestId"] == request()["id"]))

  # Whether `n` turns ran, and the runtime is done with the last.
  defp ended?(n) do
    length(runs()) == n and Enum.all?(runs(), &(&1["status"] in @ended)) and
      match?({_, %{turn: nil}}, runtime())
  end

  defp call(id) do
    stream()
    |> StreamState.list("subagent")
    |> Enum.find(&(get_in(&1, ["nativeTaskRef", "nativeId"]) == id))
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
