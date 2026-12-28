defmodule HalC2.Steps.Timeline.ApprovalsAndQuestions do
  @moduledoc """
  Steps for `features/timeline/approvals-and-questions.feature`. The agents are the
  fake providers in `test/support`: "approve run: CMD" asks to run a command, "ask: Q"
  (Codex) asks a question. The fakes log what the MC answered them, which is what
  "is told to" checks.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.Mc.World

  step "the user is looking at a thread in {string} whose agent is working",
       %{args: [project]} = context do
    context =
      if Map.has_key?(context.projects, project),
        do: context,
        else: World.create_project(context, project)

    context
    |> World.working_thread("Current thread")
    |> Map.put(:current, "Current thread")
    |> then(&World.put_client(&1, World.client(&1)))
  end

  # ACP agents only ask the user outside full access (the MC answers them itself there).
  step "the thread runs on an ACP agent such as OpenCode or Cursor", context do
    context =
      context
      |> World.working_thread("OpenCode thread", "OpenCode")
      |> Map.put(:current, "OpenCode thread")

    {{:ok, _}, context} =
      World.dispatch(context, %{
        "type" => "thread.runtime-mode.set",
        "threadId" => World.thread_id(context, "OpenCode thread"),
        "runtimeMode" => "approval-required"
      })

    context
  end

  step "the user allows it always", context do
    respond(context, "acceptAlways")
  end

  step "Codex is told to allow it once, and HAL-C2 allows the next one", context do
    accept = %{"id" => "approval-1", "result" => %{"decision" => "accept"}}
    assert [^accept] = codex_answers(context)

    title = World.current(context)
    {{:ok, _}, context} = World.send_message(context, title, "approve run: npm test")
    run_id = World.run_for(context, title, "approve run: npm test")["id"]

    World.await_thread(context, title, fn state ->
      assert [_only_the_first] = StreamState.list(state, "runtime-request")
      StreamState.get(state, "run")[run_id]["status"] == "completed"
    end)

    assert [^accept, ^accept] = codex_answers(context)
    context
  end

  defp codex_answers(context) do
    for %{"id" => "approval-1"} = answer <- World.codex_requests(context, "response"),
        do: Map.take(answer, ["id", "result"])
  end

  step "an ACP agent such as OpenCode or Cursor is told to allow it always, or once if always is not offered",
       context do
    assert [%{"result" => %{"outcome" => %{"optionId" => "always"}}}] =
             World.acp_requests(context, "response")

    # The same answer when the agent only offers a one-time allow. A different
    # command: the runtime remembers "always" for `npm test` and would not ask.
    context =
      context
      |> World.request_from_agent("approve run: npm lint, once only")
      |> respond("acceptAlways")

    assert [_, %{"result" => %{"outcome" => %{"optionId" => "allow"}}}] =
             World.acp_requests(context, "response")

    context
  end

  step "the user always allows {string} for this session", %{args: [command]} = context do
    context
    |> World.request_from_agent("approve run: #{command}")
    |> respond("acceptForSession")
    |> tap(&await_idle/1)
  end

  step "the agent asks to run {string} again", %{args: [command]} = context do
    title = World.current(context)
    {{:ok, _}, context} = World.send_message(context, title, "approve run: #{command}")
    run_id = World.run_for(context, title, "approve run: #{command}")["id"]

    World.await_thread(context, title, fn state ->
      StreamState.get(state, "run")[run_id]["status"] == "completed" or
        Enum.any?(StreamState.list(state, "runtime-request"), &(&1["status"] == "pending"))
    end)

    Map.put(context, :command, command)
  end

  step "the command runs without asking", context do
    state = World.stream(context, World.current(context))
    assert [_only_the_first] = StreamState.list(state, "runtime-request")

    assert Enum.any?(
             StreamState.list(state, "message"),
             &(&1["role"] == "assistant" and &1["text"] == "ran #{context.command} without asking")
           )

    context
  end

  step "the user always allowed {string} for this session on Claude",
       %{args: [command]} = context do
    title = "Claude thread"
    # Each start of the fake Claude is logged, for `World.claude_starts/1`.
    System.put_env("FAKE_CLAUDE_ARGV_LOG", Path.join(context.mc.home, "claude-argv.jsonl"))
    ExUnit.Callbacks.on_exit(fn -> System.delete_env("FAKE_CLAUDE_ARGV_LOG") end)

    context
    |> World.working_thread(title, "Claude")
    |> Map.put(:current, title)
    |> World.request_from_agent("approve run: #{command}")
    |> respond("acceptForSession")
    |> tap(&await_idle/1)
    |> Map.put(:command, command)
  end

  # The allowance lives in the Claude process: releasing the idle session ends it, and
  # the thread's next message starts another that resumes the conversation.
  step "the Claude session is released and a new session starts", context do
    id = World.thread_id(context, World.current(context))
    assert [{runtime, _}] = Registry.lookup(HalC2.Claude.Registry, id)
    ref = Process.monitor(runtime)
    assert :ok = HalC2.Orchestration.release_session(id)
    assert_receive {:DOWN, ^ref, :process, ^runtime, _}, 5_000
    Map.put(context, :claude_starts, length(World.claude_starts(context)))
  end

  @doc """
  The Claude half of "the user is asked again": a new Claude process, resuming the
  conversation, asks about the command the released session had been allowed. The
  step itself lives in `HalC2.Steps.Providers.PermissionModes`, which shares its text.
  """
  def asked_again_by_new_claude_session(context) do
    state = World.stream(context, World.current(context))
    request = StreamState.get(state, "runtime-request")[context.request_id]
    assert %{"status" => "pending", "kind" => "command"} = request

    assert Enum.any?(
             StreamState.list(state, "turn-item"),
             &(&1["requestId"] == context.request_id and
                 &1["prompt"] == "Bash: " <> context.command)
           )

    # Asked by a new Claude process continuing the same conversation.
    starts = World.claude_starts(context)
    assert length(starts) == context.claude_starts + 1
    assert "--resume" in List.last(starts)

    refute Enum.any?(
             StreamState.list(state, "message"),
             &(&1["text"] == "ran #{context.command} without asking")
           )

    context
  end

  step "the agent asks {string}", %{args: [question]} = context do
    context = World.request_from_agent(context, "ask: #{question}")
    state = World.stream(context, World.current(context))

    assert Enum.any?(
             StreamState.list(state, "turn-item"),
             &(&1["type"] == "user_input_request" and
                 Enum.any?(&1["questions"] || [], fn q -> q["question"] == question end))
           )

    context
  end

  step "the user dismisses the question", context do
    if World.fakes_feature?(context) do
      title = World.current_thread(context)
      request = context[:request] || World.await_request(context, title)

      {:ok, _} =
        HalC2.Orchestration.dispatch(%{
          "type" => "thread.user-input.dismiss",
          "threadId" => World.thread_id(context, title),
          "requestId" => request["id"]
        })

      Map.put(context, :request, request)
    else
      assert {:ok, _} =
               HalC2.Orchestration.dispatch(%{
                 "type" => "thread.user-input.dismiss",
                 "threadId" => World.thread_id(context, World.current(context)),
                 "requestId" => context.request_id
               })

      context
    end
  end

  step "the question is closed as dismissed", context do
    state =
      World.await_thread(
        context,
        World.current(context),
        &(StreamState.get(&1, "runtime-request")[context.request_id]["status"] != "pending")
      )

    request = StreamState.get(state, "runtime-request")[context.request_id]
    assert request["status"] == "cancelled"

    assert [%{"status" => "cancelled"}] =
             state
             |> StreamState.list("turn-item")
             |> Enum.filter(&(&1["type"] == "user_input_request"))

    refute Map.has_key?(request, "answers")
    context
  end

  # Codex's form of it: a request with no question to answer ("ask nothing").
  step "the agent asked a question that has no options and allows no custom answer", context do
    World.request_from_agent(context, "ask nothing", false)
  end

  step "the question is closed as unanswerable and the turn stops waiting", context do
    title = World.current(context)

    state =
      World.await_thread(
        context,
        title,
        &(StreamState.get(&1, "runtime-request")[context.request_id]["status"] != "pending")
      )

    request = StreamState.get(state, "runtime-request")[context.request_id]
    assert %{"status" => "cancelled", "kind" => "user_input"} = request
    refute Map.has_key?(request, "answers")

    assert [%{"status" => "cancelled", "questions" => []}] =
             state
             |> StreamState.list("turn-item")
             |> Enum.filter(&(&1["type"] == "user_input_request"))

    assert StreamState.get(state, "node")[request["nodeId"]]["status"] == "completed"

    # Nothing is left waiting on the user, and the turn ends.
    state = await_idle(context)
    refute Enum.any?(StreamState.list(state, "runtime-request"), &(&1["status"] == "pending"))
    context
  end

  step "the agent is not given an answer", context do
    # The fake Codex logs the answer before it finishes the turn.
    await_idle(context)

    assert [%{"result" => %{"answers" => answers}}] =
             World.codex_requests(context, "response") |> Enum.filter(&(&1["id"] == "input-1"))

    assert answers == %{}
    context
  end

  # --- a Stop the provider never ends (upstream #30695) --------------------------------

  # One run waits on a question and an approval at once ("ask and approve"). Its Codex
  # takes a stop and never ends the turn (FAKE_CODEX_IGNORE_INTERRUPT, read as the
  # thread's own app-server starts), so the run stays open for a Force stop.
  step "a stalled run is waiting for approval or an answer", context do
    World.put_os_env("FAKE_CODEX_IGNORE_INTERRUPT", "1")
    title = "Stalled thread"

    context =
      context
      |> World.create_thread(title, nil, %{
        "modelSelection" => %{"instanceId" => World.instance("Codex"), "model" => "gpt-5.4"}
      })
      |> Map.put(:current, title)

    {{:ok, _}, context} = World.send_message(context, title, "ask and approve")

    state =
      World.await_thread(context, title, fn state ->
        state
        |> StreamState.list("runtime-request")
        |> Enum.filter(&(&1["status"] == "pending"))
        |> Enum.map(& &1["kind"])
        |> Enum.sort() == ["command", "user_input"]
      end)

    [run] = StreamState.list(state, "run")
    assert run["status"] in ~w(running waiting)

    Map.merge(context, %{
      running: run["id"],
      requests: Enum.map(StreamState.list(state, "runtime-request"), & &1["id"])
    })
  end

  step "the user stops it and the provider never reports completion", context do
    title = World.current(context)

    assert {:ok, _} =
             HalC2.Orchestration.dispatch(%{
               "type" => "run.interrupt",
               "threadId" => World.thread_id(context, title),
               "runId" => context.running,
               "stopDelegated" => true
             })

    # Codex took the stop and never ends the turn: its run goes on.
    state =
      World.await_thread(context, title, fn state ->
        state |> StreamState.list("runtime-request") |> Enum.all?(&(&1["status"] == "cancelled"))
      end)

    assert StreamState.get(state, "run")[context.running]["completedAt"] == nil

    assert [_] = World.codex_requests(context, "turn/interrupt")
    context
  end

  step "the interrupted request no longer offers a response on any client", context do
    title = World.current(context)
    id = World.thread_id(context, title)
    state = World.stream(context, title)
    requests = StreamState.get(state, "runtime-request")
    nodes = StreamState.get(state, "node")

    # The request, its node and its card close together: no client reads any as open.
    for request_id <- context.requests do
      assert %{"status" => "cancelled"} = request = requests[request_id]

      assert nodes[request["nodeId"]]["status"] not in ~w(pending running waiting),
             inspect(nodes[request["nodeId"]])

      cards =
        for item <- StreamState.list(state, "turn-item"),
            item["requestId"] == request_id,
            do: item

      assert [card] = cards
      assert card["status"] not in ~w(pending running waiting), inspect(card)
    end

    assert World.await_row(id, &(&1["pendingRuntimeRequest"] == nil))

    # A late answer from a client that still showed the card is refused, and reaches
    # neither the request nor the provider.
    for {request_id, answer} <- [
          {Enum.find(context.requests, &(requests[&1]["kind"] == "command")),
           %{"decision" => "accept"}},
          {Enum.find(context.requests, &(requests[&1]["kind"] == "user_input")),
           %{"answers" => %{"color" => "Red"}}}
        ] do
      command =
        Map.merge(answer, %{
          "type" => "runtime-request.respond",
          "threadId" => id,
          "requestId" => request_id
        })

      assert {:error, _} = HalC2.Orchestration.dispatch(command)
    end

    assert {:error, _} =
             HalC2.Orchestration.dispatch(%{
               "type" => "thread.user-input.dismiss",
               "threadId" => id,
               "requestId" => Enum.find(context.requests, &(requests[&1]["kind"] == "user_input"))
             })

    assert World.codex_requests(context, "response")
           |> Enum.filter(&(&1["id"] in ["approval-1", "input-1"])) == []

    after_answers = StreamState.get(World.stream(context, title), "runtime-request")

    for request_id <- context.requests,
        do: assert(after_answers[request_id]["status"] == "cancelled")

    context
  end

  # --- sending a message while approvals wait (Upstream #21503) -------------------------

  @commands %{"approval-a" => "rm -rf build", "approval-b" => "npm publish"}

  step "the agent is waiting for the user to approve two commands", context do
    title = World.current(context)
    {pid, runtime} = World.codex_runtime(context, title)

    for {id, command} <- @commands do
      send(
        pid,
        {:json_rpc, runtime.conn,
         {:request, id, "item/commandExecution/requestApproval",
          %{
            "threadId" => runtime.native_thread_id,
            "turnId" => runtime.turn.native_turn_id,
            "itemId" => "cmd-#{id}",
            "command" => command
          }}}
      )
    end

    World.await_state(context, title, &(length(pending(&1)) == 2))
    [run] = World.runs(context, title)

    # What a client does with a message sent now: it declines what waits, then steers.
    Map.merge(context, %{waiting_run: run["id"], send_message: &decline_and_steer/2})
  end

  # The client's own setting: the MC is told how each message is to be delivered.
  step "follow-ups are set to queue", context do
    World.update_settings(context, %{"followUpBehavior" => "queue"})
  end

  step "both commands are declined without running", context do
    # Its reply to the message is the receipt that it heard the answers before it.
    state = redirected(context)
    assert pending(state) == []

    answers =
      for %{"id" => id, "result" => %{"decision" => decision}} <-
            World.codex_requests(context, "response"),
          is_map_key(@commands, id),
          into: %{},
          do: {id, decision}

    assert answers == %{"approval-a" => "decline", "approval-b" => "decline"}

    assert Enum.filter(StreamState.list(state, "turn-item"), &(&1["type"] == "command_execution")) ==
             []

    context
  end

  step "the message steers the waiting turn instead of queueing behind it", context do
    state = redirected(context)
    assert [%{"id" => run}] = StreamState.list(state, "run")
    assert run == context.waiting_run

    assert [%{"runId" => ^run}] =
             Enum.filter(StreamState.list(state, "message"), &(&1["text"] == context.sent))

    # The agent heard both answers before the message that redirects it.
    log = World.codex_log(context)
    answered = for {%{"method" => "response"}, at} <- log, do: at
    assert [steered] = for({%{"method" => "turn/steer"}, at} <- log, do: at)
    assert length(answered) == 2 and Enum.max(answered) < steered
    context
  end

  defp redirected(context) do
    World.await_state(context, World.current(context), fn state ->
      Enum.any?(StreamState.list(state, "message"), &(&1["text"] == "steered: " <> context.sent))
    end)
  end

  defp decline_and_steer(context, text) do
    title = World.current(context)

    context =
      for request <- pending(World.stream(context, title)), reduce: context do
        context ->
          {{:ok, _}, context} =
            World.dispatch(context, %{
              "type" => "runtime-request.respond",
              "threadId" => World.thread_id(context, title),
              "requestId" => request["id"],
              "decision" => "decline"
            })

          context
      end

    {{:ok, _}, context} =
      World.dispatch(context, %{
        "type" => "message.dispatch",
        "threadId" => World.thread_id(context, title),
        "messageId" => "msg-redirect",
        "text" => text,
        "attachments" => [],
        "deliveryIntent" => "steer",
        "dispatchMode" => %{"type" => "queue_after_active"}
      })

    Map.put(context, :sent, text)
  end

  defp pending(state),
    do: Enum.filter(StreamState.list(state, "runtime-request"), &(&1["status"] == "pending"))

  defp respond(context, decision) do
    title = World.current(context)

    assert {:ok, _} =
             HalC2.Orchestration.dispatch(%{
               "type" => "runtime-request.respond",
               "threadId" => World.thread_id(context, title),
               "requestId" => context.request_id,
               "decision" => decision
             })

    await_idle(context)
    context
  end

  # The turn the answer let finish.
  defp await_idle(context) do
    title = World.current(context)

    World.await_thread(context, title, fn state ->
      state |> StreamState.list("run") |> Enum.all?(&(&1["status"] not in ["running", "queued"]))
    end)
  end
end
