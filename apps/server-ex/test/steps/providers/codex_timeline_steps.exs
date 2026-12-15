defmodule HalC2.Steps.Providers.CodexTimeline do
  @moduledoc """
  Steps for how Codex's items become the thread's timeline in
  `features/providers/codex.feature`: hook stops, question ids, searches and
  plans a turn leaves unfinished, image generation, MCP server notices and
  native subagent progress. Codex runs on `fake_codex.py`; what the steps
  deliver as the app-server would is sent straight to the thread's runtime.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.Mc.World

  @thread "Codex work"

  defp start_waiting(context, title \\ @thread) do
    context =
      context |> World.fake_providers() |> World.launch_on(title, "codex", "wait for me")

    World.await_running(context, title)
    World.await_provider_log(context, "codex", &(get_in(&1, ["in", "method"]) == "turn/start"))
    context
  end

  defp ctx_params(context, title \\ @thread) do
    {_, runtime} = World.codex_runtime(context, title)
    %{"threadId" => runtime.native_thread_id, "turnId" => runtime.turn.native_turn_id}
  end

  defp notify(context, method, params, title \\ @thread),
    do: World.codex_notify(context, title, method, Map.merge(ctx_params(context, title), params))

  defp notify_item(context, event, item, title \\ @thread),
    do: notify(context, "item/#{event}", %{"item" => item}, title)

  defp await_item(context, fun, title \\ @thread) do
    World.await_value(context, title, fn state ->
      Enum.find(StreamState.list(state, "turn-item"), fun)
    end)
  end

  # Codex ends the running turn as `status`.
  defp end_turn(context, status, title \\ @thread) do
    {_, runtime} = World.codex_runtime(context, title)
    turn = %{"id" => runtime.turn.native_turn_id, "status" => status}

    turn =
      if status == "failed", do: Map.put(turn, "error", %{"message" => "it broke"}), else: turn

    World.codex_notify(context, title, "turn/completed", %{"turn" => turn})
    World.await_runs(context, title, [status])
    context
  end

  defp stop_result(context) do
    await_item(context, &(&1["type"] == "run_interrupt_result"))["message"]
  end

  # --- a turn a hook stopped -----------------------------------------------------------------------

  defp hook_stops(context, event, reason) do
    context = start_waiting(context)

    notify(context, "hook/completed", %{
      "run" => %{
        "id" => "hook-1",
        "eventName" => event,
        "source" => "project",
        "status" => "stopped",
        "entries" => [
          %{"kind" => "feedback", "text" => "ignored"},
          %{"kind" => "stop", "text" => " #{reason} "}
        ]
      }
    })

    # The hook's report is read before what follows it.
    World.await_value(context, @thread, fn _ ->
      {_, runtime} = World.codex_runtime(context, @thread)
      runtime.turn[:stop_reason]
    end)

    Map.put(context, :hook_reason, reason)
  end

  step "a Codex hook stops the running turn with the reason {string}",
       %{args: [reason]} = context do
    hook_stops(context, "preCompact", reason)
  end

  step "Codex ends the turn as interrupted", context do
    end_turn(context, "interrupted")
  end

  step "the turn reads as stopped with {string}", %{args: [reason]} = context do
    assert stop_result(context) =~ reason
    context
  end

  step "a Codex hook stopped the running turn with a reason", context do
    hook_stops(context, "stop", "Hold on")
  end

  step "the user stops the turn as well", context do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, @thread),
        "runId" => World.latest_run(context, @thread)["id"]
      })

    World.await_runs(context, @thread, ["interrupted"])
    context
  end

  step "the turn reads as stopped by the user", context do
    assert stop_result(context) == "Stopped by user"
    context
  end

  step "a Codex hook with an unfamiliar event name stops a run", context do
    context
    |> hook_stops("preModelRequest", "Budget exhausted")
    |> end_turn("interrupted")
  end

  step "the user sees the hook's stop reason", context do
    assert stop_result(context) == "preModelRequest hook (project): Budget exhausted"
    context
  end

  # --- question identifiers --------------------------------------------------------------------------

  step "Codex asks a question with the identifier {string}", %{args: [id]} = context do
    context = start_waiting(context)
    {pid, runtime} = World.codex_runtime(context, @thread)

    params =
      Map.merge(ctx_params(context), %{
        "itemId" => "ask-1",
        "questions" => [
          %{
            "id" => id,
            "header" => "Pick",
            "question" => "Which one?",
            "options" => [%{"label" => "Red"}, %{"label" => "Blue"}]
          }
        ]
      })

    send(
      pid,
      {:json_rpc, runtime.conn, {:request, "input-1", "item/tool/requestUserInput", params}}
    )

    Map.put(context, :request, World.await_request(context, @thread))
  end

  step "the user submits an answer", context do
    # The question as the thread shows it, and so as the user answers it.
    shown = await_item(context, &(&1["type"] == "user_input_request" and &1["questions"]))
    [question] = shown["questions"]

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "runtime-request.respond",
        "threadId" => World.thread_id(context, @thread),
        "requestId" => context.request["id"],
        "answers" => %{question["id"] => "Red"}
      })

    context
  end

  step "Codex receives the answer under {string} including the spaces", %{args: [id]} = context do
    reply =
      World.await_provider_log(
        context,
        "codex",
        &(get_in(&1, ["in", "id"]) == "input-1" and get_in(&1, ["in", "method"]) == nil)
      )

    assert get_in(reply, ["in", "result", "answers"]) == %{id => %{"answers" => ["Red"]}}
    context
  end

  # --- a search the turn left unfinished --------------------------------------------------------------

  step "Codex started a web search but never reported its outcome", context do
    Map.put(context, :search_endings, ["completed", "failed", "interrupted"])
  end

  # Each ending is its own turn of its own thread: a search a turn left open is
  # that turn's.
  step "the turn ends", context do
    results =
      for status <- context.search_endings do
        title = "Codex search #{status}"
        context = start_waiting(context, title)
        search = %{"type" => "webSearch", "id" => "search-1", "query" => "q"}
        notify_item(context, "started", search, title)
        await_item(context, &(&1["type"] == "web_search" and &1["status"] == "running"), title)
        end_turn(context, status, title)

        item =
          await_item(context, &(&1["type"] == "web_search" and &1["status"] != "running"), title)

        {status, item["status"]}
      end

    Map.put(context, :search_results, results)
  end

  step "the search is cancelled on success and otherwise shares the turn's failed or interrupted status",
       context do
    assert context.search_results == [
             {"completed", "cancelled"},
             {"failed", "failed"},
             {"interrupted", "interrupted"}
           ]

    context
  end

  # --- plan updates -----------------------------------------------------------------------------------

  step "a Codex turn emits a plan update", context do
    context = start_waiting(context)

    notify(context, "turn/plan/updated", %{
      "plan" => [
        %{"step" => "Read the code", "status" => "completed"},
        %{"step" => "Fix it", "status" => "inProgress"}
      ]
    })

    context
  end

  step "the plan update is recorded and the turn finishes", context do
    await_item(context, &(&1["type"] == "todo_list"))
    end_turn(context, "completed")
  end

  step "the plan item is marked completed rather than remaining stuck in running state",
       context do
    state = World.stream(context, @thread)
    [item] = Enum.filter(StreamState.list(state, "turn-item"), &(&1["type"] == "todo_list"))
    assert item["status"] == "completed"
    assert StreamState.get(state, "node")[item["nodeId"]]["status"] == "completed"
    context
  end

  # --- a native subagent's live progress -------------------------------------------------------------

  # Codex spawns subagent `child` on the running turn of `title`, which starts `command`.
  defp subagent_runs(context, title, child, command) do
    context = start_waiting(context, title)

    notify_item(
      context,
      "started",
      %{
        "type" => "collabAgentToolCall",
        "id" => "collab-1",
        "tool" => "spawnAgent",
        "prompt" => "Run the tests",
        "senderThreadId" => ctx_params(context, title)["threadId"],
        "receiverThreadIds" => [child],
        "status" => "inProgress",
        "agentsStates" => %{child => %{"status" => "running"}}
      },
      title
    )

    World.codex_notify(context, title, "item/started", %{
      "threadId" => child,
      "turnId" => "#{child}-turn",
      "item" => %{"type" => "commandExecution", "id" => "#{child}-cmd", "command" => command}
    })

    context
  end

  defp subagent_row(context, title, fun) do
    World.await_value(context, title, fn state ->
      with [subagent] <- StreamState.list(state, "subagent"),
           item = StreamState.get(state, "turn-item")["turn-item:subagent:#{subagent["id"]}"],
           true <- fun.(subagent, item) do
        {subagent, item}
      else
        _ -> nil
      end
    end)
  end

  step "Codex spawned a native subagent that is running {string}", %{args: [command]} = context do
    context |> subagent_runs(@thread, "native-child-1", command) |> Map.put(:command, command)
  end

  step "the subagent row shows the child's current command progress", context do
    command = context.command
    subagent_row(context, @thread, &(&1["progress"] == command and &2["progress"] == command))
    context
  end

  step "when the child finishes or the thread reopens idle, the live command progress is cleared",
       context do
    # The child finishes.
    notify_item(context, "completed", %{
      "type" => "collabAgentToolCall",
      "id" => "collab-1",
      "tool" => "spawnAgent",
      "senderThreadId" => ctx_params(context)["threadId"],
      "receiverThreadIds" => ["native-child-1"],
      "status" => "completed",
      "agentsStates" => %{"native-child-1" => %{"status" => "completed", "message" => "green"}}
    })

    subagent_row(
      context,
      @thread,
      &(&1["status"] == "completed" and &1["progress"] == nil and &2["progress"] == nil)
    )

    # The MC stops while another thread's child runs: the row keeps the progress
    # it showed until the thread is opened again, idle.
    title = "Codex reopened"
    context = subagent_runs(context, title, "native-child-2", context.command)
    subagent_row(context, title, &(&1["progress"] == context.command and &2 != nil))
    context = %{context | mc: HalC2.Test.Mc.restart(context.mc), clients: %{}}

    subagent_row(
      context,
      title,
      &(&1["status"] not in ["pending", "running"] and &2["progress"] == context.command)
    )

    context = World.post_message(context, title, "hello")

    World.await_provider_log(
      context,
      "codex",
      &(get_in(&1, ["in", "method"]) == "thread/resume")
    )

    subagent_row(context, title, &(&1["progress"] == nil and &2["progress"] == nil))
    context
  end

  # --- an MCP server that fails to start ------------------------------------------------------------

  @mcp_error "MCP client for `example_mcp` failed to start: handshaking with MCP server failed"

  step "a Codex thread starts a turn with a configured MCP server that fails to start", context do
    context = World.fake_providers(context)
    World.put_os_env("FAKE_CODEX_MCP_FAILED", "example_mcp: " <> @mcp_error)
    World.launch_on(context, @thread, "codex", "hello")
  end

  step "the thread shows a notice naming the failed MCP server and its error", context do
    World.await_runs(context, @thread, ["completed"])

    notice =
      await_item(context, &(&1["type"] == "system_notice" and &1["title"] =~ "example_mcp"))

    assert notice["title"] == "MCP server example_mcp failed to start"
    assert notice["message"] == @mcp_error
    assert notice["status"] == "completed"
    context
  end

  # --- generated images as tool calls -------------------------------------------------------

  # Codex runs with a home of the scenario's own, where it saves its images.
  defp image_home(context) do
    context = World.fake_providers(context)
    home = HalC2.Test.Mc.tmp_dir(context.mc, "codex-timeline-images")
    World.merge_settings(%{"providers" => %{"codex" => %{"homePath" => home}}})
    context
  end

  defp image_rows(context, title) do
    for item <- StreamState.list(World.stream(context, title), "turn-item"),
        item["toolName"] == "image_gen.imagegen",
        do: item
  end

  step "Codex generates an image", context do
    context = image_home(context)
    gate = HalC2.Test.Mc.tmp_dir(context.mc, "codex-timeline-image-gate")
    World.put_os_env("FAKE_CODEX_GATE", gate)

    context =
      context
      |> World.launch_on("Codex draws", "codex", "draw a fox")
      |> World.launch_on("Codex draws slowly", "codex", "draw slowly")
      |> World.launch_on("Codex draws quietly", "codex", "draw without words")

    for title <- ["Codex draws", "Codex draws slowly", "Codex draws quietly"],
        do: World.await_runs(context, title, ["completed"])

    Map.put(context, :image_gate, gate)
  end

  step "the thread shows a tool call with the image's prompt", context do
    rows = image_rows(context, "Codex draws")
    assert length(rows) == 3
    assert Enum.all?(rows, &(&1["type"] == "dynamic_tool" and &1["title"] == "Generate image"))
    assert Enum.all?(rows, &(&1["input"] == %{"prompt" => "a fox"}))
    context
  end

  step "it ends showing the image, the failure or the cancellation", context do
    rows = Enum.sort_by(image_rows(context, "Codex draws"), & &1["output"]["savedPath"])
    assert ["completed", "completed", "failed"] == Enum.map(rows, & &1["status"]) |> Enum.sort()

    for row <- rows,
        row["status"] == "completed",
        do: assert(row["output"]["savedPath"] =~ ~r/image-.*-[12]\.png$/)

    assert [%{"output" => %{"failure" => "content policy"}}] =
             Enum.filter(rows, &(&1["status"] == "failed"))

    # The turn ended with its image still generating: cancelled, until the image arrives.
    assert [%{"status" => "cancelled"}] = image_rows(context, "Codex draws slowly")
    File.write!(Path.join(context.image_gate, "image"), "")

    World.await_value(context, "Codex draws slowly", fn state ->
      match?(
        [%{"status" => "completed", "output" => %{"savedPath" => _}}],
        for(
          i <- StreamState.list(state, "turn-item"),
          i["toolName"] == "image_gen.imagegen",
          do: i
        )
      )
    end)

    context
  end

  step "an image-only reply does not replace the tool call", context do
    assert [%{"status" => "completed"} = row] = image_rows(context, "Codex draws quietly")
    [reply] = World.replies(context, "Codex draws quietly")
    assert reply == HalC2.Codex.GeneratedImages.embed(row["output"]["savedPath"])
    context
  end

  step "Codex emits an image generation item carrying a fileId without an inline data payload",
       context do
    context |> image_home() |> World.launch_on(@thread, "codex", "draw without words")
  end

  step "the MC processes the completed item", context do
    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "the generated image is kept and shown in the thread instead of being dropped", context do
    assert [%{"output" => %{"fileId" => "file-" <> _, "savedPath" => path}}] =
             image_rows(context, @thread)

    assert File.exists?(path)
    assert World.replies(context, @thread) == [HalC2.Codex.GeneratedImages.embed(path)]
    context
  end

  # --- reasoning summaries beside tool calls ---------------------------------------------------

  step "a Codex thread on Codex's built-in OpenAI provider", context do
    start_waiting(context)
  end

  # Codex reasons, calls a tool before the summary's second section, and then sends it.
  step "a turn reasons and then calls a tool", context do
    section = fn index, text ->
      part = %{"itemId" => "think-1", "summaryIndex" => index}
      notify(context, "item/reasoning/summaryPartAdded", part)
      notify(context, "item/reasoning/summaryTextDelta", Map.put(part, "delta", text))
    end

    notify_item(context, "started", %{"type" => "reasoning", "id" => "think-1"})
    section.(0, "**Reading** the file first.")

    notify_item(context, "started", %{
      "type" => "commandExecution",
      "id" => "cmd-1",
      "command" => "cat notes.md",
      "status" => "inProgress"
    })

    running =
      await_item(context, &(&1["type"] == "command_execution" and &1["input"] == "cat notes.md"))

    section.(1, "**Then** the answer.")
    notify_item(context, "completed", %{"type" => "reasoning", "id" => "think-1"})
    context = end_turn(context, "completed")
    Map.put(context, :tool_while_reasoning, running)
  end

  step "the tool call does not wait for the reasoning summary to finish", context do
    [start] =
      for %{"in" => %{"method" => "thread/start", "params" => params}} <-
            World.provider_log(context, "codex"),
          do: params

    assert start["config"]["features"]["concurrent_reasoning_summaries"] == true
    assert context.tool_while_reasoning["status"] == "running"
    context
  end

  step "the summary is shown a finished section at a time", context do
    assert %{
             "text" => "**Reading** the file first.\n\n**Then** the answer.",
             "status" => "completed"
           } =
             await_item(context, &(&1["type"] == "reasoning"))

    context
  end

  # --- delegated children archived on idle ---------------------------------------------------

  # "Parent", while its turn runs, delegates `task` to a Codex child that answers at once;
  # returns the task once its result reached "Parent".
  defp delegated_child(context, task) do
    {:ok, %{"taskId" => id}} =
      World.mcp_tool(context, "Parent", "delegate_task", %{"task" => task, "mode" => "async"})

    found =
      World.await_state(
        context,
        "Parent",
        &(get_in(StreamState.get(&1, "subagent"), [id, "completionDelivery", "state"]) in [
            "delivered",
            "acknowledged"
          ]),
        15_000
      )

    task = StreamState.get(found, "subagent")[id]
    assert task["status"] == "completed"
    World.await_row(task["childThreadId"], &(&1["activeRunId"] == nil))
    task
  end

  defp native_thread(child_id) do
    child_id
    |> HalC2.Streams.state()
    |> StreamState.list("provider-thread")
    |> Enum.find_value(&get_in(&1, ["nativeThreadRef", "nativeId"]))
  end

  defp archived(context) do
    for %{"in" => %{"method" => "thread/archive", "params" => %{"threadId" => id}}} <-
          World.provider_log(context, "codex"),
        do: id
  end

  step "a delegated Codex child task completed and its result was delivered to its parent",
       context do
    gate = HalC2.Test.Mc.tmp_dir(context.mc, "codex-timeline-parent-gate")
    World.put_os_env("FAKE_CODEX_GATE", gate)

    # Each conversation gets a native id of its own (FAKE_SESSIONS, in the scenario's home).
    World.put_os_env("FAKE_SESSIONS", "1")

    context =
      context |> image_home() |> World.launch_on("Parent", "codex", "answer from gate")

    World.await_running(context, "Parent")
    # The MCP tools find their caller by its sidebar row, which follows the stream.
    World.await_row(World.thread_id(context, "Parent"), &(&1["activeRunId"] != nil))
    delivered = delegated_child(context, "hello")

    # A second child whose result has not reached the parent yet, as when the parent
    # was never told it ended.
    pending = delegated_child(context, "hello")
    File.write!(Path.join(gate, "answer"), "Delegated both.")
    # The wake that brings the results runs and ends too.
    # The wake that brings the results waits on the fake ("wait" is in it): stopped.
    World.await_runs(context, "Parent", ["completed", "running"])

    interrupt_wakes(context, 2)

    {:ok, _} =
      HalC2.Streams.commit(World.thread_id(context, "Parent"), :thread, [
        {"subagent", pending["id"],
         %{"s" => %{"completionDelivery" => %{"state" => "pending", "observedByRunId" => nil}}}}
      ])

    Map.merge(context, %{delivered_child: delivered, pending_child: pending})
  end

  # Stops the parent's wake run, and the follow-up wake that may carry in the result
  # the stopped one did not (`Delegation.flush_pending/1`), until the parent is idle:
  # whether the second result reaches the first wake or a follow-up is down to timing.
  # Each interrupted run's report (`Delegation.report/5`) starts that follow-up; it is
  # waited on through the delegation hook, as the run ends before the report starts.
  defp interrupt_wakes(context, wakes) when wakes > 0 do
    parent = World.thread_id(context, "Parent")
    Application.put_env(:hal_c2, :delegation_hook, {__MODULE__, :reporting, [self(), parent]})

    try do
      {:ok, _} =
        HalC2.Orchestration.dispatch(%{
          "type" => "run.interrupt",
          "threadId" => parent,
          "runId" => World.latest_run(context, "Parent")["id"]
        })

      assert_receive {:reporting, reporter}, 10_000
      ref = Process.monitor(reporter)
      assert_receive {:DOWN, ^ref, _, _, _}, 30_000
    after
      Application.delete_env(:hal_c2, :delegation_hook)
    end

    active =
      parent
      |> HalC2.Streams.state()
      |> HalC2.StreamState.list("run")
      |> Enum.any?(&(&1["status"] in ~w(pending queued preparing starting running waiting)))

    if active, do: interrupt_wakes(context, wakes - 1), else: World.await_idle(context, "Parent")
  end

  @doc false
  def reporting(test, parent, :reporting, parent), do: send(test, {:reporting, self()})
  def reporting(_test, _parent, _stage, _id), do: :ok

  step "the child's provider session goes idle and is unloaded", context do
    for task <- [context.delivered_child, context.pending_child] do
      assert :ok = HalC2.Orchestration.release_session(task["childThreadId"])
    end

    context
  end

  step "Codex is asked to archive the child conversation so it does not pile up in Recents",
       context do
    native = native_thread(context.delivered_child["childThreadId"])
    assert is_binary(native)
    assert native in archived(context)
    context
  end

  step "a delegated child whose completion has not been delivered yet is unloaded without archiving",
       context do
    native = native_thread(context.pending_child["childThreadId"])
    assert is_binary(native)
    refute native in archived(context)
    assert [] == Registry.lookup(HalC2.Codex.Registry, context.pending_child["childThreadId"])
    context
  end
end
