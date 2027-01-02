defmodule HalC2.Acp.DisplayTest do
  # What a thread keeps of a registry agent's tools when the output is held back
  # (`HalC2.Acp.Progress`), a title comes late, or a compaction falls between turns. The
  # scenarios of `features/providers/acp-registry.feature` have the plain ways.
  use ExUnit.Case, async: false

  import HalC2.Test.AcpScript

  alias HalC2.Test.AcpFixtures, as: Acp
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    ctx =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> Acp.ready()
      |> acme()

    {:ok, ctx: ctx}
  end

  defp tool(fields), do: update(Map.merge(%{"sessionUpdate" => "tool_call"}, call(fields)))

  defp change(fields),
    do: update(Map.merge(%{"sessionUpdate" => "tool_call_update"}, call(fields)))

  defp call(fields) do
    {output, fields} = Map.pop(Map.new(fields, fn {k, v} -> {to_string(k), v} end), "output")
    fields = Map.put_new(fields, "toolCallId", "index")
    content = [%{"type" => "content", "content" => %{"type" => "text", "text" => output}}]
    if output, do: Map.put(fields, "content", content), else: fields
  end

  defp index, do: tool(title: "Index", kind: "other", status: "in_progress", output: "1")

  defp shown(ctx), do: Enum.find(items(ctx), &(&1["type"] == "dynamic_tool"))

  defp runtime(ctx) do
    [{pid, _}] = Registry.lookup(HalC2.Acp.Registry, thread(ctx))
    pid
  end

  # Hands the runtime an update as the agent's connection does.
  defp hear(ctx, %{"update" => update}) do
    pid = runtime(ctx)
    state = :sys.get_state(pid)
    params = %{"sessionId" => state.session_id, "update" => update}
    send(pid, {:json_rpc, state.conn, {:notification, "session/update", params}})
    :sys.get_state(pid)
  end

  test "output held back is shown when the user stops the turn", %{ctx: ctx} do
    ctx = hold(ctx, [index(), change(output: "12"), change(output: "123")])
    assert %{"status" => "running", "output" => "1"} = shown(ctx)
    assert interrupt(ctx)["status"] == "interrupted"
    assert %{"status" => "interrupted", "output" => "123"} = shown(ctx)
  end

  test "output held back is shown when the turn completes without the tool's end", %{ctx: ctx} do
    ctx = run(ctx, [index(), change(output: "12")])
    assert %{"output" => "12"} = shown(ctx)
  end

  test "output held back is shown when the agent dies", %{ctx: ctx} do
    ctx = start(ctx, [index(), change(output: "12"), %{"exit" => 3}])
    assert [%{"status" => "failed"}] = Acp.await_runs(thread(ctx), 1)
    assert %{"status" => "failed", "output" => "12"} = shown(ctx)
  end

  test "a tool's end keeps the last output unless it has one of its own", %{ctx: ctx} do
    ctx =
      run(ctx, [
        index(),
        change(output: "12"),
        change(status: "failed"),
        tool(toolCallId: "own", title: "Own", kind: "other", status: "in_progress", output: "1"),
        change(toolCallId: "own", output: "12"),
        change(toolCallId: "own", status: "completed", output: "done")
      ])

    assert [{"failed", "12"}, {"completed", "done"}] =
             for(%{"type" => "dynamic_tool"} = i <- items(ctx), do: {i["status"], i["output"]})
  end

  # Found by `prop/hal_c2/acp_progress_prop_test.exs`: what was held back before the exit
  # was written over the whole output as the turn ended.
  # Upstream #35869: of an agent of the second generation (`HalC2.Acp.Generation`).
  test "a call that takes back its title and content shows neither", %{ctx: ctx} do
    Acp.control(ctx, "acme", %{"generation" => 2})
    given = %{status: "in_progress", output: "old"}

    named = fn id, kind, more ->
      tool(Map.merge(given, Map.merge(%{toolCallId: id, kind: kind}, more)))
    end

    take_back = &change(toolCallId: &1, title: nil, content: nil, rawInput: nil)

    ctx =
      run(ctx, [
        named.("titled", "execute", %{title: "Old title"}),
        take_back.("titled"),
        named.("known", "execute", %{title: "Old title", rawInput: %{"command" => "make"}}),
        take_back.("known"),
        named.("edit", "edit", %{title: "Old title"}),
        take_back.("edit"),
        named.("look", "other", %{title: "Old title", rawInput: %{"path" => "a"}}),
        take_back.("look"),
        # What it says after is shown as ever.
        named.("again", "other", %{title: "Old title"}),
        take_back.("again"),
        change(toolCallId: "again", title: "New title", output: "new"),
        take_back.("never announced")
      ])

    assert [
             %{"input" => "Command", "output" => ""},
             %{"input" => "make", "output" => ""},
             %{"fileName" => "File change"},
             %{"toolName" => "other", "output" => "", "input" => %{}},
             %{"toolName" => "New title", "output" => "new"},
             %{"toolName" => "tool"}
           ] =
             Enum.filter(
               items(ctx),
               &(&1["type"] in ~w(command_execution file_change dynamic_tool))
             )
  end

  # Review of hal-c2#4455: the title was told from the label by comparing them.
  test "a title taken back leaves the name a call has from elsewhere", %{ctx: ctx} do
    Mc.ensure(HalC2.Mcp)
    Acp.control(ctx, "acme", %{"generation" => 2, "mcpHttp" => true})
    call = fn id, kind, more -> tool(Map.merge(%{toolCallId: id, kind: kind}, more)) end
    take_back = &change(toolCallId: &1, title: nil)
    make = %{"command" => "make"}
    place = [%{"path" => "a.ex"}]

    ctx =
      run(ctx, [
        call.("own", "other", %{title: "mcp__hal-c2__preview_open"}),
        take_back.("own"),
        # As its input and its file name them.
        call.("input", "execute", %{title: "make", rawInput: make}),
        take_back.("input"),
        call.("file", "edit", %{title: "a.ex", locations: place}),
        take_back.("file"),
        # Named so only later, by the very words of the title.
        call.("late input", "execute", %{title: "make"}),
        change(toolCallId: "late input", rawInput: make),
        take_back.("late input"),
        call.("late file", "edit", %{title: "a.ex"}),
        change(toolCallId: "late file", locations: place),
        take_back.("late file"),
        # By the title alone: a part of it, or one that a later title did not replace.
        call.("quoted", "execute", %{title: "Run `npm test`"}),
        take_back.("quoted"),
        call.("retitled", "execute", %{title: "Old"}),
        change(toolCallId: "retitled", title: "Better"),
        take_back.("retitled")
      ])

    names =
      for %{"type" => type} = item <- items(ctx),
          type in ~w(command_execution file_change dynamic_tool),
          do: item["toolName"] || item["input"] || item["fileName"]

    assert names ==
             ~w(hal-c2.preview_open make a.ex make a.ex) ++ ["Command", "Command"]
  end

  # Review of hal-c2#4455: a client asks for the output again only when its size changes.
  test "a running command that takes back its output says it has printed nothing", %{ctx: ctx} do
    Acp.control(ctx, "acme", %{"generation" => 2})
    printed = pipe(ctx, "printed")

    script = [
      create("t", "echo old; echo > #{printed}; exec sleep 60"),
      show("make", "t"),
      %{"hear" => printed}
    ]

    ctx = hold(ctx, script)

    Acp.await_stream(thread(ctx), fn _ -> (command(ctx, "make")["outputSize"] || 0) > 0 end)

    hear(ctx, %{
      "update" => %{
        :cleared => ["content"],
        "sessionUpdate" => "tool_call_update",
        "toolCallId" => "make",
        "content" => []
      }
    })

    cleared = command(ctx, "make")
    assert %{"status" => "running", "output" => ""} = cleared
    refute Map.has_key?(cleared, "outputSize")
    assert HalC2.Orchestration.CommandTail.get(thread(ctx), cleared["id"]) == nil
    interrupt(ctx)
  end

  # Review of hal-c2#4455.
  test "a subagent's call that has no output gains none by taking its content back", %{ctx: ctx} do
    ctx = registry_agent(ctx, "devin")
    Acp.control(ctx, "acme", %{"generation" => 2})
    started = %{"cognition.ai/subagent_started" => %{"agentId" => "helper", "task" => "Look"}}
    spawn = tool(toolCallId: "spawn", title: "Tool", status: "completed", _meta: started)

    calls =
      for kind <- ~w(edit search fetch execute other), step <- [&tool/1, &change/1] do
        fields = [toolCallId: kind, title: kind, kind: kind, status: "in_progress", content: nil]
        Map.put(step.(fields), "session", "helper")
      end

    ctx = run(ctx, [spawn | calls])
    [%{"childThreadId" => child}] = HalC2.StreamState.list(Acp.stream(thread(ctx)), "subagent")
    items = child |> Acp.stream() |> HalC2.StreamState.list("turn-item")

    for type <- ~w(file_change file_search web_search) do
      assert [item] = Enum.filter(items, &(&1["type"] == type))
      refute Map.has_key?(item, "output")
    end

    for type <- ~w(command_execution dynamic_tool),
        do: assert([%{"output" => ""}] = Enum.filter(items, &(&1["type"] == type)))
  end

  test "a subagent's call that takes back its title and content shows neither", %{ctx: ctx} do
    ctx = registry_agent(ctx, "devin")
    Acp.control(ctx, "acme", %{"generation" => 2})
    started = %{"cognition.ai/subagent_started" => %{"agentId" => "helper", "task" => "Look"}}
    spawn = tool(toolCallId: "spawn", title: "Tool", status: "completed", _meta: started)
    look = tool(title: "Old title", kind: "other", output: "old", rawInput: %{"path" => "a"})
    take_back = change(title: nil, content: nil, rawInput: nil)

    ctx = run(ctx, [spawn | Enum.map([look, take_back], &Map.put(&1, "session", "helper"))])

    [%{"childThreadId" => child}] = HalC2.StreamState.list(Acp.stream(thread(ctx)), "subagent")

    assert [%{"toolName" => "other", "output" => "", "input" => %{}}] =
             child
             |> Acp.stream()
             |> HalC2.StreamState.list("turn-item")
             |> Enum.filter(&(&1["type"] == "dynamic_tool"))
  end

  test "a terminal that exited keeps the output it exited with", %{ctx: ctx} do
    terminal = fn output, fields ->
      output = %{"data" => Base.encode64(output)}
      fields = Map.merge(%{"command" => "make", "output" => output}, fields)
      update(Map.merge(%{"sessionUpdate" => "terminal_update", "terminalId" => "t"}, fields))
    end

    ctx =
      run(ctx, [
        terminal.("", %{}),
        terminal.("1", %{}),
        terminal.("12", %{}),
        terminal.("123", %{"exitStatus" => %{"exitCode" => 0}})
      ])

    assert %{"status" => "completed", "output" => "123"} = command(ctx, "make")
  end

  # Clients read the result of HAL-C2's own tools as data, which half of it is not.
  test "a long result of a HAL-C2 tool is kept whole, however it comes", %{ctx: ctx} do
    Mc.ensure(HalC2.Mcp)
    ctx = Acp.control(ctx, "acme", %{"mcpOverAcp" => true})
    result = JSON.encode!(%{"text" => String.duplicate("x", 9_000)})
    own = %{title: "mcp__hal-c2__preview_open", kind: "other", output: result}
    opened = fn id, status -> tool(Map.merge(own, %{toolCallId: id, status: status})) end

    ctx =
      run(ctx, [
        opened.("at once", "completed"),
        opened.("told early", "in_progress"),
        change(toolCallId: "told early", status: "completed"),
        opened.("never ended", "in_progress"),
        tool(toolCallId: "named late", kind: "other", status: "in_progress"),
        change(Map.merge(own, %{toolCallId: "named late", status: "completed"})),
        change(toolCallId: "first an update", title: own.title, kind: "other"),
        change(toolCallId: "first an update", title: "Open", status: "completed", output: result),
        tool(toolCallId: "other", title: "Other", status: "completed", output: result)
      ])

    tools = for %{"type" => "dynamic_tool"} = i <- items(ctx), do: {i["toolName"], i["output"]}
    assert [own, own, own, own, own, {"Other", cut}] = tools
    assert own == {"hal-c2.preview_open", result}
    assert String.length(cut) < 9_000
  end

  test "a full terminal still shows what it prints", %{ctx: ctx} do
    printed = fn data ->
      data = Base.encode64(data)
      update(%{"sessionUpdate" => "terminal_output_chunk", "terminalId" => "t", "data" => data})
    end

    ctx = hold(ctx, [])
    hear(ctx, printed.(String.duplicate(".", 1024 * 1024)))

    for n <- 1..3 do
      line = "line #{n}" <> String.duplicate("-", 300)
      hear(ctx, printed.(line))
      assert command(ctx, "Terminal")["output"] |> String.ends_with?(line)
    end

    interrupt(ctx)
  end

  test "a plugin hears a tool end under the name the thread keeps", %{ctx: ctx} do
    ctx = hold(ctx, [index()])
    hooks = HalC2.Plugins.Hooks
    start_supervised!({Registry, keys: :unique, name: hooks})
    {:ok, _} = Registry.register(hooks, {:observe, "test"}, %{dropped: :counters.new(1, [])})
    hear(ctx, change(status: "completed", title: "Index lib"))
    assert_received {:observe, %{"type" => "turn.item", "tool" => heard}}
    assert {heard, shown(ctx)["toolName"]} == {"Index lib", "Index lib"}
    interrupt(ctx)
  end

  # With its provider plugin running, an instance's turns carry the plugin's driver.
  test "output is held back whichever way the turn names its driver", %{ctx: ctx} do
    ctx = hold(ctx, [index()])

    for driver <- ["acpRegistry", "acme"] do
      :sys.replace_state(runtime(ctx), &put_in(&1.turn.ids.driver, driver))
      before = shown(ctx)["output"]
      hear(ctx, change(output: before <> "x"))
      assert shown(ctx)["output"] == before
      hear(ctx, change(output: before <> String.duplicate("y", 300)))
      assert String.length(shown(ctx)["output"]) == String.length(before) + 300
    end

    interrupt(ctx)
  end

  test "a title that comes late names a tool, not a command that has its text", %{ctx: ctx} do
    late = fn id, kind, title ->
      [
        tool(toolCallId: id, kind: kind, status: "in_progress", title: " "),
        change(toolCallId: id, status: "completed", title: title)
      ]
    end

    ran = %{"command" => "make"}

    ctx =
      run(
        ctx,
        late.("t", "other", "Index") ++
          late.("c", "execute", "Build it") ++
          late.("f", "edit", "Tidy up") ++
          [
            tool(toolCallId: "m", kind: "execute", status: "in_progress", rawInput: ran),
            change(toolCallId: "m", status: "completed", title: "Build it")
          ]
      )

    named = for i <- items(ctx), do: {i["type"], i["toolName"] || i["fileName"] || i["input"]}
    assert {"dynamic_tool", "Index"} in named
    assert {"file_change", "Tidy up"} in named

    assert for({"command_execution", input} <- named, do: input) == ["Build it", "make"]
  end

  test "a compaction between turns has the next prompt carry the instructions", %{ctx: ctx} do
    Mc.ensure(HalC2.Mcp)
    ctx = ctx |> Acp.control("acme", %{"mcpOverAcp" => true}) |> run([])
    assert :sys.get_state(runtime(ctx)).announced

    compaction = &%{"sessionUpdate" => "compaction_update", "compactionId" => "c", "status" => &1}
    assert hear(ctx, update(compaction.("in_progress"))).announced
    refute hear(ctx, update(compaction.("completed"))).announced

    ctx = run(ctx, [])
    prompt = List.last(Acp.requests(ctx, "acme", "session/prompt"))["params"]["prompt"]
    assert hd(prompt)["text"] =~ "<hal_c2_orchestration_instructions>"
    assert :sys.get_state(runtime(ctx)).announced
  end

  test "a compaction's summary is kept as it streams", %{ctx: ctx} do
    part = fn text ->
      update(%{
        "sessionUpdate" => "compaction_summary_chunk",
        "compactionId" => "c",
        "content" => %{"type" => "text", "text" => text}
      })
    end

    done = %{"sessionUpdate" => "compaction_update", "compactionId" => "c"}

    ctx =
      run(ctx, [
        part.("The user "),
        part.("wants tea."),
        update(Map.put(done, "status", "completed"))
      ])

    assert [%{"status" => "completed", "summary" => "The user wants tea."}] =
             Enum.filter(items(ctx), &(&1["type"] == "compaction"))
  end
end
