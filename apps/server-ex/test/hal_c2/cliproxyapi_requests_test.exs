Code.require_file("../../../../plugins/cliproxyapi/mc/requests.ex", __DIR__)
Code.require_file("../../../../plugins/cliproxyapi/mc/usage.ex", __DIR__)

defmodule HalC2.CliProxyApiRequestsTest do
  use ExUnit.Case, async: true

  alias HalC2Plugins.CliProxyApi.{Requests, Usage}

  @records [
    %{
      "request_id" => "one",
      "timestamp" => "2026-12-17T10:00:00Z",
      "auth_id" => "claude-user.json",
      "model" => "claude-sonnet-4",
      "failed" => false,
      "status_code" => 200,
      "latency_ms" => 100,
      "ttft_ms" => 20,
      "estimated_cost_usd" => 0.5,
      "tokens" => %{
        "input_tokens" => 100,
        "output_tokens" => 20,
        "reasoning_tokens" => 5,
        "cached_tokens" => 10,
        "total_tokens" => 125
      }
    },
    %{
      "request_id" => "two",
      "timestamp" => "2026-12-17T10:01:00Z",
      "auth_id" => "claude-user.json",
      "model" => "claude-sonnet-4",
      "failed" => true,
      "status_code" => 429,
      "latency_ms" => 300,
      "ttft_ms" => 40,
      "estimated_cost_usd" => 0.25,
      "api_key" => "sk-upstream-secret",
      "response_headers" => %{"authorization" => "Bearer header-secret"},
      "fail" => %{
        "code" => "rate_limited",
        "status_code" => 429,
        "message" => "Bearer request-secret api_key=sk-query-secret",
        "body" => %{"api_key" => "sk-body-secret", "detail" => "raw upstream body"}
      },
      "tokens" => %{
        "input_tokens" => 50,
        "output_tokens" => 10,
        "cached_tokens" => 5,
        "total_tokens" => 60
      }
    }
  ]

  test "recent requests are sanitized, bounded and summarized" do
    items = Requests.add([], @records)
    encoded = JSON.encode!(items)

    for secret <- [
          "sk-upstream-secret",
          "header-secret",
          "request-secret",
          "sk-query-secret",
          "sk-body-secret",
          "raw upstream body"
        ] do
      refute encoded =~ secret
    end

    refute encoded =~ "response_headers"
    refute encoded =~ "\"api_key\""
    refute encoded =~ "\"body\""
    assert Enum.at(items, 1)["error"] == "Bearer [redacted] api_key=[redacted]"
    assert Enum.at(items, 1)["errorCode"] == "rate_limited"
    assert Enum.at(items, 1)["statusCode"] == 429

    assert Requests.summary([], 0)["successRate"] == nil

    assert Requests.summary(items, 2) == %{
             "requests" => 2,
             "failed" => 1,
             "successRate" => 50.0,
             "tokens" => 185,
             "inputTokens" => 150,
             "outputTokens" => 30,
             "reasoningTokens" => 5,
             "cachedTokens" => 15,
             "avgLatencyMs" => 200.0,
             "p95LatencyMs" => 300,
             "avgTtftMs" => 30.0,
             "estimatedCostUsd" => 0.75,
             "inFlight" => 2
           }

    many = for n <- 0..104, do: %{"request_id" => "request-#{n}"}
    kept = Requests.add([], many)
    assert length(kept) == 100
    assert List.first(kept)["id"] == "request-5"
    assert List.last(kept)["id"] == "request-104"
  end

  test "usage keeps its totals and adds latency and estimated cost" do
    today = ~D[2026-12-17]
    usage = Usage.add(Usage.new(), @records, today)
    assert [row] = Usage.rows(usage, today, 7)

    assert row["requests"] == 2
    assert row["failed"] == 1
    assert row["tokens"] == 185
    assert row["totalTokens"] == 185
    assert row["inputTokens"] == 150
    assert row["outputTokens"] == 30
    assert row["reasoningTokens"] == 5
    assert row["cachedTokens"] == 15
    assert row["avgLatencyMs"] == 200.0
    assert row["estimatedCostUsd"] == 0.75
    assert Usage.load(Usage.dump(usage)) == usage
  end

  test "usage is kept per hour and handed to HAL-C2's Usage per hour, account and model" do
    today = ~D[2026-12-17]
    later = %{hd(@records) | "timestamp" => "2026-12-17T11:30:00Z", "request_id" => "three"}
    other = %{later | "auth_id" => "claude-other.json", "estimated_cost_usd" => nil}
    usage = Usage.add(Usage.new(), @records ++ [later, other], today)

    # The page still sums a day per account and model.
    assert usage |> Usage.rows(today, 7) |> Map.new(&{&1["account"], &1["requests"]}) ==
             %{"claude-user.json" => 3, "claude-other.json" => 1}

    # Usage gets each hour, account and model, the account by the name it is given
    # (else its id); cached input is not input twice.
    labels = %{"claude-user.json" => "user@example.com"}

    assert Usage.records(usage, labels) == [
             %{
               "at" => "2026-12-17T10:00:00Z",
               "account" => "user@example.com",
               "model" => "claude-sonnet-4",
               "requests" => 2,
               "inputTokens" => 135,
               "cachedInputTokens" => 15,
               "outputTokens" => 30,
               "reasoningTokens" => 5,
               "costUsd" => 0.75
             },
             # Its one request reported no cost, so the account's hour has none.
             %{
               "at" => "2026-12-17T11:00:00Z",
               "account" => "claude-other.json",
               "model" => "claude-sonnet-4",
               "requests" => 1,
               "inputTokens" => 90,
               "cachedInputTokens" => 10,
               "outputTokens" => 20,
               "reasoningTokens" => 5,
               "costUsd" => nil
             },
             %{
               "at" => "2026-12-17T11:00:00Z",
               "account" => "user@example.com",
               "model" => "claude-sonnet-4",
               "requests" => 1,
               "inputTokens" => 90,
               "cachedInputTokens" => 10,
               "outputTokens" => 20,
               "reasoningTokens" => 5,
               "costUsd" => 0.5
             }
           ]

    assert Usage.load(Usage.dump(usage)) == usage
  end

  test "usage kept per day before it was kept per hour counts at the day's first hour" do
    legacy = [
      %{
        "day" => "2026-12-16",
        "account" => "claude-user.json",
        "model" => "claude-sonnet-4",
        "requests" => 4,
        "inputTokens" => 40,
        "outputTokens" => 8
      }
    ]

    assert [%{"at" => "2026-12-16T00:00:00Z", "requests" => 4, "inputTokens" => 40}] =
             Usage.records(Usage.load(legacy))

    assert [%{"day" => "2026-12-16", "requests" => 4}] =
             Usage.rows(Usage.load(legacy), ~D[2026-12-17], 7)
  end

  test "CLIProxyAPI v8 success fail payload, cost_details, reasoning_effort and service_tier decode cleanly" do
    records = [
      %{
        "request_id" => "v8-ok-cost",
        "timestamp" => "2026-12-17T10:02:00Z",
        "auth_id" => "claude-user.json",
        "model" => "claude-opus-4",
        "failed" => false,
        "fail" => %{"status_code" => 200, "body" => ""},
        "latency_ms" => 250,
        "reasoning_effort" => "high",
        "service_tier" => "default",
        "effective_service_tier" => "priority",
        "cost_details" => %{"cost" => 0.12},
        "tokens" => %{"input_tokens" => 10, "output_tokens" => 5, "total_tokens" => 15}
      },
      %{
        "request_id" => "v8-ok-ticks",
        "timestamp" => "2026-12-17T10:03:00Z",
        "auth_id" => "claude-user.json",
        "model" => "claude-opus-4",
        "failed" => false,
        "fail" => %{"status_code" => 200, "body" => ""},
        "latency_ms" => 350,
        "service_tier" => "flex",
        "cost_details" => %{"cost_in_usd_ticks" => 500_000_000},
        "tokens" => %{"input_tokens" => 10, "output_tokens" => 5, "total_tokens" => 15}
      },
      %{
        "request_id" => "v8-ok-upstream-parts",
        "timestamp" => "2026-12-17T10:04:00Z",
        "auth_id" => "claude-user.json",
        "model" => "claude-opus-4",
        "failed" => false,
        "cost_details" => %{
          "upstream_inference_prompt_cost" => 0.01,
          "upstream_inference_completions_cost" => 0.02
        },
        "tokens" => %{"input_tokens" => 10, "output_tokens" => 5, "total_tokens" => 15}
      }
    ]

    items = Requests.add([], records)
    assert Enum.all?(items, &(&1["failed"] == false))
    assert Enum.at(items, 0)["statusCode"] == 200
    assert Enum.at(items, 0)["reasoningEffort"] == "high"
    assert Enum.at(items, 0)["serviceTier"] == "priority"
    assert Enum.at(items, 0)["estimatedCostUsd"] == 0.12
    assert Enum.at(items, 1)["serviceTier"] == "flex"
    assert Enum.at(items, 1)["estimatedCostUsd"] == 0.05
    assert Enum.at(items, 2)["estimatedCostUsd"] == 0.03

    summary = Requests.summary(items, 0)
    assert summary["failed"] == 0
    assert summary["successRate"] == 100.0
    assert summary["estimatedCostUsd"] == 0.2

    today = ~D[2026-12-17]
    usage = Usage.add(Usage.new(), records, today)
    assert [row] = Usage.rows(usage, today, 7)
    assert row["estimatedCostUsd"] == 0.2
    assert row["avgLatencyMs"] == 300.0
  end

  test "historical usage rows without latencyMs do not dilute new latency samples" do
    today = ~D[2026-12-17]

    legacy =
      Usage.load([
        %{
          "day" => "2026-12-17",
          "account" => "claude-user.json",
          "model" => "claude-sonnet-4",
          "requests" => 99,
          "failed" => 0,
          "inputTokens" => 1000,
          "outputTokens" => 500,
          "totalTokens" => 1500
        }
      ])

    updated =
      Usage.add(
        legacy,
        [
          %{
            "timestamp" => "2026-12-17T12:00:00Z",
            "auth_id" => "claude-user.json",
            "model" => "claude-sonnet-4",
            "latency_ms" => 1000,
            "tokens" => %{"input_tokens" => 10, "output_tokens" => 5, "total_tokens" => 15}
          }
        ],
        today
      )

    assert [row] = Usage.rows(updated, today, 7)
    assert row["requests"] == 100
    assert row["avgLatencyMs"] == 1000.0
  end

  test "requests falls back when total_tokens is 0 and redacts provider key formats" do
    [item] =
      Requests.add([], [
        %{
          "request_id" => "req-zero-total",
          "tokens" => %{"input_tokens" => 40, "output_tokens" => 15, "total_tokens" => 0},
          "fail" => %{
            "message" =>
              "x-api-key: sk_live_header x-goog-api-key: goog_secret https://gen.invalid/v1?key=gem_secret AIzaSyAbCdEfGhIjKlMnOpQr"
          }
        }
      ])

    assert item["tokens"] == 55
    assert item["error"] =~ "x-api-key: [redacted]"
    assert item["error"] =~ "x-goog-api-key: [redacted]"
    assert item["error"] =~ "?key=[redacted]"
    refute item["error"] =~ "sk_live_header"
    refute item["error"] =~ "goog_secret"
    refute item["error"] =~ "gem_secret"
    refute item["error"] =~ "AIzaSy"
  end

  test "usage aligns failure detection and camelCase tokens with requests" do
    today = ~D[2026-12-17]

    records = [
      %{
        "timestamp" => "2026-12-17T10:00:00Z",
        "auth_id" => "claude-user.json",
        "model" => "claude-opus-4-6",
        "fail" => %{"status_code" => 200, "body" => ""},
        "tokens" => %{
          "inputTokens" => 100,
          "outputTokens" => 50,
          "cachedTokens" => 25,
          "reasoningTokens" => 10,
          "totalTokens" => 150
        }
      },
      %{
        "timestamp" => "2026-12-17T10:01:00Z",
        "auth_id" => "claude-user.json",
        "model" => "claude-opus-4-6",
        "statusCode" => 429,
        "tokens" => %{"inputTokens" => 20, "outputTokens" => 0}
      },
      %{
        "timestamp" => "2026-12-17T10:02:00Z",
        "auth_id" => "claude-user.json",
        "model" => "claude-opus-4-6",
        "fail" => %{"code" => "rate_limited", "message" => "quota exceeded"},
        "tokens" => %{"input_tokens" => 10, "output_tokens" => 0}
      }
    ]

    usage = Usage.add(%{}, records, today)
    assert [row] = Usage.rows(usage, today, 7)
    assert row["requests"] == 3
    assert row["failed"] == 2
    assert row["inputTokens"] == 130
    assert row["outputTokens"] == 50
    assert row["cachedTokens"] == 25
    assert row["reasoningTokens"] == 10
    assert row["totalTokens"] == 180
  end

  test "requests accepts camelCase fail statusCode and errorCode" do
    items =
      Requests.add([], [
        %{
          "requestId" => "req-camel-status",
          "fail" => %{"statusCode" => 502}
        },
        %{
          "requestId" => "req-camel-code",
          "errorCode" => "upstream_timeout"
        }
      ])

    by_id = Map.new(items, &{&1["id"], &1})
    assert by_id["req-camel-status"]["failed"] == true
    assert by_id["req-camel-status"]["statusCode"] == 502
    assert by_id["req-camel-code"]["failed"] == true
    assert by_id["req-camel-code"]["errorCode"] == "upstream_timeout"
  end
end
