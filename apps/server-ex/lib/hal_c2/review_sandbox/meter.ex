defmodule HalC2.ReviewSandbox.Meter do
  @moduledoc """
  The tokens one CLIProxyAPI response says its model call used, read as
  `HalC2.ReviewSandbox.Gateway` streams it to a sandboxed review. Every model call a
  review makes passes the gateway, so their sum is what the review spent, whatever its
  agent reports about its context (`HalC2.ReviewSandbox.charged/2`).

  Reads the usage of OpenAI chat completions and responses, Anthropic messages and
  Gemini, from one JSON body or from server-sent events. A response that reports none
  adds nothing. One too long to read is charged for its size, a token for each 4 bytes,
  where it reports no more than that.

      meter = Meter.new(content_type)
      {meter, tokens} = Meter.feed(meter, chunk)   # for each chunk
      tokens = Meter.finish(meter)                 # once the response ends

  Each call returns only the tokens not returned before, so a caller charges as it goes.
  """

  # A body, or an event's line, longer than this is not read.
  @max_buffer 8 * 1024 * 1024

  # Usage counts, by format. Each response reports its own; the field-wise maximum
  # merges a stream's partial reports (Anthropic's input in `message_start`, its output
  # in `message_delta`; OpenAI's and Gemini's last chunk carries the whole).
  @fields ~w(
    input_tokens output_tokens cache_creation_input_tokens cache_read_input_tokens
    prompt_tokens completion_tokens total_tokens
    promptTokenCount candidatesTokenCount totalTokenCount
  )

  @type t :: %{
          events: boolean,
          buffer: binary | :skip,
          usage: %{optional(String.t()) => non_neg_integer},
          unread: non_neg_integer,
          max_buffer: pos_integer,
          charged: non_neg_integer
        }

  @doc """
  A meter for a response with `content_type` (nil when it has none), whose body, or each
  event's line, is read up to `max_buffer` bytes.
  """
  @spec new(String.t() | nil, pos_integer) :: t
  def new(content_type, max_buffer \\ @max_buffer) do
    events = is_binary(content_type) and content_type =~ ~r/text\/event-stream/i
    %{events: events, buffer: "", usage: %{}, unread: 0, max_buffer: max_buffer, charged: 0}
  end

  @doc "Reads `data`, the response's next bytes; returns the meter and the tokens they add."
  @spec feed(t, binary) :: {t, non_neg_integer}
  def feed(%{events: true} = meter, data) do
    {lines, rest, unread} = lines(meter.buffer, data, meter.max_buffer)
    usage = Enum.reduce(lines, meter.usage, &line/2)
    charge(%{meter | buffer: rest, usage: usage, unread: meter.unread + unread})
  end

  def feed(%{buffer: :skip} = meter, data),
    do: charge(%{meter | unread: meter.unread + byte_size(data)})

  def feed(meter, data) do
    buffer = meter.buffer <> data

    if byte_size(buffer) > meter.max_buffer,
      do: charge(%{meter | buffer: :skip, unread: byte_size(buffer)}),
      else: {%{meter | buffer: buffer}, 0}
  end

  @doc "The tokens the response's end adds: a JSON body's usage, or an unterminated event's."
  @spec finish(t) :: non_neg_integer
  def finish(%{buffer: :skip}), do: 0

  def finish(%{events: true} = meter) do
    meter |> Map.update!(:usage, &line(meter.buffer, &1)) |> charge() |> elem(1)
  end

  def finish(meter) do
    meter |> Map.update!(:usage, &decoded(meter.buffer, &1)) |> charge() |> elem(1)
  end

  # The complete lines in `buffer <> data`, what follows the last of them, and how many
  # bytes went unread. An event line too long to keep is skipped up to its end.
  defp lines(:skip, data, max) do
    case String.split(data, "\n", parts: 2) do
      [partial] ->
        {[], :skip, byte_size(partial)}

      [partial, rest] ->
        {lines, rest, unread} = lines("", rest, max)
        {lines, rest, byte_size(partial) + unread}
    end
  end

  defp lines(buffer, data, max) do
    {lines, [rest]} = (buffer <> data) |> String.split("\n") |> Enum.split(-1)
    if byte_size(rest) > max, do: {lines, :skip, byte_size(rest)}, else: {lines, rest, 0}
  end

  defp line(:skip, usage), do: usage
  defp line("data:" <> json, usage), do: decoded(json, usage)
  defp line(_line, usage), do: usage

  defp decoded(json, usage) do
    case JSON.decode(String.trim(json)) do
      {:ok, value} -> merge(usage, value)
      {:error, _} -> usage
    end
  end

  # Gemini's streamed JSON is an array of responses.
  defp merge(usage, list) when is_list(list), do: Enum.reduce(list, usage, &merge(&2, &1))

  defp merge(usage, %{} = value) do
    [
      value["usage"],
      at(value, ["message", "usage"]),
      at(value, ["response", "usage"]),
      value["usageMetadata"]
    ]
    |> Enum.filter(&is_map/1)
    |> Enum.reduce(usage, fn report, usage ->
      for {field, count} <- Map.take(report, @fields),
          is_integer(count) and count >= 0,
          reduce: usage,
          do: (usage -> Map.update(usage, field, count, &max(&1, count)))
    end)
  end

  defp merge(usage, _value), do: usage

  defp at(value, []), do: value
  defp at(%{} = map, [key | keys]), do: at(map[key], keys)
  defp at(_value, _keys), do: nil

  defp charge(meter) do
    total = max(total(meter.usage), div(meter.unread, 4))
    {%{meter | charged: max(total, meter.charged)}, max(total - meter.charged, 0)}
  end

  # A reported total, else the parts: Anthropic counts cached input apart from the rest.
  defp total(%{"total_tokens" => total}), do: total
  defp total(%{"totalTokenCount" => total}), do: total
  defp total(usage), do: usage |> Map.values() |> Enum.sum()
end
