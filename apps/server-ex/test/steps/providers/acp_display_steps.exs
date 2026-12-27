defmodule HalC2.Steps.Providers.AcpDisplay do
  @moduledoc """
  Steps for `features/providers/acp-registry.feature`: what the thread shows of the session
  updates a registry agent sends, its tools, plans, compactions and messages. The agent is
  the scripted "acme" (`HalC2.Test.AcpScript`).
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions
  import HalC2.Test.AcpScript

  alias HalC2.StreamState
  alias HalC2.Test.AcpFixtures, as: Acp
  alias HalC2.Test.Mc

  # --- helpers -----------------------------------------------------------------------

  defp call(id, fields),
    do: update(Map.merge(%{"sessionUpdate" => "tool_call", "toolCallId" => id}, fields))

  defp change(id, fields),
    do: update(Map.merge(%{"sessionUpdate" => "tool_call_update", "toolCallId" => id}, fields))

  defp printed(text), do: [%{"type" => "content", "content" => text(text)}]
  defp text(text), do: %{"type" => "text", "text" => text}

  defp chunk(kind, text, id),
    do: update(%{"sessionUpdate" => kind, "messageId" => id, "content" => text(text)})

  defp of_type(ctx, type), do: Enum.filter(items(ctx), &(&1["type"] == type))
  defp tool_names(ctx), do: ctx |> of_type("dynamic_tool") |> Enum.map(& &1["toolName"])
  defp entities(ctx, kind), do: ctx |> thread() |> Acp.stream() |> StreamState.list(kind)

  # What the thread showed of an item, one entry each time that changed: a client gets
  # every write of the log.
  defp shown(ctx, item_id, fields) do
    {_, shown} =
      HalC2.Store.reduce_stream(
        ctx.mc.store,
        thread(ctx),
        0,
        {nil, []},
        fn %{patch: patch}, {entity, shown} ->
          entity = HalC2.Patch.apply(entity, patch)
          {entity, [Enum.map(fields, &entity[&1]) | shown]}
        end,
        entities: [item_id]
      )

    shown |> Enum.reverse() |> Enum.dedup()
  end

  # --- a tool's output ----------------------------------------------------------------

  # A command's output is the user's to read whole, so it keeps 256 KiB
  # (`HalC2.Orchestration.CommandTail`); this is any other tool's.
  step "a tool of {string} has produced more than 8,000 characters of output", context do
    long = Enum.map_join(1..2_000, "\n", &"é line #{&1}")
    assert String.length(long) > 8_000
    index = %{"title" => "Index", "kind" => "other", "status" => "in_progress"}
    ctx = context |> acme() |> hold([call("index", Map.put(index, "content", printed(long)))])
    running = of_type(ctx, "dynamic_tool")
    interrupt(ctx)

    ctx =
      run(ctx, [
        call("again", index),
        change("again", %{"status" => "completed", "content" => printed(long)})
      ])

    [_, completed] = of_type(ctx, "dynamic_tool")
    Map.merge(ctx, %{long: long, long_tools: running ++ [completed]})
  end

  step "the thread keeps the last 8,000 characters under the line {string}",
       %{args: [line]} = context do
    kept = line <> "\n\n" <> String.slice(context.long, -8_000, 8_000)

    assert Enum.map(context.long_tools, &{&1["status"], &1["output"]}) ==
             [{"running", kept}, {"completed", kept}]

    context
  end

  # Each report has the whole output so far, as ACP has it.
  step "a tool of {string} reports its output many times a second", context do
    so_far = fn characters -> String.duplicate("x", characters) end
    at = fn characters -> change("index", %{"content" => printed(so_far.(characters))}) end

    reports =
      [call("index", %{"title" => "Index", "kind" => "other", "status" => "pending"}), at.(10)] ++
        Enum.map(11..13, at) ++
        [change("index", %{"title" => "Index lib", "content" => printed(so_far.(14))})] ++
        Enum.map(15..16, at) ++
        [change("index", %{"status" => "in_progress", "content" => printed(so_far.(17))})] ++
        Enum.map(18..27, at) ++
        Enum.map([28, 282, 283], at) ++
        Enum.map(284..286, at) ++
        [status("index", "completed")]

    context |> acme() |> Map.put(:script, reports)
  end

  step "the updates arrive", context do
    ctx = run(context, context.script)
    [%{"id" => id}] = of_type(ctx, "dynamic_tool")
    Map.put(ctx, :shown, shown(ctx, id, ~w(toolName status output)))
  end

  step "the first update, every change of title or status, and the tool's completion are always shown",
       context do
    sizes = for [name, status, output] <- context.shown, do: {name, status, size(output)}

    assert {"Index", "running", 10} in sizes
    assert {"Index lib", "running", 14} in sizes
    assert {"Index lib", "running", 17} in sizes
    # It completed without output: what it last reported is not lost.
    assert List.last(sizes) == {"Index lib", "completed", 286}
    context
  end

  step "updates in between are shown only once 256 new characters or ten skipped updates have built up",
       context do
    sizes =
      for([_, _, output] <- context.shown, size(output) > 0, do: size(output)) |> Enum.dedup()

    # 27 is the tenth since 17, and 283 brings the 256th character since 27.
    assert sizes == [10, 14, 17, 27, 283, 286]
    context
  end

  defp size(nil), do: 0
  defp size(output), do: String.length(output)

  step "a character of more than one byte arrives half in one piece of output and half in the next",
       context do
    <<first::binary-size(2), rest::binary>> = "€"

    chunk = fn bytes ->
      update(%{
        "sessionUpdate" => "terminal_output_chunk",
        "terminalId" => "euro",
        "data" => Base.encode64(bytes)
      })
    end

    opened = %{"sessionUpdate" => "terminal_update", "terminalId" => "euro", "command" => "price"}

    # The thread has had the turn of the step before.
    context
    |> acme()
    |> Map.put(:turns, 1)
    |> run([
      update(opened),
      chunk.("5 " <> first),
      chunk.(rest <> " each\n"),
      update(Map.put(opened, "exitStatus", %{"exitCode" => 0}))
    ])
  end

  step "the output shows that character once and unbroken", context do
    assert %{"output" => "5 € each\n", "status" => "completed"} = command(context, "price")
    context
  end

  # --- a tool's title and exit code -----------------------------------------------------

  step ~r/^"(?<agent>[^"]+)" runs a tool of the kind (?<kind>command|file edit|background monitor|terminal) without a title$/,
       %{args: [_, kind]} = context do
    untitled =
      case kind do
        "command" ->
          call("untitled", %{"kind" => "execute", "status" => "completed"})

        "file edit" ->
          call("untitled", %{"kind" => "edit", "status" => "completed"})

        "background monitor" ->
          call("untitled", %{"status" => "completed", "rawInput" => %{"variant" => "monitor"}})

        "terminal" ->
          update(%{
            "sessionUpdate" => "terminal_update",
            "terminalId" => "untitled",
            "exitStatus" => %{"exitCode" => 0}
          })
      end

    context |> acme() |> run([untitled])
  end

  step "the thread shows it as {string}", %{args: [title]} = context do
    assert [item] =
             Enum.filter(
               items(context),
               &(&1["type"] in ~w(command_execution file_change dynamic_tool))
             )

    # A tool's `input` is a map; what a command's line shows is its text.
    shown = [item["toolName"], item["fileName"], item["input"]]
    assert Enum.find(shown, &is_binary/1) == title
    context
  end

  @code %{"rawOutput" => %{"exitCode" => 3, "output" => "said"}}

  step ~r/^a command "(?<agent>[^"]+)" runs (?<state>finished|failed|is still running|was interrupted)$/,
       %{args: [_, state]} = context do
    ctx = acme(context)

    running =
      call("made", %{
        "kind" => "execute",
        "status" => "in_progress",
        "rawInput" => %{"command" => "make"}
      })

    ended = fn status -> change("made", Map.put(@code, "status", status)) end

    case state do
      "finished" ->
        run(ctx, [running, ended.("completed")])

      "failed" ->
        run(ctx, [running, ended.("failed")])

      "is still running" ->
        hold(ctx, [running, ended.("in_progress")])

      # The command the user stopped reports how it died.
      "was interrupted" ->
        ctx =
          start(ctx, [
            running,
            ended.("in_progress"),
            %{"hold" => true, "last" => [ended.("failed")["update"]]}
          ])

        Acp.await_stream(thread(ctx), fn _ -> command(ctx, "held") end)
        assert interrupt(ctx)["status"] == "interrupted"
        assert command(ctx, "make")["status"] == "interrupted"
        ctx
    end
  end

  step "its exit code is shown", context do
    assert %{"exitCode" => 3} = command(context, "make")
    context
  end

  step "its exit code is not shown", context do
    command = command(context, "make")
    assert command["output"] == "said"
    refute command["exitCode"]
    context
  end

  # --- HAL-C2's own tools ------------------------------------------------------------------

  # An agent has HAL-C2's tools once it says how it reaches them.
  defp with_tools(ctx, agent) do
    Mc.ensure(HalC2.Mcp)
    Acp.control(ctx, agent, %{"mcpOverAcp" => true})
  end

  step "{string} names tools of the HAL-C2 MCP server in its own style", context do
    context |> acme() |> with_tools("acme")
  end

  step "{string} calls a HAL-C2 tool", context do
    input = %{"title" => "Look at the logs"}

    own = [
      %{"title" => "mcp__hal-c2__delegate_task"},
      %{"title" => "hal-c2_delegate_task"},
      %{"title" => "hal-c2.delegate_task"},
      %{"title" => "@hal-c2/delegate_task"},
      %{"title" => "delegate_task (hal-c2 MCP Server)"},
      %{"title" => "delegate_task", "_meta" => %{"serverId" => "hal-c2"}},
      %{
        "title" => "Call a tool",
        "_meta" => %{"is_mcp_tool_call" => true},
        "rawInput" => %{
          "server" => "hal-c2",
          "tool" => "delegate_task",
          "arguments" => input
        }
      }
    ]

    others = [
      %{"title" => "mcp__hal-c2-docs__delegate_task"},
      %{"title" => "mcp__linear__delegate_task"},
      %{"title" => "delegate_task (linear MCP Server)"},
      %{"title" => "hal-c2.make_tea"},
      %{"title" => "delegate_task", "_meta" => %{"serverId" => "linear"}}
    ]

    calls = fn calls, name ->
      for {fields, n} <- Enum.with_index(calls) do
        call(
          "#{name}-#{n}",
          Map.merge(%{"kind" => "other", "status" => "completed", "rawInput" => input}, fields)
        )
      end
    end

    ctx = run(context, calls.(own, "own") ++ calls.(others, "other"))
    Map.merge(ctx, %{tool_input: input, own_calls: length(own), others: others})
  end

  step "the thread shows it as a HAL-C2 tool", context do
    shown = context |> of_type("dynamic_tool") |> Enum.take(context.own_calls)

    assert Enum.map(shown, &{&1["toolName"], &1["input"]}) ==
             List.duplicate({"hal-c2.delegate_task", context.tool_input}, context.own_calls)

    context
  end

  step "a tool of another MCP server with a similar name is not shown as one", context do
    assert Enum.drop(tool_names(context), context.own_calls) ==
             Enum.map(context.others, & &1["title"])

    context
  end

  step "the registry agent Hermes has its own tool {string}", context do
    ctx = context |> Acp.ready() |> Acp.publish() |> Acp.run_as("hermes", "hermes")
    Acp.add_registry_instance("hermes", "hermes")
    with_tools(ctx, "hermes")
  end

  step "Hermes calls it with the title {string}", %{args: [title]} = context do
    calls = [
      call("own", %{"title" => title, "kind" => "other", "status" => "completed"})["update"]
    ]

    ctx = Acp.launch(context, "Acme", "hermes", "updates " <> JSON.encode!(calls))
    assert [%{"status" => "completed"}] = Acp.await_runs(thread(ctx), 1)
    # It was given HAL-C2's tools, so the name could have been one of theirs.
    assert HalC2.Mcp.current(thread(ctx), "hermes")
    Map.put(ctx, :title, title)
  end

  step "the call is shown as Hermes' own tool, not as HAL-C2's delegation", context do
    assert tool_names(context) == [context.title]
    context
  end

  # --- plans ------------------------------------------------------------------------------

  @three ["Read the code", "Fix the bug", "Run the tests"]

  defp entries(statuses) do
    for {text, status} <- Enum.zip(@three, statuses),
        do: %{"content" => text, "priority" => "medium", "status" => status}
  end

  defp plan(entries), do: update(%{"sessionUpdate" => "plan", "entries" => entries})

  defp plan_update(plan),
    do: update(%{"sessionUpdate" => "plan_update", "plan" => Map.put(plan, "planId", "the-plan")})

  # The task list as the thread has it: its state, and its steps.
  defp task_list(ctx) do
    assert [%{"steps" => steps, "status" => status}] = entities(ctx, "plan")
    assert [%{"steps" => ^steps}] = of_type(ctx, "todo_list")
    {status, Enum.map(steps, &{&1["text"], &1["status"]})}
  end

  step "{string} reported a plan of three steps during a turn", context do
    script = [plan(entries(~w(completed in_progress pending)))]
    ctx = context |> acme() |> hold(script)
    assert {"active", [_, _, _]} = task_list(ctx)
    interrupt(ctx)
    Map.merge(context, %{script: script})
  end

  step "{string} replaces its plan with an empty one", context do
    # A turn of a thread of its own, where the plan it replaces is the turn's.
    %{context | threads: %{}} |> acme() |> run(context.script ++ [plan([])])
  end

  step "the task list shows no steps", context do
    assert task_list(context) == {"completed", []}
    context
  end

  step "{string} shares a plan of three steps", context do
    context |> acme() |> Map.put(:script, [plan(entries(~w(in_progress pending pending)))])
  end

  step "{string} completes the first and last steps and cancels the second", context do
    run(context, context.script ++ [plan(entries(~w(completed cancelled completed)))])
  end

  step "the plan shows the two completed steps and leaves the cancelled one out", context do
    assert {_, [{"Read the code", "completed"}, {"Run the tests", "completed"}]} =
             task_list(context)

    context
  end

  step "the plan is complete", context do
    assert {"completed", _} = task_list(context)
    context
  end

  @plan_file "file:///w/PLAN.md"

  step ~r/^"(?<agent>[^"]+)" (?<sends>sends a list of plan entries|sends an entry with no text|sends a plan written as markdown|points to a plan file|sends a plan of a kind HAL-C2 cannot read|removes its plan)$/,
       %{args: [_, sends]} = context do
    items = fn entries -> plan_update(%{"type" => "items", "entries" => entries}) end
    listed = entries(~w(completed in_progress pending))

    updates =
      case sends do
        "sends a list of plan entries" ->
          [items.(listed)]

        "sends an entry with no text" ->
          [items.(List.update_at(listed, 1, &Map.put(&1, "content", " ")))]

        "sends a plan written as markdown" ->
          [plan_update(%{"type" => "markdown", "content" => "# Plan\n\n- read it"})]

        "points to a plan file" ->
          [plan_update(%{"type" => "file", "uri" => @plan_file})]

        "sends a plan of a kind HAL-C2 cannot read" ->
          [plan_update(%{"type" => "hologram", "beam" => 1})]

        "removes its plan" ->
          [items.(listed), update(%{"sessionUpdate" => "plan_removed", "planId" => "the-plan"})]
      end

    context |> acme() |> run(updates)
  end

  step ~r/^the thread's plan (?<shows>shows each entry with its status|names that entry by its position, such as "Step 2"|shows the text as one pending step|shows "Plan file:" and the file's address|says the plan content is unsupported, naming its kind|is emptied)$/,
       %{args: [shows | _]} = context do
    {_, steps} = task_list(context)

    case shows do
      "shows each entry" <> _ ->
        assert steps == Enum.zip(@three, ~w(completed running pending))

      "names that entry" <> _ ->
        assert [_, {"Step 2", "running"}, _] = steps

      "shows the text" <> _ ->
        assert steps == [{"# Plan\n\n- read it", "pending"}]

      "shows \"Plan file:\"" <> _ ->
        assert steps == [{"Plan file: #{@plan_file}", "pending"}]

      "says the plan content" <> _ ->
        assert steps == [{"[Unsupported ACP plan content: hologram]", "pending"}]

      "is emptied" ->
        assert steps == []
    end

    refute Enum.any?(items(context), &((&1["title"] || "") =~ "Unsupported ACP update"))
    context
  end

  # --- compaction -----------------------------------------------------------------------

  defp compacting(status, fields \\ %{}) do
    update(
      Map.merge(
        %{"sessionUpdate" => "compaction_update", "compactionId" => "c1", "status" => status},
        fields
      )
    )
  end

  step ~r/^"(?<agent>[^"]+)" reports that compacting the conversation (?<state>started|finished|failed|was cancelled)$/,
       %{args: [_, state]} = context do
    ctx = acme(context)
    started = compacting("in_progress")

    case state do
      "started" -> hold(ctx, [started])
      "finished" -> run(ctx, [started, compacting("completed")])
      "failed" -> run(ctx, [started, compacting("failed", %{"error" => "No room"})])
      "was cancelled" -> run(ctx, [started, compacting("cancelled")])
    end
  end

  step ~r/^the thread shows the work item "(?<title>[^"]+)" as (?<shown>in progress|completed|failed)$/,
       %{args: [title, shown]} = context do
    status = if shown == "in progress", do: "running", else: shown
    assert [%{"title" => ^title, "status" => ^status}] = of_type(context, "compaction")
    context
  end

  # What the last prompt the agent got says of HAL-C2's tools.
  defp instructed?(ctx) do
    [%{"text" => text} | _] =
      List.last(Acp.requests(ctx, "acme", "session/prompt"))["params"]["prompt"]

    text =~ "<hal_c2_orchestration_instructions>" and text =~ "## HAL-C2 collaborative browser"
  end

  step "{string} was given HAL-C2's browser and orchestration instructions", context do
    ctx = context |> acme() |> with_tools("acme") |> run([])
    assert instructed?(ctx)
    ctx = run(ctx, [])
    refute instructed?(ctx)
    ctx
  end

  step ~r/^compacting the conversation in "(?<agent>[^"]+)" (?<result>finishes|finishes from "\/compact" with no report|fails)$/,
       %{args: [_, result | _]} = context do
    case result do
      "finishes" ->
        run(context, [compacting("in_progress"), compacting("completed")])

      "fails" ->
        run(context, [compacting("in_progress"), compacting("failed")])

      _ ->
        Acp.follow_up(context, "Acme", "/compact")
        turns = context.turns + 1
        assert List.last(Acp.await_runs(thread(context), turns))["status"] == "completed"
        Map.put(context, :turns, turns)
    end
  end

  step ~r/^the next prompt (?<resends>carries|does not carry) the instructions$/,
       %{args: [resends]} = context do
    ctx = run(context, [])
    assert instructed?(ctx) == (resends == "carries")
    # Once is enough.
    refute instructed?(run(ctx, []))
    ctx
  end

  # --- messages ---------------------------------------------------------------------------

  step "{string} echoes the user's message back as part of the turn", context do
    ctx = acme(context)

    echoes = [
      chunk("user_message_chunk", "please fix it", "u1"),
      update(%{
        "sessionUpdate" => "user_message",
        "messageId" => "u1",
        "content" => [text("please fix it")]
      }),
      chunk("agent_message_chunk", "On it.", "a1")
    ]

    run(ctx, echoes)
  end

  step "the thread shows the message once", context do
    assert [%{"text" => "script " <> _}] = of_type(context, "user_message")

    assert Enum.map(of_type(context, "assistant_message"), & &1["text"]) == [
             "On it.",
             "script done"
           ]

    # Nor does it say that it could not read the echo.
    assert of_type(context, "system_notice") == []
    context
  end

  step "an ACP agent streams {string} in a message, then a thought, then {string} in the same message",
       %{args: [first, second]} = context do
    context
    |> acme()
    |> run([
      chunk("agent_message_chunk", first, "m1"),
      chunk("agent_thought_chunk", "Is that all?", "t1"),
      chunk("agent_message_chunk", second, "m1")
    ])
  end

  step("the user looks at the reply", context, do: context)

  step "the message reads {string} in its first place in the thread",
       %{args: [reply]} = context do
    [message, thought, _done] =
      context
      |> items()
      |> Enum.filter(&(&1["type"] in ["assistant_message", "reasoning"]))
      |> Enum.sort_by(& &1["ordinal"])

    assert {message["type"], thought["type"]} == {"assistant_message", "reasoning"}
    # Both parts bring the space between them; Markdown shows one.
    assert String.replace(message["text"], ~r/ +/, " ") == reply
    context
  end

  # --- context usage ------------------------------------------------------------------------

  step "{string} reported 37,347 tokens used of a 1,000,000 token window during a turn",
       context do
    usage = %{"sessionUpdate" => "usage_update", "used" => 37_347, "size" => 1_000_000}
    context |> acme() |> Map.put(:script, [update(usage)])
  end

  step "the turn ends with a total of 94,740 tokens spent across its model requests",
       context do
    context
    |> Acp.control("acme", %{
      "promptUsage" => %{
        "totalTokens" => 94_740,
        "inputTokens" => 90_000,
        "outputTokens" => 4_740
      }
    })
    |> run(context.script)
  end

  step "the context meter still shows 37,347 of 1,000,000 tokens", context do
    assert [%{"contextUsage" => usage}] = entities(context, "provider-thread")
    assert usage == %{"usedTokens" => 37_347, "maxTokens" => 1_000_000}
    assert [%{"tokenUsage" => turn}] = entities(context, "provider-turn")
    assert Map.delete(turn, "updatedAt") == usage
    context
  end

  # --- a turn's tokens ----------------------------------------------------------------------

  @used %{"totalTokens" => 2_612, "inputTokens" => 2_432, "outputTokens" => 180}

  step "the GLM agent from the registry reports the tokens each prompt used", context do
    ctx = context |> Acp.ready() |> Acp.publish()
    Acp.publish(ctx, [Acp.acme_agent(ctx, id: "glm-acp-agent")])
    Acp.run_as(ctx, "glm", "glm")
    Acp.control(ctx, "glm", %{"promptUsage" => @used})
    Acp.add_registry_instance("glm", "glm-acp-agent")
    ctx
  end

  step "a turn on it completes having used 2432 input and 180 output tokens", context do
    ctx = Acp.launch(context, "Acme", "glm", "hello")
    assert [%{"status" => "completed"}] = Acp.await_runs(thread(ctx), 1)
    ctx
  end

  step "the turn's token usage is 2432 input and 180 output tokens", context do
    assert [%{"turnTokenUsage" => usage}] = entities(context, "provider-turn")

    assert %{"usageStatus" => "complete", "inputTokens" => 2_432, "outputTokens" => 180} = usage
    context
  end

  # It does report a usage, so recording that would be the guess.
  step "{string} is not known to report the tokens each prompt used", context do
    context |> acme() |> Acp.control("acme", %{"promptUsage" => @used})
  end

  step "a turn on {string} completes", context do
    ctx = run(context, [])
    assert [%{"status" => "completed"}] = Acp.await_runs(thread(ctx), 1)
    ctx
  end

  step "the turn's token usage is unavailable", context do
    assert [%{"turnTokenUsage" => usage}] = entities(context, "provider-turn")
    assert usage["usageStatus"] == "unavailable"
    refute Map.has_key?(usage, "inputTokens")
    context
  end

  step "switching the thread to another provider is not refused for lack of context allowance",
       context do
    Acp.run_as(context, "other", "other")
    Acp.add_registry_instance("other", "acme")

    for {instance, turns} <- [{"other", 2}, {"acme", 3}] do
      selection = %{"instanceId" => instance, "model" => "default"}
      Acp.follow_up(context, "Acme", "go on", %{"modelSelection" => selection})
      assert List.last(Acp.await_runs(thread(context), turns))["status"] == "completed"
      assert [_ | _] = Acp.requests(context, instance, "session/prompt")
    end

    context
  end

  # --- output an agent replaces ----------------------------------------------------------------

  step "a tool in the root session streamed partial output", context do
    index = %{"title" => "Index", "kind" => "other", "status" => "in_progress"}

    script = [
      call("index", index),
      change("index", %{"content" => printed("a partial line")})
    ]

    ctx = context |> acme() |> hold(script)
    assert [%{"output" => "a partial line"}] = of_type(ctx, "dynamic_tool")
    interrupt(ctx)
    Map.put(ctx, :script, script)
  end

  step "the agent replaces its content with the final result", context do
    final = change("index", %{"status" => "completed", "content" => printed("the result")})
    run(context, context.script ++ [final])
  end

  step "only the final result appears as output", context do
    assert %{"status" => "completed", "output" => "the result"} =
             context |> of_type("dynamic_tool") |> List.last()

    context
  end

  step "an ACP tool streams text followed by a patch", context do
    patch = %{"type" => "diff", "path" => "notes.txt", "oldText" => "old\n", "newText" => "new\n"}
    index = %{"title" => "Rewrite", "kind" => "other", "status" => "in_progress"}

    context
    |> acme()
    |> run([
      call("rewrite", index),
      change("rewrite", %{"content" => printed("Rewriting notes")}),
      change("rewrite", %{
        "status" => "completed",
        "content" => printed("Rewriting notes") ++ [patch]
      })
    ])
  end

  step "the output includes the text followed by the patch", context do
    assert [%{"output" => output}] = of_type(context, "dynamic_tool")
    assert output == "Rewriting notes\nnotes.txt\n--- before\nold\n\n+++ after\nnew\n"
    context
  end

  step "an ACP v1 agent sends a null name while updating a named tool call", context do
    named = %{"title" => "Look it up", "name" => "lookup", "kind" => "other"}
    nameless = %{"name" => nil, "title" => nil, "status" => "completed"}

    context
    |> acme()
    |> run([
      call("kept", Map.put(named, "status", "completed")),
      call("nulled", Map.put(named, "status", "in_progress")),
      change("nulled", nameless)
    ])
  end

  step "the call keeps its original name", context do
    assert [kept, nulled] = of_type(context, "dynamic_tool")
    assert is_binary(kept["toolName"])
    fields = ~w(toolName title status)
    assert Map.take(nulled, fields) == Map.take(kept, fields)
    context
  end
end
