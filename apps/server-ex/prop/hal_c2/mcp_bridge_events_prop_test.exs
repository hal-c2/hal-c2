defmodule HalC2.McpBridgeEventsPropTest do
  @moduledoc """
  `HalC2.Mcp.Bridge.Http.events/2` and `finish/1`: whatever line endings an MCP event
  stream uses (LF, CRLF, a lone CR, mixed) and wherever the transport cuts it into
  chunks, a CRLF split between two chunks included, the bridge gives every event's
  payload once, in order, and each as soon as the chunk holding its blank line arrives.
  """
  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.Mcp.Bridge.Http

  defp ending, do: oneof(["\n", "\r", "\r\n"])

  # One event: an optional event line, a data line with an object, the blank line, each
  # with its own ending. A lone CR before the blank line's LF would make one CRLF, as the
  # SSE spec reads it, so that blank line ends in CR or CRLF.
  defp event do
    let {id, named?, a, b, c} <- {nat(), boolean(), ending(), ending(), ending()} do
      name = if named?, do: "event: message#{a}", else: ""
      c = if b == "\r" and c == "\n", do: "\r", else: c
      {%{"id" => id}, name <> "data: {\"id\":#{id}}" <> b <> c}
    end
  end

  # Where each event is complete: its blank line's CR, for one ended by CRLF.
  defp done(events) do
    {offsets, _} =
      Enum.map_reduce(events, 0, fn {_, text}, from ->
        stop = from + byte_size(text)
        {if(String.ends_with?(text, "\r\n"), do: stop - 1, else: stop), stop}
      end)

    offsets
  end

  # The stream cut at the given points.
  defp chunks(body, cuts) do
    points = cuts |> Enum.map(&rem(&1, byte_size(body) + 1)) |> Enum.uniq() |> Enum.sort()

    {parts, last} =
      Enum.map_reduce(points, 0, fn point, from ->
        {binary_part(body, from, point - from), point}
      end)

    parts ++ [binary_part(body, last, byte_size(body) - last)]
  end

  property "every event is given once, in order, whatever the endings and chunking" do
    forall {events, cuts} <- {list(event()), list(nat())} do
      body = Enum.map_join(events, &elem(&1, 1))
      chunks = chunks(body, cuts)

      done = done(events)

      # After each chunk, exactly the events complete by its end have been given.
      {given, {state, _offset, on_time?}} =
        Enum.reduce(chunks, {[], {nil, 0, true}}, fn chunk, {given, {state, offset, ok?}} ->
          {payloads, state} = Http.events(state, chunk)
          given = given ++ payloads
          offset = offset + byte_size(chunk)
          {given, {state, offset, ok? and length(given) == Enum.count(done, &(&1 <= offset))}}
        end)

      given == Enum.map(events, &elem(&1, 0)) and on_time? and Http.finish(state) == []
    end
  end
end
