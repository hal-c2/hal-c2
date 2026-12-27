defmodule HalC2.Test.OpencodeBackground do
  @moduledoc """
  Steps of `fake_acp_scripted.py` for an OpenCode 1 agent whose subagent works in the
  background: what its ACP sends, and what its server tells of the sessions. The order and
  the shapes are those of upstream's `opencode_background_wake` recording (OpenCode 1.19).
  """

  @child "ses_child"

  @doc "The subagent's session."
  def child, do: @child

  @doc "The turn that launches the subagent `id`, says `text`, and is answered."
  def launch(text, id \\ "task-1") do
    [
      %{"followed" => true},
      message("ROOT", "msg_user", "user", "go"),
      status("ROOT", "busy"),
      call(id),
      launched(id),
      status(@child, "busy"),
      %{"text" => text},
      rest("ROOT"),
      %{"answer" => true}
    ]
  end

  @doc "The call that launches the subagent `id`, as it starts."
  def call(id) do
    %{
      "update" => %{
        "sessionUpdate" => "tool_call",
        "toolCallId" => id,
        "title" => "task",
        "kind" => "other",
        "status" => "in_progress",
        "rawInput" => %{
          "description" => "Explore",
          "prompt" => "Explore the codebase",
          "subagent_type" => "general",
          "background" => true
        }
      }
    }
  end

  @doc "The answer to that call: the subagent works on."
  def launched(id) do
    text = report("running", "Background task started", "Background task started")

    %{
      "update" => %{
        "sessionUpdate" => "tool_call_update",
        "toolCallId" => id,
        "title" => "Explore",
        "status" => "completed",
        "content" => [%{"type" => "content", "content" => %{"type" => "text", "text" => text}}],
        "rawOutput" => %{
          "output" => text,
          "metadata" => %{"sessionId" => @child, "background" => true, "jobId" => @child}
        }
      }
    }
  end

  @doc "The subagent ends with `answer`, or with the `error` of its session."
  def child_ends(answer, error \\ nil) do
    [
      message(@child, "msg_child", "assistant", answer),
      if(error, do: failed(@child, error), else: []),
      rest(@child)
    ]
  end

  @doc "OpenCode writes the subagent's result into the thread's session, and starts to work."
  def wakes(answer, message \\ "msg_result") do
    [
      message(
        "ROOT",
        message,
        "user",
        report("completed", "Background task completed: Explore", answer)
      ),
      status("ROOT", "busy")
    ]
  end

  @doc "A piece of the reply `message`, as ACP sends it."
  def said(text, message \\ "msg_reply") do
    %{
      "update" => %{
        "sessionUpdate" => "agent_message_chunk",
        "messageId" => message,
        "content" => %{"type" => "text", "text" => text}
      }
    }
  end

  @doc "The reply `message`, whole, is in the session, which is at rest again."
  def replied(text, message \\ "msg_reply"),
    do: [message("ROOT", message, "assistant", text), rest("ROOT")]

  @doc "A message of `session`, with its text."
  def message(session, id, role, text) do
    info = %{"id" => id, "sessionID" => session, "role" => role}

    part = %{
      "id" => "prt_#{id}",
      "messageID" => id,
      "sessionID" => session,
      "type" => "text",
      "text" => text
    }

    [
      event("message.updated", %{"info" => info}),
      event("message.part.updated", %{"part" => part})
    ]
  end

  @doc "`session` is `type`: busy, retry or idle."
  def status(session, type),
    do: event("session.status", %{"sessionID" => session, "status" => %{"type" => type}})

  @doc "`session` is at rest, which OpenCode says twice."
  def rest(session),
    do: [status(session, "idle"), event("session.idle", %{"sessionID" => session})]

  @doc "`session` met `error`."
  def failed(session, error),
    do: event("session.error", %{"sessionID" => session, "error" => error})

  defp event(type, properties), do: %{"event" => type, "properties" => properties}

  defp report(state, summary, result) do
    "<task id=\"#{@child}\" state=\"#{state}\">\n<summary>#{summary}</summary>\n" <>
      "<task_result>\n#{result}\n</task_result>\n</task>"
  end
end
