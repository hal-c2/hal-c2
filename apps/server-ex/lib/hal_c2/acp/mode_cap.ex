defmodule HalC2.Acp.ModeCap do
  @moduledoc """
  The modes a registry agent keeps itself, held to the permission mode a policy allows at
  most (`HalC2.ManagedPolicy.Limits`). They are the agent's own and decide what it does
  without asking, so a mode HAL-C2 does not know is taken to allow anything when it is
  picked. One the session is in already is changed only when it is known to be too broad:
  an agent's ordinary mode may have any name.
  """

  alias HalC2.ManagedPolicy.Limits

  @known %{
    "approval-required" => ~w(default ask manual read-only plan architect),
    "auto-accept-edits" => ~w(acceptedits accept-edits accept_edits auto_edit auto-edit autoedit),
    "auto" => ~w(auto),
    "full-access" =>
      ~w(yolo bypasspermissions bypass-permissions bypass full-access full_access autopilot)
  }

  @doc "Why `value` may not be picked for the session option `option`, or nil."
  @spec refusal(map, term) :: String.t() | nil
  def refusal(option, value) do
    if mode?(option) and Limits.above?(grants(value), Limits.max_mode()),
      do:
        Limits.mode_refusal("full-access") <>
          " Pick another #{option["name"] || "mode"} for this agent to continue."
  end

  @doc """
  The mode options of `options` that `config` has in a mode known to allow more than the cap,
  each with the mode to go to instead: the broadest offered within the cap, nil for none.
  """
  @spec over([map], map) :: [{String.t(), String.t() | nil}]
  def over(options, config) do
    cap = Limits.max_mode()

    for %{"id" => id} = option <- options,
        mode?(option),
        granted = grants(config[id]),
        Limits.above?(granted, cap),
        do: {id, within(option, cap)}
  end

  defp within(option, cap) do
    option["options"]
    |> List.wrap()
    |> Enum.flat_map(&(&1["options"] || [&1]))
    |> Enum.map(& &1["value"])
    |> Enum.reject(&(HalC2.Acp.plan_mode?(&1) or grants(&1) == nil))
    |> Enum.reject(&Limits.above?(grants(&1), cap))
    |> Enum.sort(&Limits.above?(grants(&1), grants(&2)))
    |> List.first()
  end

  defp mode?(option),
    do: option["id"] == "mode" or option["category"] in ["mode", "collaboration_mode"]

  # The permission mode an agent's mode comes to, nil for one HAL-C2 does not know. Copilot
  # names its modes by address, where the part after the "#" says.
  defp grants(mode) when is_binary(mode) do
    name = mode |> String.split("#") |> List.last() |> String.downcase()
    Enum.find_value(@known, fn {granted, names} -> if name in names, do: granted end)
  end

  defp grants(_mode), do: nil
end
