defmodule HalC2.Orchestration.McpServers do
  @moduledoc """
  What a thread's live agent session says of its MCP servers: each one's name and state,
  for a log that has to tell whether a tool was within the agent's reach. The sessions
  also report addresses, headers, arguments and errors, which can hold credentials; those
  never leave this module.
  """

  alias HalC2.Claude
  alias HalC2.Codex
  alias HalC2.JsonRpc.Connection

  # Asked of a session about to be closed, which may be stuck.
  @timeout 5_000

  @doc """
  `{:ok, [%{"name" => name, "state" => state}]}`, the state in the agent's own word:
  Claude's (`connected`, `failed`, `needs-auth`, `pending`), or for Codex, which gives
  none, whether it has tools from the server (`ready` or `no tools`). `{:error, why}` when
  no session runs, the agent does not say, or it does not answer in time.
  """
  def states(thread_id) do
    cond do
      session = Claude.ThreadRuntime.session(thread_id) -> claude(session)
      session = Codex.ThreadRuntime.mcp_session(thread_id) -> codex(session)
      true -> {:error, "not known: its agent has no live session that says"}
    end
  end

  defp claude(session) do
    case ask(fn -> Claude.Session.control(session, "mcp_status", %{}, @timeout) end) do
      {:ok, %{"mcpServers" => servers}} when is_list(servers) ->
        {:ok, for(%{"name" => name} = server <- servers, do: state(name, server["status"]))}

      _ ->
        unanswered()
    end
  end

  defp codex({conn, native, _instance}) when is_pid(conn) and is_binary(native) do
    params = %{"threadId" => native, "detail" => "toolsAndAuthOnly"}

    case ask(fn -> Connection.call(conn, "mcpServerStatus/list", params, @timeout) end) do
      {:ok, %{"data" => servers}} when is_list(servers) ->
        {:ok,
         for %{"name" => name} = server <- servers do
           state(name, if(server["tools"] in [nil, %{}, []], do: "no tools", else: "ready"))
         end}

      _ ->
        unanswered()
    end
  end

  defp codex(_session), do: unanswered()

  defp state(name, state),
    do: %{"name" => name, "state" => if(is_binary(state), do: state, else: "unknown")}

  defp unanswered, do: {:error, "not known: its agent did not say"}

  defp ask(question) do
    question.()
  catch
    :exit, _ -> :no_answer
  end
end
