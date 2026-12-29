defmodule HalC2.Acp.CursorChildThreadTest do
  # Review of hal-c2/hal-c2#1284: what a Cursor subagent's updates write to its child
  # thread. The updates are the ACP ones the sidecar sends for the child's session.
  use ExUnit.Case, async: false

  alias HalC2.Acp.ThreadRuntime
  alias HalC2.Orchestration.NativeSubagent
  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Survey"

  setup %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.create_thread(@thread)

    thread = World.thread_id(context, @thread)

    ids = %{
      thread: thread,
      run: "run-1",
      root_node: "node:root",
      provider_thread: nil,
      driver: "cursor"
    }

    sub = NativeSubagent.start(ids, "task-1", %{"prompt" => "List the modules"})

    state = %{
      subagents: %{"task-1" => %{session: "child-s", sub: sub}},
      orphans: %{},
      flush_timer: nil
    }

    {:ok, state: state, sub: sub}
  end

  defp said(id, text),
    do: %{
      "sessionUpdate" => "agent_message_chunk",
      "messageId" => id,
      "content" => %{"text" => text}
    }

  defp texts(state),
    do: for(%{"type" => "assistant_message", "text" => text} <- items(state), do: text)

  # What was written to `stream` since the last look, one entry a write.
  defp writes(stream) do
    receive do
      {:hal_c2_stream, ^stream, {:events, events}} -> [events | writes(stream)]
    after
      0 -> []
    end
  end

  defp update(state, update),
    do: ThreadRuntime.child_update(%{"sessionId" => "child-s", "update" => update}, state)

  defp items(state) do
    state.subagents["task-1"].sub.child
    |> HalC2.Streams.ensure()
    |> HalC2.Streams.Server.state()
    |> StreamState.list("turn-item")
    |> Enum.sort_by(& &1["ordinal"])
  end

  test "the child's messages keep to their ids, in order around its tool call", %{state: state} do
    text =
      &%{
        "sessionUpdate" => "agent_message_chunk",
        "messageId" => &1,
        "content" => %{"text" => &2}
      }

    state =
      state
      |> update(text.("m1", "Check"))
      |> update(text.("m1", "ing"))
      |> update(%{
        "sessionUpdate" => "tool_call",
        "toolCallId" => "c1",
        "kind" => "execute",
        "rawInput" => %{"command" => "ls"}
      })
      |> update(text.("m2", "Done"))

    assert [
             {"assistant_message", "Checking"},
             {"command_execution", _},
             {"assistant_message", "Done"}
           ] =
             items(state)
             |> Enum.filter(&(&1["type"] != "user_message"))
             |> Enum.map(&{&1["type"], &1["text"] || &1["input"]})
  end

  test "the child's thinking is its own item, written on the flush, and never its answer",
       %{state: state, sub: sub} do
    thought = &%{said(&1, &2) | "sessionUpdate" => "agent_thought_chunk"}
    state = update(state, thought.("t1", "Where to"))
    :ok = HalC2.Streams.subscribe(sub.child, self(), nil)
    state = state |> update(thought.("t1", " look")) |> update(thought.("t1", " first"))
    assert writes(sub.child) == []

    # What it says next leaves the thought whole before it.
    state = update(state, said("m1", "Looking"))

    assert [
             %{"type" => "reasoning", "text" => "Where to look first", "streaming" => false},
             %{"type" => "assistant_message", "text" => "Looking"}
           ] = Enum.filter(items(state), &(&1["type"] != "user_message"))

    assert NativeSubagent.said(state.subagents["task-1"].sub) == "Looking"
  end

  test "a child that only thought ends without an answer", %{state: state, sub: sub} do
    chunk = %{said("t1", "Hm") | "sessionUpdate" => "agent_thought_chunk"}
    state = state |> update(chunk) |> update(chunk)
    NativeSubagent.finish(state.subagents["task-1"].sub, "completed", nil)

    assert texts(state) == []
    assert ["HmHm"] = for(%{"type" => "reasoning", "text" => text} <- items(state), do: text)
    thread = HalC2.Streams.state(sub.thread)
    assert StreamState.fetch(thread, "subagent", sub.id)["result"] == nil
  end

  test "a tool that ends while the child speaks does not split what it says", %{state: state} do
    state =
      state
      |> update(%{
        "sessionUpdate" => "tool_call",
        "toolCallId" => "c1",
        "kind" => "execute",
        "rawInput" => %{"command" => "make test"}
      })
      |> update(said(nil, "While that "))
      |> update(%{
        "sessionUpdate" => "tool_call_update",
        "toolCallId" => "c1",
        "status" => "completed"
      })
      |> update(said(nil, "runs"))

    NativeSubagent.write_held(state.subagents["task-1"].sub)
    assert texts(state) == ["While that runs"]
  end

  test "a sparse update keeps the command the child announced", %{state: state} do
    state =
      state
      |> update(%{
        "sessionUpdate" => "tool_call",
        "toolCallId" => "c1",
        "kind" => "execute",
        "rawInput" => %{"command" => "make test"}
      })
      |> update(%{
        "sessionUpdate" => "tool_call_update",
        "toolCallId" => "c1",
        "status" => "completed",
        "content" => [%{"type" => "content", "content" => %{"type" => "text", "text" => "ok"}}]
      })

    assert [
             %{
               "type" => "command_execution",
               "input" => "make test",
               "output" => "ok",
               "status" => "completed"
             }
           ] =
             Enum.filter(items(state), &(&1["type"] == "command_execution"))
  end

  test "the cached call keeps the bounded output, not the whole one", %{state: state} do
    big = String.duplicate("x", HalC2.Orchestration.CommandTail.kept() * 3)

    state =
      state
      |> update(%{
        "sessionUpdate" => "tool_call",
        "toolCallId" => "c1",
        "kind" => "execute",
        "rawInput" => %{"command" => "yes"}
      })
      |> update(%{
        "sessionUpdate" => "tool_call_update",
        "toolCallId" => "c1",
        "status" => "completed",
        "content" => [%{"type" => "content", "content" => %{"type" => "text", "text" => big}}],
        "rawOutput" => %{"output" => big, "exitCode" => 0}
      })

    call = state.subagents["task-1"].sub.calls["c1"]
    assert byte_size(:erlang.term_to_binary(call)) < HalC2.Orchestration.CommandTail.kept() * 2
    assert call["rawOutput"]["exitCode"] == 0
    assert call["rawInput"] == %{"command" => "yes"}
  end

  test "a child's command output is cut to what a thread keeps", %{state: state} do
    big = String.duplicate("x", HalC2.Orchestration.CommandTail.kept() * 3)

    state =
      update(state, %{
        "sessionUpdate" => "tool_call",
        "toolCallId" => "c1",
        "kind" => "execute",
        "status" => "completed",
        "rawInput" => %{"command" => "yes"},
        "content" => [%{"type" => "content", "content" => %{"type" => "text", "text" => big}}]
      })

    [%{"output" => output}] = Enum.filter(items(state), &(&1["type"] == "command_execution"))
    assert byte_size(output) <= HalC2.Orchestration.CommandTail.kept() + 200
  end

  test "a final summary that repeats the end of the streamed text adds no message", %{
    state: state
  } do
    text =
      &%{
        "sessionUpdate" => "agent_message_chunk",
        "messageId" => &1,
        "content" => %{"text" => &2}
      }

    state =
      state
      |> update(text.("m1", "Reading lib/a.ex. "))
      |> update(text.("m1", "Summary: lib has three modules"))

    NativeSubagent.finish(state.subagents["task-1"].sub, "completed", "lib has three modules")

    assert ["Reading lib/a.ex. Summary: lib has three modules"] =
             items(state)
             |> Enum.filter(&(&1["type"] == "assistant_message"))
             |> Enum.map(& &1["text"])
  end

  # Regression: a subagent's call kept no image its tool returned.
  test "an image a child's tool returned is one of the call's attachments, saved once", %{
    state: state
  } do
    data = Base.encode64(<<137, 80, 78, 71, 13, 10, 26, 10, 1>>)

    returned = [
      %{"type" => "content", "content" => %{"type" => "text", "text" => "The page."}},
      %{
        "type" => "content",
        "content" => %{"type" => "image", "mimeType" => "image/png", "data" => data}
      }
    ]

    call = %{"sessionUpdate" => "tool_call_update", "toolCallId" => "c1", "kind" => "other"}

    state =
      state
      |> update(%{call | "sessionUpdate" => "tool_call"} |> Map.put("title", "browser_capture"))
      |> update(Map.put(call, "content", returned))

    tools = &Enum.filter(items(&1), fn item -> item["type"] == "dynamic_tool" end)
    assert [%{"attachments" => [%{"id" => id}] = saved}] = tools.(state)
    assert File.read!(HalC2.Attachments.path(%{"id" => id})) == Base.decode64!(data)

    # The update that ends the call says it all again, or leaves it out.
    state = update(state, call |> Map.put("content", returned) |> Map.put("status", "completed"))
    assert [%{"attachments" => ^saved, "status" => "completed"} = item] = tools.(state)
    refute JSON.encode!(item) =~ data

    assert [%{"attachments" => ^saved}] =
             tools.(update(state, Map.put(call, "status", "completed")))
  end

  # hal-c2#4285: each chunk wrote the whole reply again, and sent it to every client.
  test "a long reply is written as it starts and once more as it ends, not for every chunk", %{
    state: state,
    sub: sub
  } do
    :ok = HalC2.Streams.subscribe(sub.child, self(), nil)
    _ = writes(sub.child)
    chunks = for n <- 1..200, do: "word #{n} "

    state = update(state, said("m1", hd(chunks)))
    assert texts(state) == ["word 1 "]
    assert length(writes(sub.child)) == 1

    state = Enum.reduce(tl(chunks), state, &update(&2, said("m1", &1)))
    NativeSubagent.finish(state.subagents["task-1"].sub, "completed", nil)
    assert texts(state) == [Enum.join(chunks)]
    assert length(writes(sub.child)) == 1
  end

  describe "what was gathered is written first" do
    setup %{state: state, sub: sub} do
      state = state |> update(said("m1", "One ")) |> update(said("m1", "two"))
      assert texts(state) == ["One "]
      # One process writes to both threads and hears of both, in the order they changed.
      for stream <- [sub.thread, sub.child],
          do: :ok = HalC2.Streams.subscribe(stream, self(), nil)

      _ = changes([sub.thread, sub.child])
      {:ok, state: state}
    end

    for status <- ~w(completed failed interrupted cancelled) do
      test "as the subagent ends as #{status}", %{state: state, sub: sub} do
        ended = NativeSubagent.finish(state.subagents["task-1"].sub, unquote(status), nil)

        changes = changes([sub.thread, sub.child])
        said = Enum.find_index(changes, &match?({_, "turn-item", _}, &1))
        over = Enum.find_index(changes, &match?({_, "subagent", _}, &1))
        assert {stream, _, _} = Enum.at(changes, said)
        assert stream == sub.child
        assert said < over

        assert texts(state) == ["One two"]
        refute Map.has_key?(ended, :held)

        assert %{"status" => unquote(status), "result" => "One two"} =
                 sub.thread
                 |> HalC2.Streams.ensure()
                 |> HalC2.Streams.Server.state()
                 |> StreamState.fetch("subagent", sub.id)
      end
    end

    test "as the subagent calls a tool, or starts another message", %{state: state} do
      call = %{"sessionUpdate" => "tool_call", "toolCallId" => "c1", "kind" => "execute"}

      state = update(state, Map.put(call, "rawInput", %{"command" => "ls"}))
      assert texts(state) == ["One two"]

      state = state |> update(said("m2", "Three ")) |> update(said("m2", "four"))
      assert texts(state) == ["One two", "Three "]
      state = update(state, said("m3", "Five"))
      assert texts(state) == ["One two", "Three four", "Five"]
    end

    test "as an answer of its own follows it", %{state: state} do
      NativeSubagent.finish(state.subagents["task-1"].sub, "completed", "The answer")
      assert texts(state) == ["One two", "The answer"]
    end

    test "but for the message that is replaced, whose old text is not written again", %{
      state: state,
      sub: sub
    } do
      handle = state.subagents["task-1"].sub
      fields = %{"text" => "Replaced"}
      native = "cursor-task-message:m1"
      handle = NativeSubagent.item(handle, native, "assistant_message", "completed", fields)

      assert texts(state) == ["Replaced"]
      assert length(writes(sub.child)) == 1
      NativeSubagent.finish(handle, "completed", nil)
      assert texts(state) == ["Replaced"]
    end
  end

  # The entities changed in `streams` since the last look, in order: `{stream, kind, id}`.
  defp changes(streams) do
    receive do
      {:hal_c2_stream, stream, {:events, events}} ->
        true = stream in streams
        for(event <- events, do: {stream, event.kind, event.entity}) ++ changes(streams)

      {:hal_c2_stream, _stream, _other} ->
        changes(streams)
    after
      0 -> []
    end
  end
end
