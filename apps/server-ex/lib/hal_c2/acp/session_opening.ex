defmodule HalC2.Acp.SessionOpening do
  @moduledoc """
  What an ACP agent sends of a session while it opens it, ahead of its answer
  (`HalC2.Acp.ThreadRuntime`): the mode and options it reports, and the history a
  `session/load` replays, which can end without the load being answered.
  """

  # What tells that a load goes on. The user's own messages, and thoughts and answers with
  # nothing in them, are also what an agent keeps its connection alive with.
  @activity ~w(tool_call tool_call_update plan plan_update plan_removed available_commands_update
                current_mode_update config_option_update session_info_update usage_update
                compaction_update compaction_summary_chunk)
  @said ~w(agent_message_chunk agent_thought_chunk agent_message agent_thought)

  @doc """
  How long after the last update it replayed (`replays?/2`) a load the agent has not
  answered counts as done.
  """
  @spec quiet_ms() :: pos_integer
  def quiet_ms, do: Application.get_env(:hal_c2, :acp_load_quiet_ms, 2_000)

  @doc "How long an agent may take to load a session, replaying it or not."
  @spec load_timeout_ms() :: pos_integer
  def load_timeout_ms, do: Application.get_env(:hal_c2, :acp_load_timeout_ms, 90_000)

  @doc "Whether the agent marked this `session/update` as history it replays."
  @spec replay?(map) :: boolean
  def replay?(%{"_meta" => %{"isReplay" => true}}), do: true
  def replay?(_params), do: false

  @doc "Whether this `session/update` shows that the load of `session` goes on."
  @spec replays?(map, String.t()) :: boolean
  def replays?(%{"sessionId" => session, "update" => update} = params, session),
    do: replay?(params) or activity?(update)

  def replays?(_params, _session), do: false

  defp activity?(%{"sessionUpdate" => kind}) when kind in @activity, do: true

  defp activity?(%{"sessionUpdate" => kind, "content" => content}) when kind in @said,
    do: content |> List.wrap() |> Enum.any?(&(is_map(&1) and &1["text"] not in [nil, ""]))

  defp activity?(_update), do: false

  @doc """
  The session's opening `result` with a mode or options the agent reported of `session`
  before it: they are how the session opens, over what the answer says.
  """
  @spec reported(map, map, String.t()) :: map
  def reported(result, %{"sessionId" => session, "update" => update} = params, session),
    do: if(replay?(params), do: result, else: report(result, update))

  def reported(result, _params, _session), do: result

  defp report(result, %{"sessionUpdate" => "config_option_update", "configOptions" => options})
       when is_list(options),
       do: Map.put(result, "configOptions", options)

  defp report(
         %{"modes" => %{"availableModes" => [_ | _] = modes}} = result,
         %{"sessionUpdate" => "current_mode_update", "currentModeId" => id}
       )
       when is_binary(id) do
    if Enum.any?(modes, &(is_map(&1) and &1["id"] == id)),
      do: put_in(result, ["modes", "currentModeId"], id),
      else: result
  end

  defp report(result, _update), do: result
end
