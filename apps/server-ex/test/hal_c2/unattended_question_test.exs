defmodule HalC2.UnattendedQuestionTest do
  # hal-c2#4224: a question asked in a thread a plugin runs with nobody watching is
  # refused as it opens, and each provider is told why as far as its protocol has room.
  # Codex's and Claude's blocking questions are in `orchestration_test.exs`.
  use ExUnit.Case, async: false

  alias HalC2.StreamState
  alias HalC2.Test.{FakeAcp, Mc}
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Review"
  @text "choose please"
  @reason "Nobody is here to answer. File the report."

  setup %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))

    %{context: context}
  end

  # As `HalC2.Plugins.Host.launch_thread/4` launches one with `:unattended`.
  defp launch(context, instance, text) do
    id = "th-review-#{System.unique_integer([:positive])}"
    :ok = HalC2.Streams.subscribe(id, self(), nil)

    {:ok, _} =
      HalC2.Orchestration.launch_thread(
        %{
          "commandId" => "cmd-#{id}",
          "threadId" => id,
          "projectId" => World.project(context, "shop").id,
          "title" => @thread,
          "modelSelection" => %{"instanceId" => instance, "model" => "fake/one"},
          "runtimeMode" => "full-access",
          "interactionMode" => "default",
          "workspaceStrategy" => %{"type" => "root"},
          "createdBy" => "system",
          "creationSource" => "server",
          "initialMessage" => %{"messageId" => "msg-#{id}", "text" => text, "attachments" => []}
        },
        plugin: %{"id" => "reviewer", "kind" => "review", "unattended" => "File the report."}
      )

    context |> put_in([:threads, @thread], id) |> Map.put(:thread, @thread)
  end

  defp ask(context, instance, step) do
    turns = [%{"match" => @text, "steps" => [step]}]
    context = launch(installed(context, instance, turns), instance, @text)
    state = FakeAcp.await_run(context, "completed")

    assert [%{"status" => "cancelled", "kind" => "user_input"} = request] =
             StreamState.list(state, "runtime-request")

    refute Map.has_key?(request, "answers")
    context
  end

  defp installed(context, "muse", turns),
    do: FakeAcp.install_muse(context, %{"turns" => turns}, enabled: true)

  # Antigravity signed in with Google: its token file is all the MC looks at.
  defp installed(context, "antigravity", turns) do
    config = %{"googleAuth" => true, "turns" => turns}
    binary = "agy_acp_server.par"
    context = FakeAcp.install(context, "antigravity", config, binary: binary, enabled: true)
    harness = Path.join(Path.dirname(context.fakes["antigravity"].bin), "localharness_external")
    File.write!(harness, "#!/bin/sh\n")
    File.chmod!(harness, 0o755)
    token = HalC2.Acp.Antigravity.token_path("antigravity")
    assert String.starts_with?(token, context.mc.home)
    File.mkdir_p!(Path.dirname(token))
    File.write!(token, JSON.encode!(%{"account" => "user@example.com"}))
    context
  end

  defp installed(context, instance, turns),
    do: FakeAcp.install(context, instance, %{"turns" => turns}, enabled: true)

  defp request(method, params), do: %{"request" => %{"method" => method, "params" => params}}

  test "Grok gets the reason as its answer to each question", %{context: context} do
    options = [%{"label" => "Postgres"}, %{"label" => "SQLite"}]

    questions =
      for text <- ["Which database?", "Which port?"],
          do: %{"question" => text, "options" => options}

    params = %{"toolCallId" => "q-1", "mode" => "default", "questions" => questions}
    context = ask(context, "grok", request("x.ai/ask_user_question", params))

    assert [%{"result" => %{"outcome" => "accepted"} = result}] = FakeAcp.answers(context)
    assert %{"Which database?" => ["Other"], "Which port?" => ["Other"]} = result["answers"]

    assert %{"Which database?" => %{"notes" => @reason}, "Which port?" => %{"notes" => @reason}} =
             result["annotations"]
  end

  test "Muse Code gets the reason as its answer", %{context: context} do
    question = %{"header" => "Color", "question" => "Pick a color", "options" => ~w(red green)}
    context = ask(context, "muse", %{"question" => question})

    assert [%{"params" => %{"answers" => [%{"questionId" => "q1", "freeText" => @reason}]}}] =
             FakeAcp.received(context, "userInput/answer")
  end

  test "OpenCode's form is cancelled", %{context: context} do
    params = %{
      "mode" => "form",
      "message" => "Questions",
      "requestedSchema" => %{
        "type" => "object",
        "properties" => %{"q0" => %{"type" => "string", "title" => "Which database?"}},
        "required" => []
      }
    }

    context = ask(context, "opencode", request("elicitation/create", params))
    assert [%{"result" => %{"action" => "cancel"}}] = FakeAcp.answers(context)
  end

  test "Antigravity's question is cancelled", %{context: context} do
    params = %{
      "toolCall" => %{
        "toolCallId" => "interaction_1",
        "title" => "Pick a color?",
        "status" => "pending"
      },
      "options" => [
        %{"optionId" => "opt-red", "name" => "Red", "kind" => "allow_once"},
        %{"optionId" => "opt-blue", "name" => "Blue", "kind" => "allow_once"}
      ]
    }

    context = ask(context, "antigravity", request("session/request_permission", params))

    assert [%{"result" => %{"outcome" => %{"outcome" => "cancelled"}}}] =
             FakeAcp.answers(context)
  end

  defp working(context) do
    context = context |> World.fake_providers() |> launch("codex", "wait for me")
    World.await_running(context, @thread)
    World.await_provider_log(context, "codex", &(get_in(&1, ["in", "method"]) == "turn/start"))
    context
  end

  # A user who writes into the run is there to answer, though a plugin started it.
  test "a question is asked once the user has steered the run", %{context: context} do
    # Codex accepts the steer, and its turn goes on.
    context = context |> working() |> World.open_gate("queue-steer")
    id = World.thread_id(context, @thread)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => id,
        "messageId" => "steer",
        "text" => "ask me which color",
        "attachments" => [],
        "dispatchMode" => %{"type" => "start_immediately"},
        "deliveryIntent" => "auto"
      })

    {pid, runtime} = World.codex_runtime(context, @thread)

    question = %{
      "id" => "color",
      "question" => "Which color?",
      "options" => [%{"label" => "Red"}]
    }

    params = %{"itemId" => "ask-1", "questions" => [question]}
    send(pid, {:json_rpc, runtime.conn, {:request, 991, "item/tool/requestUserInput", params}})

    # A refused one is pending for a moment too: only one that is asked takes an answer.
    request_id =
      World.await_stream(id, fn state ->
        with [%{"status" => "pending", "id" => request_id}] <-
               StreamState.list(state, "runtime-request"),
             do: request_id,
             else: (_ -> nil)
      end)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "runtime-request.respond",
        "threadId" => id,
        "requestId" => request_id,
        "answers" => %{"color" => "Red"}
      })

    World.await_stream(id, fn state ->
      match?([%{"status" => "resolved"}], StreamState.list(state, "runtime-request"))
    end)
  end

  test "a question Codex goes on without is closed, and its turn runs on", %{context: context} do
    context = working(context)
    {_, runtime} = World.codex_runtime(context, @thread)

    World.codex_notify(context, @thread, "item/completed", %{
      "threadId" => runtime.native_thread_id,
      "turnId" => runtime.turn.native_turn_id,
      "item" => %{
        "type" => "agentMessage",
        "id" => "msg-async",
        "delivery" => "async",
        "text" => "",
        "questions" => [%{"title" => "Which color?", "options" => ["Red", "Blue"]}]
      }
    })

    World.await_stream(World.thread_id(context, @thread), fn state ->
      match?([%{"status" => "cancelled"}], StreamState.list(state, "runtime-request"))
    end)

    assert %{"status" => "running"} = World.latest_run(context, @thread)
  end
end
