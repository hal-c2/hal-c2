defmodule HalC2.Steps.Providers.AcpRegistryUpdates do
  @moduledoc """
  Steps for `features/providers/acp-registry.feature`: whose message a chunk is, what an
  agent of the protocol's second generation takes back of a tool call, the output of a
  subagent's tool, the models of a session opened again, and Kiro's compaction. The agent
  is the scripted "acme" (`HalC2.Test.AcpScript`).
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions
  import HalC2.Test.AcpScript

  alias HalC2.StreamState
  alias HalC2.Test.AcpFixtures, as: Acp

  # --- helpers -----------------------------------------------------------------------

  defp call(id, fields),
    do: update(Map.merge(%{"sessionUpdate" => "tool_call", "toolCallId" => id}, fields))

  defp change(id, fields),
    do: update(Map.merge(%{"sessionUpdate" => "tool_call_update", "toolCallId" => id}, fields))

  defp printed(text), do: %{"type" => "content", "content" => %{"type" => "text", "text" => text}}

  defp piece(id, text),
    do:
      update(%{
        "sessionUpdate" => "tool_call_content_chunk",
        "toolCallId" => id,
        "content" => printed(text)
      })

  defp of_type(items, type), do: Enum.filter(items, &(&1["type"] == type))

  defp second_generation(ctx) do
    ctx = acme(ctx)
    Acp.control(ctx, "acme", %{"generation" => 2})
    ctx
  end

  # --- messages ----------------------------------------------------------------------

  step "an agent streams chunks under {string} and {string}", %{args: [one, other]} = context do
    says = fn text, id ->
      update(%{
        "sessionUpdate" => "agent_message_chunk",
        "messageId" => id,
        "content" => %{"type" => "text", "text" => text}
      })
    end

    context
    |> acme()
    |> run([says.("First", one), says.("Second", other), says.(" goes on", one)])
  end

  step "the conversation shows two separate messages", context do
    said = context |> items() |> of_type("assistant_message") |> Enum.map(& &1["text"])
    assert ["First goes on", "Second", "script done"] = said
    context
  end

  # --- what a second generation agent takes back ---------------------------------------

  @lookup %{
    "title" => "Old title",
    "kind" => "other",
    "status" => "in_progress",
    "content" => [
      %{"type" => "content", "content" => %{"type" => "text", "text" => "old content"}}
    ],
    "rawInput" => %{"path" => "old.txt", "obsolete" => true}
  }

  step "the agent clears the title and content of a tool call with explicit null values in ACP v2",
       context do
    ctx = context |> second_generation() |> hold([call("lookup", @lookup)])

    assert [%{"toolName" => "Old title", "output" => "old content"}] =
             ctx |> items() |> of_type("dynamic_tool")

    interrupt(ctx)
    clear = change("lookup", %{"title" => nil, "content" => nil})
    ctx = hold(ctx, [call("lookup", @lookup), clear])
    running = ctx |> items() |> of_type("dynamic_tool") |> List.last()
    interrupt(ctx)

    # Its end says nothing of either.
    ctx = run(ctx, [call("lookup", @lookup), clear, status("lookup", "completed")])
    Map.put(ctx, :tools, [running, ctx |> items() |> of_type("dynamic_tool") |> List.last()])
  end

  step "the old title and content disappear", context do
    assert Enum.map(context.tools, & &1["status"]) == ["running", "completed"]

    for tool <- context.tools do
      assert {tool["toolName"], tool["output"]} == {"other", ""}
      refute JSON.encode!(tool) =~ ~r/old title|old content/i
      # What it did not take back stays.
      assert tool["input"] == @lookup["rawInput"]
    end

    context
  end

  step "an ACP v2 agent replaces a tool's input with only a new path", context do
    new = %{"rawInput" => %{"path" => "new.txt"}}
    ctx = second_generation(context)
    ctx = hold(ctx, [call("lookup", @lookup), change("lookup", new)])
    running = ctx |> items() |> of_type("dynamic_tool") |> List.last()
    interrupt(ctx)

    # With the call's end too.
    ended = change("lookup", Map.put(new, "status", "completed"))
    ctx = run(ctx, [call("lookup", @lookup), ended])
    Map.put(ctx, :tools, [running, ctx |> items() |> of_type("dynamic_tool") |> List.last()])
  end

  step "the displayed arguments contain only that path", context do
    assert Enum.map(context.tools, &{&1["status"], &1["input"]}) ==
             [{"running", %{"path" => "new.txt"}}, {"completed", %{"path" => "new.txt"}}]

    context
  end

  # --- a subagent's tools ----------------------------------------------------------------

  @child "helper"

  step "a registry agent's subagent runs in a child thread", context do
    ctx = registry_agent(context, "devin")
    Acp.control(ctx, "acme", %{"generation" => 2})

    started =
      call("spawn", %{
        "title" => "Tool",
        "status" => "completed",
        "_meta" => %{
          "cognition.ai/subagent_started" => %{"agentId" => @child, "task" => "Build it."}
        }
      })

    Map.put(ctx, :script, [started])
  end

  step "a tool there streams its output in several parts and then reports only that it completed",
       context do
    tool = %{"kind" => "other", "status" => "in_progress"}

    work = [
      call("build", Map.put(tool, "title", "Build")),
      piece("build", "first"),
      piece("build", "second"),
      piece("build", "third"),
      status("build", "completed"),
      call("watch", Map.put(tool, "title", "Watch")),
      piece("watch", "one")
    ]

    ctx = hold(context, context.script ++ Enum.map(work, &Map.put(&1, "session", @child)))

    [%{"childThreadId" => child}] =
      ctx |> thread() |> Acp.stream() |> StreamState.list("subagent")

    Map.put(ctx, :child, child)
  end

  step "the child thread shows the tool's whole output in the order it arrived", context do
    assert %{"status" => "completed", "output" => "first\nsecond\nthird"} =
             child_tool(context, "Build")

    context
  end

  step "output that arrives after the user stopped the turn keeps the tool shown as interrupted",
       context do
    assert %{"status" => "running", "output" => "one"} = child_tool(context, "Watch")
    assert interrupt(context)["status"] == "interrupted"
    assert %{"status" => "interrupted", "output" => "one"} = child_tool(context, "Watch")

    [{pid, _}] = Registry.lookup(HalC2.Acp.Registry, thread(context))
    conn = :sys.get_state(pid).conn

    for {late, output} <- [
          {%{"content" => [printed("one"), printed("two")]}, "one\ntwo"},
          {%{"status" => "completed"}, "one\ntwo"}
        ] do
      %{"update" => update} = change("watch", late)
      params = %{"sessionId" => @child, "update" => update}
      send(pid, {:json_rpc, conn, {:notification, "session/update", params}})
      :sys.get_state(pid)
      assert %{"status" => "interrupted", "output" => ^output} = child_tool(context, "Watch")
    end

    context
  end

  defp child_tool(ctx, name) do
    ctx.child
    |> Acp.stream()
    |> StreamState.list("turn-item")
    |> Enum.find(&(&1["toolName"] == name))
  end

  # --- the models of a session opened again ------------------------------------------------

  @models for n <- 1..12, do: ["kimi/k#{n}", "K#{n}"]

  defp effort(levels) do
    %{
      "id" => "effort",
      "name" => "Effort",
      "category" => "thought_level",
      "type" => "select",
      "currentValue" => hd(levels),
      "options" => Enum.map(levels, &%{"value" => &1, "name" => &1})
    }
  end

  step "{string} offers twelve models when probed", %{args: ["acme"]} = context do
    ctx = acme(context)

    Acp.control(ctx, "acme", %{
      "models" => @models,
      "legacyModels" => true,
      "sessionOptions" => [effort(["low", "high"])]
    })

    assert offered(Acp.check("acme")) == Enum.map(@models, &hd/1)
    ctx
  end

  # As Kimi does: `session/load` names no model, and `session/resume` it has not.
  step "{string} reloads a saved session reporting no models", %{args: ["acme"]} = context do
    ctx = run(context, [])

    Acp.control(ctx, "acme", %{
      "resume" => false,
      "resumeWithoutModels" => true,
      "sessionOptions" => [effort(["low", "high", "max"])]
    })

    ctx
  end

  step "the user reopens an {string} thread", %{args: ["acme"]} = context do
    [{pid, _}] = Registry.lookup(HalC2.Acp.Registry, thread(context))
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}, HalC2.Test.Wait.ms()
    ctx = run(context, [])
    assert [_] = Acp.requests(ctx, "acme", "session/load")
    ctx
  end

  step "the model picker still offers the twelve models", context do
    assert offered(Acp.provider("acme")) == Enum.map(@models, &hd/1)

    # Nor does a model option without a choice in it take them.
    :ok =
      HalC2.Acp.put_models("acme", [%{"id" => "model", "type" => "select", "options" => []}])

    assert offered(Acp.provider("acme")) == Enum.map(@models, &hd/1)
    context
  end

  step "option controls the reload reported apply to those models", context do
    for model <- Acp.provider("acme")["models"] do
      assert [%{"id" => "effort", "options" => options}] =
               model["capabilities"]["optionDescriptors"]

      assert Enum.map(options, & &1["id"]) == ["low", "high", "max"]
    end

    context
  end

  defp offered(provider), do: Enum.map(provider["models"], & &1["slug"])

  # --- Kiro ----------------------------------------------------------------------------------

  step "Kiro did not advertise its compact session extension", context do
    ctx = registry_agent(context, "kiro")
    Acp.control(ctx, "acme", %{"kiro" => %{"extensionMethods" => ["_kiro/session/context"]}})
    run(ctx, [])
  end

  step "the user requests compaction", context do
    Acp.follow_up(context, "Acme", "/compact")
  end

  step "the request is refused as unsupported without starting a failing turn", context do
    assert [_, %{"id" => id, "status" => "failed"}] = Acp.await_runs(thread(context), 2)

    assert [%{"runId" => ^id, "title" => "Cannot compact this conversation"} = error] =
             context |> items() |> of_type("error")

    assert %{
             "message" => "This provider does not support context compaction.",
             "retryable" => false
           } = error["failure"]

    # Kiro heard nothing of it, and the conversation goes on in the session it has.
    assert [%{"params" => %{"sessionId" => session}}] =
             Acp.requests(context, "acme", "session/prompt")

    assert Acp.requests(context, "acme", "_kiro/session/compact") == []
    Acp.follow_up(context, "Acme", "hello")
    assert [_, _, %{"status" => "completed"}] = Acp.await_runs(thread(context), 3)

    assert [_, %{"params" => %{"sessionId" => ^session}}] =
             Acp.requests(context, "acme", "session/prompt")

    context
  end
end
