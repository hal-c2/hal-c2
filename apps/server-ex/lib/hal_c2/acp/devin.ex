defmodule HalC2.Acp.Devin do
  @moduledoc """
  What the registry agent "devin" adds to plain ACP in an update's `_meta`: whose work it
  is, which message a chunk belongs to, a tool's own name, and how its subagents start and
  end.
  """

  @doc """
  The `session/update` params of a Devin update as plain ACP has them. An update that starts
  or ends a subagent becomes a call of it marked `:subagent`, an atom, which nothing an
  agent sends can be.
  """
  @spec update(map) :: map
  def update(%{"update" => %{"_meta" => %{} = meta} = update} = params) do
    params = %{params | "update" => update |> message(meta) |> tool(meta)}

    case meta["cognition.ai/subagent_context"] do
      %{"parentAgentId" => agent} when is_binary(agent) and agent != "root" ->
        Map.put(params, "sessionId", agent)

      _ ->
        params
    end
  end

  def update(%{"update" => update} = params), do: %{params | "update" => tool(update, %{})}

  defp message(%{"sessionUpdate" => kind} = update, %{"cognition.ai/streamingMessageId" => id})
       when kind in ["agent_message_chunk", "agent_thought_chunk"] and is_binary(id),
       do: Map.put(update, "messageId", id)

  defp message(update, _meta), do: update

  defp tool(%{"sessionUpdate" => kind} = call, meta)
       when kind in ["tool_call", "tool_call_update"],
       do: subagent(call, meta) || named(call, meta["cognition.ai/inferenceToolName"])

  defp tool(update, _meta), do: update

  defp subagent(call, %{"cognition.ai/subagent_completed" => %{"agentId" => agent} = ended})
       when is_binary(agent) do
    status = if ended["success"] == false, do: "failed", else: "completed"
    summary = ended["summary"]

    content =
      if is_binary(summary) and summary != "",
        do: [%{"type" => "content", "content" => %{"type" => "text", "text" => summary}}],
        else: []

    call |> subagent_call(agent, status) |> Map.put("content", content)
  end

  defp subagent(call, %{"cognition.ai/subagent_started" => %{"agentId" => agent} = started})
       when is_binary(agent) do
    input =
      for {field, key} <- [{"prompt", "task"}, {"description", "title"}, {"model", "model"}],
          is_binary(started[key]),
          into: %{},
          do: {field, started[key]}

    call |> subagent_call(agent, "in_progress") |> Map.put("rawInput", input)
  end

  defp subagent(_call, _meta), do: nil

  # Keyed by the subagent: the call that ends one is not the call that started it.
  defp subagent_call(call, agent, status) do
    %{
      :subagent => true,
      "sessionUpdate" => call["sessionUpdate"],
      "toolCallId" => "devin-subagent:#{agent}",
      "status" => status,
      "_meta" => %{"childSessionId" => agent}
    }
  end

  # Devin titles most tools only "Tool". An update that says no more than that must not take
  # away the name the call has.
  defp named(call, name) do
    untitled? = call["title"] == "Tool" or (new?(call) and call["title"] in [nil, ""])

    cond do
      untitled? and is_binary(name) and name != "" -> Map.put(call, "title", name)
      call["title"] == "Tool" and not new?(call) -> Map.delete(call, "title")
      true -> call
    end
  end

  defp new?(call), do: call["sessionUpdate"] == "tool_call"
end
