defmodule HalC2.Steps.Timeline.ToolCalls do
  @moduledoc """
  Steps for `features/timeline/tool-calls.feature`. The three turns each write one file
  with the fake Codex: "turn-1.txt", "turn-2.txt", "turn-3.txt". The ACP agent is the
  scripted fake (`HalC2.Test.FakeAcp`) standing in for OpenCode.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.FakeAcp
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  # What the agent's tool call carries, by its ACP kind.
  @acp_calls %{
    "read" => %{
      "title" => "Read src/app.ts",
      "locations" => [%{"path" => "src/app.ts"}],
      "rawInput" => %{"path" => "src/app.ts"}
    },
    "search" => %{"title" => "Search for TODO", "rawInput" => %{"pattern" => "TODO"}},
    "fetch" => %{
      "title" => "Fetch the docs",
      "rawInput" => %{"url" => "https://example.com/docs"}
    }
  }

  step "a thread with three finished turns", context do
    World.finished_turns(
      context,
      World.current(context),
      for(n <- 1..3, do: "write turn-#{n}.txt")
    )
  end

  step "a client asks for the diff of the second turn", context do
    {result, context} =
      World.call!(context, "orchestration.getTurnDiff", %{
        "threadId" => World.thread_id(context, World.current(context)),
        "fromTurnCount" => 1,
        "toTurnCount" => 2
      })

    Map.put(context, :diff, result)
  end

  step "it receives the changes made during the second turn", context do
    assert %{"fromTurnCount" => 1, "toTurnCount" => 2, "diff" => diff} = context.diff
    assert changed_files(diff) == ["turn-2.txt"]
    assert diff =~ "+write turn-2.txt"
    context
  end

  step "a client asks for the whole thread's diff", context do
    {result, context} =
      World.call!(context, "orchestration.getFullThreadDiff", %{
        "threadId" => World.thread_id(context, World.current(context)),
        "toTurnCount" => 3
      })

    Map.put(context, :diff, result)
  end

  step "it receives the changes from before the first turn to after the last", context do
    assert %{"fromTurnCount" => 0, "toTurnCount" => 3, "diff" => diff} = context.diff
    assert changed_files(diff) == ["turn-1.txt", "turn-2.txt", "turn-3.txt"]
    context
  end

  # The turn removes a file the one before it wrote and adds the rest, so it has both
  # added and removed lines. A client follows the thread meanwhile.
  step "a turn changed {int} files", %{args: [count]} = context do
    thread = World.current(context)
    context = World.finished_turns(context, thread, ["write old.txt"])
    client = context |> World.client() |> Mc.sub(71, thread_shape(context, thread))
    {_, client} = Mc.await(client, &(&1["t"] == "snapshot" and &1["id"] == 71 and &1["done"]))

    context
    |> World.put_client(client)
    |> World.finished_turns(thread, ["swap old.txt for #{count - 1} files"])
    |> Map.put(:changed, count)
  end

  # As events while it followed the thread, and as a snapshot when it opens it after.
  step "a client receives the turn's checkpoint", context do
    {live, client} = live_checkpoints(World.client(context), %{})

    # Another client, as a socket follows a thread once.
    other =
      context
      |> World.client("phone")
      |> Mc.sub(72, thread_shape(context, World.current(context)))

    {opened, other} = snapshot_checkpoints(other, %{})

    context
    |> World.put_client(client)
    |> World.put_client("phone", other)
    |> Map.put(:checkpoints, live: live, opened: opened)
  end

  step "it lists at most {int} of the changed files", %{args: [most]} = context do
    for {how, checkpoints} <- context.checkpoints, {kind, checkpoint} <- checkpoints do
      assert length(checkpoint["files"]) == most, "#{how} #{kind}"
      assert %{"path" => "many/" <> _, "additions" => 1} = hd(checkpoint["files"])
    end

    context
  end

  step "it carries the totals of all {int} files and their added and removed lines",
       %{args: [count]} = context do
    # Every new file has one line, and the removed one had one.
    totals = %{"count" => count, "additions" => count - 1, "deletions" => 1}

    for {how, checkpoints} <- context.checkpoints,
        {kind, checkpoint} <- checkpoints,
        do: assert(checkpoint["filesTotal"] == totals, "#{how} #{kind}")

    context
  end

  step "the full list is still kept for the turn's diff", context do
    thread = World.current(context)
    state = World.state(context, thread)

    for kind <- ["checkpoint", "turn-item"] do
      kept = state |> StreamState.list(kind) |> Enum.filter(&many?/1)
      assert [%{"files" => files} = checkpoint] = kept
      assert length(files) == context.changed
      refute Map.has_key?(checkpoint, "filesTotal")
    end

    {%{"diff" => diff}, context} =
      World.call!(context, "orchestration.getTurnDiff", %{
        "threadId" => World.thread_id(context, thread),
        "fromTurnCount" => 1,
        "toTurnCount" => 2
      })

    assert length(changed_files(diff)) == context.changed
    context
  end

  step "an ACP agent's tool call is of kind {string}", %{args: [kind]} = context do
    call = Map.merge(Map.fetch!(@acp_calls, kind), %{"toolCallId" => "call-1", "kind" => kind})

    turn = %{
      "match" => "use the tool",
      "steps" => [
        %{"update" => Map.merge(call, %{"sessionUpdate" => "tool_call", "status" => "pending"})},
        %{
          "update" => %{
            "sessionUpdate" => "tool_call_update",
            "toolCallId" => "call-1",
            "status" => "completed",
            "content" => [
              %{"type" => "content", "content" => %{"type" => "text", "text" => "export {}"}}
            ]
          }
        },
        %{"text" => "Done."}
      ]
    }

    context
    |> FakeAcp.install("opencode", %{"turns" => [turn | FakeAcp.turns()]}, enabled: true)
    |> FakeAcp.thread("Agent work")
  end

  # The announcement has nothing but the kind, with the input as text for a search
  # (an agent may send that); the input comes with a later update.
  step ~r/^an ACP agent announces a call of kind "(?<kind>read|search)" and names its input (?<at>while it runs|when it finishes)$/,
       %{args: [kind, at]} = context do
    named = Map.delete(Map.fetch!(@acp_calls, kind), "title")
    update = %{"sessionUpdate" => "tool_call_update", "toolCallId" => "call-1"}
    announced = if kind == "search", do: %{"rawInput" => ""}, else: %{}

    updates =
      case at do
        "while it runs" ->
          [
            Map.merge(update, Map.put(named, "status", "in_progress")),
            Map.put(update, "status", "completed")
          ]

        "when it finishes" ->
          [Map.merge(update, Map.put(named, "status", "completed"))]
      end

    turn = %{
      "match" => "use the tool",
      "steps" =>
        [
          %{
            "update" =>
              Map.merge(announced, %{
                "sessionUpdate" => "tool_call",
                "toolCallId" => "call-1",
                "kind" => kind,
                "title" => kind,
                "status" => "pending"
              })
          }
        ] ++ Enum.map(updates, &%{"update" => &1}) ++ [%{"text" => "Done."}]
    }

    context
    |> FakeAcp.install("opencode", %{"turns" => [turn | FakeAcp.turns()]}, enabled: true)
    |> FakeAcp.thread("Agent work")
  end

  # Kimi Code's calls as `packages/acp-server/src/events-map.ts` sends them: created
  # from the first streamed arguments under the tool's name, the arguments' JSON text
  # as the content while they stream, then the whole input under the call's
  # description, and the result at the end.
  @kimi_args %{
    "Bash" => %{"command" => "ls -la", "description" => "List the files"},
    "Read" => %{"path" => "src/app.ts"},
    "Grep" => %{"pattern" => "TODO", "path" => "src"},
    "Write" => %{"path" => "notes.md", "content" => "hi"}
  }

  @kimi_kinds %{"Bash" => "execute", "Read" => "read", "Grep" => "read", "Write" => "edit"}

  step "Kimi streams a {string} call's arguments while it runs", %{args: [tool]} = context do
    input = Map.fetch!(@kimi_args, tool)
    args = JSON.encode!(input)
    text = &[%{"type" => "content", "content" => %{"type" => "text", "text" => &1}}]
    call = %{"toolCallId" => "call-1"}

    turn = %{
      "match" => "use the tool",
      "steps" =>
        Enum.map(
          [
            Map.merge(call, %{
              "sessionUpdate" => "tool_call",
              "title" => tool,
              "kind" => @kimi_kinds[tool],
              "status" => "pending",
              "content" => text.(String.slice(args, 0, 8))
            }),
            Map.merge(call, %{
              "sessionUpdate" => "tool_call_update",
              "status" => "in_progress",
              "content" => text.(args)
            }),
            Map.merge(call, %{
              "sessionUpdate" => "tool_call_update",
              "title" => input["description"] || tool,
              "kind" => @kimi_kinds[tool],
              "status" => "in_progress",
              "rawInput" => input,
              "content" => text.(args)
            }),
            Map.merge(call, %{
              "sessionUpdate" => "tool_call_update",
              "status" => "completed",
              "content" => text.("export {}"),
              "rawOutput" => "export {}"
            })
          ],
          &%{"update" => &1}
        ) ++ [%{"text" => "Done."}]
    }

    context |> kimi(turn) |> FakeAcp.thread("Agent work")
  end

  @kimi_task "List the modules in lib"

  # Kimi Code's Agent tool: created as "Agent" while its arguments stream in, named by
  # its description once they are whole. The subagent's work goes only to the session's
  # records: the main agent's names it under the call's id (the part of ACP's id after
  # the turn's) and how it ended, its own holds its messages.
  step "Kimi hands a task to one of its subagents", context do
    input = %{"description" => "Survey lib", "prompt" => @kimi_task}
    args = JSON.encode!(input)

    call = fn update, fields ->
      %{
        "update" =>
          Map.merge(
            %{"sessionUpdate" => update, "toolCallId" => "1:functions.Agent:0"},
            fields
          )
      }
    end

    text = &[%{"type" => "content", "content" => %{"type" => "text", "text" => &1}}]
    main = &%{"kimiWire" => %{"agent" => "main", "records" => &1}}
    sub = &%{"kimiWire" => %{"agent" => "sub-a1", "records" => &1}}
    message = &%{"type" => "context.append_message", "message" => &1}

    turn = %{
      "match" => "survey the code",
      "steps" => [
        call.("tool_call", %{
          "title" => "Agent",
          "kind" => "other",
          "status" => "pending",
          "content" => text.(binary_part(args, 0, 10))
        }),
        call.("tool_call_update", %{"status" => "in_progress", "content" => text.(args)}),
        call.("tool_call_update", %{
          "title" => "Survey lib",
          "status" => "in_progress",
          "rawInput" => input,
          "content" => text.(args)
        }),
        main.([
          %{"type" => "turn.started"},
          %{
            "type" => "subagent.spawned",
            "subagentId" => "sub-a1",
            "parentToolCallId" => "functions.Agent:0"
          }
        ]),
        sub.([
          message.(%{"role" => "user", "content" => [%{"type" => "text", "text" => @kimi_task}]}),
          message.(%{
            "role" => "assistant",
            "content" => [%{"type" => "think", "think" => "Look at lib."}],
            # A call in a shape the record does not use is passed over.
            "toolCalls" => [
              %{"id" => "ls", "name" => "Bash", "arguments" => ~s({"command":"ls lib"})},
              %{"id" => "odd", "function" => %{"name" => "Bash"}}
            ]
          }),
          %{"type" => "usage.updated"},
          message.(%{
            "role" => "tool",
            "toolCallId" => "ls",
            "content" => [%{"type" => "text", "text" => "a.ex\nb.ex\n"}]
          }),
          message.(%{
            "role" => "assistant",
            "content" => [%{"type" => "text", "text" => "lib has two modules"}]
          })
        ]),
        main.([
          %{
            "type" => "subagent.completed",
            "subagentId" => "sub-a1",
            "resultSummary" => "lib has two modules"
          }
        ]),
        call.("tool_call_update", %{
          "status" => "completed",
          "content" => text.("Subagent sub-a1 finished.\n\nlib has two modules")
        }),
        %{"text" => "The survey is done."}
      ]
    }

    context |> kimi(turn) |> FakeAcp.thread("Agent work")
  end

  step "Kimi hands a task to a subagent in the background", context do
    input = %{"description" => "Survey lib", "prompt" => @kimi_task, "run_in_background" => true}
    text = &[%{"type" => "content", "content" => %{"type" => "text", "text" => &1}}]

    call = fn fields ->
      %{
        "update" =>
          Map.merge(
            %{"sessionUpdate" => "tool_call_update", "toolCallId" => "1:functions.Agent:0"},
            fields
          )
      }
    end

    spawned = %{
      "type" => "subagent.spawned",
      "subagentId" => "sub-a1",
      "parentToolCallId" => "functions.Agent:0"
    }

    turn = %{
      "match" => "survey the code",
      "steps" => [
        call.(%{"sessionUpdate" => "tool_call", "title" => "Agent", "status" => "pending"}),
        call.(%{"title" => "Survey lib", "status" => "in_progress", "rawInput" => input}),
        %{"kimiWire" => %{"agent" => "main", "records" => [spawned]}},
        call.(%{
          "status" => "completed",
          "content" => text.("Started sub-a1 in the background.")
        }),
        %{"text" => "The survey runs in the background."}
      ]
    }

    context |> kimi(turn) |> FakeAcp.thread("Agent work")
  end

  step "Kimi's turn fails while one of its subagents works", context do
    input = %{"description" => "Survey lib", "prompt" => @kimi_task}

    spawned = %{
      "type" => "subagent.spawned",
      "subagentId" => "sub-a1",
      "parentToolCallId" => "functions.Agent:0"
    }

    turn = %{
      "match" => "survey the code",
      "steps" => [
        %{
          "update" => %{
            "sessionUpdate" => "tool_call",
            "toolCallId" => "1:functions.Agent:0",
            "title" => "Survey lib",
            "status" => "in_progress",
            "rawInput" => input
          }
        },
        %{"kimiWire" => %{"agent" => "main", "records" => [spawned]}},
        # Kimi answers the prompt with an error and keeps running.
        %{"error" => %{"code" => -32603, "message" => "The model is overloaded."}}
      ]
    }

    context |> kimi(turn) |> FakeAcp.thread("Agent work")
  end

  step "the turn fails", context do
    if context[:self_settle],
      do: HalC2.Steps.Orchestration.McpThreadTools.self_settle_ending(context, "fails"),
      else: codex_or_turn_fails(context)
  end

  defp codex_or_turn_fails(context) do
    if context[:codex_held] do
      # A Codex turn held by its scenario (`:codex_held` names its thread):
      # Codex ends it as failed.
      title = context.codex_held
      {_, runtime} = World.codex_runtime(context, title)

      World.codex_notify(context, title, "turn/completed", %{
        "turn" => %{
          "id" => runtime.turn.native_turn_id,
          "status" => "failed",
          "error" => %{"message" => "the turn failed"}
        }
      })

      World.await_runs(context, title, ["failed"])
      context
    else
      turn_fails(context)
    end
  end

  defp turn_fails(context) do
    if context[:cursor_world] do
      # An ACP provider feature on the AcpFixtures world (Cursor): the run
      # the scenario started has failed.
      assert [%{"status" => "failed"}] =
               HalC2.Test.AcpFixtures.runs(context.threads[context.thread])

      context
    else
      batch_or_subagent_fails(context)
    end
  end

  defp batch_or_subagent_fails(context) do
    if context[:batch_pending] do
      # An Antigravity batch held by its scenario (features/providers):
      # kill its agent process, so its turn fails around it.
      [{pid, _}] =
        Registry.lookup(HalC2.Acp.Registry, World.thread_id(context, context.thread))

      %{conn: conn} = :sys.get_state(pid)
      if conn, do: Process.exit(conn, :kill)
      Map.put(context, :run_state, FakeAcp.await_run(context, "failed"))
    else
      context = FakeAcp.send_message(context, "survey the code")
      state = FakeAcp.await_run(context, "failed")
      assert [subagent] = StreamState.list(state, "subagent")
      Map.put(context, :subagent, subagent)
    end
  end

  step "the subagent ends with it", context do
    assert context.subagent["status"] == "failed"
    context
  end

  step "the subagent is still running", context do
    assert context.subagent["status"] == "running"
    context
  end

  # Kimi writes the end to the main agent's record, which the MC reads while one runs.
  step "Kimi records that the subagent finished", context do
    [main] =
      Path.wildcard(Path.join(context.fakes["kimi"].dir, "kimi-code/sessions/*/*/agents/main"))

    record = %{
      "type" => "subagent.completed",
      "subagentId" => "sub-a1",
      "resultSummary" => "lib has two modules"
    }

    File.write!(Path.join(main, "wire.jsonl"), JSON.encode!(record) <> "\n", [:append])
    thread_id = World.thread_id(context, context.thread)

    subagent =
      World.await_stream(thread_id, fn state ->
        Enum.find(StreamState.list(state, "subagent"), &(&1["status"] == "completed"))
      end)

    Map.put(context, :subagent, subagent)
  end

  step "the MC projects the subagent", context do
    context = FakeAcp.send_message(context, "survey the code")
    state = FakeAcp.await_run(context, "completed")
    assert [subagent] = StreamState.list(state, "subagent")
    child = HalC2.Streams.Server.state(HalC2.Streams.ensure(subagent["childThreadId"]))
    Map.merge(context, %{subagent: subagent, child: child})
  end

  step "the subagent's thread opens with its task", context do
    assert %{"title" => "Survey lib", "prompt" => @kimi_task, "status" => "completed"} =
             context.subagent

    assert [%{"role" => "user", "text" => @kimi_task} | _] =
             Enum.sort_by(StreamState.list(context.child, "message"), & &1["createdAt"])

    context
  end

  step "the subagent's thinking, commands and replies appear in its thread", context do
    items = Enum.sort_by(StreamState.list(context.child, "turn-item"), & &1["ordinal"])

    assert [
             %{"type" => "user_message"},
             %{"type" => "reasoning", "text" => "Look at lib."},
             %{"type" => "command_execution", "input" => "ls lib", "output" => "a.ex\nb.ex\n"} =
               command,
             %{"type" => "assistant_message", "text" => "lib has two modules"}
           ] = items

    assert command["status"] == "completed"
    context
  end

  step "the subagent's result is the summary Kimi recorded", context do
    assert context.subagent["result"] == "lib has two modules"
    context
  end

  @doc """
  Kimi Code as a registry instance, running the fake with `turn`, and keeping its
  session records in the fake's directory.
  """
  def kimi(context, turn) do
    context = FakeAcp.install(context, "kimi", %{"turns" => [turn | FakeAcp.turns()]})
    World.put_app_env(:acp_commands, %{"kimi" => [context.fakes["kimi"].bin]})
    HalC2.Acp.forget("kimi")
    ExUnit.Callbacks.on_exit(fn -> HalC2.Acp.forget("kimi") end)
    home = Path.join(context.fakes["kimi"].dir, "kimi-code")

    FakeAcp.settings(fn settings ->
      put_in(settings, [Access.key("providerInstances", %{}), "kimi"], %{
        "driver" => "acpRegistry",
        "enabled" => true,
        "config" => %{"agentId" => "kimi"},
        "environment" => [%{"name" => "KIMI_CODE_HOME", "value" => home}]
      })
    end)

    context
  end

  step "the MC projects the call", context do
    context = FakeAcp.send_message(context, "use the tool")
    state = FakeAcp.await_run(context, "completed")

    assert [item] =
             Enum.filter(
               StreamState.list(state, "turn-item"),
               &(get_in(&1, ["nativeItemRef", "nativeId"]) == "call-1")
             )

    Map.put(context, :projected, item)
  end

  step ~r/^the timeline shows it as a (?<kind>file read|file search|web search|command|file change)$/,
       %{args: [kind]} = context do
    item = context.projected
    assert item["status"] == "completed"

    case kind do
      "file read" ->
        assert %{"type" => "file_search", "pattern" => "src/app.ts"} = item
        assert item["results"] == [%{"fileName" => "src/app.ts"}]

      "file search" ->
        assert %{"type" => "file_search", "pattern" => "TODO"} = item
        refute Map.has_key?(item, "results")

      "web search" ->
        assert %{"type" => "web_search", "patterns" => ["https://example.com/docs"]} = item

      "command" ->
        assert %{"type" => "command_execution", "input" => "ls -la", "output" => "export {}"} =
                 item

      "file change" ->
        assert item["fileName"] == "notes.md"
        refute Map.has_key?(item, "input")
    end

    context
  end

  # The agent backgrounds a command, then writes a markdown table while the command
  # ticks, finishes, and reports its end again (upstream T3 Code #13386). The chunks
  # carry no message id, as Antigravity's do.
  step "the agent is writing a message", context do
    say = &%{"update" => %{"sessionUpdate" => "agent_message_chunk", "content" => &1}}
    text = &say.(%{"type" => "text", "text" => &1})

    progress =
      &%{
        "update" => %{
          "sessionUpdate" => "tool_call_update",
          "toolCallId" => "background-1",
          "status" => &1,
          "rawOutput" => %{"stdout" => &2}
        }
      }

    started = %{
      "update" => %{
        "sessionUpdate" => "tool_call",
        "toolCallId" => "background-1",
        "title" => "Terminal",
        "kind" => "execute",
        "status" => "in_progress",
        "rawInput" => %{"command" => "sleep 3 && echo done"}
      }
    }

    steps = [
      started,
      text.("| a | b |\n|---|---|\n| 1 "),
      progress.("in_progress", "."),
      text.("| x |\n"),
      progress.("completed", "done"),
      text.("| 2 | y |\n"),
      progress.("completed", "done"),
      text.("| 3 | z |")
    ]

    turn = %{"match" => "write the table", "steps" => steps}

    context
    |> FakeAcp.install("opencode", %{"turns" => [turn | FakeAcp.turns()]}, enabled: true)
    |> FakeAcp.thread("Agent work")
  end

  step "the provider reports a file change for {string} with an empty list of changes",
       %{args: [name]} = context do
    call = %{"toolCallId" => "call-1", "kind" => "edit", "locations" => [%{"path" => name}]}

    turn = %{
      "match" => "use the tool",
      "steps" => [
        %{
          "update" =>
            Map.merge(call, %{
              "sessionUpdate" => "tool_call",
              "title" => "Write",
              "status" => "pending",
              "content" => []
            })
        },
        %{
          "update" => %{
            "sessionUpdate" => "tool_call_update",
            "toolCallId" => "call-1",
            "status" => "completed",
            "content" => []
          }
        },
        %{"text" => "Done."}
      ]
    }

    context =
      context
      |> FakeAcp.install("opencode", %{"turns" => [turn | FakeAcp.turns()]}, enabled: true)
      |> FakeAcp.thread("Agent work")
      |> FakeAcp.send_message("use the tool")

    Map.put(context, :state, FakeAcp.await_run(context, "completed"))
  end

  step "the work log and handoff history both name {string}", %{args: [name]} = context do
    {items, context} = World.timeline(context, "Agent work")
    assert [change] = Enum.filter(items, &(&1["type"] == "file_change"))
    assert change["fileName"] == name
    assert change["changes"] in [nil, []]

    [run] = StreamState.list(context.state, "run")
    history = HalC2.Orchestration.Handoff.transcript(context.state, run["ordinal"] + 1)
    assert List.last(String.split(history, "\n\n")) == "Files changed: " <> name
    context
  end

  # One character to the reader, made of three emoji.
  @family "👩‍👩‍👧"

  # An MCP app's result is the one tool output a client is sent a summary of.
  step "a tool's output is too large to send and an emoji falls at the summary's limit",
       context do
    result = fn text -> %{"content" => [%{"type" => "text", "text" => text}]} end
    [opening, _] = result.("|") |> JSON.encode!() |> String.split("|")
    text = String.duplicate("a", 159 - String.length(opening)) <> @family
    result = result.(text <> String.duplicate("b", 20_000))

    context
    |> World.add_item(World.current(context), "item-large", "dynamic_tool", nil, %{
      "toolName" => "show",
      "input" => %{},
      "mcpApp" => %{"resourceUri" => "ui://demo/app", "toolResult" => result}
    })
    |> Map.merge(%{tool_item: "item-large", whole: JSON.encode!(result)})
  end

  step "its summary ends on a whole character", context do
    assert %{"summary" => summary, "truncated" => true} = context.shown["mcpApp"]["toolResult"]
    assert String.starts_with?(context.whole, summary)
    assert String.last(summary) == @family
    context
  end

  # It has all a Claude Bash result has too.
  @printed ~s({"stdout":"built\\n","stderr":"","interrupted":false,"requestId":"r-1"}\n)

  step ~s(a shell command prints a JSON object containing keys like {string} and {string} with a trailing newline),
       %{args: keys} = context do
    assert [] == keys -- Map.keys(JSON.decode!(String.trim(@printed)))
    run = JSON.encode!(%{"command" => "cat result.json", "output" => @printed})

    {{:ok, _}, context} =
      World.send_message(context, World.current(context), "run command " <> run)

    await_command(context, &(&1["status"] == "completed"))
    context
  end

  step "the user expands that command's output in the work log", context do
    Map.put(context, :shown, command_output(context))
  end

  step "the literal JSON object including its braces, {string} field and trailing newline is preserved verbatim",
       %{args: [field]} = context do
    assert context.shown == %{"output" => @printed, "running" => false}
    assert context.shown["output"] =~ ~s("#{field}":)
    context
  end

  step "legacy Claude envelope unpacking applies only to rows recorded by Claude before October 8, 2026",
       context do
    rows = [
      {"claudeAgent", "2026-10-07T23:59:59.999Z", "built\n"},
      {"claudeAgent", "2026-10-08T00:00:00.000Z", @printed},
      {"codex", "2026-10-07T23:59:59.999Z", @printed}
    ]

    for {{driver, at, shown}, n} <- Enum.with_index(rows), reduce: context do
      context ->
        context =
          World.add_item(context, World.current(context), "old-#{n}", "command_execution", nil, %{
            "nativeItemRef" => %{"driver" => driver, "nativeId" => "native-#{n}"},
            "input" => "cat result.json",
            "output" => @printed,
            "exitCode" => 0,
            "startedAt" => at,
            "completedAt" => at,
            "updatedAt" => at
          })

        assert command_output(context, "old-#{n}")["output"] == shown
        context
    end
  end

  step "a command it started in the background reports progress in the middle of the message",
       context do
    context = FakeAcp.send_message(context, "write the table")
    Map.put(context, :run_state, FakeAcp.await_run(context, "completed"))
  end

  step "the message stays one message", context do
    assert [message] =
             Enum.filter(
               StreamState.list(context.run_state, "turn-item"),
               &(&1["type"] == "assistant_message")
             )

    Map.put(context, :message, message)
  end

  step "the text the agent writes after the progress is part of it", context do
    assert context.message["text"] ==
             "| a | b |\n|---|---|\n| 1 | x |\n| 2 | y |\n| 3 | z |"

    assert [command] =
             Enum.filter(
               StreamState.list(context.run_state, "turn-item"),
               &(&1["type"] == "command_execution")
             )

    assert command["status"] == "completed"
    context
  end

  # --- images a tool returned ---------------------------------------------------------
  # The MC saves each as an attachment of the thread and names it in the call's output,
  # beside the text; a client loads it as it does an image pasted into a message.

  @page "The page."

  # A 1x1 PNG.
  @pixel "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="

  # Codex and Claude hand an MCP tool's result over each in their own shape.
  step "an agent, over MCP called a tool that returned text and an image", context do
    context = World.fake_providers(context)

    for {thread, agent} <- [{"Codex tool", "codex"}, {"Claude tool", "claudeAgent"}],
        reduce: Map.put(context, :tool_threads, []) do
      context ->
        context = World.launch_on(context, thread, agent, "use a tool with an image")
        World.await_runs(context, thread, ["completed"])
        Map.update!(context, :tool_threads, &[thread | &1])
    end
  end

  # The subagent's thread is named here as the ones a user made are, so that the steps
  # that follow read its call as they do a thread's own.
  step ~r/^a subagent of (?<agent>Codex|Claude) called a tool that returned text and an image$/,
       %{args: [agent]} = context do
    {instance, prompt} =
      case agent do
        "Codex" -> {"codex", "spawn a subagent that captures a page"}
        "Claude" -> {"claudeAgent", "have a subagent capture a page"}
      end

    context =
      context |> World.fake_providers() |> World.launch_on("Survey", instance, prompt)

    World.await_runs(context, "Survey", ["completed"])

    assert [%{"childThreadId" => child}] =
             StreamState.list(World.state(context, "Survey"), "subagent")

    context
    |> Map.update!(:threads, &Map.put(&1, "Subagent", child))
    |> Map.put(:tool_threads, ["Subagent"])
  end

  # As the MC wrote a Codex call before calls had `attachments`: the saved image takes the
  # place of its block in the output.
  step "a thread whose Codex tool call kept its image in its output", context do
    context = context |> World.fake_providers() |> World.create_thread("Old tool")
    thread = World.thread_id(context, "Old tool")

    pasted = %{
      "dataUrl" => "data:image/png;base64," <> @pixel,
      "mimeType" => "image/png",
      "name" => "tool-image-1"
    }

    {:ok, %{"attachments" => [saved]}} =
      HalC2.Attachments.persist(%{"threadId" => thread, "attachments" => [pasted]})

    call = %{
      "id" => "old-call",
      "type" => "dynamic_tool",
      "toolName" => "browser.capture",
      "status" => "completed",
      "output" => [%{"type" => "text", "text" => @page}, saved]
    }

    context
    |> World.put_entity("Old tool", "turn-item", "old-call", %{"s" => call})
    |> Map.put(:tool_threads, ["Old tool"])
  end

  step "a tool call that returned a structured result of more than 256 KiB", context do
    context = context |> World.fake_providers() |> World.create_thread("Large result")
    rows = for n <- 1..20_000, do: %{"n" => n, "name" => "row #{n}"}

    call = %{
      "id" => "large-call",
      "type" => "dynamic_tool",
      "toolName" => "browser.capture",
      "status" => "completed",
      "output" => %{"rows" => rows}
    }

    context
    |> World.put_entity("Large result", "turn-item", "large-call", %{"s" => call})
    |> Map.merge(%{tool_threads: ["Large result"], rows: rows})
  end

  step "the start of the result is shown as JSON, saying how much was left out", context do
    assert [{_thread, _call, text}] = context.calls
    assert byte_size(text) <= 256 * 1024
    assert %{"rows" => shown} = JSON.decode!(text)
    assert {[_ | _] = kept, [note]} = Enum.split(shown, -1)
    # The last row there was any room for may itself be cut.
    assert Enum.drop(kept, -1) == Enum.take(context.rows, length(kept) - 1)
    assert note == "… (#{20_000 - length(kept)} more)"
    context
  end

  # As OpenCode sends it (`acp/tool.ts`): image blocks after the text, and the file again
  # in `rawOutput`.
  step "OpenCode called a tool that returned text and an image", context do
    data = @pixel
    call = %{"toolCallId" => "call-1", "title" => "browser_capture", "kind" => "other"}

    ended =
      Map.merge(call, %{
        "sessionUpdate" => "tool_call_update",
        "status" => "completed",
        "content" => [
          %{"type" => "content", "content" => %{"type" => "text", "text" => @page}},
          %{
            "type" => "content",
            "content" => %{"type" => "image", "mimeType" => "image/png", "data" => data}
          }
        ],
        "rawOutput" => %{
          "output" => @page,
          "attachments" => [
            %{"type" => "file", "mime" => "image/png", "url" => "data:image/png;base64," <> data}
          ]
        }
      })

    started = Map.merge(call, %{"sessionUpdate" => "tool_call", "status" => "pending"})
    steps = [%{"update" => started}, %{"update" => ended}, %{"text" => "Took it."}]

    context =
      context
      |> FakeAcp.install(
        "opencode",
        %{"turns" => [%{"match" => "capture the page", "steps" => steps}]},
        enabled: true
      )
      |> FakeAcp.thread("OpenCode tool")
      |> FakeAcp.send_message("capture the page")

    FakeAcp.await_run(context, "completed")
    Map.put(context, :tool_threads, ["OpenCode tool"])
  end

  # A client holds the item as the wire trims it, and asks for the text.
  step "the user inspects the call", context do
    calls =
      for thread <- context.tool_threads do
        items = StreamState.list(World.state(context, thread), "turn-item")
        captures = &(&1["type"] == "dynamic_tool" and &1["toolName"] =~ "capture")
        assert [call] = Enum.filter(items, captures)

        assert {:ok, %{"output" => text, "running" => false}} =
                 HalC2.Orchestration.handle("orchestration.getCommandOutput", %{
                   "threadId" => World.thread_id(context, thread),
                   "itemId" => call["id"]
                 })

        {thread, HalC2.Web.Wire.entity("turn-item", call), text}
      end

    Map.put(context, :calls, calls)
  end

  step "the image is shown beside the tool's text", context do
    for {thread, call, text} <- context.calls do
      assert call["status"] == "completed"
      assert text == @page
      assert [%{"type" => "image", "id" => id, "mimeType" => "image/png"}] = call["attachments"]
      assert File.read!(HalC2.Attachments.path(%{"id" => id})) == Base.decode64!(@pixel)

      resource = %{
        "_tag" => "attachment",
        "threadId" => World.thread_id(context, thread),
        "attachmentId" => id
      }

      assert {:ok, %{"relativeUrl" => "/api/assets/" <> _}} =
               HalC2.Attachments.create_url(%{"resource" => resource})

      # Its data stays out of the thread, which every client holds.
      items = StreamState.list(World.state(context, thread), "turn-item")
      refute JSON.encode!(items) =~ "iVBORw0KGgo"
    end

    context
  end

  # --- command output -----------------------------------------------------------
  # The fake Codex's "print output N" runs a command that prints N letters, a to z
  # over and over, and holds it open at the gates "printed" and "more". The thread
  # never holds the output: its item carries `outputSize`, and a client that opens the
  # command asks for the output (`orchestration.getCommandOutput`).

  # The structured results are what Claude Code sends beside the tool's text, the whole of
  # the file before the edit among them (upstream's ClaudeAdapterV2.test.ts).
  @claude_edit %{
    "oldString" => "  total = 0",
    "newString" => "  total = 1",
    "originalFile" => "def cart():\n  total = 0\n  return total\n# far from the edit\n",
    "structuredPatch" => [
      %{
        "oldStart" => 1,
        "oldLines" => 3,
        "newStart" => 1,
        "newLines" => 3,
        "lines" => [" def cart():", "-  total = 0", "+  total = 1", "   return total"]
      }
    ]
  }

  step ~r/^Claude (?<edit>edited|wrote the new file|wrote an empty new file|failed to edit) "(?<path>[^"]+)" in a tool call$/,
       %{args: [edit, path]} = context do
    # Claude names its files by their absolute paths.
    path = "/work/shop/" <> path
    written = if edit == "wrote the new file", do: "def basket():\n  return []\n", else: ""

    {name, input, said, result} =
      case edit do
        "edited" ->
          {"Edit", Map.take(@claude_edit, ~w(oldString newString)), "The file has been updated.",
           Map.put(@claude_edit, "filePath", path)}

        "failed to edit" ->
          {"Edit", %{}, "<tool_use_error>String to replace not found in file.</tool_use_error>",
           "Error: String to replace not found in file."}

        _wrote ->
          {"Write", %{"content" => written}, "File created successfully at: #{path}",
           %{
             "type" => "create",
             "filePath" => path,
             "content" => written,
             "structuredPatch" => [],
             "originalFile" => nil
           }}
      end

    context =
      context
      |> World.fake_providers()
      |> World.launch_on("Claude edit", "claudeAgent", "wait for me")

    World.await_running(context, "Claude edit")
    World.await_provider_log(context, "claude", &(get_in(&1, ["in", "type"]) == "user"))

    input = Map.put(input, "file_path", path)
    use = %{"type" => "tool_use", "id" => "edit-1", "name" => name, "input" => input}

    ended = %{
      "type" => "tool_result",
      "tool_use_id" => "edit-1",
      "content" => said,
      "is_error" => edit == "failed to edit"
    }

    for message <- [
          %{"type" => "assistant", "message" => %{"id" => "m-edit", "content" => [use]}},
          %{
            "type" => "user",
            "message" => %{"role" => "user", "content" => [ended]},
            "tool_use_result" => result
          },
          %{"type" => "result", "subtype" => "success", "is_error" => false}
        ],
        do: claude_says(context, "Claude edit", message)

    World.await_runs(context, "Claude edit", ["completed"])
    Map.merge(context, %{edit_thread: "Claude edit", edited: path})
  end

  defp claude_says(context, thread, message) do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, thread))
    send(pid, {:claude, :sys.get_state(pid, :infinity).session, {:message, message}})
  end

  step ~r/^an ACP agent changed "(?<a>[^"]+)" and "(?<b>[^"]+)" in one tool call$/,
       %{args: [a, b]} = context do
    # One file as its git patch, the other as its text before and after.
    patched = %{
      "type" => "diff",
      "changes" => [%{"operation" => "modify", "path" => a}],
      "patch" => %{"format" => "git_patch", "text" => "@@ -4 +4 @@\n-old a\n+new a\n"}
    }

    acp_edit(context, [a, b], [patched, replaced(b, "old b\n", "new b\n")])
  end

  step "an ACP agent edits a file by giving the old text and the new text", context do
    acp_edit(context, ["src/a.ts"], [replaced("src/a.ts", "one\ntwo", "one\n2")])
  end

  defp replaced(path, old, new),
    do: %{"type" => "diff", "path" => path, "oldText" => old, "newText" => new}

  defp acp_edit(context, paths, content) do
    call = %{
      "toolCallId" => "edit-1",
      "title" => "Edit",
      "kind" => "edit",
      "locations" => for(path <- paths, do: %{"path" => path}),
      "content" => content
    }

    started = Map.merge(call, %{"sessionUpdate" => "tool_call", "status" => "pending"})

    ended = %{
      "sessionUpdate" => "tool_call_update",
      "toolCallId" => "edit-1",
      "status" => "completed"
    }

    turn = %{
      "match" => "change it",
      "steps" => [%{"update" => started}, %{"update" => ended}, %{"text" => "Done."}]
    }

    context =
      context
      |> FakeAcp.install("opencode", %{"turns" => [turn | FakeAcp.turns()]}, enabled: true)
      |> FakeAcp.thread("ACP edit")
      |> FakeAcp.send_message("change it")

    FakeAcp.await_run(context, "completed")
    Map.merge(context, %{edit_thread: "ACP edit", edited: paths})
  end

  # A client holds the item as the wire trims it, and asks for the diff only where it says
  # there is one.
  step(~s(the user chooses "Open diff" on that tool call), context, do: open_diff(context))
  step("the user looks at the change", context, do: open_diff(context))

  defp open_diff(context) do
    items = StreamState.list(World.state(context, context.edit_thread), "turn-item")
    assert [change] = Enum.filter(items, &(&1["type"] == "file_change"))
    # Claude's result also holds the whole file.
    refute inspect(change, limit: :infinity, printable_limit: :infinity) =~ "far from the edit"

    shown = HalC2.Web.Wire.entity("turn-item", change)
    refute Map.has_key?(shown, "diffStr")

    asked =
      HalC2.Orchestration.handle("orchestration.getFileChangeDiff", %{
        "threadId" => World.thread_id(context, context.edit_thread),
        "itemId" => change["id"]
      })

    assert match?({:ok, _}, asked) == (shown["hasDiff"] == true)
    Map.merge(context, %{edit_shown: shown, edit_diff: asked})
  end

  step "the diff shows the replaced lines", context do
    assert {:ok, %{"diff" => diff}} = context.edit_diff
    assert diff =~ "@@ -1,2 +1,2 @@\n one\n-two\n+2\n"
    context
  end

  step "the diff is not empty just because the agent sent no patch", context do
    assert %{"hasDiff" => true, "additions" => 1, "deletions" => 1} = context.edit_shown
    context
  end

  step "the diff view shows the lines Claude changed", context do
    assert {:ok, %{"diff" => diff}} = context.edit_diff

    assert diff == """
           diff --git a/#{context.edited} b/#{context.edited}
           --- a/#{context.edited}
           +++ b/#{context.edited}
           @@ -1,3 +1,3 @@
            def cart():
           -  total = 0
           +  total = 1
              return total
           """

    assert %{"additions" => 1, "deletions" => 1, "status" => "completed"} = context.edit_shown
    context
  end

  step "the diff view shows {string} as an added file", %{args: [path]} = context do
    assert {:ok, %{"diff" => diff}} = context.edit_diff
    assert String.ends_with?(context.edited, path)

    assert diff =~
             "\n--- /dev/null\n+++ b/#{context.edited}\n@@ -0,0 +1,2 @@\n" <>
               "+def basket():\n+  return []\n"

    context
  end

  step "the diff view says there is no patch for this selection", context do
    assert {:error, %{"message" => "That tool call has no diff in this thread."}} =
             context.edit_diff

    assert context.edit_shown["status"] == "completed"
    context
  end

  step "the tool call shows Claude's error", context do
    assert %{"status" => "failed", "failure" => "String to replace not found in file."} =
             context.edit_shown

    assert {:error, _} = context.edit_diff
    context
  end

  step ~r/^the diff view shows the change to "(?<a>[^"]+)" and the change to "(?<b>[^"]+)"$/,
       %{args: [a, b]} = context do
    assert {:ok, %{"diff" => diff}} = context.edit_diff
    assert changed_files(diff) == [a, b]
    assert [_, of_a, of_b] = String.split(diff, "diff --git ")
    assert of_a =~ "@@ -4 +4 @@\n-old a\n+new a\n"
    assert of_b =~ "\n-old b\n+new b\n"
    assert %{"additions" => 2, "deletions" => 2} = context.edit_shown
    context
  end

  step "the agent's command is still running and printing", context do
    print_output(context, 100_000)
  end

  step "the agent's command prints 17 MB of output", context do
    print_output(context, 17 * 1024 * 1024)
  end

  step "the agent's command has printed more than 64K bytes", context do
    print_output(context, 100_000)
  end

  step("no client has opened the command's details", context, do: context)

  step "a client watching a running command falls more than 16 KB behind", context do
    # A client that did not follow the command's output: it has seen none of it.
    print_output(context, 100_000)
  end

  step "the user opens the command's details", context do
    Map.put(context, :shown, command_output(context))
  end

  step "the output printed so far is shown", context do
    assert %{"running" => true, "output" => output} = context.shown
    # It printed 100,000 bytes; the MC keeps the last 64K.
    assert output == String.slice(printed(100_000), -65_536, 65_536)
    context
  end

  step "new output is added as it is printed, at most every 100 ms", context do
    # What the thread holds of it is its size, so there is nothing to throttle but the
    # client's own refetch; the MC adds each delta to what the next fetch returns.
    context = World.open_gate(context, "printed")
    item = await_command(context, &(&1["outputSize"] == 100_005))
    assert item["output"] == ""
    assert %{"running" => true, "output" => output} = command_output(context)
    assert output == String.slice(printed(100_000) <> "more\n", -65_536, 65_536)
    context
  end

  step "once the command ends the output is replaced by the output the thread kept",
       context do
    context = World.open_gate(context, "more")
    item = await_command(context, &(&1["status"] == "completed"))
    assert item["output"] == "kept output\n"
    assert %{"running" => false, "output" => "kept output\n"} = command_output(context)
    context
  end

  step "the agent ran a command that finished", context do
    title = World.current(context)

    {{:ok, _}, context} =
      World.send_message(
        context,
        title,
        ~s(run command {"command": "ls", "output": "a.txt\\n"})
      )

    await_command(context, &(&1["status"] == "completed"))
    context
  end

  step "the provider reported a command as completed with exit code 0", context do
    Map.merge(context, %{reported_command: "ls", reported_output: ""})
  end

  step ~r/^the command's (?<part>output|command) says "(?<text>.*)"$/,
       %{args: [part, text]} = context do
    case part do
      "output" -> Map.put(context, :reported_output, text <> "\n")
      "command" -> Map.put(context, :reported_command, text)
    end
  end

  step "the user reads the activity group", context do
    title = World.current(context)

    run =
      JSON.encode!(%{
        "command" => context.reported_command,
        "output" => context.reported_output
      })

    {{:ok, _}, context} = World.send_message(context, title, "run command " <> run)
    item = await_command(context, &(&1["status"] == "completed"))
    Map.put(context, :command_item, item)
  end

  step "the command is shown as succeeded", context do
    item = context.command_item
    assert item["status"] == "completed"
    assert item["exitCode"] == 0
    refute Map.get(item, "outputIndicatesFailure")
    context
  end

  step "the command's final output is shown", context do
    assert %{"running" => false, "output" => "a.txt\n"} = context.shown
    context
  end

  step "no client receives any of that output", context do
    item = await_command(context, &(&1["outputSize"] == 17 * 1024 * 1024))
    assert item["output"] == ""
    # What the thread's clients were sent is a size, not the 17 MB.
    assert Process.get(:sent, 0) < 1_000_000
    context
  end

  step "the thread's history and stream do not grow by it", context do
    thread = HalC2.Streams.Server.state(HalC2.Streams.ensure(thread_id(context)))
    assert :erlang.external_size(thread) < 1_000_000
    context
  end

  step "the last 64K bytes are shown", context do
    assert %{"running" => true, "output" => output} = context.shown
    assert byte_size(output) == 65_536
    assert output == String.slice(printed(100_000), -65_536, 65_536)
    context
  end

  step "it is sent the whole kept output instead of the missed parts, at most every 500 ms",
       context do
    context = Map.put(context, :shown, command_output(context))
    assert byte_size(context.shown["output"]) == 65_536
    context
  end

  step "what it shows afterwards matches what a client that kept up shows", context do
    # A second connection that has followed the command from the start.
    {kept_up, _} =
      World.call!(
        context,
        "orchestration.getCommandOutput",
        %{"threadId" => thread_id(context), "itemId" => command_item(context)["id"]},
        "kept-up"
      )

    assert kept_up == context.shown
    context
  end

  # --- what a terminal would show of it --------------------------------------------
  # The output a client is given has the output's control codes applied, with only its
  # colours left in it. Drawing those is each client's half.

  @layers ["\e[33mlayer a: 10%\e[0m\nlayer b: 10%\n[=>  ] 1/3", "\r[==> ] 2/3"] ++
            ["\e[?25l\r\e[K\e[32m[===>] 3/3\e[0m\e]0;done\a\e[?25h\n"]

  # The last 64K bytes start two bytes into each.
  step ~r/^the 64K bytes kept of a running command's output start inside (?<part>.*)$/,
       %{args: [part]} = context do
    split =
      case part do
        "a colour code" -> "\e[38;5;196m"
        "a multi-byte character" -> "日"
      end

    rest = String.duplicate("x", 65_536 - (byte_size(split) - 2))
    context |> print_writes(["before" <> split <> rest]) |> Map.put(:after_cut, rest)
  end

  step "the output shown starts after it", context do
    assert %{"running" => true, "output" => output} = context.shown
    assert output == context.after_cut
    context
  end

  @halves ["red: \e[3", "1mhot\e[0m\n"]

  step "a running command has printed the first half of a colour code", context do
    print_writes(context, @halves)
  end

  step "no part of the colour code is shown", context do
    assert %{"running" => true, "output" => "red: "} = context.shown
    context
  end

  step "once the rest is printed the output has the colour", context do
    context = next_write(context, @halves, 1)
    assert command_output(context)["output"] =~ ~r/^red: \e\[[\d;]*31mhot\e\[0m\n$/
    context
  end

  step "the agent's command draws a progress bar that redraws its line", context do
    print_writes(context, @layers)
  end

  step "the progress bar is shown once, at its latest state", context do
    assert %{"running" => true, "output" => output} = context.shown
    assert plain(output) == "layer a: 10%\nlayer b: 10%\n[=>  ] 1/3"

    context = next_write(context, @layers, 1)
    assert plain(command_output(context)["output"]) == "layer a: 10%\nlayer b: 10%\n[==> ] 2/3"

    context = next_write(context, @layers, 2)
    drawn = "layer a: 10%\nlayer b: 10%\n[===>] 3/3\n"
    assert %{"running" => true, "output" => output} = command_output(context)
    assert plain(output) == drawn

    # Once it ended the output is the one the thread kept, which is drawn the same.
    context = World.open_gate(context, "written")
    await_command(context, &(&1["status"] == "completed"))
    context = Map.put(context, :shown, command_output(context))
    assert %{"running" => false, "output" => output} = context.shown
    assert plain(output) == drawn
    context
  end

  step "the output's colours are shown", context do
    assert context.shown["output"] =~ "\e[0;33mlayer a: 10%\e[0m\n"
    assert context.shown["output"] =~ "\e[0;32m[===>] 3/3\e[0m\n"
    context
  end

  step "other terminal control codes are not shown", context do
    refute plain(context.shown["output"]) =~ ~r/[\x00-\x09\x0B-\x1F\x7F]|done/
    context
  end

  step ~r/^the agent's command prints "a", "b" and "c" on three lines, then (?<code>.+), then "X"$/,
       %{args: [code]} = context do
    ran(context, "a\nb\nc" <> control_code(code) <> "X")
  end

  step ~s(the output reads "a", "b" and "cX" on three lines), context do
    assert context.shown == %{"output" => "a\nb\ncX", "running" => false}
    context
  end

  step "the agent's command sets a title without ending it, then prints {string} in red",
       %{args: [text]} = context do
    ran(context, "ok \e]0;building\e[31m#{text}\e[0m")
  end

  step "the output reads {string} in red", %{args: [text]} = context do
    assert context.shown["output"] == "ok \e[0;31m#{text}\e[0m"
    context
  end

  step "a title or link sequence ended properly, or split across two writes, is still hidden",
       context do
    ended = "\e]0;title\ea \e]8;;https://example.com\e\\link\e]8;;\e\\"
    context = ran(context, String.replace(ended, "\ea", "\a"))
    assert command_output(context)["output"] == " link"

    writes = ["one \e]0;ti", "tle\atwo \e]8;;https://exam", "ple.com\e\\three"]
    context = print_writes(context, writes)
    assert command_output(context)["output"] == "one "
    context = next_write(context, writes, 1)
    assert command_output(context)["output"] == "one two "
    context = next_write(context, writes, 2)
    assert command_output(context)["output"] == "one two three"
    context
  end

  step ~r/^the agent's command prints "(?<before>\w+)", then (?<sequence>the .+), then "(?<after>\w+)"$/,
       %{args: [before, sequence, later]} = context do
    ran(context, before <> control_code(sequence) <> later)
  end

  step ~r/^the output reads "(?<text>[^"]+)"$/, %{args: [text]} = context do
    assert context.shown == %{"output" => text, "running" => false}
    context
  end

  step "a command printed {string}", %{args: [text]} = context do
    Map.put(context, :printed, text)
  end

  step "the command replaces the fourth terminal column with {string}",
       %{args: [text]} = context do
    context = ran(context, context.printed <> "\e[4G" <> text)
    Map.put(context, :shown, command_output(context))
  end

  defp control_code(~s(a cursor move up by "1.5" rows)), do: "\e[1.5A"
  defp control_code("an erase of the display with an intermediate byte"), do: "\e[1$J"
  defp control_code("a cursor move with a colon parameter"), do: "\e[1:2A"
  defp control_code("an erase of the line, mode 3"), do: "\e[3K"
  defp control_code("an erase of the display, mode 4"), do: "\e[4J"
  defp control_code(~s(the screen alignment test "ESC # 8")), do: "\e#8"
  defp control_code(~s(the UTF-8 selection "ESC % G")), do: "\e%G"
  defp control_code(~s(the 96-character set "ESC - A")), do: "\e-A"
  defp control_code(~s[the multi-byte designation "ESC ( % 5"]), do: "\e(%5"

  defp plain(output), do: String.replace(output, ~r/\e\[[\d;]*m/, "")

  # The agent ran a command that printed `output`, and it ended.
  defp ran(context, output) do
    # A step may run several: `command_item/1` finds the one named here.
    context = Map.put(context, :command, "make #{System.unique_integer([:positive])}")
    run = JSON.encode!(%{"command" => context.command, "output" => output})

    {{:ok, _}, context} =
      World.send_message(context, World.current(context), "run command " <> run)

    await_command(context, &(&1["status"] == "completed"))
    context
  end

  # The agent runs a command that has printed the first of `writes` and is still running;
  # `next_write/3` has it print the one at `n`.
  defp print_writes(context, writes) do
    context = Map.put(context, :command, "make")
    prompt = "print writes " <> JSON.encode!(writes)
    {{:ok, _}, context} = World.send_message(context, World.current(context), prompt)
    printed_writes(context, writes, 0)
  end

  defp next_write(context, writes, n),
    do: context |> World.open_gate("write-#{n}") |> printed_writes(writes, n)

  defp printed_writes(context, writes, n) do
    size = writes |> Enum.take(n + 1) |> IO.iodata_length()
    await_command(context, &(&1["outputSize"] == size and &1["status"] == "running"))
    context
  end

  defp print_output(context, size) do
    title = World.current(context)
    {{:ok, _}, context} = World.send_message(context, title, "print output #{size}")
    Process.put(:sent, 0)
    await_command(context, &(&1["outputSize"] == size))
    context
  end

  # Output of the fake's "print output": the letters a to z over and over.
  defp printed(size) do
    alphabet = String.duplicate("abcdefghijklmnopqrstuvwxyz", div(size, 26) + 1)
    binary_part(alphabet, 0, size)
  end

  defp thread_id(context), do: World.thread_id(context, World.current(context))

  defp command_item(context) do
    thread_id(context)
    |> HalC2.Streams.ensure()
    |> HalC2.Streams.Server.state()
    |> StreamState.list("turn-item")
    |> Enum.find(&(&1["type"] == "command_execution" and context[:command] in [nil, &1["input"]]))
  end

  defp command_output(context, item_id \\ nil) do
    {output, _} =
      World.call!(context, "orchestration.getCommandOutput", %{
        "threadId" => thread_id(context),
        "itemId" => item_id || command_item(context)["id"]
      })

    output
  end

  # Waits for the thread's command to satisfy `pred`; returns it.
  defp await_command(context, pred) do
    id = thread_id(context)

    Enum.reduce_while(Stream.repeatedly(fn -> :tick end), nil, fn _, _ ->
      item = command_item(context)

      cond do
        item && pred.(item) ->
          {:halt, item}

        true ->
          receive do
            {:hal_c2_stream, ^id, event} ->
              Process.put(:sent, Process.get(:sent, 0) + :erlang.external_size(event))
              {:cont, nil}
          after
            10_000 -> flunk("the command stopped at #{inspect(item)}")
          end
      end
    end)
  end

  defp thread_shape(context, thread),
    do: %{
      "type" => "stream",
      "mc" => Atom.to_string(node()),
      "stream" => World.thread_id(context, thread)
    }

  # The checkpoint of the turn that changed very many files and its timeline item, by
  # kind, folded from the events the client is sent.
  defp live_checkpoints(client, held) do
    {frame, client} = Mc.await(client, &(&1["t"] == "events" and &1["id"] == 71))

    held =
      for [_seq, kind, id, patch, _at] <- frame["events"],
          kind in ["checkpoint", "turn-item"] and patch != %{"s" => nil},
          reduce: held,
          do: (held -> Map.put(held, {kind, id}, HalC2.Patch.apply(held[{kind, id}], patch)))

    case many(held) do
      %{"checkpoint" => _, "turn-item" => _} = both -> {both, client}
      _ -> live_checkpoints(client, held)
    end
  end

  defp snapshot_checkpoints(client, held) do
    {frame, client} = Mc.await(client, &(&1["t"] == "snapshot" and &1["id"] == 72))
    held = for [kind, id, entity] <- frame["rows"], into: held, do: {{kind, id}, entity}

    if frame["done"] do
      assert %{"checkpoint" => _, "turn-item" => _} = both = many(held)
      {both, client}
    else
      snapshot_checkpoints(client, held)
    end
  end

  defp many(held) do
    for {{kind, _id}, entity} <- held,
        kind in ["checkpoint", "turn-item"] and many?(entity),
        into: %{},
        do: {kind, entity}
  end

  defp many?(entity), do: match?([_, _ | _], entity["files"])

  defp changed_files(diff),
    do: for([_, path] <- Regex.scan(~r/^diff --git a\/(\S+) /m, diff), do: path) |> Enum.sort()
end
