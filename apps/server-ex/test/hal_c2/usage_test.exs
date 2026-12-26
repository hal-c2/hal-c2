defmodule HalC2.UsageTest do
  use ExUnit.Case, async: false

  alias HalC2.Test.FakePriceHosts
  alias HalC2.Usage.Pricing

  @moduletag :tmp_dir

  @window %{"sinceDay" => "2026-07-31", "untilDay" => "2026-08-02", "timeZone" => "UTC"}

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:hal_c2, :home)
    home = Path.join(dir, "home")
    File.mkdir_p!(home)
    Application.put_env(:hal_c2, :home, home)
    on_exit(fn -> Application.put_env(:hal_c2, :home, previous) end)

    claude = Path.join([dir, "claude", "projects", "proj"])
    codex = Path.join([dir, "codex", "sessions", "2026", "08", "01"])
    File.mkdir_p!(claude)
    File.mkdir_p!(codex)

    settings = %{
      "providers" => %{
        "claudeAgent" => %{"homePath" => Path.join(dir, "claude")},
        "codex" => %{"homePath" => Path.join(dir, "codex")}
      },
      "providerInstances" => %{
        "grok" => %{
          "driver" => "grok",
          "environment" => [%{"name" => "GROK_HOME", "value" => Path.join(dir, "grok")}]
        }
      }
    }

    %{home: home, claude: claude, codex: codex, settings: settings}
  end

  defp start(home, settings) do
    File.write!(Path.join(home, "settings.json"), JSON.encode!(settings))
    start_supervised!(HalC2.Settings)
    start_supervised!(HalC2.Usage)
    :ok
  end

  defp restart_usage do
    :ok = stop_supervised(HalC2.Usage)
    start_supervised!(HalC2.Usage)
  end

  defp claude_line(id, output, opts \\ []) do
    JSON.encode!(%{
      "type" => "assistant",
      "timestamp" => opts[:at] || "2026-08-01T10:00:00Z",
      "requestId" => "req_#{id}",
      "sessionId" => opts[:session] || "session-1",
      "costUSD" => opts[:cost],
      "message" => %{
        "id" => "msg_#{id}",
        "model" => opts[:model] || "claude-fable-5",
        "content" => [%{"type" => opts[:block] || "text"}],
        "usage" => %{
          "input_tokens" => 10,
          "cache_read_input_tokens" => opts[:cached] || 0,
          "output_tokens" => output,
          "iterations" => opts[:iterations] || []
        }
      }
    }) <> "\n"
  end

  defp advisor(model, output),
    do: %{
      "type" => "advisor_message",
      "model" => model,
      "input_tokens" => 100,
      "cache_read_input_tokens" => 20,
      "output_tokens" => output
    }

  defp codex_lines(session, outputs) do
    meta = %{"type" => "session_meta", "payload" => %{"id" => session}}
    context = %{"type" => "turn_context", "payload" => %{"model" => "gpt-5.6-sol"}}

    counts =
      for output <- outputs do
        %{
          "type" => "event_msg",
          "timestamp" => "2026-08-01T10:00:00Z",
          "payload" => %{
            "type" => "token_count",
            "info" => %{
              "last_token_usage" => %{
                "input_tokens" => 100,
                "cached_input_tokens" => 40,
                "output_tokens" => output
              }
            }
          }
        }
      end

    Enum.map_join([meta, context | counts], &(JSON.encode!(&1) <> "\n"))
  end

  defp summary(input \\ @window) do
    {:ok, summary} = HalC2.Usage.summary(input)
    summary
  end

  defp output_tokens(summary),
    do: summary["buckets"] |> Enum.map(& &1["totals"]["outputTokens"]) |> Enum.sum()

  test "a history folder that exists but cannot be listed fails the scan", ctx do
    {uid, 0} = System.cmd("id", ["-u"])

    if String.trim(uid) == "0" do
      # root lists anything, so there is nothing to refuse.
      :ok
    else
      File.write!(Path.join(ctx.claude, "a.jsonl"), claude_line(1, 5))
      start(ctx.home, ctx.settings)
      projects = Path.dirname(ctx.claude)
      File.chmod!(projects, 0o000)
      on_exit(fn -> File.chmod(projects, 0o755) end)

      assert {:error,
              %{"reason" => "scanFailed", "detail" => "Transcripts could not be scanned."}} =
               HalC2.Usage.summary(@window)
    end
  end

  # The rollout of a conversation Codex archived, by the user or for HAL-C2, moves to another
  # folder of the same home.
  test "a Codex session counts once, also after Codex archived it", ctx do
    rollout = Path.join(ctx.codex, "rollout-a.jsonl")
    File.write!(rollout, codex_lines("codex-1", [11, 12]))
    start(ctx.home, ctx.settings)
    assert output_tokens(summary()) == 23

    archived =
      Path.join([ctx.codex |> Path.split() |> Enum.drop(-4) |> Path.join(), "archived_sessions"])

    File.mkdir_p!(archived)
    File.rename!(rollout, Path.join(archived, "rollout-a.jsonl"))
    assert output_tokens(summary()) == 23

    # One archived before HAL-C2 first counted it does too.
    File.write!(Path.join(archived, "rollout-b.jsonl"), codex_lines("codex-2", [13]))
    assert output_tokens(summary()) == 36
  end

  test "a history folder that is gone when listed counts as empty", ctx do
    # A link whose target does not exist resolves no further, so the scan lists the link
    # itself and gets :enoent, as it would for a folder removed after it was resolved.
    File.rm_rf!(Path.dirname(ctx.claude))
    File.ln_s!(Path.join(ctx.home, "gone"), Path.dirname(ctx.claude))
    File.write!(Path.join(ctx.codex, "r.jsonl"), codex_lines("s", [9]))
    start(ctx.home, ctx.settings)

    summary = summary()
    assert output_tokens(summary) == 9

    assert %{"status" => "missing"} =
             Enum.find(summary["sources"], &(&1["fingerprint"]["provider"] == "claude"))
  end

  test "repeated records count once, within and across transcripts", ctx do
    # Every content block of a message repeats its usage, and a resumed session
    # copies earlier messages into its own transcript.
    File.write!(
      Path.join(ctx.claude, "a.jsonl"),
      claude_line(1, 5) <> claude_line(1, 5, block: "tool_use") <> claude_line(2, 7)
    )

    File.write!(
      Path.join(ctx.claude, "b.jsonl"),
      claude_line(1, 5, session: "session-2") <> claude_line(3, 11, session: "session-2")
    )

    # A-B-A keeps both As; an immediate repeat is a re-emission. The moved copy of
    # the rollout adds nothing.
    rollout = codex_lines("codex-1", [11, 12, 12, 11])
    File.write!(Path.join(ctx.codex, "rollout-a.jsonl"), rollout)
    File.write!(Path.join(ctx.codex, "rollout-copy.jsonl"), rollout)

    start(ctx.home, ctx.settings)
    summary = summary()

    [claude] = for b <- summary["buckets"], b["provider"] == "claude", do: b
    assert claude["records"] == 3
    assert claude["totals"]["outputTokens"] == 5 + 7 + 11
    assert claude["sessions"] == 2

    [codex] = for b <- summary["buckets"], b["provider"] == "codex", do: b
    assert codex["records"] == 3
    assert codex["totals"]["outputTokens"] == 11 + 12 + 11
    assert codex["totals"]["uncachedInputTokens"] == 3 * 60
    assert codex["totals"]["cachedInputTokens"] == 3 * 40

    sources = Map.new(summary["sources"], &{&1["fingerprint"]["provider"], &1})
    assert sources["claude"]["scannedFiles"] == 2
    assert sources["claude"]["distinctSessions"] == 2
    assert sources["codex"]["distinctSessions"] == 1
    assert sources["grok"]["status"] == "missing"

    assert %{"volumeId" => volume, "resolvedHomePath" => path} = sources["claude"]["fingerprint"]
    {:ok, stat} = File.stat(path)
    assert volume == "#{stat.major_device}:#{stat.inode}"
    assert path == ctx.claude |> Path.dirname() |> real()
  end

  test "Claude's local error replies are not counted as a model", ctx do
    # Claude Code labels its own error replies '<synthetic>'; they are not a model.
    File.write!(
      Path.join(ctx.claude, "a.jsonl"),
      claude_line(1, 0, model: "<synthetic>") <> claude_line(2, 5)
    )

    start(ctx.home, ctx.settings)
    summary = summary()

    models = for b <- summary["buckets"], b["provider"] == "claude", do: b["model"]
    assert Enum.uniq(models) == ["claude-fable-5"]
    assert output_tokens(summary) == 5
  end

  test "a Claude advisor call counts under the advisor's model, the executor once", ctx do
    iterations = [
      %{"type" => "message", "input_tokens" => 10, "output_tokens" => 5},
      advisor("claude-opus-5", 40),
      advisor("<synthetic>", 99),
      advisor("claude-opus-5", 2)
    ]

    # Each content block repeats the message's usage, iterations included.
    File.write!(
      Path.join(ctx.claude, "a.jsonl"),
      claude_line(1, 5, iterations: iterations) <>
        claude_line(1, 5, iterations: iterations, block: "tool_use")
    )

    start(ctx.home, ctx.settings)

    buckets =
      for b <- summary()["buckets"], b["provider"] == "claude", into: %{}, do: {b["model"], b}

    assert buckets["claude-fable-5"]["records"] == 1
    assert buckets["claude-fable-5"]["totals"]["outputTokens"] == 5
    assert buckets["claude-opus-5"]["records"] == 2
    assert buckets["claude-opus-5"]["totals"]["outputTokens"] == 42
    assert buckets["claude-opus-5"]["totals"]["uncachedInputTokens"] == 200
    assert buckets["claude-opus-5"]["totals"]["cachedInputTokens"] == 40
    assert Map.keys(buckets) |> Enum.sort() == ["claude-fable-5", "claude-opus-5"]
  end

  test "a Claude call is fast when its own usage says so, advisor calls included" do
    line = fn speed, advisor_speed ->
      %{
        "type" => "assistant",
        "timestamp" => "2026-08-01T10:00:00Z",
        "requestId" => "req_1",
        "message" => %{
          "id" => "msg_1",
          "model" => "claude-opus-5-5",
          "usage" =>
            Map.merge(%{"output_tokens" => 5, "speed" => speed}, %{
              "iterations" => [Map.put(advisor("claude-opus-5", 40), "speed", advisor_speed)]
            })
        }
      }
    end

    speeds = fn line ->
      for record <- HalC2.Usage.Transcripts.claude(line), do: elem(record, 6)
    end

    assert speeds.(line.("fast", "fast")) == ["fast", "fast"]
    assert speeds.(line.("fast", nil)) == ["fast", nil]
    assert speeds.(line.("standard", "fast")) == [nil, "fast"]
  end

  test "an older release's scan cache seeds this one's and is left as it was", ctx do
    File.write!(
      Path.join(ctx.claude, "a.jsonl"),
      claude_line(1, 5, iterations: [advisor("claude-opus-5", 40)])
    )

    File.write!(Path.join(ctx.claude, "b.jsonl"), claude_line(2, 7))
    start(ctx.home, ctx.settings)
    assert output_tokens(summary()) == 5 + 40 + 7

    # The cache as the release before advisor calls left it: the executor's records only,
    # without the speed that served them.
    :ok = stop_supervised(HalC2.Usage)
    cache = HalC2.Usage.cache_path() |> File.read!() |> :erlang.binary_to_term()

    files =
      Map.new(cache.files, fn {path, entry} ->
        records =
          for record <- entry.records,
              elem(record, 1) != "claude-opus-5",
              do: Tuple.delete_at(record, 6)

        {path, %{entry | records: records}}
      end)

    # It kept its cache in a file of its own, which a release rolled back to reads.
    older = Path.join(Path.dirname(HalC2.Usage.cache_path()), "usage-scan-cache.bin")
    saved = :erlang.term_to_binary(%{cache | version: 2, files: files})
    File.write!(older, saved)
    File.rm!(HalC2.Usage.cache_path())

    # A transcript the CLI deleted since keeps what the old cache counted.
    File.rm!(Path.join(ctx.claude, "b.jsonl"))
    start_supervised!(HalC2.Usage)
    assert output_tokens(summary()) == 5 + 40 + 7

    # This release saved its own cache and left the older one's as it was.
    assert File.read!(older) == saved

    assert %{version: version} =
             HalC2.Usage.cache_path() |> File.read!() |> :erlang.binary_to_term()

    assert version > 2
  end

  test "a fast or ultrafast request is priced at its tier's rate" do
    table =
      Pricing.parse(%{
        # Claude's fast mode bills a multiple of every rate.
        "claude-opus-5-5" => %{
          "input_cost_per_token" => 4.0e-6,
          "output_cost_per_token" => 2.0e-5,
          "cache_read_input_token_cost" => 2.0e-7,
          "cache_creation_input_token_cost" => 5.0e-6,
          "provider_specific_entry" => %{"fast" => 2}
        },
        # OpenAI's Fast tier is its priority rates; one without a cache rate of its own
        # keeps the standard tier's ratio to input.
        "gpt-5.5" => %{
          "input_cost_per_token" => 5.0e-6,
          "output_cost_per_token" => 3.0e-5,
          "cache_read_input_token_cost" => 5.0e-7,
          "input_cost_per_token_priority" => 1.25e-5,
          "output_cost_per_token_priority" => 7.5e-5,
          "input_cost_per_token_ultrafast" => 2.5e-5,
          "output_cost_per_token_ultrafast" => 1.5e-4,
          "cache_read_input_token_cost_ultrafast" => 1.0e-6
        }
      })

    totals = {1000, 1000, 100, 100, 0}
    cost = fn model, speed -> elem(Pricing.price(table, %{}, model, totals, nil, speed), 0) end

    opus = 1000 * 4.0e-6 + 1000 * 2.0e-7 + 100 * 5.0e-6 + 100 * 2.0e-5
    assert_in_delta cost.("claude-opus-5-5", nil), opus, 1.0e-12
    assert_in_delta cost.("claude-opus-5-5", "standard"), opus, 1.0e-12
    assert_in_delta cost.("claude-opus-5-5", "fast"), 2 * opus, 1.0e-12
    # A tier the model has no rate for is the standard tier.
    assert_in_delta cost.("claude-opus-5-5", "ultrafast"), opus, 1.0e-12

    assert_in_delta cost.("gpt-5.5", "fast"),
                    1000 * 1.25e-5 + 1000 * 1.25e-6 + 100 * 1.25e-5 + 100 * 7.5e-5,
                    1.0e-12

    assert_in_delta cost.("gpt-5.5", "ultrafast"),
                    1000 * 2.5e-5 + 1000 * 1.0e-6 + 100 * 2.5e-5 + 100 * 1.5e-4,
                    1.0e-12

    # A custom price applies as entered at every speed.
    overrides = %{"gpt-5.5" => {1.0e-6, 1.0e-6, 1.0e-6, 1.0e-6}}

    assert_in_delta elem(Pricing.price(table, overrides, "gpt-5.5", totals, nil, "fast"), 0),
                    2200 * 1.0e-6,
                    1.0e-12
  end

  @priced %{"openai/gpt-x" => %{"input_cost_per_token" => 1.0, "output_cost_per_token" => 2.0}}

  # Two price hosts of the test's own, neither answering.
  defp price_hosts do
    for key <- [:usage_rates_url, :usage_rates_fallback_url, :usage_rates_head_start_ms] do
      previous = Application.fetch_env(:hal_c2, key)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:hal_c2, key, value)
          :error -> Application.delete_env(:hal_c2, key)
        end
      end)
    end

    FakePriceHosts.start(&Application.put_env(:hal_c2, &1, &2))
  end

  test "prices come from GitHub's API when the usual address gives no usable table" do
    price_hosts()
    FakePriceHosts.answer("/api", 200, @priced)

    # An error, a page that is not JSON, a table with no prices, and a redirect.
    for {status, body} <- [{503, "down"}, {200, "<html>"}, {200, %{}}, {302, ""}] do
      FakePriceHosts.answer("/raw", status, body)
      File.rm(Pricing.snapshot_path())
      before = length(FakePriceHosts.asked())

      assert %{status: "fresh", failed_at_ms: nil, table: table} =
               Pricing.load(Pricing.empty(), true)

      assert %{"gpt-x" => %{standard: {1.0, 2.0, 1.0, 1.0}}} = table
      assert [{"/raw", raw}, {"/api", api}] = Enum.drop(FakePriceHosts.asked(), before)

      # Nothing of the user's goes with either request.
      for headers <- [raw, api] do
        assert headers["accept"] =~ "application/vnd.github.raw+json"
        assert headers["user-agent"] == "hal-c2"
        assert headers |> Map.keys() |> Enum.sort() == ~w(accept connection host user-agent)
      end

      # And they price the next start, which asks no one.
      asked = length(FakePriceHosts.asked())
      assert %{status: "cached", table: ^table} = Pricing.load(Pricing.empty(), false)
      assert length(FakePriceHosts.asked()) == asked
    end
  end

  test "a price host that takes the request and stays silent leaves GitHub its turn" do
    price_hosts()
    Application.put_env(:hal_c2, :usage_rates_head_start_ms, 1)
    FakePriceHosts.hold("/raw", self())
    FakePriceHosts.answer("/api", 200, @priced)
    load = Task.async(fn -> Pricing.load(Pricing.empty(), false) end)
    assert_receive {:held, "/raw", _}, HalC2.Test.Wait.ms()

    assert {:ok, %{status: "fresh"}} =
             Task.yield(load, HalC2.Test.Wait.ms()) || Task.shutdown(load)

    # Both are asked a millisecond apart, so either may be heard first.
    assert FakePriceHosts.asked() |> Enum.map(&elem(&1, 0)) |> Enum.sort() == ["/api", "/raw"]
  end

  test "the first price host's head start leaves half of a scan's wait" do
    # A scan is what waits for prices; with less the fallback would not get its turn.
    assert Pricing.head_start_ms() * 2 <= HalC2.Usage.rates_timeout_ms()
  end

  test "a slow price host still gives the prices when the other does not" do
    price_hosts()
    Application.put_env(:hal_c2, :usage_rates_head_start_ms, 1)
    FakePriceHosts.hold("/raw", self())
    FakePriceHosts.hold("/api", self())

    load = fn answers ->
      task = Task.async(fn -> Pricing.load(Pricing.empty(), true) end)
      assert_receive {:held, "/raw", raw}, HalC2.Test.Wait.ms()
      assert_receive {:held, "/api", api}, HalC2.Test.Wait.ms()

      held = %{raw: raw, api: api}
      for {path, status, body} <- answers, do: send(held[path], {:answer, status, body})
      rates = Task.await(task, HalC2.Test.Wait.ms())
      # One still held lets go of its connection, which the next request may be sent on.
      for {_, pid} <- Map.drop(held, Enum.map(answers, &elem(&1, 0))),
          do: send(pid, {:answer, 503, "late"})

      File.rm(Pricing.snapshot_path())
      rates
    end

    assert %{status: "fresh", table: table} = load.([{:raw, 200, @priced}])
    assert %{status: "fresh", table: ^table} = load.([{:api, 503, "down"}, {:raw, 200, @priced}])
    assert %{status: "fresh", table: ^table} = load.([{:raw, 503, "down"}, {:api, 200, @priced}])
    assert %{status: "unavailable"} = load.([{:raw, 503, "down"}, {:api, 200, %{}}])
  end

  test "a price table of one's own is not looked for at GitHub" do
    price_hosts()
    Application.delete_env(:hal_c2, :usage_rates_fallback_url)
    FakePriceHosts.answer("/api", 200, @priced)
    assert %{status: "unavailable", table: table} = Pricing.load(Pricing.empty(), true)
    assert table == %{}
    assert [{"/raw", _}] = FakePriceHosts.asked()
  end

  test "failed prices keep the saved ones and are not asked for again for a minute" do
    price_hosts()
    FakePriceHosts.answer("/raw", 200, @priced)
    assert %{status: "fresh"} = saved = Pricing.load(Pricing.empty(), true)

    FakePriceHosts.answer("/raw", 503, "")
    FakePriceHosts.answer("/api", 503, "")
    stale = %{saved | fetched_at_ms: saved.fetched_at_ms - 25 * 60 * 60 * 1000}
    failed = Pricing.load(stale, false)
    assert %{status: "cached", table: table} = failed
    assert table == saved.table
    assert failed.fetched_at_ms == stale.fetched_at_ms
    assert length(FakePriceHosts.asked()) == 3

    FakePriceHosts.answer("/api", 200, @priced)
    assert Pricing.load(failed, false) == failed
    assert Pricing.load(failed, true) == failed
    assert length(FakePriceHosts.asked()) == 3

    later = %{failed | failed_at_ms: failed.failed_at_ms - 60_000}
    assert %{status: "fresh", failed_at_ms: nil} = Pricing.load(later, true)
  end

  test "a scan that gives up on the price fetch uses the saved prices and waits a minute", ctx do
    price_hosts()
    FakePriceHosts.answer("/raw", 200, @priced)
    Pricing.load(Pricing.empty(), true)
    snapshot = Pricing.snapshot_path() |> File.read!() |> JSON.decode!()
    old = %{snapshot | "fetchedAtMs" => snapshot["fetchedAtMs"] - 25 * 60 * 60 * 1000}
    File.write!(Pricing.snapshot_path(), JSON.encode!(old))
    test = self()

    Application.put_env(:hal_c2, :usage_rates_timeout_ms, 0)

    Application.put_env(:hal_c2, :usage_rates_fetch, fn ->
      send(test, :fetching)
      receive do: (:never -> :error)
    end)

    on_exit(fn ->
      Application.delete_env(:hal_c2, :usage_rates_timeout_ms)
      Application.delete_env(:hal_c2, :usage_rates_fetch)
    end)

    start(ctx.home, ctx.settings)
    assert %{"status" => "cached", "knownModels" => 2} = summary()["pricing"]

    # The next scan and a refresh both leave the address alone.
    drain_fetches()
    assert %{"status" => "cached"} = summary()["pricing"]
    assert {:ok, %{"status" => "cached"}} = HalC2.Usage.refresh_rates(%{})
    refute_received :fetching
  end

  defp drain_fetches do
    receive do
      :fetching -> drain_fetches()
    after
      0 -> :ok
    end
  end

  test "a model some list without a faster tier takes that tier from the ones that have it" do
    base = %{"input_cost_per_token" => 1.0, "output_cost_per_token" => 2.0}

    fast =
      Map.merge(base, %{
        "input_cost_per_token_priority" => 3.0,
        "output_cost_per_token_priority" => 6.0
      })

    ultrafast =
      Map.merge(base, %{
        "input_cost_per_token_ultrafast" => 5.0,
        "output_cost_per_token_ultrafast" => 10.0
      })

    table = Pricing.parse(%{"a/m" => base, "b/m" => fast, "c/m" => ultrafast})
    assert %{standard: {1.0, 2.0, _, _}, fast: {3.0, 6.0, _, _}} = table["m"]
    assert {5.0, 10.0, _, _} = table["m"].ultrafast

    # A real difference in any tier leaves the bare name without a price.
    dearer = Map.put(fast, "input_cost_per_token_priority", 4.0)
    refute Map.has_key?(Pricing.parse(%{"a/m" => fast, "b/m" => dearer, "c/m" => base}), "m")
    dearer = Map.put(base, "input_cost_per_token", 1.5)
    refute Map.has_key?(Pricing.parse(%{"a/m" => fast, "b/m" => dearer}), "m")
  end

  test "a Gemini model named with its thinking level is priced as its model" do
    base = %{"input_cost_per_token" => 1.0, "output_cost_per_token" => 2.0}
    own = %{"input_cost_per_token" => 7.0, "output_cost_per_token" => 8.0}

    table =
      Pricing.parse(%{
        "gemini/gemini-4-argon" => base,
        "gemini/gemini-5-high" => own,
        "gemini/gemini-5" => base,
        "mistral/mistral" => base
      })

    for level <- ~w(low medium high),
        do: assert(Pricing.lookup(table, "gemini-4-argon-#{level}") == table["gemini-4-argon"])

    # A level listed at its own price keeps it, and another maker's `-medium` is a model.
    assert Pricing.lookup(table, "gemini-5-high") == table["gemini-5-high"]
    assert Pricing.lookup(table, "gemini-4-argon-flash") == nil
    assert Pricing.lookup(table, "mistral-medium") == nil
  end

  test "a Codex request carries the tier its rollout recorded, else the turn's" do
    alias HalC2.Usage.Transcripts

    count = %{
      "type" => "event_msg",
      "timestamp" => "2026-08-01T10:00:00Z",
      "payload" => %{
        "type" => "token_count",
        "info" => %{"last_token_usage" => %{"input_tokens" => 10, "output_tokens" => 1}}
      }
    }

    settings = fn tier ->
      %{
        "type" => "event_msg",
        "payload" => %{
          "type" => "thread_settings_applied",
          "thread_settings" => %{"service_tier" => tier}
        }
      }
    end

    lines = [
      %{"type" => "session_meta", "payload" => %{"id" => "s"}},
      %{"type" => "turn_context", "payload" => %{"turn_id" => "t1", "model" => "gpt-5.5"}},
      count,
      settings.("priority"),
      put_in(count, ["payload", "info", "last_token_usage", "output_tokens"], 2),
      settings.("ultrafast"),
      put_in(count, ["payload", "info", "last_token_usage", "output_tokens"], 3),
      settings.("default"),
      put_in(count, ["payload", "info", "last_token_usage", "output_tokens"], 4)
    ]

    {records, _} =
      Enum.flat_map_reduce(lines, Transcripts.codex_state(), &Transcripts.codex/2)

    assert Enum.map(records, &elem(&1, 6)) == [{:asked, "t1"}, "fast", "ultrafast", "standard"]
  end

  test "an interrupted Codex request keeps its tier when a later total takes it in" do
    alias HalC2.Usage.Transcripts

    at = fn second -> "2026-08-01T10:00:0#{second}Z" end

    request = fn second, output ->
      %{
        "type" => "token_usage_record",
        "timestamp" => at.(second),
        "payload" => %{"usage" => %{"input_tokens" => 0, "output_tokens" => output}}
      }
    end

    settings = fn second, tier ->
      %{
        "type" => "event_msg",
        "timestamp" => at.(second),
        "payload" => %{
          "type" => "thread_settings_applied",
          "thread_settings" => %{"service_tier" => tier}
        }
      }
    end

    total = fn second, last, total ->
      %{
        "type" => "event_msg",
        "timestamp" => at.(second),
        "payload" => %{
          "type" => "token_count",
          "info" => %{
            "last_token_usage" => %{"input_tokens" => 0, "output_tokens" => last},
            "total_token_usage" => %{"input_tokens" => 0, "output_tokens" => total}
          }
        }
      }
    end

    # The thread's first total, then a Fast request cut off by an interrupt, then a
    # Standard one, both written only as their own records until the next total.
    lines = [
      %{"type" => "session_meta", "payload" => %{"id" => "s"}},
      %{"type" => "turn_context", "payload" => %{"turn_id" => "t1", "model" => "gpt-5.5"}},
      total.(1, 10, 10),
      settings.(2, "priority"),
      request.(3, 390),
      %{"type" => "turn_context", "payload" => %{"turn_id" => "t2", "model" => "gpt-5.5"}},
      settings.(4, "default"),
      request.(5, 120),
      total.(6, 120, 520)
    ]

    {records, _} =
      Enum.flat_map_reduce(lines, Transcripts.codex_state(), &Transcripts.codex/2)

    assert [{:asked, "t1"}, "fast", "standard"] = Enum.map(records, &elem(&1, 6))
    assert [10, 390, 120] = Enum.map(records, &elem(elem(&1, 3), 3))

    # Before any tier is recorded, a request keeps the turn it was asked in.
    lines = [
      %{"type" => "session_meta", "payload" => %{"id" => "s"}},
      %{"type" => "turn_context", "payload" => %{"turn_id" => "t1", "model" => "gpt-5.5"}},
      total.(1, 10, 10),
      request.(3, 390),
      %{"type" => "turn_context", "payload" => %{"turn_id" => "t2", "model" => "gpt-5.5"}},
      request.(5, 120),
      total.(6, 120, 520)
    ]

    {records, _} =
      Enum.flat_map_reduce(lines, Transcripts.codex_state(), &Transcripts.codex/2)

    assert [{:asked, "t1"}, {:asked, "t1"}, {:asked, "t2"}] = Enum.map(records, &elem(&1, 6))
  end

  test "a Codex turn's asked tier that cannot be kept is logged, never raised" do
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        # No store on this node: nothing waits for one.
        assert HalC2.Usage.asked_codex_tier("turn-1", "fast") == :ok

        # A store whose write fails: here a process that dies on the call.
        {:ok, store} = Agent.start(fn -> nil end, name: HalC2.Store)
        assert HalC2.Usage.asked_codex_tier("turn-2", "priority") == :ok
        refute Process.alive?(store)
      end)

    assert log =~ "turn-1"
    assert log =~ "turn-2"
  end

  test "a Grok turn with only aggregate usage counts", ctx do
    alias HalC2.Usage.Transcripts

    line = %{
      "timestamp" => 1_785_578_400_000,
      "params" => %{
        "sessionId" => "grok-1",
        "update" => %{
          "sessionUpdate" => "turn_completed",
          "prompt_id" => "p1",
          "usage" => %{"inputTokens" => 30, "outputTokens" => 70, "modelUsage" => %{}}
        }
      }
    }

    assert [{_, "grok", "grok-1", _, nil, _, nil}] = Transcripts.grok(line)

    # A whole scan holding one still answers, counted, rather than failing.
    dir = Path.join([Path.dirname(ctx.home), "grok", "sessions", "grok-1"])
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "updates.jsonl"), JSON.encode!(line) <> "\n")
    start(ctx.home, ctx.settings)

    usage = summary()

    assert %{"status" => "ok"} =
             Enum.find(usage["sources"], &(&1["fingerprint"]["provider"] == "grok"))

    assert output_tokens(usage) == 70
  end

  test "days are the requested zone's wall-clock days", ctx do
    File.write!(
      Path.join(ctx.claude, "a.jsonl"),
      claude_line(1, 5, at: "2026-08-01T03:30:00Z") <>
        claude_line(2, 7, at: "2026-08-01T12:00:00Z")
    )

    start(ctx.home, ctx.settings)

    days = fn summary -> for b <- summary["buckets"], do: {b["day"], b["records"]} end
    assert days.(summary()) == [{"2026-08-01", 2}]

    la = %{@window | "timeZone" => "America/Los_Angeles"}
    assert days.(summary(la)) == [{"2026-07-31", 1}, {"2026-08-01", 1}]

    # The window is in the zone's days too.
    assert days.(summary(%{la | "sinceDay" => "2026-08-01"})) == [{"2026-08-01", 1}]

    # An unknown zone falls back to UTC rather than failing the page.
    assert days.(summary(%{@window | "timeZone" => "Nowhere/Special"})) == [{"2026-08-01", 2}]
  end

  test "costs come from the rate table, custom prices, or the transcript", ctx do
    rates = Path.join(ctx.tmp_dir, "rates.json")

    File.write!(
      rates,
      JSON.encode!(%{
        "anthropic/claude-fable-5" => %{
          "input_cost_per_token" => 0.001,
          "output_cost_per_token" => 0.01,
          "cache_read_input_token_cost" => 0.0001
        },
        "sample_spec" => %{"input_cost_per_token" => "per token"}
      })
    )

    previous = Application.get_env(:hal_c2, :usage_rates_url)
    Application.put_env(:hal_c2, :usage_rates_url, rates)
    on_exit(fn -> Application.put_env(:hal_c2, :usage_rates_url, previous) end)

    File.write!(
      Path.join(ctx.claude, "a.jsonl"),
      # Priced by the bare-name alias; the [1m] variant prices at the base tier.
      claude_line(1, 100, cached: 1000) <>
        claude_line(2, 100, model: "claude-fable-5[1m]") <>
        claude_line(3, 100, model: "<synthetic>") <>
        claude_line(4, 100, model: "claude-reported", cost: 0.5) <>
        claude_line(5, 100, model: "claude-custom", cost: 0.5)
    )

    settings =
      Map.put(ctx.settings, "usagePriceOverrides", %{
        "claude-custom" => %{
          "inputCostPerMillionTokens" => 1.0e6,
          "outputCostPerMillionTokens" => 0
        }
      })

    start(ctx.home, settings)
    summary = summary()
    buckets = Map.new(summary["buckets"], &{&1["model"], &1})

    assert %{"status" => "fresh", "knownModels" => 2, "source" => ^rates} = summary["pricing"]

    fable = buckets["claude-fable-5"]
    assert fable["costSource"] == "modelPriced"
    assert_in_delta fable["costUsd"], 10 * 0.001 + 1000 * 0.0001 + 100 * 0.01, 1.0e-9
    assert_in_delta fable["cacheSavingsUsd"], 1000 * (0.001 - 0.0001), 1.0e-9
    assert_in_delta buckets["claude-fable-5[1m]"]["costUsd"], 10 * 0.001 + 100 * 0.01, 1.0e-9

    # Claude Code's error replies are not a model, so they make no bucket.
    refute Map.has_key?(buckets, "<synthetic>")

    assert %{"costSource" => "providerReported", "costUsd" => 0.5} = buckets["claude-reported"]
    assert %{"costSource" => "modelPriced"} = buckets["claude-custom"]
    assert_in_delta buckets["claude-custom"]["costUsd"], 10.0, 1.0e-9

    # Offline, the snapshot on disk still prices.
    Application.put_env(:hal_c2, :usage_rates_url, Path.join(ctx.tmp_dir, "missing.json"))
    restart_usage()
    assert %{"status" => "cached", "knownModels" => 2} = summary()["pricing"]
    assert {:ok, %{"status" => "cached"}} = HalC2.Usage.refresh_rates(%{})
  end

  test "hourly windows bucket by the hour from their start", ctx do
    File.write!(
      Path.join(ctx.claude, "a.jsonl"),
      claude_line(1, 1, at: "2026-08-01T09:00:00Z") <>
        claude_line(2, 2, at: "2026-08-01T10:05:00Z") <>
        claude_line(3, 3, at: "2026-08-01T10:55:00Z") <>
        claude_line(4, 4, at: "2026-08-01T11:10:00Z") <>
        claude_line(5, 5, at: "2026-08-02T09:30:00Z")
    )

    start(ctx.home, ctx.settings)

    hourly =
      Map.merge(@window, %{
        "resolution" => "hour",
        "sinceTime" => "2026-08-01T09:30:00.000Z",
        "untilTime" => "2026-08-02T09:30:00.000Z"
      })

    assert for(b <- summary(hourly)["buckets"], do: {b["hourStart"], b["totals"]["outputTokens"]}) ==
             [{"2026-08-01T09:30:00.000Z", 2}, {"2026-08-01T10:30:00.000Z", 7}]

    assert {:error, %{"_tag" => "UsageReadError", "reason" => "invalidWindow"}} =
             HalC2.Usage.summary(%{hourly | "untilTime" => "2026-08-02T09:30:01.000Z"})

    assert {:error, %{"_tag" => "UsageReadError", "reason" => "invalidWindow"}} =
             HalC2.Usage.summary(%{@window | "sinceDay" => "2026-08-03"})
  end

  test "an hour straddling the zone's midnight is one bucket on the day it starts in", ctx do
    # Midnight in New York is 04:00Z, inside the hour that starts at 03:57Z.
    File.write!(
      Path.join(ctx.claude, "a.jsonl"),
      claude_line(1, 1, at: "2026-10-20T03:07:00Z") <>
        claude_line(2, 2, at: "2026-10-20T03:58:00Z") <>
        claude_line(3, 3, at: "2026-10-20T04:07:00Z") <>
        claude_line(4, 4, at: "2026-10-20T04:58:00Z")
    )

    start(ctx.home, ctx.settings)

    summary =
      summary(%{
        "sinceDay" => "2026-10-18",
        "untilDay" => "2026-10-22",
        "timeZone" => "America/New_York",
        "resolution" => "hour",
        "sinceTime" => "2026-10-20T02:57:00.000Z",
        "untilTime" => "2026-10-21T02:57:00.000Z"
      })

    assert for(
             b <- summary["buckets"],
             do: {b["day"], b["hourStart"], b["totals"]["outputTokens"]}
           ) ==
             [
               {"2026-10-19", "2026-10-20T02:57:00.000Z", 1},
               {"2026-10-19", "2026-10-20T03:57:00.000Z", 5},
               {"2026-10-20", "2026-10-20T04:57:00.000Z", 4}
             ]
  end

  test "a transcript that grows counts its new lines once, even across restarts", ctx do
    path = Path.join(ctx.claude, "a.jsonl")
    File.write!(path, claude_line(1, 1))
    start(ctx.home, ctx.settings)
    assert output_tokens(summary()) == 1

    # A line the writer has not finished counts now and is not counted again.
    line = claude_line(2, 2)
    File.write!(path, binary_part(line, 0, byte_size(line) - 1), [:append])
    assert output_tokens(summary()) == 3
    File.write!(path, "\n" <> claude_line(3, 4), [:append])
    assert output_tokens(summary()) == 7

    # The parse survives a restart, and outlives the transcript's cleanup.
    restart_usage()
    File.rm!(path)
    assert output_tokens(summary()) == 7
  end

  test "Codex requests of the same size each count when the running total moves", ctx do
    # Equal consecutive requests used to be dropped as a re-emission; the running total
    # tells a new request (it moves) from a repeated report (it does not), even a
    # repeat of a run's first count written a moment later.
    count = fn output, total, second ->
      usage = %{"input_tokens" => 100, "cached_input_tokens" => 40, "output_tokens" => output}

      %{
        "type" => "event_msg",
        "timestamp" => "2026-08-01T10:00:0#{second}Z",
        "payload" => %{
          "type" => "token_count",
          "info" => %{
            "last_token_usage" => usage,
            "total_token_usage" => %{usage | "output_tokens" => total}
          }
        }
      }
    end

    meta = %{"type" => "session_meta", "payload" => %{"id" => "same"}}
    context = %{"type" => "turn_context", "payload" => %{"model" => "gpt-5.6-sol"}}
    counts = [count.(12, 12, 0), count.(12, 12, 1), count.(12, 24, 2), count.(12, 24, 3)]
    lines = [meta, context | counts ++ [count.(12, 36, 4)]]

    File.write!(
      Path.join(ctx.codex, "r.jsonl"),
      Enum.map_join(lines, &(JSON.encode!(&1) <> "\n"))
    )

    start(ctx.home, ctx.settings)

    assert output_tokens(summary()) == 36
  end

  # Each `{input, cached, output}`: the request a count reports, and the running total.
  defp codex_count(second, last, total) do
    usage = fn {input, cached, output} ->
      %{"input_tokens" => input, "cached_input_tokens" => cached, "output_tokens" => output}
    end

    %{
      "type" => "event_msg",
      "timestamp" => "2026-08-01T10:00:#{String.pad_leading("#{second}", 2, "0")}Z",
      "payload" => %{
        "type" => "token_count",
        "info" => %{
          "last_token_usage" => usage.(last),
          "total_token_usage" => usage.(total)
        }
      }
    }
  end

  defp codex_rollout(events) do
    meta = %{"type" => "session_meta", "payload" => %{"id" => "counters"}}
    context = %{"type" => "turn_context", "payload" => %{"model" => "gpt-5.6-sol"}}
    Enum.map_join([meta, context | events], &(JSON.encode!(&1) <> "\n"))
  end

  # The output tokens of each request read, in order.
  defp codex_requests(ctx, events) do
    path = Path.join(ctx.codex, "counters.jsonl")
    File.write!(path, codex_rollout(events))
    read = HalC2.Usage.Transcripts.read(path, "codex")
    assert read.malformed == 0
    for record <- read.records ++ read.tail, do: record |> elem(3) |> elem(3)
  end

  # A request of an interrupted turn, written only as its own record.
  defp codex_record(second, {input, cached, output}) do
    %{
      "type" => "token_usage_record",
      "timestamp" => "2026-08-01T10:00:#{String.pad_leading("#{second}", 2, "0")}Z",
      "payload" => %{
        "usage" => %{
          "input_tokens" => input,
          "cached_input_tokens" => cached,
          "output_tokens" => output
        }
      }
    }
  end

  test "a Codex total written again takes in no request, even one as large as the total", ctx do
    first = codex_count(0, {0, 0, 10}, {0, 0, 10})
    waiting = codex_record(1, {0, 0, 10})
    marker = &codex_count(&1, {0, 0, 0}, {0, 0, &2})

    # The context's size, reported with the total still at the first request.
    assert codex_requests(ctx, [first, waiting, marker.(2, 10)]) == [10]
    # Said again later, it still took in nothing, and the request waits for a total.
    again = [first, waiting, marker.(2, 10), marker.(3, 10)]
    assert codex_requests(ctx, again) == [10]
    assert codex_requests(ctx, again ++ [marker.(4, 20)]) == [10, 10]
    assert codex_requests(ctx, again ++ [marker.(4, 20), marker.(5, 20)]) == [10, 10]
    # So does the first total written whole again.
    whole = codex_count(2, {0, 0, 10}, {0, 0, 10})
    assert codex_requests(ctx, [first, waiting, whole, marker.(3, 20)]) == [10, 10]
  end

  # Upstream #22558: the new process's totals start again from zero.
  test "a Codex session resumed in a new process counts its first request", ctx do
    first = codex_count(0, {100, 40, 10}, {100, 40, 10})

    before = [first, codex_count(1, {200, 50, 20}, {300, 90, 30})]
    # Larger than all before it, so its total is no lower than the last one.
    resumed = codex_count(2, {900, 400, 50}, {900, 400, 50})
    assert codex_requests(ctx, before ++ [resumed]) == [10, 20, 50]

    smaller = codex_count(2, {50, 0, 5}, {50, 0, 5})
    next = codex_count(3, {60, 0, 6}, {110, 0, 11})
    assert codex_requests(ctx, before ++ [smaller, next]) == [10, 20, 5, 6]
    # Events from before the resume written again are not requests.
    assert codex_requests(ctx, before ++ [smaller, first, next, smaller]) == [10, 20, 5, 6]
  end

  # Upstream #29366: the totals go on from an earlier snapshot, below the last one but
  # above the request itself.
  test "a Codex request whose totals rewound to an earlier snapshot counts as made", ctx do
    before = [
      codex_count(0, {100, 0, 10}, {100, 0, 10}),
      codex_count(1, {200, 0, 20}, {300, 0, 30}),
      codex_count(2, {400, 0, 40}, {700, 0, 70})
    ]

    rewound = codex_count(3, {50, 0, 5}, {350, 0, 35})
    next = codex_count(4, {60, 0, 6}, {410, 0, 41})
    assert codex_requests(ctx, before ++ [rewound, next]) == [10, 20, 40, 5, 6]

    # So large that its total passes the last one: how far the total moved is not it.
    large = codex_count(3, {900, 0, 90}, {1200, 0, 120})
    assert codex_requests(ctx, before ++ [large]) == [10, 20, 40, 90]

    # After a process that counted from zero, the earlier snapshot is above the last total.
    resumed = codex_count(3, {50, 0, 5}, {50, 0, 5})
    rewound = codex_count(4, {60, 0, 6}, {360, 0, 36})
    assert codex_requests(ctx, before ++ [resumed, rewound]) == [10, 20, 40, 5, 6]
  end

  # An interrupted turn writes its request only as a record of its own.
  test "an interrupted Codex request is counted when a total takes it in", ctx do
    record = %{
      "type" => "token_usage_record",
      "timestamp" => "2026-08-01T10:00:01Z",
      "payload" => %{"usage" => %{"input_tokens" => 50, "output_tokens" => 5}}
    }

    first = codex_count(0, {100, 0, 10}, {100, 0, 10})
    # The context's size, at a total the record's request moved, or a new process's.
    for total <- [{150, 0, 15}, {50, 0, 5}] do
      assert codex_requests(ctx, [first, record, codex_count(2, {0, 0, 0}, total)]) == [10, 5]
    end
  end

  # Upstream #22558: compacting reports the context's new size with no input or output.
  test "a Codex compaction is neither a request nor a bad record", ctx do
    request = codex_count(0, {100, 40, 10}, {100, 40, 10})
    marker = &codex_count(&1, {0, 0, 0}, &2)

    for total <- [{100, 40, 10}, {0, 0, 0}] do
      {input, cached, output} = total
      next = codex_count(2, {30, 0, 3}, {input + 30, cached, output + 3})
      assert codex_requests(ctx, [request, marker.(1, total), next]) == [10, 3]
    end
  end

  test "a cache from before Codex counters that went back reads its rollouts again", ctx do
    path = Path.join(ctx.codex, "r.jsonl")

    File.write!(
      path,
      codex_rollout([
        codex_count(0, {200, 0, 20}, {200, 0, 20}),
        codex_count(1, {50, 0, 5}, {50, 0, 5})
      ])
    )

    gone = Path.join(ctx.codex, "gone.jsonl")
    File.write!(gone, codex_lines("gone", [100]))
    File.write!(Path.join(ctx.claude, "a.jsonl"), claude_line(1, 1000))
    start(ctx.home, ctx.settings)
    assert output_tokens(summary()) == 1125

    # As the release before saved it: without the request after the counter went back.
    :ok = stop_supervised(HalC2.Usage)
    cache = HalC2.Usage.cache_path() |> File.read!() |> :erlang.binary_to_term()
    short = &%{&1 | records: Enum.take(&1.records, 1)}
    files = Map.new(cache.files, fn {path, entry} -> {path, short.(entry)} end)
    older = Path.join(Path.dirname(HalC2.Usage.cache_path()), "usage-scan-cache.v4.bin")
    saved = :erlang.term_to_binary(%{cache | version: 4, files: files})
    File.write!(older, saved)
    File.rm!(HalC2.Usage.cache_path())

    # A rollout Codex deleted since keeps what the old cache counted.
    File.rm!(gone)
    start_supervised!(HalC2.Usage)
    assert output_tokens(summary()) == 1125

    # This release saved its own cache and left the older one's as it was.
    assert File.read!(older) == saved

    assert %{version: version} =
             HalC2.Usage.cache_path() |> File.read!() |> :erlang.binary_to_term()

    assert version > 4
  end

  test "a compressed rollout and one with an over-long line count like plain ones", ctx do
    Application.put_env(:hal_c2, :usage_max_line_bytes, 600)
    on_exit(fn -> Application.delete_env(:hal_c2, :usage_max_line_bytes) end)

    packed = Path.join(ctx.codex, "packed.jsonl.zst")
    File.write!(packed, IO.iodata_to_binary(:zstd.compress(codex_lines("packed", [5]))))

    long =
      JSON.encode!(%{
        "type" => "response_item",
        "payload" => %{"output" => String.duplicate("x", 2000)}
      })

    File.write!(
      Path.join(ctx.claude, "a.jsonl"),
      claude_line(1, 7) <> long <> "\n" <> claude_line(2, 9)
    )

    start(ctx.home, ctx.settings)

    summary = summary()
    assert output_tokens(summary) == 5 + 7 + 9
    assert Enum.all?(summary["sources"], &(&1["malformedRecords"] == 0))
  end

  test "a transcript unreadable on its first read leaves the scan incomplete, not failed",
       ctx do
    File.write!(Path.join(ctx.codex, "r.jsonl"), codex_lines("s", [9]))
    # Not zstd at all, as a rollout cut short or corrupted on disk reads.
    File.write!(Path.join(ctx.codex, "broken.jsonl.zst"), "not zstd")
    start(ctx.home, ctx.settings)

    summary = summary()
    assert output_tokens(summary) == 9

    # Reported as unread, not also as a transcript without usage.
    assert [
             %{
               "status" => "partial",
               "scannedFiles" => 1,
               "skippedFiles" => 0,
               "message" => message
             }
           ] =
             Enum.filter(summary["sources"], &(&1["fingerprint"]["provider"] == "codex"))

    assert message =~ "1 transcript could not be read"
  end

  test "an over-long line is counted malformed when its usage marker straddles a chunk",
       ctx do
    Application.put_env(:hal_c2, :usage_max_line_bytes, 600)
    on_exit(fn -> Application.delete_env(:hal_c2, :usage_max_line_bytes) end)

    # Reads are 64 KiB; the marker starts four bytes before the boundary.
    prefix = ~s({"payload":{"output":")
    suffix = ~s(","type":"token_count"}})
    filler = 65_536 - 4 - byte_size(prefix) - byte_size(~s(","type":))
    line = prefix <> String.duplicate("x", filler) <> suffix
    path = Path.join(ctx.codex, "split.jsonl")
    File.write!(path, line <> "\n")

    assert :binary.match(line, ~s("token_count")) == {65_536 - 4, 13}
    assert %{malformed: 1, records: []} = HalC2.Usage.Transcripts.read(path, "codex")
  end

  test "the host id is kept in the home and an operator's id wins", ctx do
    previous = System.get_env("HAL_C2_HOST_ID")
    System.delete_env("HAL_C2_HOST_ID")

    on_exit(fn ->
      if previous, do: System.put_env("HAL_C2_HOST_ID", previous)
    end)

    {:ok, host} = :net.gethostname()
    assert HalC2.Usage.host_id() == to_string(host)
    path = Path.join(HalC2.Paths.data_dir(), "usage-host-id")
    assert File.read!(path) == "#{host}\n"

    File.write!(path, "kept\n")
    assert HalC2.Usage.host_id() == "kept"
    System.put_env("HAL_C2_HOST_ID", " operator ")
    assert HalC2.Usage.host_id() == "operator"
    _ = ctx
  end

  test "a record that could not be understood keeps a transcript incomplete as it grows",
       ctx do
    path = Path.join(ctx.claude, "g.jsonl")
    File.write!(path, claude_line(1, 40) <> ~s({"type":"assistant","message":{"usage":{) <> "\n")
    start(ctx.home, ctx.settings)
    first = summary()
    assert output_tokens(first) == 40
    assert [%{"status" => "partial", "malformedRecords" => 1}] = claude_sources(first)

    :erlang.trace_pattern({HalC2.Usage.Transcripts, :read, 3}, true, [])
    :erlang.trace(Process.whereis(HalC2.Usage), true, [:call, :set_on_spawn])
    on_exit(fn -> :erlang.trace_pattern({HalC2.Usage.Transcripts, :read, 3}, false, []) end)

    File.write!(path, claude_line(2, 3), [:append])
    second = summary()
    assert_received {:trace, _, :call, {_, :read, [_, "claude", {offset, _, _, _}]}}
    assert offset > 0
    assert output_tokens(second) == 43
    assert [%{"status" => "partial", "malformedRecords" => 1}] = claude_sources(second)
  end

  defp claude_sources(summary),
    do: Enum.filter(summary["sources"], &(&1["fingerprint"]["provider"] == "claude"))

  # Regression (upstream #35912): an instance with a shadow home counted the default
  # `~/.codex` instead of the home its shadow is made over, its own `CODEX_HOME`.
  test "a shadow home's usage is that of the home it is made over", %{tmp_dir: dir} = ctx do
    rollout = fn home, session, output ->
      day = Path.join([dir, home, "sessions", "2026", "08", "01"])
      File.mkdir_p!(day)
      File.write!(Path.join(day, "rollout.jsonl"), codex_lines(session, [output]))
    end

    rollout.("work-codex", "work", 444)
    rollout.("user/.codex", "default", 7)
    rollout.("mc-codex", "mc", 50)
    HalC2.Test.Env.put_system("HOME", Path.join(dir, "user"))
    # The MC's own `CODEX_HOME` is no home of an instance's (`HalC2.Codex.Home.env/1`).
    HalC2.Test.Env.put_system("CODEX_HOME", Path.join(dir, "mc-codex"))

    codex = fn shadow, environment ->
      %{
        "driver" => "codex",
        "config" => %{"shadowHomePath" => Path.join(dir, shadow)},
        "environment" => environment
      }
    end

    settings =
      update_in(ctx.settings, ["providerInstances"], fn instances ->
        Map.merge(instances, %{
          "codex-work" =>
            codex.("work-shadow", [
              %{"name" => "CODEX_HOME", "value" => Path.join(dir, "work-codex")}
            ]),
          "codex-other" => codex.("other-shadow", [])
        })
      end)

    start(ctx.home, settings)

    # `codex-work`'s own home and `codex-other`'s `~/.codex`, never the MC's `CODEX_HOME`.
    assert output_tokens(summary()) == 444 + 7
  end

  # An older WSL's `wslpath -w` writes a distro's files under `\\wsl$\`, Windows reads
  # them under `\\wsl.localhost\`: both name the same folder, so they fingerprint alike.
  test "a distro's folder is named alike under \\\\wsl$\\ and \\\\wsl.localhost\\" do
    named = &HalC2.Usage.windows_path(&1, {:win32, :nt}, false)
    home = ~S(\\wsl.localhost\Ubuntu\home\ada\.claude)

    assert named.(~S(\\wsl$\Ubuntu\home\ada\.claude)) == home
    assert named.(~S(\\WSL$\Ubuntu\home\ada\.claude)) == home
    assert named.("//wsl$/Ubuntu/home/ada/.claude") == home
    assert named.(home) == home
    # Only the `wsl$` host is renamed, not a share that merely starts with it.
    assert named.(~S(\\wsl$x\share)) == ~S(\\wsl$x\share)
    assert named.(~S(\\server\wsl$\x)) == ~S(\\server\wsl$\x)
  end

  defp real(path) do
    {out, 0} = System.cmd("realpath", [path])
    String.trim(out)
  end
end
