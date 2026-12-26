defmodule HalC2.Steps.Providers.OpencodeAnswer do
  @moduledoc """
  Steps for `features/providers/opencode.feature`: answers and requests that cannot be
  applied. The scripted fake (`test/support/fake_acp_scripted.py`) stands in for
  `opencode acp`: it asks for an approval (`session/request_permission`, both versions) or a
  question (`elicitation/create`, OpenCode 2), and may answer `session/new` with nothing.

  A scenario calls its request "q1" or "a1"; the MC names it itself, so the refusal is read
  with the MC's id put back to the scenario's.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.FakeAcp
  alias HalC2.Test.Mc.World

  @thread "Work"

  @question %{
    "request" => %{
      "method" => "elicitation/create",
      "params" => %{
        "mode" => "form",
        "message" => "Questions",
        "requestedSchema" => %{
          "type" => "object",
          "properties" => %{"q0" => %{"type" => "string", "title" => "Which database?"}},
          "required" => []
        }
      }
    }
  }

  @approval %{
    "permission" => %{
      "toolCallId" => "call-1",
      "title" => "bash",
      "kind" => "execute",
      "rawInput" => %{"command" => "npm test"}
    }
  }

  step "a client answers the request {string} that is not open", %{args: [name]} = context do
    context = asking(context, @approval)
    # Another request is open: the answer is not taken for that one's.
    context = Map.put(context, :reply, answer(context, name, %{"decision" => "accept"}))
    unanswered(context)
  end

  step "a client answers the question {string} without any answers",
       %{args: [name]} = context do
    context |> asking(@question) |> refused(name)
  end

  step "a client answers the approval {string} without a decision",
       %{args: [name]} = context do
    context |> asking(@approval) |> refused(name)
  end

  step "OpenCode answers creating a session with nothing at all", context do
    context =
      context
      |> FakeAcp.install(
        "opencode",
        %{"version" => "2.4.5", "sessionNothing" => true},
        enabled: true
      )
      |> FakeAcp.thread(@thread)
      |> FakeAcp.send_message("hello OpenCode")

    state = FakeAcp.await_run(context, "failed")
    assert FakeAcp.received(context, "session/prompt") == []
    assert [%{"lastError" => error}] = StreamState.list(state, "provider-session")
    Map.put(context, :reply, {:error, "the turn failed", error})
  end

  # An OpenCode turn that waits on `ask`.
  defp asking(context, ask) do
    context =
      context
      |> FakeAcp.install(
        "opencode",
        %{"version" => "2.4.5", "turns" => [%{"match" => "ask me", "steps" => [ask]}]},
        enabled: true
      )
      |> FakeAcp.thread(@thread, "approval-required")
      |> FakeAcp.send_message("ask me")

    Map.put(context, :request, FakeAcp.await_request(context))
  end

  # Answers the open request with neither a decision nor answers.
  defp refused(context, name) do
    id = context.request["id"]

    reply =
      with {:error, message} <- answer(context, id, %{}),
           do: {:error, String.replace(message, id, name)}

    context |> Map.put(:reply, reply) |> unanswered()
  end

  # OpenCode was told nothing, and the request can still be answered.
  defp unanswered(context) do
    assert {:error, _} = context.reply
    assert FakeAcp.answers(context) == []
    assert FakeAcp.await_request(context)["id"] == context.request["id"]
    given = if context.request["kind"] == "user_input", do: "answers", else: "decision"
    value = if given == "answers", do: %{"q0" => ["SQLite"]}, else: "accept"
    assert {:ok, _} = answer(context, context.request["id"], %{given => value})
    FakeAcp.await_run(context, "completed")
    assert [_] = FakeAcp.answers(context)
    context
  end

  defp answer(context, request, response) do
    HalC2.Orchestration.dispatch(
      Map.merge(
        %{
          "type" => "runtime-request.respond",
          "commandId" => "cmd-#{System.unique_integer([:positive])}",
          "threadId" => World.thread_id(context, @thread),
          "requestId" => request
        },
        response
      )
    )
  end
end
