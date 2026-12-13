defmodule HalC2.Mcp.Bridge.Http do
  @moduledoc """
  The real HTTP transport for `HalC2.Mcp.Bridge` and `HalC2.Mcp.OverAcp`:
  one POST per message, answering `{status, headers}` and emitting each
  JSON payload — the single JSON body, or each `data:` event of an SSE
  body in order as it arrives. Notification acknowledgements (202/204) emit none.
  """

  @doc """
  POSTs `body`, emitting each decoded payload as soon as its event ends, not when the
  body does: a streamed answer reaches the agent while the call still runs. See
  `HalC2.Mcp.Bridge`.
  """
  def post(endpoint, headers, body, emit) do
    # A forwarded call may wait as long as the MCP tool itself may
    # (`delegate_task` mode=wait, `hal_c2_thread_wait`): Req's 15s default
    # receive timeout would sever exactly the long calls the bridge exists for.
    timeout = HalC2.Mcp.tool_timeout_ms()

    into = fn {:data, data}, {request, response} ->
      if response.status in [202, 204] do
        {:cont, {request, response}}
      else
        {payloads, events} = events(Req.Response.get_private(response, :events), data)
        Enum.each(payloads, emit)
        {:cont, {request, Req.Response.put_private(response, :events, events)}}
      end
    end

    case Req.post(endpoint,
           headers: Map.to_list(headers),
           body: body,
           decode_body: false,
           receive_timeout: timeout,
           into: into
         ) do
      {:ok, %{status: status, headers: resp_headers} = response} ->
        if status not in [202, 204],
          do: Enum.each(finish(Req.Response.get_private(response, :events)), emit)

        {:ok, status, flatten(resp_headers)}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    error -> {:error, error}
  end

  @doc """
  Reads `chunk` of a response body on from `events` (nil at the start): the payloads of
  the events it ends, in order, and what is left over. An event ends at a blank line;
  a line ends at a carriage return, a line feed or both (a lone CR included, as SSE
  allows, even when the LF of a CRLF arrives in the next chunk). An event's payload is
  its `data:` lines, or the event's own text for a plain JSON body. `finish/1` gives
  the payload of the last event when the body ends without a blank line.
  """
  def events(nil, chunk), do: events(%{line: "", lines: [], cr: false}, chunk)

  def events(%{} = state, raw) do
    chunk = if state.cr, do: String.replace_prefix(raw, "\n", ""), else: raw
    [rest | complete] = (state.line <> chunk) |> String.split(~r/\r\n|\r|\n/) |> Enum.reverse()

    {payloads, lines} =
      complete
      |> Enum.reverse()
      |> Enum.reduce({[], state.lines}, fn
        "", {payloads, []} -> {payloads, []}
        "", {payloads, lines} -> {[payload(lines) | payloads], []}
        line, {payloads, lines} -> {payloads, [line | lines]}
      end)

    {payloads |> Enum.reverse() |> Enum.reject(&is_nil/1),
     %{
       line: rest,
       lines: lines,
       cr: if(raw == "", do: state.cr, else: String.ends_with?(raw, "\r"))
     }}
  end

  @doc "The payload of the event `events/2` left unfinished when the body ended."
  def finish(nil), do: []

  def finish(%{line: line, lines: lines}) do
    lines = if line == "", do: lines, else: [line | lines]
    if lines == [], do: [], else: Enum.reject([payload(lines)], &is_nil/1)
  end

  @doc "DELETEs the endpoint (ending an MCP session): `{:ok, status}` or `{:error, term}`."
  def delete(endpoint, headers) do
    case Req.delete(endpoint,
           headers: Map.to_list(headers),
           receive_timeout: HalC2.Mcp.tool_timeout_ms()
         ) do
      {:ok, %{status: status}} -> {:ok, status}
      {:error, reason} -> {:error, reason}
    end
  rescue
    error -> {:error, error}
  end

  # The JSON an event carries, from its lines in reverse; nil when it carries none.
  defp payload(lines) do
    lines = Enum.reverse(lines)

    data =
      for "data:" <> value <- lines, do: String.trim_leading(value)

    text = if data == [], do: String.trim(Enum.join(lines, "\n")), else: Enum.join(data, "\n")

    case JSON.decode(text) do
      {:ok, payload} -> payload
      _ -> nil
    end
  end

  defp flatten(headers) do
    Map.new(headers, fn {key, values} -> {String.downcase(key), List.first(values)} end)
  end
end
