defmodule HalC2.UsageTest do
  use ExUnit.Case, async: false

  alias HalC2.Test.{Env, FakePriceHosts}
  alias HalC2.Usage.Pricing

  @moduletag :tmp_dir

  @window %{"sinceDay" => "2026-07-31", "untilDay" => "2026-08-02", "timeZone" => "UTC"}

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:hal_c2, :home)
    home = Path.join(dir, "home")
    File.mkdir_p!(home)
    Application.put_env(:hal_c2, :home, home)
    on_exit(fn -> Application.put_env(:hal_c2, :home, previous) end)

    # Each provider's default home counts too, and must not be this machine's.
    for {name, default} <- [
          {"CLAUDE_CONFIG_DIR", ".claude"},
          {"CODEX_HOME", ".codex"},
          {"GROK_HOME", ".grok"}
        ],
        do: Env.put_system(name, Path.join([dir, "default", default]))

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
        "usage" =>
          Map.merge(
            %{
              "input_tokens" => 10,
              "cache_read_input_tokens" => opts[:cached] || 0,
              "output_tokens" => output,
              "iterations" => opts[:iterations] || []
            },
            opts[:usage] || %{}
          )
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

    # Read already, an archived one counts when Codex has deleted it, as any other does.
    File.rm!(Path.join(archived, "rollout-a.jsonl"))
    assert output_tokens(summary()) == 36
    restart_usage()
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

  # Upstream #20276: Claude Code writes a request's usage as it stood at each content
  # block, and a subagent's transcript can hold only the early copy.
  test "copies of one Claude request count its fullest usage, once", ctx do
    early = [usage: %{"cache_creation_input_tokens" => 1097, "cache_read_input_tokens" => 67_934}]
    full = [usage: %{"cache_creation_input_tokens" => 1097, "cache_read_input_tokens" => 67_900}]

    File.write!(Path.join(ctx.claude, "a.jsonl"), claude_line(1, 3, early) <> claude_line(2, 7))
    start(ctx.home, ctx.settings)
    assert output_tokens(summary()) == 10

    # The fuller copy arrives later in the same transcript, or in another one.
    File.write!(Path.join(ctx.claude, "a.jsonl"), claude_line(1, 200, full), [:append])
    assert output_tokens(summary()) == 207
    File.write!(Path.join(ctx.claude, "b.jsonl"), claude_line(1, 264, full))

    [bucket] = for b <- summary()["buckets"], b["provider"] == "claude", do: b
    assert bucket["records"] == 2
    assert bucket["totals"]["outputTokens"] == 264 + 7
    assert bucket["totals"]["cachedInputTokens"] == 67_934
    assert bucket["totals"]["cacheCreationTokens"] == 1097
  end

  test "a copy whose request began before the window is not counted in it", ctx do
    File.write!(
      Path.join(ctx.claude, "a.jsonl"),
      claude_line(1, 3, at: "2026-07-30T23:59:59Z") <> claude_line(1, 9) <> claude_line(2, 7)
    )

    start(ctx.home, ctx.settings)
    assert output_tokens(summary()) == 7
  end

  # An entry saved before copies were merged holds a request's first copy.
  test "a cache from before the fullest copy counted reads its transcripts again", ctx do
    path = Path.join(ctx.claude, "a.jsonl")
    File.write!(path, claude_line(1, 3) <> claude_line(1, 264))
    gone = Path.join(ctx.claude, "gone.jsonl")
    File.write!(gone, claude_line(2, 7))
    grok = Path.join([Path.dirname(ctx.home), "grok", "sessions", "grok-1"])
    File.mkdir_p!(grok)
    File.write!(Path.join(grok, "updates.jsonl"), grok_line("p1", 0, 70))
    start(ctx.home, ctx.settings)
    assert output_tokens(summary()) == 264 + 7 + 70

    save_as_v5(fn
      {ts, model, session, _totals, cost, "msg_1:" <> _ = key, speed} ->
        {ts, model, session, {10, 0, 0, 3, 0}, cost, key, speed}

      {ts, model, session, totals, cost, "grok-1:" <> _, speed} ->
        {ts, model, session, totals, cost, "grok-1:p1:#{model}", speed}

      record ->
        record
    end)

    File.rm!(gone)
    # A copy of the turn the old entry holds, read by this release from another folder.
    copy = Path.join([Path.dirname(ctx.home), "grok", "sessions", "copy"])
    File.rename!(grok, copy)
    start_supervised!(HalC2.Usage)
    assert output_tokens(summary()) == 264 + 7 + 70
  end

  # Upstream #30694: a resumed process counts its prompts from the start again.
  test "Grok turns of a resumed session count beside those with the same prompt", ctx do
    dir = Path.join([Path.dirname(ctx.home), "grok", "sessions", "grok-1"])
    File.mkdir_p!(dir)
    first = grok_line("p1", 0, 10) <> grok_line("p2", 1, 20)
    resumed = grok_line("p1", 5, 40) <> grok_line("p2", 6, 80)
    File.write!(Path.join(dir, "updates.jsonl"), first <> resumed <> resumed)
    start(ctx.home, ctx.settings)
    assert output_tokens(summary()) == 150
  end

  # The release before kept no `:checked`, records of seven and rates of four.
  test "an MC upgraded in place, or taken back, goes on counting", ctx do
    price = %{"input_cost_per_token" => 0.001, "output_cost_per_token" => 0.01}
    known = %{"anthropic/claude-fable-5" => price}
    Env.put_app(:usage_rates_fetch, fn -> {:ok, known} end)
    path = Path.join(ctx.claude, "a.jsonl")
    File.write!(path, claude_line(1, 3) <> claude_line(2, 7, model: "claude-new"))
    start(ctx.home, ctx.settings)
    before = summary()["buckets"]
    assert output_tokens(summary()) == 10

    older = fn state ->
      record = &Tuple.delete_at(&1, 7)
      entry = &%{&1 | records: Enum.map(&1.records, record), tail: Enum.map(&1.tail, record)}

      table =
        Map.new(state.rates.table, fn {model, %{standard: rate}} ->
          {model, %{standard: Tuple.delete_at(rate, 4)}}
        end)

      %{state | files: Map.new(state.files, fn {path, saved} -> {path, entry.(saved)} end)}
      |> put_in([:rates, :table], table)
      |> Map.delete(:checked)
    end

    :sys.suspend(HalC2.Usage)
    :sys.replace_state(HalC2.Usage, older)
    :ok = :sys.change_code(HalC2.Usage, HalC2.Usage, "1", [])
    :sys.resume(HalC2.Usage)
    assert summary()["buckets"] == before

    # The older version reads its own saved scan and price table again.
    :sys.suspend(HalC2.Usage)
    :ok = :sys.change_code(HalC2.Usage, HalC2.Usage, {:down, "1"}, [])

    assert :sys.get_state(HalC2.Usage) == %{
             files: %{},
             sources: %{},
             loaded: false,
             dirty: false,
             rates: Pricing.empty()
           }
  end

  # Rewrites the saved scan as the release before this one kept it, each record a tuple of
  # seven as `change` gives it.
  defp save_as_v5(change) do
    :ok = stop_supervised(HalC2.Usage)
    cache = HalC2.Usage.cache_path() |> File.read!() |> :erlang.binary_to_term()
    old = &Enum.map(&1, fn record -> record |> Tuple.delete_at(7) |> change.() end)
    # What it kept to read a transcript on from says nothing this release reads.
    entry = &%{&1 | records: old.(&1.records), tail: old.(&1.tail)}
    files = Map.new(cache.files, fn {path, saved} -> {path, entry.(saved)} end)
    older = Path.join(Path.dirname(HalC2.Usage.cache_path()), "usage-scan-cache.v5.bin")
    File.write!(older, :erlang.term_to_binary(%{cache | version: 5, files: files}))
    File.rm!(HalC2.Usage.cache_path())
  end

  defp grok_line(prompt, second, output) do
    JSON.encode!(%{
      "timestamp" => 1_785_578_400_000 + second * 1000,
      "params" => %{
        "sessionId" => "grok-1",
        "update" => %{
          "sessionUpdate" => "turn_completed",
          "prompt_id" => prompt,
          "usage" => %{"inputTokens" => 30, "outputTokens" => output, "modelUsage" => %{}}
        }
      }
    }) <> "\n"
  end

  # Upstream #36727: the provider's default home keeps its history after every account
  # moved to another one.
  test "a default home no account uses any more still counts its history", ctx do
    default = Path.join(System.get_env("CODEX_HOME"), "sessions")
    start(ctx.home, ctx.settings)

    # Without history there is no such source.
    sources = fn ->
      Enum.count(summary()["sources"], &(&1["fingerprint"]["provider"] == "codex"))
    end

    assert sources.() == 1

    File.mkdir_p!(default)
    File.write!(Path.join(default, "rollout-old.jsonl"), codex_lines("old", [9]))
    File.write!(Path.join(ctx.codex, "rollout-new.jsonl"), codex_lines("new", [5]))
    assert sources.() == 2
    assert output_tokens(summary()) == 14

    # Read already, it counts when the folder is gone too.
    File.rm_rf!(default)
    assert output_tokens(summary()) == 14
  end

  test "a default home that cannot be listed and no account uses stops no scan", ctx do
    default = Path.join(System.get_env("CODEX_HOME"), "sessions")
    File.mkdir_p!(default)
    File.write!(Path.join(ctx.codex, "rollout-new.jsonl"), codex_lines("new", [5]))
    File.chmod!(default, 0o000)
    on_exit(fn -> File.chmod(default, 0o755) end)
    start(ctx.home, ctx.settings)
    assert output_tokens(summary()) == 5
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
              do: record |> Tuple.delete_at(7) |> Tuple.delete_at(6)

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
    overrides = %{"gpt-5.5" => {1.0e-6, 1.0e-6, 1.0e-6, 1.0e-6, 1.0e-6}}

    assert_in_delta elem(Pricing.price(table, overrides, "gpt-5.5", totals, nil, "fast"), 0),
                    2200 * 1.0e-6,
                    1.0e-12
  end

  @opus %{
    "input_cost_per_token" => 5.0e-6,
    "output_cost_per_token" => 2.5e-5,
    "cache_read_input_token_cost" => 5.0e-7,
    "cache_creation_input_token_cost" => 6.25e-6
  }

  # Upstream #35423: a cache kept an hour is written at a rate of its own.
  test "Claude's hour-long cache writes cost their own rate" do
    line = fn usage ->
      %{
        "type" => "assistant",
        "timestamp" => "2026-08-01T10:00:00Z",
        "message" => %{"id" => "m", "model" => "claude-opus-4-5", "usage" => usage}
      }
    end

    split = %{"ephemeral_5m_input_tokens" => 400_000, "ephemeral_1h_input_tokens" => 600_000}
    writes = %{"cache_creation_input_tokens" => 1_000_000, "cache_creation" => split}
    advisor = Map.merge(advisor("claude-opus-4-5", 0), writes)

    # An advisor's call says its own.
    [executor, called] =
      HalC2.Usage.Transcripts.claude(line.(Map.put(writes, "iterations", [advisor])))

    assert elem(executor, 7) == 600_000
    assert elem(called, 7) == 600_000
    # Never more than was written at all.
    [short] =
      HalC2.Usage.Transcripts.claude(line.(%{writes | "cache_creation_input_tokens" => 5}))

    assert elem(short, 7) == 5

    cost = fn entry ->
      table = Pricing.parse(%{"claude-opus-4-5" => entry})
      totals = elem(executor, 3)

      {cost, "modelPriced", _, _} =
        Pricing.price(table, %{}, "claude-opus-4-5", totals, nil, nil, elem(executor, 7))

      cost
    end

    listed = Map.put(@opus, "cache_creation_input_token_cost_above_1hr", 1.0e-5)
    assert_in_delta cost.(listed), 400_000 * 6.25e-6 + 600_000 * 1.0e-5, 1.0e-9
    # A model without that rate writes at the 5-minute one.
    assert_in_delta cost.(@opus), 1_000_000 * 6.25e-6, 1.0e-9
  end

  # Upstream #25430: above the size, the whole request costs the higher rates.
  test "a request above a model's context size costs that size's rates" do
    entry = %{
      "input_cost_per_token" => 2.0e-6,
      "output_cost_per_token" => 1.0e-5,
      "cache_read_input_token_cost" => 2.0e-7,
      "input_cost_per_token_above_272k_tokens" => 4.0e-6,
      "output_cost_per_token_above_272k_tokens" => 1.5e-5,
      "input_cost_per_token_priority" => 5.0e-6,
      "output_cost_per_token_priority" => 2.0e-5
    }

    cost = fn entry, totals, speed ->
      table = Pricing.parse(%{"openai/gpt-6-sol" => entry})
      Pricing.price(table, %{}, "gpt-6-sol", totals, nil, speed)
    end

    assert {at, "modelPriced", _, _} = cost.(entry, {272_000, 0, 0, 10, 0}, nil)
    assert_in_delta at, 272_000 * 2.0e-6 + 10 * 1.0e-5, 1.0e-9

    # Cached and written tokens are part of the prompt; the cache keeps its ratio to input.
    assert {above, _, savings, _} = cost.(entry, {200_000, 72_000, 1, 10, 0}, nil)
    expected = 200_000 * 4.0e-6 + 72_000 * 4.0e-7 + 4.0e-6 + 10 * 1.5e-5
    assert_in_delta above, expected, 1.0e-9
    assert_in_delta savings, 72_000 * (4.0e-6 - 4.0e-7), 1.0e-9

    # A speed the size does not list keeps its own rate, and lists one of its own if any.
    assert {fast, _, _, _} = cost.(entry, {300_000, 0, 0, 0, 0}, "fast")
    assert_in_delta fast, 300_000 * 5.0e-6, 1.0e-9

    priority =
      Map.merge(entry, %{
        "input_cost_per_token_above_272k_tokens_priority" => 9.0e-6,
        "output_cost_per_token_above_272k_tokens_priority" => 3.0e-5
      })

    assert {fast, _, _, _} = cost.(priority, {300_000, 0, 0, 0, 0}, "fast")
    assert_in_delta fast, 300_000 * 9.0e-6, 1.0e-9

    # The largest size below the prompt counts, and an output rate left out stays.
    sizes =
      entry
      |> Map.delete("output_cost_per_token_above_272k_tokens")
      |> Map.put("input_cost_per_token_above_1000k_tokens", 8.0e-6)

    assert {most, _, _, _} = cost.(sizes, {1_000_001, 0, 0, 10, 0}, nil)
    assert_in_delta most, 1_000_001 * 8.0e-6 + 10 * 1.0e-5, 1.0e-9
  end

  test "a record that sums several requests is not one long prompt" do
    model = %{
      "input_cost_per_token" => 2.0e-6,
      "output_cost_per_token" => 1.0e-5,
      "input_cost_per_token_above_272k_tokens" => 4.0e-6
    }

    new = fn ->
      HalC2.Usage.Aggregator.new(
        time_zone: "Etc/UTC",
        since_day: "2026-08-01",
        until_day: "2026-08-01",
        rates: Pricing.parse(%{"openai/gpt-6-sol" => model})
      )
    end

    # A plugin's hour, whose cost the bucket and the account agree on.
    hour = fn requests, input ->
      record = %{
        "at" => "2026-08-01T10:00:00Z",
        "account" => "a@x",
        "model" => "gpt-6-sol",
        "requests" => requests,
        "inputTokens" => input
      }

      {source, acc} =
        HalC2.Usage.aggregate_plugin({"proxy", %{"records" => [record]}}, new.(), "h")

      assert [%{"costUsd" => cost}] = source["accounts"]
      assert [%{"costUsd" => ^cost}] = HalC2.Usage.Aggregator.finish(acc)
      cost
    end

    assert_in_delta hour.(10, 1_000_000), 1_000_000 * 2.0e-6, 1.0e-9
    assert_in_delta hour.(2, 1_000_000), 1_000_000 * 4.0e-6, 1.0e-9
    assert_in_delta hour.(1, 300_000), 300_000 * 4.0e-6, 1.0e-9
    # The average is not rounded: just above the size is above it.
    assert_in_delta hour.(2, 544_000), 544_000 * 2.0e-6, 1.0e-9
    assert_in_delta hour.(2, 544_001), 544_001 * 4.0e-6, 1.0e-9

    # Grok reports a turn's requests as one sum.
    turn = {1_785_578_400_000, "gpt-6-sol", "s", {1_000_000, 0, 0, 0, 0}, nil, nil, nil, 0}
    {true, acc} = HalC2.Usage.Aggregator.add(new.(), "grok", turn)
    assert [%{"costUsd" => cost}] = HalC2.Usage.Aggregator.finish(acc)
    assert_in_delta cost, 1_000_000 * 2.0e-6, 1.0e-9
  end

  test "resellers that disagree on a context size leave the bare name without a price" do
    entry = fn above ->
      Map.merge(
        @opus,
        Map.new(above, fn {k, v} -> {"input_cost_per_token_above_#{k}k_tokens", v} end)
      )
    end

    priced? = fn a, b ->
      table = Pricing.parse(%{"azure/m" => entry.(a), "openrouter/m" => entry.(b)})
      table["m"] && table["m"].above != []
    end

    # One that leaves the sizes out takes them from the other.
    assert priced?.([{200, 1.0e-5}], [])
    assert priced?.([{200, 1.0e-5}], [{200, 1.0e-5}])
    refute priced?.([{200, 1.0e-5}], [{200, 2.0e-5}])
    refute priced?.([{200, 1.0e-5}], [{272, 1.0e-5}])
    refute priced?.([{200, 1.0e-5}], [{200, 1.0e-5}, {400, 2.0e-5}])
  end

  # Upstream #33721: the table lists Mythos 5.2 only by its Bedrock ids.
  test "a Claude model listed only on Bedrock costs its base id's rate" do
    regional = Map.put(@opus, "input_cost_per_token", 5.5e-6)

    table =
      Pricing.parse(%{
        "anthropic.claude-mythos-5-2" => @opus,
        "us.anthropic.claude-mythos-5-2" => regional,
        "bedrock/us-gov-west-1/anthropic.claude-mythos-5-2" => regional
      })

    price = &Pricing.price(table, %{}, &1, {1_000_000, 0, 0, 0, 0}, nil, nil)
    assert {cost, "modelPriced", _, _} = price.("claude-mythos-5-2")
    assert_in_delta cost, 5.0, 1.0e-9
    # Regional ids alone, which cost more, give the bare name no price.
    only = Pricing.parse(%{"us.anthropic.claude-mythos-5-2" => regional})
    refute Map.has_key?(only, "claude-mythos-5-2")

    # Nor does a region's folder give one to the base id.
    gov = Pricing.parse(%{"bedrock/us-gov-west-1/anthropic.claude-mythos-5-2" => regional})
    assert Map.keys(gov) == ["bedrock/us-gov-west-1/anthropic.claude-mythos-5-2"]
  end

  test "a model the table does not list asks for a new table once, and only a real one", ctx do
    asked = :counters.new(1, [])
    test = self()

    HalC2.Test.Env.put_app(:usage_rates_fetch, fn ->
      :counters.add(asked, 1, 1)
      send(test, {:asked, self()})
      receive do: ({:answer, answer} -> answer)
    end)

    scan = fn answers ->
      before = :counters.get(asked, 1)
      task = Task.async(&summary/0)

      for answer <- answers do
        assert_receive {:asked, from}
        send(from, {:answer, answer})
      end

      usage = Task.await(task)
      assert :counters.get(asked, 1) - before == length(answers)
      Map.new(usage["buckets"], &{&1["model"], &1})
    end

    # The minute between fetches, and after a failed one, has passed.
    later = fn ->
      :sys.replace_state(HalC2.Usage, fn state ->
        aged = &(&1 && &1 - 61_000)

        rates =
          state.rates |> Map.update!(:fetched_at_ms, aged) |> Map.update!(:failed_at_ms, aged)

        %{state | rates: rates}
      end)
    end

    price = %{"input_cost_per_token" => 0.001, "output_cost_per_token" => 0.01}
    known = %{"anthropic/claude-fable-5" => price}
    path = Path.join(ctx.claude, "a.jsonl")
    # A reply that says its cost, a bare family name and a priced model need no table.
    File.write!(path, claude_line(1, 1) <> claude_line(2, 1, model: "opus"))
    start(ctx.home, ctx.settings)
    scan.([{:ok, known}])
    later.()
    scan.([])

    File.write!(path, claude_line(3, 100, model: "claude-new"), [:append])
    # A failed fetch is no check: it is tried again, after its minute.
    assert scan.([:error])["claude-new"]["costSource"] == "unpriced"
    scan.([])
    later.()
    buckets = scan.([{:ok, known}])
    assert buckets["claude-new"]["unpricedTokens"] == 110
    assert buckets["claude-fable-5"]["unpricedTokens"] == 0
    # The new table does not list it either: no more until the daily refresh.
    later.()
    scan.([])

    # Another model is checked for itself, and the same scan prices it.
    File.write!(path, claude_line(4, 100, model: "claude-newer"), [:append])
    newer = Map.put(known, "anthropic/claude-newer", price)

    assert %{"costSource" => "modelPriced", "costUsd" => cost} =
             scan.([{:ok, newer}])["claude-newer"]

    assert_in_delta cost, 10 * 0.001 + 100 * 0.01, 1.0e-9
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

      assert %{"gpt-x" => %{standard: {1.0, 2.0, 1.0, 1.0, 1.0}}} = table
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
    assert %{standard: {1.0, 2.0, _, _, _}, fast: {3.0, 6.0, _, _, _}} = table["m"]
    assert {5.0, 10.0, _, _, _} = table["m"].ultrafast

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

    assert [{_, "grok", "grok-1", _, nil, _, nil, 0}] = Transcripts.grok(line)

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

  test "a bucket's cost is split by speed and token type, and a total alone is not", ctx do
    rates = Path.join(ctx.tmp_dir, "rates.json")

    entry = %{
      "input_cost_per_token" => 0.001,
      "output_cost_per_token" => 0.01,
      "cache_read_input_token_cost" => 0.0001,
      "provider_specific_entry" => %{"fast" => 2}
    }

    File.write!(rates, JSON.encode!(%{"anthropic/claude-fable-5" => entry}))
    Env.put_app(:usage_rates_url, rates)

    File.write!(
      Path.join(ctx.claude, "a.jsonl"),
      claude_line(1, 100, cached: 1000) <>
        claude_line(2, 200, usage: %{"speed" => "fast"}) <>
        claude_line(3, 100, cost: 0.5) <>
        claude_line(4, 100, model: "claude-unknown")
    )

    start(ctx.home, ctx.settings)
    [fable, unknown] = summary()["buckets"]

    # Nothing was written to the cache, and nothing fast was read from it.
    assert %{"standard" => standard, "fast" => fast, "unsplitUsd" => 0.5} = fable["costParts"]
    assert map_size(fable["costParts"]) == 3
    assert Enum.sort(Map.keys(standard)) == ~w(cachedInputUsd outputUsd uncachedInputUsd)
    assert_in_delta standard["uncachedInputUsd"], 0.01, 1.0e-9
    assert_in_delta standard["cachedInputUsd"], 0.1, 1.0e-9
    assert_in_delta standard["outputUsd"], 1.0, 1.0e-9
    assert Enum.sort(Map.keys(fast)) == ~w(outputUsd uncachedInputUsd)
    assert_in_delta fast["uncachedInputUsd"], 0.02, 1.0e-9
    assert_in_delta fast["outputUsd"], 4.0, 1.0e-9
    assert_in_delta fable["costUsd"], 0.01 + 0.1 + 1.0 + 0.02 + 4.0 + 0.5, 1.0e-9

    # No cost, no parts.
    refute is_map_key(unknown, "costParts")

    # Saved totals keep their parts; those an older MC saved have only the sum.
    assert [%{"costParts" => saved}, _] =
             summary(Map.put(@window, "provisional", true))["buckets"]

    assert saved == fable["costParts"]

    path = HalC2.Usage.Saved.path()

    {_, older} =
      path
      |> File.read!()
      |> JSON.decode!()
      |> pop_in(["entries", Access.all(), "buckets", Access.all(), "costParts"])

    File.write!(path, JSON.encode!(older))

    assert [held, unpriced] = summary(Map.put(@window, "provisional", true))["buckets"]
    assert held["costParts"] == %{"unsplitUsd" => held["costUsd"]}
    refute is_map_key(unpriced, "costParts")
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

  defp identified(second, usage, id),
    do: put_in(codex_record(second, usage), ["payload", "response_id"], id)

  # Upstream #35497's own sequence.
  test "Codex requests with a response id count from their records, not the totals", ctx do
    turn = %{"type" => "turn_context", "payload" => %{"model" => "gpt-5.6-sol"}}

    count = fn second, {input, output}, {total, out} ->
      codex_count(second, {input, 0, output}, {total, 0, out})
    end

    record = fn second, {input, output}, id -> identified(second, {input, 0, output}, id) end

    events = [
      count.(0, {100, 20}, {1000, 200}),
      record.(1, {80, 10}, "response-1"),
      # The resumed process's totals went back, and leave out what compacting used.
      count.(2, {80, 10}, {580, 110}),
      count.(2, {80, 10}, {580, 110}),
      record.(3, {90, 15}, "compaction"),
      turn,
      count.(4, {0, 0}, {580, 110}),
      record.(5, {30, 5}, "response-2"),
      count.(6, {30, 5}, {610, 115}),
      turn,
      # A turn of an older Codex, without records.
      count.(7, {20, 2}, {630, 117}),
      record.(8, {40, 4}, "interrupted"),
      turn,
      count.(9, {10, 1}, {680, 122}),
      record.(10, {15, 3}, ""),
      turn,
      record.(11, {25, 5}, "upgraded"),
      count.(12, {25, 5}, {720, 130}),
      record.(13, {10, 1}, ""),
      count.(14, {10, 1}, {730, 131}),
      count.(14, {10, 1}, {730, 131})
    ]

    assert codex_requests(ctx, events) == [20, 10, 15, 5, 2, 4, 1, 3, 5, 1]
  end

  test "a Codex response written again moves the total by what it adds alone", ctx do
    turn = %{"type" => "turn_context", "payload" => %{"model" => "gpt-5.6-sol"}}
    # Cut off before a total was written; the next request is as large.
    next = [turn, codex_count(3, {0, 0, 10}, {0, 0, 20})]
    record = &identified(&1, {0, 0, &2}, "r1")

    assert codex_requests(ctx, [record.(1, 10), record.(2, 10) | next]) == [10, 10, 10]
    # A copy with less of it, and one with the rest.
    assert codex_requests(ctx, [record.(1, 4), record.(2, 10) | next]) == [4, 10, 10]
    assert codex_requests(ctx, [record.(1, 10), record.(2, 4) | next]) == [10, 4, 10]
  end

  test "a Codex response counts once in every rollout that holds it", ctx do
    first = [identified(0, {100, 0, 10}, "r1"), identified(1, {100, 0, 20}, "r2")]
    # Resumed into a rollout of its own, written again at another time.
    resumed = [identified(7, {100, 0, 20}, "r2"), identified(8, {100, 0, 40}, "r3")]
    File.write!(Path.join(ctx.codex, "rollout-a.jsonl"), codex_rollout(first))
    File.write!(Path.join(ctx.codex, "rollout-b.jsonl"), codex_rollout(resumed))
    start(ctx.home, ctx.settings)
    assert output_tokens(summary()) == 70
  end

  # Upstream #35497: compressed or moved, a rollout is the one it was, and what an older
  # release saved of it counted by the totals.
  test "an archived Codex rollout replaces what was saved of it", ctx do
    path = Path.join(ctx.codex, "rollout-a.jsonl")
    text = codex_rollout([identified(0, {100, 0, 10}, "r1"), identified(1, {100, 0, 20}, "r2")])
    sessions = ctx.codex |> Path.split() |> Enum.drop(-3) |> Path.join()
    archived = Path.join(Path.dirname(sessions), "archived_sessions")
    File.mkdir_p!(archived)

    for {move, to} <- [
          {&File.write!(&1, IO.iodata_to_binary(:zstd.compress(text))), path <> ".zst"},
          {&File.write!(&1, text), Path.join(archived, "rollout-a.jsonl")}
        ] do
      # The bad line leaves a warning with it.
      File.write!(path, text <> ~s({"type":"token_count"\n))

      if Process.whereis(HalC2.Settings),
        do: start_supervised!(HalC2.Usage),
        else: start(ctx.home, ctx.settings)

      assert output_tokens(summary()) == 30
      assert codex_source(summary())["status"] == "partial"

      # By the totals it counted one more, under no id.
      save_as_v5(fn {ts, model, session, {input, 0, 0, output, 0}, nil, _key, speed} ->
        {ts, model, session, {input, 0, 0, output + 1, 0}, nil, nil, speed}
      end)

      File.rm!(path)
      move.(to)
      start_supervised!(HalC2.Usage)
      usage = summary()
      assert output_tokens(usage) == 30
      assert %{"status" => "ok", "malformedRecords" => 0} = codex_source(usage)

      :ok = stop_supervised(HalC2.Usage)
      File.rm!(to)
      File.rm!(HalC2.Usage.cache_path())
    end
  end

  defp codex_source(summary),
    do: Enum.find(summary["sources"], &(&1["fingerprint"]["provider"] == "codex"))

  # Upstream #36367: Codex writes an old total again after newer requests.
  test "a Codex total from before the last request counts nothing when written again", ctx do
    alone = fn second, last ->
      {_, event} =
        pop_in(codex_count(second, last, last), ["payload", "info", "total_token_usage"])

      event
    end

    first = codex_count(0, {100, 0, 20}, {100, 0, 20})
    second = codex_count(5, {20, 0, 4}, {120, 0, 24})
    third = codex_count(10, {30, 0, 6}, {150, 0, 30})
    next = codex_count(11, {10, 0, 2}, {160, 0, 32})

    # Requests that came without a total count into it.
    totalless = [first, alone.(5, {20, 0, 4}), alone.(10, {30, 0, 6})]
    assert codex_requests(ctx, totalless ++ [second]) == [20, 4, 6]
    assert codex_requests(ctx, totalless ++ [second, next]) == [20, 4, 6, 2]

    assert codex_requests(ctx, [first, second, third, second, third, first, next]) == [
             20,
             4,
             6,
             2
           ]

    # The same total with another time is no request either.
    assert codex_requests(ctx, [first, second, third, codex_count(6, {20, 0, 4}, {120, 0, 24})]) ==
             [20, 4, 6]

    # The first total counts its own request, not the ones it was added to.
    assert codex_requests(ctx, [alone.(0, {100, 0, 20}), codex_count(10, {20, 0, 4}, {60, 0, 12})]) ==
             [20, 4]
  end

  # The first total says what came before it, not that all of it is new.
  test "a Codex total inherited by a session is not counted after its first record", ctx do
    turn = %{"type" => "turn_context", "payload" => %{"model" => "gpt-5.6-sol"}}
    events = [identified(0, {50, 0, 5}, "r1"), turn, codex_count(1, {20, 0, 2}, {9070, 0, 907})]
    assert codex_requests(ctx, events) == [5, 2]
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
    # The MC's own `CODEX_HOME` is no home of an instance's (`HalC2.Codex.Home.env/1`),
    # but the default account's, whose history counts beside theirs.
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

    # `codex-work`'s own home, `codex-other`'s `~/.codex` and the default account's.
    assert output_tokens(summary()) == 444 + 7 + 50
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

  @provisional Map.put(@window, "provisional", true)

  defp day_line(id, day, output, opts \\ []),
    do: claude_line(id, output, [at: "2026-#{day}T10:00:00Z"] ++ opts)

  defp by_model(summary),
    do: Map.new(summary["buckets"], &{&1["model"], &1["totals"]["outputTokens"]})

  # `summary` as the scan gave it, without the marks of a saved one.
  defp unmarked(summary),
    do: %{summary | "sources" => Enum.map(summary["sources"], &Map.delete(&1, "refreshing"))}

  test "a provisional request gets the last totals at once, marked, and without a scan", ctx do
    path = Path.join(ctx.claude, "a.jsonl")
    File.write!(path, day_line(1, "07-31", 5) <> day_line(2, "08-01", 7))
    start(ctx.home, ctx.settings)

    # Nothing saved yet: the exact answer, unmarked.
    exact = summary(@provisional)
    assert output_tokens(exact) == 12
    refute Enum.any?(exact["sources"], & &1["refreshing"])

    File.write!(path, day_line(3, "08-02", 100), [:append])
    # The saved totals need no scan, so they come while the server answers nobody, and
    # after a restart.
    restart_usage()
    :sys.suspend(HalC2.Usage)
    saved = summary(@provisional)
    assert unmarked(saved) == exact

    marks = Map.new(saved["sources"], &{&1["fingerprint"]["provider"], &1["refreshing"]})
    # Grok's folder is not there, so there is nothing to read again.
    assert marks == %{"claude" => true, "codex" => true, "grok" => nil}

    # A shorter period is part of the one scanned.
    day = %{@provisional | "sinceDay" => "2026-08-01", "untilDay" => "2026-08-01"}
    assert output_tokens(summary(day)) == 7
    assert %{"sinceDay" => "2026-08-01", "untilDay" => "2026-08-01"} = summary(day)

    :sys.resume(HalC2.Usage)
    assert output_tokens(summary()) == 112
    assert output_tokens(summary(@provisional)) == 112

    # Reading further back than any scan did takes a scan.
    longer = %{@provisional | "sinceDay" => "2026-07-01"}
    refute Enum.any?(summary(longer)["sources"], & &1["refreshing"])
    assert Enum.any?(summary(longer)["sources"], & &1["refreshing"])
  end

  test "scans of overlapping periods keep the days of both", ctx do
    path = Path.join(ctx.claude, "a.jsonl")
    lines = for {day, n} <- [{"07-29", 1}, {"07-31", 2}, {"08-02", 4}], do: day_line(n, day, n)
    File.write!(path, lines)
    start(ctx.home, ctx.settings)

    summary(%{@window | "sinceDay" => "2026-07-29", "untilDay" => "2026-07-31"})
    File.write!(path, day_line(8, "07-31", 8), [:append])
    summary(%{@window | "sinceDay" => "2026-07-31"})

    both = %{@provisional | "sinceDay" => "2026-07-29"}
    saved = summary(both)
    assert Enum.any?(saved["sources"], & &1["refreshing"])

    assert for(b <- saved["buckets"], do: {b["day"], b["totals"]["outputTokens"]}) ==
             [{"2026-07-29", 1}, {"2026-07-31", 10}, {"2026-08-02", 4}]

    # Periods with a gap between them do not join: the later one alone is kept.
    summary(%{@window | "sinceDay" => "2026-06-01", "untilDay" => "2026-06-02"})
    summary(@window)
    gap = %{@provisional | "sinceDay" => "2026-06-01"}
    refute Enum.any?(summary(gap)["sources"], & &1["refreshing"])
  end

  test "totals saved under other settings, or damaged, are not shown", ctx do
    File.write!(Path.join(ctx.claude, "a.jsonl"), day_line(1, "08-01", 5))
    start(ctx.home, ctx.settings)
    saved? = fn input -> Enum.any?(summary(input)["sources"], & &1["refreshing"]) end
    summary()
    assert saved?.(@provisional)

    refute saved?.(%{@provisional | "timeZone" => "America/New_York"})

    only = %{"include" => [%{"model" => "claude-fable-5"}]}
    refute saved?.(Map.put(@provisional, "modelFilter", only))
    assert saved?.(Map.put(@provisional, "modelFilter", only))

    settings = HalC2.Settings.settings()

    for patch <- [
          %{"usageModelAliases" => %{"claude-fable-5" => "orbit-1"}},
          %{
            "usagePriceOverrides" => %{
              "claude-fable-5" => %{
                "inputCostPerMillionTokens" => 1,
                "outputCostPerMillionTokens" => 1
              }
            }
          }
        ] do
      {:ok, other} = HalC2.Usage.summary(@provisional, Map.merge(settings, patch))
      refute Enum.any?(other["sources"], & &1["refreshing"])
    end

    for text <- ["{", ~s({"version":1,"entries":[{"key":1},7]}), ~s({"version":99})] do
      summary()
      assert saved?.(@provisional)
      File.write!(HalC2.Usage.Saved.path(), text)
      refute saved?.(@provisional)
    end
  end

  test "saved hours are placed in the hours of the window asked for", ctx do
    File.write!(
      Path.join(ctx.claude, "a.jsonl"),
      claude_line(1, 1, at: "2026-08-01T09:35:00Z") <>
        claude_line(2, 2, at: "2026-08-01T10:35:00Z") <>
        claude_line(3, 4, at: "2026-08-01T11:35:00Z")
    )

    start(ctx.home, ctx.settings)

    hourly =
      Map.merge(@window, %{
        "resolution" => "hour",
        "sinceTime" => "2026-08-01T09:30:00.000Z",
        "untilTime" => "2026-08-01T21:30:00.000Z"
      })

    summary(hourly)

    # Two minutes on, the hour that began before the window is left out.
    later =
      Map.merge(hourly, %{
        "provisional" => true,
        "sinceTime" => "2026-08-01T09:32:00.000Z",
        "untilTime" => "2026-08-01T21:32:00.000Z"
      })

    saved = summary(later)
    assert Enum.any?(saved["sources"], & &1["refreshing"])

    assert for(b <- saved["buckets"], do: {b["hourStart"], b["totals"]["outputTokens"]}) ==
             [{"2026-08-01T09:32:00.000Z", 2}, {"2026-08-01T10:32:00.000Z", 4}]

    # The day's totals are saved apart from the hours'.
    refute Enum.any?(summary(@provisional)["sources"], & &1["refreshing"])
  end

  test "a filter counts only the models it keeps, a session's others left out", ctx do
    File.write!(
      Path.join(ctx.claude, "a.jsonl"),
      claude_line(1, 1, model: "orbit-1", session: "mixed") <>
        claude_line(2, 2, model: "drift-9", session: "mixed") <>
        claude_line(3, 4, model: "drift-9", session: "other")
    )

    File.write!(
      Path.join(ctx.codex, "rollout-a.jsonl"),
      codex_lines("c", [8]) |> String.replace("gpt-5.6-sol", "orbit-1")
    )

    exclude = %{"exclude" => [%{"model" => "drift-9"}]}
    start(ctx.home, Map.put(ctx.settings, "usageModelFilter", exclude))

    summary = summary()
    assert by_provider(summary) == %{"claude" => 1, "codex" => 8}
    assert summary["modelFilter"] == exclude

    # Only the session that ran a counted model is one.
    claude = Enum.find(summary["sources"], &(&1["fingerprint"]["provider"] == "claude"))
    assert claude["distinctSessions"] == 1

    # The request's filter takes the place of the one in settings.
    asked = fn filter -> summary(Map.put(@window, "modelFilter", filter)) end
    include = %{"include" => [%{"model" => " orbit-1 ", "provider" => "claude"}]}
    assert by_provider(asked.(include)) == %{"claude" => 1}
    assert by_provider(asked.(%{})) == %{"claude" => 7, "codex" => 8}
    refute Map.has_key?(asked.(%{}), "modelFilter")
    assert by_provider(asked.(%{"include" => []})) == %{}

    for bad <- ["orbit-1", %{"include" => "orbit-1"}, %{"exclude" => [%{"model" => " "}]}] do
      assert {:error, %{"_tag" => "UsageReadError", "reason" => "invalidWindow"}} =
               HalC2.Usage.summary(Map.put(@window, "modelFilter", bad))

      # One in settings that cannot be read limits nothing.
      settings = Map.put(HalC2.Settings.settings(), "usageModelFilter", bad)
      {:ok, all} = HalC2.Usage.summary(@window, settings)
      assert by_provider(all) == %{"claude" => 7, "codex" => 8}
    end
  end

  defp by_provider(summary) do
    Enum.reduce(summary["buckets"], %{}, fn bucket, sums ->
      output = bucket["totals"]["outputTokens"]
      Map.update(sums, bucket["provider"], output, &(&1 + output))
    end)
  end

  test "a mapped model counts as the other one, at its price", ctx do
    price = %{"input_cost_per_token" => 0, "output_cost_per_token" => 0.01}
    test = self()

    Env.put_app(:usage_rates_fetch, fn ->
      send(test, :fetched)
      {:ok, %{"anthropic/orbit-1" => price}}
    end)

    File.write!(
      Path.join(ctx.claude, "a.jsonl"),
      # A cost reported for the preview is not one at the other model's price.
      claude_line(1, 1, model: "orbit-1") <>
        claude_line(2, 2, model: "orbit-preview", cost: 50) <>
        claude_line(3, 4, model: "orbit-older") <>
        claude_line(4, 8, model: "loop-a")
    )

    aliases = %{
      "orbit-older" => "orbit-preview",
      "orbit-preview" => " orbit-1 ",
      "loop-a" => "loop-b",
      "loop-b" => "loop-a"
    }

    start(ctx.home, Map.put(ctx.settings, "usageModelAliases", aliases))
    summary = summary()
    assert by_model(summary) == %{"orbit-1" => 7, "loop-a" => 8}
    orbit = Enum.find(summary["buckets"], &(&1["model"] == "orbit-1"))
    assert_in_delta orbit["costUsd"], 0.07, 1.0e-9

    settings = Map.delete(HalC2.Settings.settings(), "usageModelAliases")
    {:ok, plain} = HalC2.Usage.summary(@window, settings)

    assert by_model(plain) ==
             %{"orbit-1" => 1, "orbit-preview" => 2, "orbit-older" => 4, "loop-a" => 8}

    # A filter names models as the history does.
    preview = %{"include" => [%{"model" => "orbit-preview"}]}
    assert by_model(summary(Map.put(@window, "modelFilter", preview))) == %{"orbit-1" => 2}
  end

  test "a plugin's record is priced by its reseller's rate, and its sessions counted" do
    rate = &%{"input_cost_per_token" => &1, "output_cost_per_token" => &1}

    new = fn opts ->
      HalC2.Usage.Aggregator.new(
        [
          time_zone: "Etc/UTC",
          since_day: "2026-08-01",
          until_day: "2026-08-01",
          rates:
            Pricing.parse(%{
              "deepseek/deepseek-v9" => rate.(0.01),
              "opencode_go/deepseek-v9" => rate.(1)
            })
        ] ++ opts
      )
    end

    record = fn session, rate_model ->
      %{
        "at" => "2026-08-01T10:00:00Z",
        "model" => "deepseek-v9",
        "rateModel" => rate_model,
        "session" => session,
        "outputTokens" => 10
      }
    end

    cost = fn records, opts ->
      {source, acc} =
        HalC2.Usage.aggregate_plugin({"opencode", %{"records" => records}}, new.(opts), "h")

      assert [%{"model" => model, "costUsd" => cost}] = HalC2.Usage.Aggregator.finish(acc)
      {model, Float.round(cost * 1.0, 6), source["distinctSessions"]}
    end

    go = "opencode_go/deepseek-v9"

    assert cost.([record.("a", go), record.("a", go), record.("b", go)], []) ==
             {"deepseek-v9", 30.0, 2}

    assert cost.([record.(nil, nil)], []) == {"deepseek-v9", 0.1, 0}
    # A rate the table does not list falls back to the model's own.
    assert cost.([record.("a", "opencode_go/other")], []) == {"deepseek-v9", 0.1, 1}

    # The user's own price and mapping go by the model's name.
    custom = Pricing.overrides(%{"usagePriceOverrides" => %{"deepseek-v9" => price_of(2)}})
    assert cost.([record.("a", go)], overrides: custom) == {"deepseek-v9", 20.0, 1}
    aliases = %{"deepseek-v9" => "deepseek-v10"}
    custom = Pricing.overrides(%{"usagePriceOverrides" => %{"deepseek-v10" => price_of(3)}})

    assert cost.([record.("a", go)], aliases: aliases, overrides: custom) ==
             {"deepseek-v10", 30.0, 1}
  end

  defp price_of(usd),
    do: %{
      "inputCostPerMillionTokens" => usd * 1.0e6,
      "outputCostPerMillionTokens" => usd * 1.0e6
    }
end
