defmodule HalC2.ReviewSandbox.MeterPropTest do
  @moduledoc """
  `HalC2.ReviewSandbox.Meter`: a response costs what its usage reports, however the
  network splits it into chunks, and the charges as it streams never exceed that. One
  too long to read costs its size instead, so it is never free.
  """
  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.ReviewSandbox.Meter

  property "a response costs its reported usage however it is chunked",
    numtests: HalC2.Prop.numtests(200) do
    forall {format, usage, cuts} <- {oneof([:anthropic, :openai, :gemini]), usage(), list(nat())} do
      {content_type, body, expected} = response(format, usage)

      {meter, fed} =
        body
        |> chunks(cuts)
        |> Enum.reduce({Meter.new(content_type), 0}, fn chunk, {meter, sum} ->
          {meter, tokens} = Meter.feed(meter, chunk)
          true = tokens >= 0 and sum + tokens <= expected
          {meter, sum + tokens}
        end)

      fed + Meter.finish(meter) == expected
    end
  end

  property "a response too long to read costs its size",
    numtests: HalC2.Prop.numtests(200) do
    forall {format, usage, cuts, max} <-
             {oneof([:anthropic, :openai, :gemini]), usage(), list(nat()), range(1, 400)} do
      {content_type, body, reported} = response(format, usage)
      size = div(byte_size(body), 4)
      longest = body |> String.split("\n") |> Enum.map(&byte_size/1) |> Enum.max()

      cost =
        body
        |> chunks(cuts)
        |> Enum.reduce({Meter.new(content_type, max), 0}, fn chunk, {meter, sum} ->
          {meter, tokens} = Meter.feed(meter, chunk)
          true = tokens >= 0
          {meter, sum + tokens}
        end)
        |> then(fn {meter, sum} -> sum + Meter.finish(meter) end)

      cond do
        longest <= max -> cost == reported
        content_type == "application/json" -> cost == size
        # How much of an event's line is read depends on how it came.
        true -> cost >= min(reported, div(max, 4)) and cost <= max(reported, size)
      end
    end
  end

  defp usage, do: {non_neg_integer(), non_neg_integer(), non_neg_integer()}

  defp response(:anthropic, {input, cached, output}) do
    start = %{
      "type" => "message_start",
      "message" => %{
        "usage" => %{
          "input_tokens" => input,
          "cache_read_input_tokens" => cached,
          "output_tokens" => 1
        }
      }
    }

    delta = %{"type" => "message_delta", "usage" => %{"output_tokens" => output}}

    {"text/event-stream", events([start, %{"type" => "ping"}, delta]),
     input + cached + max(output, 1)}
  end

  defp response(:openai, {input, _cached, output}) do
    usage = %{
      "input_tokens" => input,
      "output_tokens" => output,
      "total_tokens" => input + output
    }

    done = %{"type" => "response.completed", "response" => %{"usage" => usage}}
    {"text/event-stream", events([%{"type" => "response.created"}, done]), input + output}
  end

  defp response(:gemini, {input, _cached, output}) do
    parts = [
      %{"usageMetadata" => %{"promptTokenCount" => input, "totalTokenCount" => input}},
      %{
        "usageMetadata" => %{
          "promptTokenCount" => input,
          "candidatesTokenCount" => output,
          "totalTokenCount" => input + output
        }
      }
    ]

    {"application/json", JSON.encode!(parts), input + output}
  end

  defp events(events), do: Enum.map_join(events, &"data: #{JSON.encode!(&1)}\r\n\r\n")

  # `body` cut at the offsets `cuts` names, in order.
  defp chunks(body, cuts) do
    {chunks, rest} =
      Enum.reduce(cuts, {[], body}, fn cut, {chunks, rest} ->
        {chunk, rest} = String.split_at(rest, rem(cut, byte_size(rest) + 1))
        {[chunk | chunks], rest}
      end)

    Enum.reverse([rest | chunks])
  end
end
