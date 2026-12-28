defmodule HalC2.Acp.ClientDisplay do
  @moduledoc """
  The terminals an ACP agent shows in its tool calls (`{"type": "terminal"}` content): the
  call shows what the command printed. While both run, a command's output streams as every
  running command's does, off the thread's log (`HalC2.Orchestration.CommandTail`). What a
  terminal prints after its call completed is added once, when the command ends, and leaves
  the call complete.

  The calls of the turn that show one are the runtime state's `client.shown`, by tool call.
  """

  import HalC2.Orchestration.TurnWriter, only: [commit: 2]

  alias HalC2.Acp.ClientTerminals
  alias HalC2.Orchestration
  alias HalC2.Orchestration.CommandTail

  @ended ~w(completed failed cancelled)

  @doc """
  A tool call's update with the terminals in it read: text in place of each when the call
  ends, or when there is no such terminal, and left out while it runs. `linked/2` follows
  once the thread has the call.
  """
  @spec read(map, map) :: {map, map}
  def read(%{client: %{shown: shown}} = state, %{"sessionUpdate" => s, "toolCallId" => id} = call)
      when s in ["tool_call", "tool_call_update"] do
    entry = shown[id] || %{content: [], done: false, sent: %{}}
    content = if named?(call["content"]), do: call["content"], else: entry.content

    cond do
      not named?(content) ->
        {state, call}

      # What the call showed before it ended stays, unless its end shows something else.
      call["status"] in @ended and call["content"] not in [nil, [], content] ->
        {put_in(state.client.shown[id], %{entry | content: [], done: true}), call}

      call["status"] in @ended or entry.done ->
        state = put_in(state.client.shown[id], %{entry | content: content, done: true})
        {state, Map.put(call, "content", texts(state, content))}

      true ->
        state = put_in(state.client.shown[id], %{entry | content: content})

        {state,
         if(call["content"], do: Map.put(call, "content", running(state, content)), else: call)}
    end
  end

  def read(state, call), do: {state, call}

  @doc "Shows what the terminals of the call printed before it named them."
  @spec linked(map, map) :: map
  def linked(%{client: %{shown: shown}} = state, %{"toolCallId" => id})
      when is_map_key(shown, id) do
    for %{"type" => "terminal", "terminalId" => terminal} <- shown[id].content, reduce: state do
      state -> if shown[id].done, do: state, else: stream(state, id, terminal)
    end
  end

  def linked(state, _call), do: state

  @doc "A shown terminal printed more, or its command ended."
  @spec event(map, :output | :ended, String.t()) :: map
  def event(state, event, terminal) do
    for {id, entry} <- state.client.shown, shows?(entry.content, terminal), reduce: state do
      state ->
        cond do
          not entry.done -> stream(state, id, terminal)
          event == :ended -> write(state, id, entry.content)
          true -> state
        end
    end
  end

  # What a running command printed since it was last shown. A tool that is no command has
  # no output while it runs.
  defp stream(state, id, terminal) do
    entry = state.client.shown[id]
    from = Map.get(entry.sent, terminal, 0)

    with %{kind: :command, id: item} <- state.items[id],
         true <- CommandTail.running?(),
         %{text: text, total: total} when text != "" <- show(state, terminal, from) do
      size = CommandTail.append(state.thread_id, item, text)
      commit(state, fn _ -> [{"turn-item", item, %{"s" => %{"outputSize" => size}}}] end)
      put_in(state.client.shown[id].sent[terminal], total)
    else
      _ -> state
    end
  end

  # The whole output, of a call that ended before its terminal did.
  defp write(state, id, content) do
    with %{kind: kind, id: item} when kind in [:command, :tool] <- state.items[id] do
      output = CommandTail.cut(state |> texts(content) |> text() || "", CommandTail.kept())

      commit(state, fn stream ->
        [Orchestration.upsert(stream, "turn-item", item, &Map.put(&1, "output", output))]
      end)
    end

    state
  end

  @doc "Tool content as text: its text blocks, and diffs as a small before/after."
  @spec text(term) :: String.t() | nil
  def text([_ | _] = content) do
    content
    |> Enum.map(fn
      %{"type" => "content", "content" => %{"type" => "text", "text" => text}} ->
        text

      %{"type" => "diff", "path" => path, "newText" => new} = diff ->
        "#{path}\n--- before\n#{diff["oldText"] || ""}\n+++ after\n#{new}"

      _ ->
        nil
    end)
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> nil
      parts -> Enum.join(parts, "\n")
    end
  end

  def text(_content), do: nil

  @doc "The image blocks of tool content, such as a screenshot an MCP tool returned."
  @spec images(term) :: [map]
  def images(content) when is_list(content),
    do:
      for(%{"type" => "content", "content" => %{"type" => "image"} = image} <- content, do: image)

  def images(_content), do: []

  # Every terminal as text, sharing what the thread keeps of a command's output.
  defp texts(state, content) do
    share = div(CommandTail.kept(), max(Enum.count(content, &terminal?/1), 1))

    Enum.map(content, fn block ->
      if terminal?(block) do
        case show(state, block["terminalId"], 0) do
          nil -> unknown(block)
          %{text: text} -> block(CommandTail.cut(text, share))
        end
      else
        block
      end
    end)
  end

  defp running(state, content) do
    Enum.flat_map(content, fn block ->
      cond do
        not terminal?(block) -> [block]
        show(state, block["terminalId"], 0) == nil -> [unknown(block)]
        true -> []
      end
    end)
  end

  defp unknown(%{"terminalId" => id}), do: block("[terminal #{id}]")

  defp block(text),
    do: %{"type" => "content", "content" => %{"type" => "text", "text" => text}}

  defp show(%{client: %{terminals: nil}}, _terminal, _from), do: nil

  defp show(state, terminal, from) do
    ClientTerminals.show(state.client.terminals, terminal, from)
  catch
    # The terminals ended; the runtime is about to hear of it (`ClientAccess.gone/1`).
    :exit, _ -> nil
  end

  defp named?(content), do: is_list(content) and Enum.any?(content, &terminal?/1)

  defp shows?(content, terminal), do: Enum.any?(content, &(&1["terminalId"] == terminal))

  defp terminal?(%{"type" => "terminal", "terminalId" => id}), do: is_binary(id)
  defp terminal?(_block), do: false
end
