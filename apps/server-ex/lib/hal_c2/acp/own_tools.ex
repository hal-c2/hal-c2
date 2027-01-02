defmodule HalC2.Acp.OwnTools do
  @moduledoc """
  Recognises an ACP agent's calls of HAL-C2's own MCP tools. ACP has no field for the MCP
  server a tool came from, so each agent puts it where it likes: in the call's title
  (`mcp__hal-c2__<tool>`, `hal-c2_<tool>`, `@hal-c2/<tool>`, `<tool> (hal-c2 MCP Server)`)
  or in its `_meta`. Hermes gives every server a client passes it a name of its own,
  `editor_hal_c2_<8 hex digits of its session>` (upstream #29141).

  An agent's word is untrusted. A call is HAL-C2's only when it names HAL-C2's server and
  a tool that server has: a tool's bare name is not enough, for the agent may have a tool
  of its own under it (upstream #20376), and a call that names another server is never
  HAL-C2's. It decides how the call is shown and nothing else.
  """

  @server ~r/\Ahal[-_ ]?c2\z/i
  # "@" is Kiro's, "mcp__" Claude's. What follows the tool's name after a colon is its input.
  @prefixed ~r/\A@?(?:mcp[-_]{1,2})?hal[-_ ]?c2[-_.:\/ ]{1,3}(\w+)(?::.*)?\z/is
  @hermes ~r/\A(?:mcp__)?editor_hal_c2_[0-9a-f]{8}(?:__|\.)(\w+)(?::.*)?\z/s
  @suffixed ~r/\A(\w+?)(?: \(hal[-_ ]?c2 MCP Server\)(?::.*)?|[-_.]hal[-_ ]?c2)\z/is
  # The tools whose own name says whose they are.
  @bare ~r/\A(hal_c2_\w+)(?::.*)?\z/s

  @doc """
  The name the thread shows for `call` (`hal-c2.<tool>`) with the tool's input, or nil when
  the call is not of a HAL-C2 tool. `known?` says whether HAL-C2 has a tool of a name.
  """
  @spec named(map, (String.t() -> boolean)) :: {String.t(), map | nil} | nil
  def named(call, known? \\ &known?/1) do
    meta = map(call["_meta"])
    goose = map(map(meta["goose"])["toolCall"])
    tagged = if meta["is_mcp_tool_call"] == true, do: map(call["rawInput"]), else: %{}

    servers =
      Enum.filter([meta["serverId"], goose["extensionName"], tagged["server"]], &filled?/1)

    names = [
      tagged["tool"],
      meta["toolName"],
      goose["toolName"],
      map(meta["claudeCode"])["toolName"],
      call["title"]
    ]

    # With its server named beside it, the tool's bare name will do.
    tool =
      if Enum.all?(servers, &(String.trim(&1) =~ @server)),
        do: Enum.find_value(names, &tool(&1, servers != [], known?))

    if tool, do: {"hal-c2." <> tool, input(call["rawInput"])}
  end

  @doc "What a call gives the tool: its `arguments` when the agent wraps them."
  @spec input(term) :: map | nil
  def input(%{"arguments" => %{} = arguments}), do: arguments
  def input(%{} = input), do: input
  def input(_input), do: nil

  defp tool(name, server_named?, known?) when is_binary(name) do
    name = String.trim(name)

    tools =
      for r <- [@prefixed, @hermes, @suffixed, @bare], [_, tool] <- [Regex.run(r, name)], do: tool

    Enum.find(if(server_named?, do: tools ++ [name], else: tools), known?)
  end

  defp tool(_name, _server_named?, _known?), do: nil

  defp known?(name), do: Enum.any?(HalC2.Mcp.Tools.list(), &(&1["name"] == name))

  defp filled?(value), do: is_binary(value) and String.trim(value) != ""

  defp map(%{} = value), do: value
  defp map(_value), do: %{}
end
