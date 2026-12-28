defmodule HalC2.Acp.ThreadRuntimeTest do
  import HalC2.Test.Shell, only: [sh: 1]
  # Regressions from the review of hal-c2/hal-c2#1265: a prompt error whose JSON-RPC
  # `data` is not a map crashed the runtime in the OpenCode usage-limit check, and
  # the workers-only OpenCode config dropped the user's own config when it came
  # from the instance's environment or the project's.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Orchestration.TurnWatch
  alias HalC2.Test.{CallTrace, Env}

  @moduletag :tmp_dir
  @fake_acp Path.expand("../support/fake_acp.py", __DIR__)
  @instances ~w(opencode grok)

  setup %{tmp_dir: dir} do
    work = Path.join(dir, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    Env.put_app(:home, dir)

    # OpenCode runs through a wrapper that records, per process it starts, the
    # `OPENCODE_CONFIG_CONTENT` it was started with.
    config_log = Path.join(dir, "config.log")
    trace = Path.join(dir, "opencode.log")
    wrapper = Path.join(dir, "fake-opencode")

    File.write!(wrapper, """
    #!/bin/sh
    printf '%s %s\n' "$$" "$OPENCODE_CONFIG_CONTENT" >> #{sh(config_log)}
    export FAKE_ACP_LOG=#{sh(Path.join(dir, "opencode-acp.log"))}
    FAKE_ACP_TRACE=#{sh(trace)} exec python3 -u #{sh(@fake_acp)} "$@"
    """)

    File.chmod!(wrapper, 0o755)

    Env.put_app(:acp_commands, %{
      "opencode" => [wrapper],
      "grok" => [
        "env",
        "FAKE_ACP_TRACE=#{Path.join(dir, "grok.log")}",
        "python3",
        "-u",
        @fake_acp
      ]
    })

    File.write!(Path.join(dir, "config.json"), "{}")
    Env.put_app(:settings_check_ms, nil)
    start_supervised!(HalC2.Settings)
    for id <- @instances, do: HalC2.Acp.forget(id)

    # The workers-only config merge must not read this test machine's own value.
    had = System.get_env("OPENCODE_CONFIG_CONTENT")
    System.delete_env("OPENCODE_CONFIG_CONTENT")

    on_exit(fn ->
      for id <- @instances, do: HalC2.Acp.forget(id)
      if had, do: System.put_env("OPENCODE_CONFIG_CONTENT", had)
    end)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(TurnWatch)
    start_supervised!({Registry, keys: :unique, name: HalC2.Codex.Registry})

    for registry <- [HalC2.Claude.Registry, HalC2.Acp.Registry, HalC2.Pi.Registry],
        do: start_supervised!({Registry, keys: :unique, name: registry}, id: registry)

    start_supervised!({DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one})

    %{work: work, dir: dir, config_log: config_log, trace: trace}
  end

  for {instance, model} <- [{"grok", "grok-4"}, {"opencode", "fake/one"}] do
    test "a #{instance} prompt error with a string `data` fails the turn with its message",
         %{work: work, dir: dir} do
      thread_id = create_thread(work, unquote(instance), unquote(model))
      trace = Path.join(dir, "#{unquote(instance)}.log")

      {:ok, _} = send_message(thread_id, "m1", "wait for me")
      await_statuses(thread_id, ["running"])
      [{runtime, _}] = Registry.lookup(HalC2.Acp.Registry, thread_id)

      fail_waiting(thread_id, trace, %{
        "code" => -32603,
        "message" => "Internal error",
        "data" => "the step blew up"
      })

      await_statuses(thread_id, ["failed"])

      # Grok's failures name their JSON-RPC code; other agents' do not.
      expected =
        if unquote(instance) == "grok", do: "Internal error (-32603)", else: "Internal error"

      sessions = StreamState.list(current(thread_id), "provider-session")
      assert Enum.any?(sessions, &(&1["lastError"] == expected))
      refute Enum.any?(sessions, &(&1["lastErrorClass"] == "usage_limit"))

      # The runtime survived the error and runs the next turn.
      assert [{^runtime, _}] = Registry.lookup(HalC2.Acp.Registry, thread_id)
      {:ok, _} = send_message(thread_id, "m2", "say done")
      await_statuses(thread_id, ["failed", "completed"])
    end
  end

  test "output that is not a protocol message fails the turn, and the next one runs",
       %{work: work} do
    for {instance, model, label} <- [
          {"grok", "grok-4", "Grok"},
          {"opencode", "fake/one", "OpenCode"}
        ] do
      thread_id = create_thread(work, instance, model)
      {:ok, _} = send_message(thread_id, "m1", "wait for me, stray output")
      [run] = await_statuses(thread_id, ["failed"])
      assert run["failure"] == "#{label} sent output that is not a protocol message"

      {:ok, _} = send_message(thread_id, "m2", "say done")
      await_statuses(thread_id, ["failed", "completed"])
    end
  end

  # A crashed runtime fails its turn from `terminate/2`, still stopping its agent: the
  # queued message that failure lets start went to the dying runtime and failed to
  # start, and its error replaced the crash's (main check 50702864003).
  test "a message queued behind a turn whose runtime crashes runs on a new runtime",
       %{work: work} do
    thread_id = create_thread(work, "opencode", "fake/one")
    {:ok, _} = send_message(thread_id, "m1", "wait for me")
    await_statuses(thread_id, ["running"])
    {:ok, _} = send_message(thread_id, "m2", "say done")

    [{crashed, _}] = Registry.lookup(HalC2.Acp.Registry, thread_id)
    ref = Process.monitor(crashed)
    catch_exit(GenServer.call(crashed, :crash))
    assert_receive {:DOWN, ^ref, :process, _, {:function_clause, _}}

    await_statuses(thread_id, ["failed", "completed"])

    assert Enum.any?(
             StreamState.list(current(thread_id), "provider-session"),
             &(&1["lastError"] == "OpenCode's session ended unexpectedly.")
           )

    assert [{runtime, _}] = Registry.lookup(HalC2.Acp.Registry, thread_id)
    assert runtime != crashed
  end

  # A Grok command the agent reports completed with only a non-zero exit in
  # its raw output failed: the plain-`exitCode`-is-not-a-failure reading is
  # Antigravity's alone (its feature asserts it).
  test "a Grok command with a non-zero exit code and no failed status is shown as failed",
       %{work: work} do
    thread_id = create_thread(work, "grok", "grok-4")
    {:ok, _} = send_message(thread_id, "m1", "run a failing command")
    await_statuses(thread_id, ["completed"])

    items = StreamState.list(current(thread_id), "turn-item")

    assert [%{"status" => "failed", "exitCode" => 1, "output" => output}] =
             Enum.filter(
               items,
               &(&1["type"] == "command_execution" and &1["input"] == "make test")
             )

    assert output =~ "boom"
  end

  # Review of #1284: a subagent's tool call dropped what the parent's calls keep.
  describe "a subagent's tool call" do
    alias HalC2.Acp.ThreadRuntime

    test "the agent closed as never finished is interrupted, not failed" do
      call = %{
        "kind" => "execute",
        "status" => "failed",
        "rawInput" => %{"command" => "sleep 9"},
        "_meta" => %{"interrupted" => true}
      }

      assert {"command_execution", "interrupted", _} = ThreadRuntime.child_item(call, %{})
      assert {_, "failed", _} = ThreadRuntime.child_item(Map.delete(call, "_meta"), %{})
    end

    test "an OpenCode command completed with a non-zero metadata exit failed; a plain exitCode did not" do
      call = %{
        "kind" => "execute",
        "status" => "completed",
        "rawInput" => %{"command" => "false"},
        "rawOutput" => %{"output" => "", "metadata" => %{"exit" => 1}}
      }

      assert {"command_execution", "failed", _} = ThreadRuntime.child_item(call, %{})

      plain = Map.put(call, "rawOutput", %{"output" => "", "exitCode" => 1})
      assert {"command_execution", "completed", _} = ThreadRuntime.child_item(plain, %{})
    end

    test "a command keeps its exit code and a file change its line counts" do
      command = %{
        "kind" => "execute",
        "status" => "completed",
        "rawInput" => %{"command" => "make test"},
        "rawOutput" => %{"output" => "boom\n", "exitCode" => 2}
      }

      assert {"command_execution", "completed", %{"exitCode" => 2}} =
               ThreadRuntime.child_item(command, %{})

      edit = %{
        "kind" => "edit",
        "status" => "completed",
        "title" => "Edit a.ex",
        "locations" => [%{"path" => "a.ex"}],
        "rawOutput" => %{"linesAdded" => 4, "linesRemoved" => 1}
      }

      assert {"file_change", "completed", %{"additions" => 4, "deletions" => 1}} =
               ThreadRuntime.child_item(edit, %{})
    end

    test "a file change keeps the diff of every file, and the text beside them as its output" do
      block = &%{"type" => "diff", "path" => &1, "oldText" => "a\n", "newText" => "b\n"}
      text = %{"type" => "content", "content" => %{"type" => "text", "text" => "Changed both."}}

      edit = %{
        "kind" => "edit",
        "status" => "completed",
        "locations" => [%{"path" => "a.ex"}],
        "content" => [block.("a.ex"), text, block.("b.ex")]
      }

      assert {"file_change", "completed", %{"output" => "Changed both."} = fields} =
               ThreadRuntime.child_item(edit, %{})

      assert %{"additions" => 2, "deletions" => 2, "diffStr" => diff} = fields
      assert diff =~ "+++ b/a.ex\n" and diff =~ "+++ b/b.ex\n"

      # A refused edit says why; its text is never taken for a diff.
      failed = %{edit | "status" => "failed", "content" => [text]}

      assert {_, "failed", %{"failure" => "Changed both."} = fields} =
               ThreadRuntime.child_item(failed, %{})

      refute is_map_key(fields, "diffStr")
    end
  end

  # OpenCode's steering keys on the instance's driver, not on the id "opencode":
  # an instance saved under an id of its own still takes a steer mid-turn.
  test "an OpenCode instance with an id of its own takes a steer mid-turn",
       %{work: work, dir: dir} do
    trace = Path.join(dir, "opencode_work.log")
    commands = Application.get_env(:hal_c2, :acp_commands)

    Env.put_app(
      :acp_commands,
      Map.put(commands, "opencode_work", [
        "env",
        "FAKE_ACP_TRACE=#{trace}",
        "python3",
        "-u",
        @fake_acp
      ])
    )

    on_exit(fn -> HalC2.Acp.forget("opencode_work") end)

    update_settings(%{
      "providerInstances" => %{
        "opencode_work" => %{"driver" => "opencode", "enabled" => true}
      }
    })

    assert HalC2.Acp.driver("opencode_work") == "opencode"
    thread_id = create_thread(work, "opencode_work", "fake/one")
    {:ok, _} = send_message(thread_id, "m1", "wait for me")
    [%{"id" => run_id}] = await_statuses(thread_id, ["running"])
    await_waiting_file(thread_id, trace <> ".waiting")

    assert :ok =
             HalC2.Acp.ThreadRuntime.steer(thread_id, run_id, %{
               text: "use the new API",
               attachments: []
             })

    await_message(thread_id, "steered: use the new API")
  end

  # The sandbox blanks the MC's own variables, except those the launch sets itself.
  test "an OpenCode in a sandboxed review is not given the config the MC was started with",
       %{work: work, dir: dir, config_log: config_log, trace: trace} do
    config = JSON.encode!(%{"provider" => %{"own" => %{"options" => %{"apiKey" => "secret"}}}})
    Env.put_system("OPENCODE_CONFIG_CONTENT", config)

    thread_id = create_thread(work, "opencode", "fake/one")
    {:ok, _} = send_message(thread_id, "m1", "wait for me")
    await_waiting_file(thread_id, trace <> ".waiting")
    assert %{"provider" => %{"own" => _}} = session_config(thread_id, dir, config_log)

    [{runtime, _}] = Registry.lookup(HalC2.Acp.Registry, thread_id)
    review = Map.put(:sys.get_state(runtime).turn, :review_sandbox, true)
    GenServer.stop(runtime)
    HalC2.Acp.ThreadRuntime.start_turn(thread_id, review)

    assert session_config(thread_id, dir, config_log) == %{
             "permission" => %{"external_directory" => "allow"}
           }
  end

  test "an OpenCode in a sandboxed review is not offered to ask the user",
       %{work: work, dir: dir, trace: trace} do
    thread_id = create_thread(work, "opencode", "fake/one")
    {:ok, _} = send_message(thread_id, "m1", "wait for me")
    await_waiting_file(thread_id, trace <> ".waiting")
    assert %{"elicitation" => %{"form" => _, "url" => _}} = last_capabilities(dir)

    [{runtime, _}] = Registry.lookup(HalC2.Acp.Registry, thread_id)
    review = Map.put(:sys.get_state(runtime).turn, :review_sandbox, true)
    GenServer.stop(runtime)
    HalC2.Acp.ThreadRuntime.start_turn(thread_id, review)

    capabilities = last_capabilities(dir)
    assert %{"opencode/child-session-updates" => true} = capabilities["_meta"]
    refute Map.has_key?(capabilities, "elicitation")
  end

  test "an OpenCode config from the instance keeps its settings when its task tool is denied",
       %{work: work, dir: dir, config_log: config_log} do
    start_supervised!(HalC2.Mcp)

    update_settings(%{
      "nativeSubagents" => "hal-c2",
      "providerInstances" => %{
        "opencode" => %{
          "driver" => "opencode",
          "enabled" => true,
          "environment" => [
            %{
              "name" => "OPENCODE_CONFIG_CONTENT",
              "value" =>
                JSON.encode!(%{"theme" => "from-instance", "permission" => %{"edit" => "allow"}})
            }
          ]
        }
      }
    })

    thread_id = create_thread(work, "opencode", "fake/one")
    {:ok, _} = send_message(thread_id, "m1", "say done")
    await_statuses(thread_id, ["completed"])

    assert session_config(thread_id, dir, config_log) == %{
             "theme" => "from-instance",
             "permission" => %{
               "edit" => "allow",
               "task" => "deny",
               "external_directory" => "allow"
             }
           }
  end

  test "an OpenCode config from the project keeps its settings when its task tool is denied",
       %{work: work, dir: dir, config_log: config_log} do
    start_supervised!(HalC2.Mcp)

    config = JSON.encode!(%{"theme" => "from-project", "permission" => %{"edit" => "allow"}})
    File.write!(Path.join(work, ".env"), "OPENCODE_CONFIG_CONTENT=#{config}\n")

    update_settings(%{
      "nativeSubagents" => "hal-c2",
      "projectSettingsOverrides" => %{"project-1" => %{"projectEnvironment" => "dotenv"}}
    })

    thread_id = create_thread(work, "opencode", "fake/one")
    {:ok, _} = send_message(thread_id, "m1", "say done")
    await_statuses(thread_id, ["completed"])

    assert session_config(thread_id, dir, config_log) == %{
             "theme" => "from-project",
             "permission" => %{
               "edit" => "allow",
               "task" => "deny",
               "external_directory" => "allow"
             }
           }
  end

  # Upstream #35401: a subagent asks about work outside the project by its own agent's
  # rules, and OpenCode 1 never forwards that ask, so Full access allows it in the
  # config OpenCode starts with; no other mode does, and a rule of the user's own holds.
  describe "work outside the project in the config OpenCode starts with" do
    test "is allowed in Full access", %{work: work, dir: dir, config_log: config_log} do
      thread_id = create_thread(work, "opencode", "fake/one")
      {:ok, _} = send_message(thread_id, "m1", "say done")
      await_statuses(thread_id, ["completed"])

      assert session_config(thread_id, dir, config_log) == %{
               "permission" => %{"external_directory" => "allow"}
             }
    end

    test "is left to OpenCode in approval required",
         %{work: work, dir: dir, config_log: config_log} do
      thread_id = create_thread(work, "opencode", "fake/one", "approval-required")
      {:ok, _} = send_message(thread_id, "m1", "say done")
      await_statuses(thread_id, ["completed"])

      assert session_config(thread_id, dir, config_log) == nil
    end

    test "keeps the user's own rule, and allows their \"ask\"",
         %{work: work, dir: dir, config_log: config_log} do
      for {own, started} <- [
            {%{"external_directory" => %{"/secrets/*" => "deny"}},
             %{"external_directory" => %{"/secrets/*" => "deny"}}},
            {%{"external_directory" => "deny"}, %{"external_directory" => "deny"}},
            {%{"external_directory" => "ask"}, %{"external_directory" => "allow"}},
            {%{"*" => "deny"}, %{"*" => "deny"}},
            {"deny", %{"*" => "deny"}},
            {"ask", %{"*" => "ask", "external_directory" => "allow"}}
          ] do
        config = JSON.encode!(%{"permission" => own})

        update_settings(%{
          "providerInstances" => %{
            "opencode" => %{
              "driver" => "opencode",
              "enabled" => true,
              "environment" => [%{"name" => "OPENCODE_CONFIG_CONTENT", "value" => config}]
            }
          }
        })

        thread_id = create_thread(work, "opencode", "fake/one")
        {:ok, _} = send_message(thread_id, "m1", "say done")
        await_statuses(thread_id, ["completed"])

        assert session_config(thread_id, dir, config_log) == %{"permission" => started}
      end
    end
  end

  test "a connection killed during a session load ends the turn without waiting out the load",
       %{work: work} do
    # The fake never answers `session/load`, and offers no `session/resume`.
    fake_env(%{
      "FAKE_ACP_CAPS" => ~s({"loadSession": true, "sessionCapabilities": {}}),
      "FAKE_ACP_HANG_LOAD" => "1"
    })

    thread_id = create_thread(work, "opencode", "fake/one")
    {:ok, _} = send_message(thread_id, "m1", "say done")
    await_statuses(thread_id, ["completed"])

    # The next turn starts a new process, which loads the recorded session.
    [{first, _}] = Registry.lookup(HalC2.Acp.Registry, thread_id)
    first_ref = Process.monitor(first)
    GenServer.stop(first)
    assert_receive {:DOWN, ^first_ref, :process, ^first, _}

    # Trace the load request: it names the connection and says the runtime is now
    # blocked waiting for the reply.
    CallTrace.calls({HalC2.JsonRpc.Connection, :ask, 4}, [[:_, "session/load", :_, :_]])

    # Dispatching the turn waits on the runtime, so it runs apart from the test.
    dispatch = Task.async(fn -> send_message(thread_id, "m2", "say done") end)

    assert_receive {:trace, runtime, :call, {_, :ask, [conn, "session/load", _, _]}}, 10_000
    ref = Process.monitor(runtime)

    # Killed, so its terminate never runs and no `:json_rpc` close message is sent:
    # only the link's exit tells the runtime.
    Process.exit(conn, :kill)

    # Well inside the load's 90 s wait the runtime has given up on it and answers again.
    assert {:ok, _} = Task.await(dispatch, 5_000)
    assert %{replaying: false} = :sys.get_state(runtime, 5_000)
    await_statuses(thread_id, ["completed", "failed"])
    refute_received {:DOWN, ^ref, :process, ^runtime, _}
  end

  # hal-c2#1737: a stop that came while the session opened waited behind the opening,
  # and the agent got the prompt and then a cancel.
  for instance <- @instances do
    test "a #{instance} turn stopped while its session opens never sends the prompt",
         %{work: work, dir: dir} do
      hold = Path.join(dir, "hold-open")
      File.write!(hold, "")
      fake_env(%{"FAKE_ACP_HOLD_OPEN" => hold})

      thread_id = create_thread(work, unquote(instance), "default")
      trace = Path.join(dir, "#{unquote(instance)}.log")
      CallTrace.calls({HalC2.JsonRpc.Connection, :call, 4}, [[:_, "session/new", :_, :_]])

      # Starting the turn waits on the opening the fake holds, so it runs aside.
      sending = Task.async(fn -> send_message(thread_id, "m1", "never sent") end)
      assert_receive {:trace, _runtime, :call, {_, :call, [_, "session/new", _, _]}}, 10_000

      stop =
        Task.async(fn ->
          Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => thread_id})
        end)

      await_interrupt_request(thread_id)
      File.rm!(hold)

      assert {:ok, _} = Task.await(sending, 10_000)
      assert {:ok, _} = Task.await(stop, 10_000)
      await_statuses(thread_id, ["interrupted"])

      methods =
        for line <- String.split(File.read!(trace), "\n", trim: true),
            do: get_in(JSON.decode!(line), ["in", "method"])

      assert "session/new" in methods
      refute "session/prompt" in methods
      refute "session/cancel" in methods

      # The session it opened takes the next turn.
      {:ok, _} = send_message(thread_id, "m2", "say done")
      await_statuses(thread_id, ["interrupted", "completed"])
    end
  end

  # Upstream #36122: Copilot answers a prompt only once its background shells exit, and
  # says it is idle when its reply is done.
  test "Copilot's own idle ends the turn it started on, and no other idle does",
       %{work: work, dir: dir} do
    thread_id = registry_thread(work, dir, "github-copilot-cli", "full-access")
    {:ok, _} = send_message(thread_id, "m1", "wait for me")
    await_statuses(thread_id, ["running"])
    [{runtime, _}] = Registry.lookup(HalC2.Acp.Registry, thread_id)

    # Late, from the turn before: Copilot has not started on this prompt.
    assert copilot(runtime, "assistant.idle") == :running
    assert copilot(runtime, "assistant.turn_start", %{"agentId" => "sub-1"}) == :running
    assert copilot(runtime, "assistant.idle") == :running
    assert copilot(runtime, "assistant.turn_start") == :running
    assert copilot(runtime, "assistant.idle", %{"agentId" => "sub-1"}) == :running
    assert copilot(runtime, "assistant.idle", %{"sessionId" => "another"}) == :running
    assert copilot(runtime, "assistant.idle", %{"data" => %{"aborted" => true}}) == :running
    assert copilot(runtime, "assistant.idle") == :ended
    await_statuses(thread_id, ["completed"])

    # The next turn waits for a start of its own.
    {:ok, _} = send_message(thread_id, "m2", "wait for me")
    await_statuses(thread_id, ["completed", "running"])
    assert copilot(runtime, "assistant.idle") == :running
    assert copilot(runtime, "assistant.turn_start") == :running
    assert copilot(runtime, "assistant.idle") == :ended
    await_statuses(thread_id, ["completed", "completed"])
  end

  test "another registry agent's idle event ends no turn", %{work: work, dir: dir} do
    thread_id = registry_thread(work, dir, "acme", "full-access")
    {:ok, _} = send_message(thread_id, "m1", "wait for me")
    await_statuses(thread_id, ["running"])
    [{runtime, _}] = Registry.lookup(HalC2.Acp.Registry, thread_id)

    assert copilot(runtime, "assistant.turn_start") == :running
    assert copilot(runtime, "assistant.idle") == :running
  end

  # Upstream #26647: Devin asks by tool call id alone.
  test "a permission asked by tool call alone names what the agent announced under it",
       %{work: work, dir: dir} do
    for {announced, kind, prompt} <- [
          {%{
             "title" => "Run build",
             "kind" => "execute",
             "rawInput" => %{"command" => "python3 build.py"}
           }, "command", "python3 build.py"},
          {%{
             "title" => "Edit notes.md",
             "kind" => "edit",
             "locations" => [%{"path" => "notes.md"}]
           }, "file-change", "notes.md"}
        ] do
      thread_id = registry_thread(work, dir, "acme", "approval-required")

      ask = %{
        "toolCall" => announced,
        "bare" => true,
        "options" => [%{"optionId" => "allow", "name" => "Allow", "kind" => "allow_once"}]
      }

      {:ok, _} = send_message(thread_id, "m1", "permit " <> JSON.encode!(ask))
      request = await_request(thread_id)
      items = thread_id |> current() |> StreamState.list("turn-item")
      asked = Enum.find(items, &(&1["requestId"] == request["id"]))
      assert {request["kind"], asked["prompt"]} == {kind, prompt}
    end
  end

  describe "an approval asked as a form" do
    @mark %{"codex_approval_kind" => "mcp_tool_call"}

    defp ask_form(fields), do: "ask elicitation/create " <> JSON.encode!(form(fields))

    defp form(fields) do
      Map.merge(
        %{
          "mode" => "form",
          "message" => "Allow the docs server to run tool search?",
          "requestedSchema" => %{"type" => "object", "properties" => %{}}
        },
        fields
      )
    end

    # What the agent got back for its forms, in order.
    defp form_answers(dir) do
      for line <- File.stream!(Path.join(dir, "registry.log")),
          %{"event" => "response", "id" => "ask-" <> _} = answer <- [JSON.decode!(line)],
          do: answer["result"]
    end

    defp decide(thread_id, answer) do
      request = await_request(thread_id)

      {:ok, _} =
        Orchestration.dispatch(
          Map.merge(
            %{
              "type" => "runtime-request.respond",
              "threadId" => thread_id,
              "requestId" => request["id"]
            },
            answer
          )
        )

      request
    end

    test "is decided as any other, and remembered for the session", %{work: work, dir: dir} do
      thread_id = registry_thread(work, dir, "acme", "approval-required")
      marked = ask_form(%{"_meta" => @mark})

      other =
        ask_form(%{"_meta" => @mark, "message" => "Allow the docs server to run tool drop?"})

      for {text, decision, runs} <- [
            {marked, "decline", 1},
            {marked, "cancel", 2},
            {marked, "acceptForSession", 3},
            # Allowed by the answer before it, which covers this tool alone.
            {marked, nil, 4},
            {other, "accept", 5}
          ] do
        {:ok, _} = send_message(thread_id, "m#{runs}", text)
        if decision, do: decide(thread_id, %{"decision" => decision})
        await_statuses(thread_id, List.duplicate("completed", runs))
      end

      accept = %{"action" => "accept", "content" => %{}}

      assert form_answers(dir) == [
               %{"action" => "decline"},
               %{"action" => "cancel"},
               Map.put(accept, "_meta", %{"persist" => "session"}),
               accept,
               accept
             ]

      requests = thread_id |> current() |> StreamState.list("runtime-request")
      assert length(requests) == 4
      assert Enum.all?(requests, &(&1["kind"] == "permission"))
    end

    test "is a question in full access without the mark, or with something to fill in",
         %{work: work, dir: dir} do
      thread_id = registry_thread(work, dir, "acme", "full-access")

      schema = %{
        "type" => "object",
        "properties" => %{"go" => %{"type" => "boolean", "title" => "Go ahead"}}
      }

      for {fields, runs} <- [
            {%{"requestedSchema" => schema}, 1},
            {%{"requestedSchema" => schema, "_meta" => @mark}, 2}
          ] do
        {:ok, _} = send_message(thread_id, "m#{runs}", ask_form(fields))
        request = decide(thread_id, %{"answers" => %{"go" => "No"}})
        assert request["kind"] == "user_input"
        await_statuses(thread_id, List.duplicate("completed", runs))
      end

      # Worded as an approval and nothing more, it is no question the user could answer.
      {:ok, _} = send_message(thread_id, "m3", ask_form(%{}))
      await_statuses(thread_id, List.duplicate("completed", 3))

      no = %{"action" => "accept", "content" => %{"go" => false}}
      assert form_answers(dir) == [no, no, %{"action" => "decline"}]
    end

    test "ends with the turn the user stops, as a question does", %{work: work, dir: dir} do
      thread_id = registry_thread(work, dir, "acme", "approval-required")
      field = %{"properties" => %{"name" => %{"type" => "string"}}}

      for {fields, answer, runs} <- [
            {%{"_meta" => @mark}, %{"decision" => "accept"}, 1},
            {%{"requestedSchema" => field}, %{"answers" => %{"name" => "Ada"}}, 2}
          ] do
        {:ok, _} = send_message(thread_id, "m#{runs}", ask_form(fields))
        %{"id" => request} = await_request(thread_id)
        {:ok, _} = Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => thread_id})
        await_statuses(thread_id, List.duplicate("interrupted", runs))

        assert StreamState.get(current(thread_id), "runtime-request")[request]["status"] ==
                 "cancelled"

        # Too late: the agent has its one answer.
        late = %{"type" => "runtime-request.respond", "threadId" => thread_id}
        Orchestration.dispatch(late |> Map.put("requestId", request) |> Map.merge(answer))
        assert form_answers(dir) == List.duplicate(%{"action" => "cancel"}, runs)
      end
    end
  end

  test "an update without what it is about is left out of the turn and logged once",
       %{work: work, dir: dir} do
    thread_id = registry_thread(work, dir, "acme", "full-access")
    usage = %{"sessionUpdate" => "usage_update", "cost" => "private"}

    updates = [
      reply("Half "),
      usage,
      %{"sessionUpdate" => "agent_message_chunk", "content" => "private"},
      "private",
      usage,
      reply("done.")
    ]

    log =
      capture_log(fn ->
        {:ok, _} = send_message(thread_id, "m1", "wait for me")
        await_statuses(thread_id, ["running"])
        [{runtime, _}] = Registry.lookup(HalC2.Acp.Registry, thread_id)
        for update <- updates, do: deliver(runtime, %{"update" => update})
        for params <- [nil, "private", %{}], do: deliver(runtime, params)
        assert %{turn: %{}} = :sys.get_state(runtime)
      end)

    assert said(thread_id) == ["Half done."]

    assert Regex.scan(~r/registry sent an update that was dropped: (.*) for method/, log)
           |> Enum.map(&List.last/1) == [
             ~s("update.used" is missing),
             ~s("update.content" is not valid),
             ~s("update" is not valid),
             ~s("params" is not valid),
             ~s("update" is missing)
           ]

    refute log =~ "private"
  end

  # Upstream #25704.
  test "Mistral Vibe's retries count up on one row", %{work: work, dir: dir} do
    thread_id = registry_thread(work, dir, "mistral-vibe", "full-access")
    {:ok, _} = send_message(thread_id, "m1", "wait for me")
    await_statuses(thread_id, ["running"])
    [{runtime, _}] = Registry.lookup(HalC2.Acp.Registry, thread_id)
    %{conn: conn, session_id: session} = :sys.get_state(runtime)

    retried = fn session, detail ->
      params = %{"sessionId" => session, "category" => "server_error", "detail" => detail}
      send(runtime, {:json_rpc, conn, {:notification, "_session/retrying", params}})
      :sys.get_state(runtime)

      for %{"type" => "error"} = item <- StreamState.list(current(thread_id), "turn-item"),
          do: {item["retry"]["attempt"], item["failure"]["message"]}
    end

    assert retried.(session, "Overloaded.") == [{1, "Overloaded."}]
    assert retried.("another", "Not ours.") == [{1, "Overloaded."}]
    assert retried.(session, "Still overloaded.") == [{2, "Still overloaded."}]
  end

  test "a turn the agent cancels keeps its checkpoint", %{work: work, dir: dir} do
    thread_id = registry_thread(work, dir, "acme", "full-access")
    {:ok, _} = send_message(thread_id, "m1", "stop because cancelled")
    [run] = await_statuses(thread_id, ["cancelled"])

    assert [%{"status" => "ready"}] =
             for(
               %{"runId" => id} = checkpoint <- StreamState.list(current(thread_id), "checkpoint"),
               id == run["id"],
               do: checkpoint
             )
  end

  test "a session notice is an item of its own, and the message goes on past it",
       %{work: work, dir: dir} do
    thread_id = registry_thread(work, dir, "acme", "full-access")
    {:ok, _} = send_message(thread_id, "m1", "wait for me")
    await_statuses(thread_id, ["running"])
    [{runtime, _}] = Registry.lookup(HalC2.Acp.Registry, thread_id)
    notice = %{"sessionUpdate" => "notice", "severity" => "warning"}
    skipped = Map.merge(notice, %{"title" => " Skill skipped ", "description" => " No name. "})

    for update <- [
          reply("Half "),
          skipped,
          skipped,
          Map.put(notice, "title", String.duplicate("é", 2_000)),
          Map.merge(notice, %{"title" => "  ", "description" => "Untold"}),
          reply("done.")
        ],
        do: deliver(runtime, %{"update" => update})

    :sys.get_state(runtime)
    assert said(thread_id) == ["Half done."]

    notices =
      for %{"type" => "system_notice"} = item <-
            thread_id
            |> current()
            |> StreamState.list("turn-item")
            |> Enum.sort_by(& &1["ordinal"]),
          # The MC's own notice, that the agent reads the project's configuration.
          item["title"] != "Project configuration not deferred",
          do: {item["title"], item["message"], item["status"]}

    long = String.duplicate("é", 1_024)
    told = {"Skill skipped", "Skill skipped\n\nNo name.", "completed"}
    assert notices == [told, told, {long, long, "completed"}]
  end

  defp reply(text) do
    %{
      "sessionUpdate" => "agent_message_chunk",
      "messageId" => "m1",
      "content" => %{"type" => "text", "text" => text}
    }
  end

  # Plays a session update of the agent's as the connection delivers it.
  defp deliver(runtime, params) do
    %{conn: conn, session_id: session} = :sys.get_state(runtime)
    params = if is_map(params), do: Map.put(params, "sessionId", session), else: params
    send(runtime, {:json_rpc, conn, {:notification, "session/update", params}})
  end

  defp said(thread_id) do
    [{runtime, _}] = Registry.lookup(HalC2.Acp.Registry, thread_id)
    # Text is written in batches: the turn's end writes the last.
    {:ok, _} = Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => thread_id})
    await_statuses(thread_id, ["interrupted"])
    :sys.get_state(runtime)

    for %{"type" => "assistant_message", "text" => text} <-
          StreamState.list(current(thread_id), "turn-item"),
        do: text
  end

  # A thread on a registry instance of `agent`, run by the fake Acme agent.
  defp registry_thread(work, dir, agent, mode) do
    fake = Path.expand("../support/fake_acme_agent.py", __DIR__)
    commands = Application.get_env(:hal_c2, :acp_commands)
    run = ["python3", "-u", fake, "--control", dir, "--name", "registry"]
    Env.put_app(:acp_commands, Map.put(commands, "registry", run))
    on_exit(fn -> HalC2.Acp.forget("registry") end)

    update_settings(%{
      "providerInstances" => %{
        "registry" => %{
          "driver" => "acpRegistry",
          "enabled" => true,
          "config" => %{"agentId" => agent}
        }
      }
    })

    create_thread(work, "registry", "acme/fast", mode)
  end

  # Plays one of Copilot's session events as the connection delivers it; whether the
  # turn still runs after it.
  defp copilot(runtime, type, fields \\ %{}) do
    %{conn: conn, session_id: session} = :sys.get_state(runtime)
    params = Map.merge(%{"sessionId" => session, "type" => type}, fields)
    note = {:notification, "github.com/copilot/sessionEvent", params}
    send(runtime, {:json_rpc, conn, note})
    if :sys.get_state(runtime).turn, do: :running, else: :ended
  end

  defp await_request(thread_id) do
    requests = thread_id |> current() |> StreamState.list("runtime-request")

    Enum.find(requests, &(&1["status"] == "pending")) ||
      receive do
        {:hal_c2_stream, ^thread_id, _} -> await_request(thread_id)
      after
        10_000 -> flunk("nothing was asked")
      end
  end

  defp await_interrupt_request(thread_id) do
    requested =
      thread_id
      |> current()
      |> StreamState.list("turn-item")
      |> Enum.any?(&(&1["type"] == "run_interrupt_request"))

    unless requested do
      receive do
        {:hal_c2_stream, ^thread_id, _} -> await_interrupt_request(thread_id)
      after
        10_000 -> flunk("the stop was never recorded")
      end
    end
  end

  # The config the thread's own OpenCode process (its connection's pid) started with.
  # What HAL-C2 offered the last OpenCode it started.
  defp last_capabilities(dir) do
    Path.join(dir, "opencode-acp.log")
    |> File.stream!()
    |> Stream.map(&JSON.decode!/1)
    |> Enum.filter(&(&1["method"] == "env"))
    |> List.last()
    |> Map.fetch!("capabilities")
  end

  defp session_config(thread_id, _dir, config_log) do
    [{runtime, _}] = Registry.lookup(HalC2.Acp.Registry, thread_id)
    pid = HalC2.JsonRpc.Connection.os_pid(:sys.get_state(runtime).conn)

    recorded =
      config_log
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Map.new(fn line ->
        [os_pid, json] = String.split(line, " ", parts: 2)
        {String.to_integer(os_pid), json}
      end)

    case recorded[pid] do
      json when json in [nil, ""] -> nil
      json -> JSON.decode!(json)
    end
  end

  # Fails the fake's waiting prompt with `error`, as the provider features do
  # (`fail_waiting/2` in `opencode_steps.exs`).
  defp fail_waiting(thread_id, trace, error) do
    await_waiting_file(thread_id, trace <> ".waiting")
    File.write!(trace <> ".stop", JSON.encode!(error))
    {_, 0} = System.cmd("kill", ["-USR1", File.read!(trace <> ".waiting")])
  end

  # A plugin's thread kept to its tools (an unsandboxed code review) gets HAL-C2's
  # server of those tools alone, and its prompt says nothing of orchestration.
  test "an agent kept to its plugin's tools gets that server and no orchestration instructions",
       %{work: work, dir: dir} do
    start_supervised!(HalC2.Mcp)
    thread_id = "thread-#{System.unique_integer([:positive])}"
    :ok = HalC2.Streams.subscribe(thread_id, self(), nil)

    {:ok, _} =
      Orchestration.launch_thread(
        %{
          "commandId" => "cmd-#{thread_id}",
          "threadId" => thread_id,
          "projectId" => "project-1",
          "title" => "Review",
          "modelSelection" => %{"instanceId" => "grok", "model" => "grok-4"},
          "runtimeMode" => "full-access",
          "interactionMode" => "default",
          "workspaceStrategy" => %{"type" => "existing_worktree", "worktreePath" => work},
          "initialMessage" => %{"messageId" => "m1", "text" => "say done", "attachments" => []}
        },
        plugin: %{"id" => "code-review", "kind" => "review", "tools" => "plugin"}
      )

    await_statuses(thread_id, ["completed"])
    assert %{report: true, authorization: auth} = HalC2.Mcp.current(thread_id, "grok")

    trace =
      for line <- File.stream!(Path.join(dir, "grok.log")),
          %{"in" => %{"method" => method, "params" => params}} <- [JSON.decode!(line)],
          do: {method, params}

    assert [servers] = for({"session/new", p} <- trace, do: p["mcpServers"])
    assert JSON.encode!(servers) =~ auth
    assert [prompt] = for({"session/prompt", p} <- trace, do: JSON.encode!(p["prompt"]))
    assert prompt =~ "say done"
    refute prompt =~ "hal_c2_orchestration_instructions"
  end

  defp await_waiting_file(thread_id, path) do
    if File.exists?(path) do
      :ok
    else
      receive do
        {:hal_c2_stream, ^thread_id, _} -> await_waiting_file(thread_id, path)
      after
        5_000 -> flunk("the fake never noted its waiting prompt in #{path}")
      end
    end
  end

  defp await_message(thread_id, text) do
    found =
      thread_id
      |> current()
      |> StreamState.list("message")
      |> Enum.any?(&(&1["role"] == "assistant" and &1["text"] =~ text))

    unless found do
      receive do
        {:hal_c2_stream, ^thread_id, _} -> await_message(thread_id, text)
      after
        10_000 -> flunk("no assistant message said #{inspect(text)}")
      end
    end
  end

  # Starts this test's agents with the fake's settings in `vars`, and no one else's.
  defp fake_env(vars) do
    env = for {name, value} <- vars, do: "#{name}=#{value}"

    Env.put_app(
      :acp_commands,
      Map.new(Application.fetch_env!(:hal_c2, :acp_commands), fn {id, command} ->
        {id, ["env" | env] ++ command}
      end)
    )
  end

  defp update_settings(changes) do
    {settings, version} = HalC2.Settings.get()
    {:ok, _} = HalC2.Settings.put(Map.merge(settings, changes), version)
  end

  defp create_thread(work, instance, model, mode \\ "full-access") do
    thread_id = "thread-#{System.unique_integer([:positive])}"
    :ok = HalC2.Streams.subscribe(thread_id, self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => thread_id,
        "projectId" => "project-1",
        "title" => "Turns",
        "modelSelection" => %{"instanceId" => instance, "model" => model},
        "runtimeMode" => mode,
        "interactionMode" => "default",
        "worktreePath" => work
      })

    thread_id
  end

  defp send_message(thread_id, message_id, text) do
    Orchestration.dispatch(%{
      "type" => "message.dispatch",
      "threadId" => thread_id,
      "messageId" => message_id,
      "text" => text,
      "attachments" => [],
      "dispatchMode" => %{"type" => "queue_after_active"}
    })
  end

  defp current(thread_id), do: HalC2.Streams.Server.state(HalC2.Streams.ensure(thread_id))

  defp statuses(thread_id) do
    thread_id
    |> current()
    |> StreamState.list("run")
    |> Enum.sort_by(& &1["ordinal"])
    |> Enum.map(& &1["status"])
  end

  # Waits until the thread's runs, in order, have these statuses; returns the runs.
  defp await_statuses(thread_id, expected) do
    runs =
      thread_id
      |> current()
      |> StreamState.list("run")
      |> Enum.sort_by(& &1["ordinal"])

    if Enum.map(runs, & &1["status"]) == expected do
      runs
    else
      receive do
        {:hal_c2_stream, ^thread_id, _} -> await_statuses(thread_id, expected)
      after
        10_000 ->
          flunk("runs never reached #{inspect(expected)}, at #{inspect(statuses(thread_id))}")
      end
    end
  end
end
