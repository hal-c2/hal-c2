defmodule HalC2.Acp.UpdateShape do
  @moduledoc """
  What is wrong with a `session/update` HAL-C2 cannot use, so it is dropped with a warning
  and the turn goes on. Only the field an update is nothing without counts: agents leave
  out much that the protocol asks for, and HAL-C2 does without it.
  """

  @fields %{
    "user_message_chunk" => {"content", :map},
    "agent_message_chunk" => {"content", :map},
    "agent_thought_chunk" => {"content", :map},
    "tool_call" => {"toolCallId", :id},
    "tool_call_update" => {"toolCallId", :id},
    "plan" => {"entries", :maps},
    "available_commands_update" => {"availableCommands", :list},
    "current_mode_update" => {"currentModeId", :text},
    "config_option_update" => {"configOptions", :list},
    "usage_update" => {"used", :integer},
    "state_update" => {"state", :text}
  }

  @doc """
  The first thing wrong with the `params` of a `session/update`, or nil. It names a field
  and never holds what the agent sent.
  """
  @spec flaw(term) :: String.t() | nil
  def flaw(%{"update" => %{"sessionUpdate" => kind} = update}) when is_binary(kind) do
    case @fields[kind] do
      nil ->
        nil

      {field, type} ->
        if not is?(type, update[field]), do: wrong("update.#{field}", update[field])
    end
  end

  def flaw(%{"update" => %{} = update}),
    do: wrong("update.sessionUpdate", update["sessionUpdate"])

  def flaw(%{} = params), do: wrong("update", params["update"])
  def flaw(_params), do: wrong("params", :other)

  defp wrong(field, nil), do: ~s("#{field}" is missing)
  defp wrong(field, _value), do: ~s("#{field}" is not valid)

  defp is?(:map, value), do: is_map(value)
  defp is?(:id, value), do: is_binary(value) or is_integer(value)
  defp is?(:maps, value), do: is_list(value) and Enum.all?(value, &is_map/1)
  defp is?(:list, value), do: is_list(value)
  defp is?(:text, value), do: is_binary(value)
  defp is?(:integer, value), do: is_integer(value)
end
