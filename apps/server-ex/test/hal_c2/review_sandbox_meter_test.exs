defmodule HalC2.ReviewSandbox.MeterTest do
  use ExUnit.Case, async: true

  alias HalC2.ReviewSandbox.Meter

  # The tokens a response costs when it arrives in `chunks`.
  defp cost(content_type, chunks, max_buffer \\ 8 * 1024 * 1024) do
    {meter, fed} =
      Enum.reduce(chunks, {Meter.new(content_type, max_buffer), 0}, fn chunk, {meter, sum} ->
        {meter, tokens} = Meter.feed(meter, chunk)
        {meter, sum + tokens}
      end)

    fed + Meter.finish(meter)
  end

  defp events(events), do: Enum.map_join(events, &"event: x\ndata: #{JSON.encode!(&1)}\n\n")

  test "an Anthropic stream counts its input, cached input and output once" do
    body =
      events([
        %{
          "type" => "message_start",
          "message" => %{
            "usage" => %{
              "input_tokens" => 10,
              "cache_read_input_tokens" => 900,
              "cache_creation_input_tokens" => 0,
              "output_tokens" => 1
            }
          }
        },
        %{"type" => "content_block_delta", "delta" => %{"text" => "hi"}},
        %{"type" => "message_delta", "usage" => %{"output_tokens" => 40}},
        %{"type" => "message_stop"}
      ])

    assert cost("text/event-stream; charset=utf-8", [body]) == 950

    # Split anywhere, the stream costs the same, and charges its input before it ends.
    {head, tail} = String.split_at(body, 200)
    assert cost("text/event-stream", [head, tail]) == 950
    assert cost("text/event-stream", for(<<byte <- body>>, do: <<byte>>)) == 950
  end

  test "OpenAI chat and responses, and Gemini, count their reported totals" do
    chat =
      JSON.encode!(%{
        "usage" => %{"prompt_tokens" => 7, "completion_tokens" => 3, "total_tokens" => 10}
      })

    assert cost("application/json", [chat]) == 10

    chat_stream =
      events([
        %{"choices" => [%{"delta" => %{}}], "usage" => nil},
        %{"choices" => [], "usage" => %{"total_tokens" => 12}}
      ]) <>
        "data: [DONE]\n\n"

    assert cost("text/event-stream", [chat_stream]) == 12

    responses =
      events([
        %{"type" => "response.created", "response" => %{"usage" => nil}},
        %{
          "type" => "response.completed",
          "response" => %{
            "usage" => %{"input_tokens" => 20, "output_tokens" => 5, "total_tokens" => 25}
          }
        }
      ])

    assert cost("text/event-stream", [responses]) == 25

    gemini =
      JSON.encode!([
        %{"usageMetadata" => %{"promptTokenCount" => 30, "totalTokenCount" => 31}},
        %{
          "usageMetadata" => %{
            "promptTokenCount" => 30,
            "candidatesTokenCount" => 8,
            "totalTokenCount" => 38
          }
        }
      ])

    assert cost("application/json", [gemini]) == 38
  end

  test "a response without usage, or that is not JSON, costs nothing" do
    assert cost("application/json", [~s({"data":[{"id":"m"}]})]) == 0
    assert cost("text/event-stream", ["data: one\n\n", "data: two"]) == 0
    assert cost(nil, ["not json"]) == 0
    assert cost("application/json", [~s({"input_tokens":5})]) == 0
  end

  test "a response too long to read costs its size, never nothing" do
    pad = String.duplicate("x", 400)
    body = JSON.encode!(%{"text" => pad, "usage" => %{"total_tokens" => 7}})
    chunks = for <<chunk::binary-size(1) <- body>>, do: chunk

    assert cost("application/json", [body], 1_000) == 7
    assert cost("application/json", [body], 100) == div(byte_size(body), 4)
    assert cost("application/json", chunks, 100) == div(byte_size(body), 4)

    # An event's line too long to read, and the usage a later event reports.
    long = for <<chunk::binary-size(1) <- "data: " <> body>>, do: chunk
    assert cost("text/event-stream", long, 100) == div(byte_size(body) + 6, 4)

    later = [~s(\n\ndata: {"usage":{"total_tokens":900}}\n\n)]
    assert cost("text/event-stream", long ++ later, 100) == 900
  end

  test "a last event without its blank line still counts" do
    assert cost("text/event-stream", [~s(data: {"usage":{"total_tokens":4}})]) == 4
  end
end
