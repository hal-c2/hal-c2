defmodule HalC2.Steps.Providers.Usage do
  @moduledoc """
  Steps for `features/providers/usage.feature`: `server.getUsageSummary` and
  `server.refreshUsageRates` over transcripts written into the scenario's home.

  The Background gives each provider one turn five minutes ago (`@history`), with
  Claude and Codex homes from `providers.*.homePath` and Grok's from the `grok`
  instance's `GROK_HOME`; the price table is a file (`:usage_rates_url`), never
  the network.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  # The Windows PC's own id, as its registry keeps it (`reg query ... /v MachineGuid`).
  @machine_guid "4C4C4544-0042-3510-8056-B2C04F4B4E31"

  # Per-token USD, as LiteLLM's table lists them.
  @rates %{
    "anthropic/claude-fable-5" => %{
      "input_cost_per_token" => 3.0e-6,
      "output_cost_per_token" => 1.5e-5,
      "cache_read_input_token_cost" => 3.0e-7
    },
    "anthropic/claude-sonnet" => %{
      "input_cost_per_token" => 1.0e-6,
      "output_cost_per_token" => 2.0e-6
    },
    "openai/gpt-5.6-sol" => %{"input_cost_per_token" => 1.0e-6, "output_cost_per_token" => 8.0e-6},
    "xai/grok-4" => %{"input_cost_per_token" => 2.0e-6, "output_cost_per_token" => 1.0e-5}
  }

  # --- background -------------------------------------------------------------------------------

  step "a connected environment with Codex, Claude and Grok history", context do
    home = context.mc.home

    dirs = %{
      claude: Path.join(home, "claude"),
      codex: Path.join(home, "codex"),
      grok: Path.join(home, "grok")
    }

    World.merge_settings(%{
      "providers" => %{
        "claudeAgent" => %{"homePath" => dirs.claude},
        "codex" => %{"homePath" => dirs.codex}
      },
      "providerInstances" => %{
        "grok" => %{
          "driver" => "grok",
          "environment" => [%{"name" => "GROK_HOME", "value" => dirs.grok}]
        }
      }
    })

    rates = Path.join(home, "rates.json")
    File.write!(rates, JSON.encode!(@rates))
    rates_url(rates)

    at = now() - 5 * 60_000

    claude(dirs.claude, "main", [
      claude_line("fable-1", at, input: 1000, cached: 4000, output: 500)
    ])

    codex(dirs.codex, "main", "gpt-5.6-sol", [
      codex_count(at, input: 2000, cached: 1000, output: 300)
    ])

    grok(dirs.grok, "main", [grok_completed("p1", at, "grok-4", input: 800, output: 200)])
    Mc.ensure(HalC2.Usage)
    Map.put(context, :usage_dirs, dirs)
  end

  # --- windows ----------------------------------------------------------------------------------

  step "the user opens Usage for the last seven days", context do
    summary(context)
  end

  step "tokens, cache savings and estimated cost are shown per day, provider and model",
       context do
    today = day(now() - 5 * 60_000)
    usage = context.usage

    assert %{"day" => ^today, "totals" => %{"outputTokens" => 500, "cachedInputTokens" => 4000}} =
             claude = bucket(usage, "claude", "claude-fable-5")

    assert_in_delta claude["costUsd"], 1000 * 3.0e-6 + 4000 * 3.0e-7 + 500 * 1.5e-5, 1.0e-9
    assert_in_delta claude["cacheSavingsUsd"], 4000 * (3.0e-6 - 3.0e-7), 1.0e-9

    assert %{"day" => ^today, "totals" => %{"uncachedInputTokens" => 1000, "outputTokens" => 300}} =
             codex = bucket(usage, "codex", "gpt-5.6-sol")

    assert_in_delta codex["costUsd"], 1000 * 1.0e-6 + 1000 * 1.0e-6 + 300 * 8.0e-6, 1.0e-9

    assert %{"day" => ^today, "totals" => %{"outputTokens" => 200}} =
             bucket(usage, "grok", "grok-4")

    context
  end

  step "the user asks for hourly usage over the last twelve hours", context do
    until = now()
    since = until - 12 * 3_600_000

    input = %{
      "sinceDay" => day(since),
      "untilDay" => day(until),
      "timeZone" => "UTC",
      "resolution" => "hour",
      "sinceTime" => iso(since),
      "untilTime" => iso(until)
    }

    context |> summary(input) |> Map.put(:hourly_since, since)
  end

  step "usage is shown per hour", context do
    buckets = context.usage["buckets"]
    assert length(buckets) == 3

    for bucket <- buckets do
      {:ok, start, _} = DateTime.from_iso8601(bucket["hourStart"])
      offset = DateTime.to_unix(start, :millisecond) - context.hourly_since
      assert rem(offset, 3_600_000) == 0 and offset in 0..(11 * 3_600_000)
    end

    context
  end

  step ~r/^the user asks for usage (?<window>.+)$/, %{args: [window]} = context do
    today = day(now())

    input =
      case window do
        "from 2026-09-10 until 2026-09-01" ->
          %{"sinceDay" => "2026-09-10", "untilDay" => "2026-09-01", "timeZone" => "UTC"}

        ~s(from "yesterday") ->
          %{"sinceDay" => "yesterday", "untilDay" => today, "timeZone" => "UTC"}

        "per hour over two days" ->
          %{
            "sinceDay" => day(now() - 2 * 86_400_000),
            "untilDay" => today,
            "timeZone" => "UTC",
            "resolution" => "hour",
            "sinceTime" => iso(now() - 2 * 86_400_000),
            "untilTime" => iso(now())
          }

        "per hour without start and end instants" ->
          %{"sinceDay" => today, "untilDay" => today, "timeZone" => "UTC", "resolution" => "hour"}

        "without a time zone" ->
          %{"sinceDay" => today, "untilDay" => today}
      end

    {reply, context} = World.call(context, "server.getUsageSummary", input)
    Map.put(context, :reply, reply)
  end

  # --- what is counted --------------------------------------------------------------------------

  step "the user opens Usage", context do
    summary(context)
  end

  step "the user opens Usage again", context do
    summary(context)
  end

  step "the user ran Claude Code directly in a terminal yesterday", context do
    at = noon(1)

    claude(context.usage_dirs.claude, "terminal", [
      claude_line("terminal-1", at, output: 777, session: "terminal")
    ])

    Map.put(context, :terminal_day, day(at))
  end

  step "yesterday's Claude usage includes that session", context do
    buckets =
      for b <- context.usage["buckets"],
          b["provider"] == "claude",
          b["day"] == context.terminal_day,
          do: b

    assert Enum.sum(for b <- buckets, do: b["totals"]["outputTokens"]) >= 777
    assert Enum.sum(for b <- buckets, do: b["sessions"]) >= 1
    context
  end

  step "a Grok session whose last turn never completed", context do
    at = now() - 60_000

    grok(context.usage_dirs.grok, "unfinished", [
      grok_completed("p1", at, "grok-4", input: 10, output: 20),
      # The next turn's usage so far, without its turn_completed update.
      %{
        "params" => %{
          "sessionId" => "unfinished",
          "update" => %{
            "sessionUpdate" => "agent_message_chunk",
            "prompt_id" => "p2",
            "usage" => %{"inputTokens" => 9000, "outputTokens" => 9000}
          },
          "_meta" => %{"agentTimestampMs" => at}
        }
      }
    ])

    context
  end

  step "that turn is missing from the totals", context do
    # The Background's turn and the unfinished session's completed one, which
    # land in different days' buckets when the run crosses midnight.
    output =
      context.usage |> buckets("grok", "grok-4", nil) |> Enum.map(& &1["totals"]["outputTokens"])

    assert Enum.sum(output) == 200 + 20
    context
  end

  step "a Grok turn that reported its own cost", context do
    at = now() - 60_000
    turn = grok_completed("p1", at, "grok-code", input: 100, output: 100)

    turn =
      put_in(
        turn,
        ["params", "update", "usage", "modelUsage", "grok-code", "costUsdTicks"],
        12_345_000_000
      )

    grok(context.usage_dirs.grok, "reported", [turn])
    context
  end

  step "that turn's cost is the provider's reported cost", context do
    assert %{"costSource" => "providerReported", "costUsd" => cost} =
             bucket(context.usage, "grok", "grok-code")

    assert_in_delta cost, 1.2345, 1.0e-9
    context
  end

  step "a turn on a model missing from the price table", context do
    claude(context.usage_dirs.claude, "mystery", [
      claude_line("mystery-1", now() - 60_000, model: "claude-mystery-9", output: 10)
    ])

    context
  end

  step "that model's cost is marked unpriced", context do
    assert %{"costSource" => "unpriced", "costUsd" => 0, "unpricedRecords" => 1} =
             bucket(context.usage, "claude", context[:unpriced_model] || "claude-mystery-9")

    assert bucket(context.usage, "claude", "claude-fable-5")["costSource"] == "modelPriced"
    context
  end

  # --- the price table --------------------------------------------------------------------------

  step "the MC fetched the price table before", context do
    snapshot(context, @rates, 2 * 86_400_000)
  end

  step "the price table cannot be fetched now", context do
    rates_url(Path.join(context.mc.home, "unreachable-rates.json"))
    context
  end

  step "costs use the saved price table", context do
    assert %{"status" => "cached", "knownModels" => known} = context.usage["pricing"]
    assert known > 0
    assert bucket(context.usage, "claude", "claude-fable-5")["costSource"] == "modelPriced"
    assert bucket(context.usage, "codex", "gpt-5.6-sol")["costSource"] == "modelPriced"
    context
  end

  step "the MC has never fetched the price table and cannot fetch it now", context do
    rates_url(Path.join(context.mc.home, "unreachable-rates.json"))
    refute File.exists?(Path.join(context.mc.home, "usage-model-rates.json"))
    context
  end

  step "every model is marked unpriced", context do
    assert %{"status" => "unavailable", "knownModels" => 0} = context.usage["pricing"]
    buckets = context.usage["buckets"]
    assert length(buckets) == 3
    assert Enum.all?(buckets, &(&1["costSource"] == "unpriced" and &1["costUsd"] == 0))
    context
  end

  step "a new model appeared with no cost", context do
    claude(context.usage_dirs.claude, "new", [
      claude_line("new-1", now() - 60_000, model: "claude-new-1", output: 10)
    ])

    # The MC's copy is from before the model existed; upstream knows it now.
    context = snapshot(context, @rates, 2 * 60_000)

    File.write!(
      Path.join(context.mc.home, "rates.json"),
      JSON.encode!(
        Map.put(@rates, "anthropic/claude-new-1", %{
          "input_cost_per_token" => 1.0e-6,
          "output_cost_per_token" => 1.0e-6
        })
      )
    )

    context = summary(context)
    assert bucket(context.usage, "claude", "claude-new-1")["costSource"] == "unpriced"
    context
  end

  step "the user refreshes Usage", context do
    {reply, context} = World.call(context, "server.refreshUsageRates")
    Map.put(context, :reply, reply)
  end

  step "the price table is fetched again", context do
    assert {:ok, %{"status" => "fresh", "fetchedAt" => at}} = context.reply
    {:ok, at, _} = DateTime.from_iso8601(at)
    assert DateTime.diff(DateTime.utc_now(), at) < 60
    context
  end

  step "the new model is priced when the table knows it", context do
    context = summary(context)

    assert %{"costSource" => "modelPriced", "costUsd" => cost} =
             bucket(context.usage, "claude", "claude-new-1")

    assert_in_delta cost, (10 + 10) * 1.0e-6, 1.0e-12
    context
  end

  # --- custom prices ----------------------------------------------------------------------------

  step "the user saved a custom price for {string} of {int} USD input and {int} USD output per million tokens",
       %{args: [model, input, output]} = context do
    # One turn today, and one yesterday that carried the provider's own cost.
    # Both at noon of their day, and their days remembered: a run in the first
    # minute after midnight would otherwise put both turns in yesterday's bucket.
    claude(context.usage_dirs.claude, "custom", [
      claude_line("custom-1", noon(0), model: model, input: 1000, output: 2000),
      claude_line("custom-2", noon(1), model: model, input: 1000, output: 2000, cost: 0.5)
    ])

    context
    |> save_prices(%{
      model => %{"inputCostPerMillionTokens" => input, "outputCostPerMillionTokens" => output}
    })
    |> Map.merge(%{
      custom_cost: 1000 * input / 1.0e6 + 2000 * output / 1.0e6,
      custom_today: day(noon(0)),
      custom_yesterday: day(noon(1))
    })
  end

  step "{string} is priced with the custom rates", %{args: [model]} = context do
    assert [%{"costSource" => "modelPriced", "costUsd" => cost}] =
             buckets(context.usage, "claude", model, context.custom_today)

    assert_in_delta cost, context.custom_cost, 1.0e-12
    context
  end

  step "a provider-reported cost for {string} is replaced by the custom price",
       %{args: [model]} = context do
    assert [%{"costSource" => "modelPriced", "costUsd" => cost}] =
             buckets(context.usage, "claude", model, context.custom_yesterday)

    assert_in_delta cost, context.custom_cost, 1.0e-12
    context
  end

  step "the user saved a custom price for {string} without cache rates",
       %{args: [model]} = context do
    claude(context.usage_dirs.claude, "cache", [
      claude_line("cache-1", now() - 60_000,
        model: model,
        input: 0,
        cached: 1000,
        created: 1000,
        output: 0
      )
    ])

    save_prices(context, %{
      model => %{"inputCostPerMillionTokens" => 3, "outputCostPerMillionTokens" => 9}
    })
  end

  step "cache reads and writes of {string} are priced at its input rate",
       %{args: [model]} = context do
    assert %{"costSource" => "modelPriced", "costUsd" => cost} =
             bucket(context.usage, "claude", model)

    assert_in_delta cost, 2000 * 3 / 1.0e6, 1.0e-12
    context
  end

  step "the user saved a custom price for {string}", %{args: [model]} = context do
    claude(context.usage_dirs.claude, "sonnet", [
      claude_line("sonnet-1", now() - 60_000, model: model, input: 1000, output: 1000)
    ])

    context =
      context
      |> save_prices(%{
        model => %{"inputCostPerMillionTokens" => 100, "outputCostPerMillionTokens" => 100}
      })
      |> summary()

    assert_in_delta bucket(context.usage, "claude", model)["costUsd"], 0.2, 1.0e-12
    context
  end

  step "the user resets {string} to automatic", %{args: [model]} = context do
    {%{"settings" => settings, "version" => version}, context} =
      World.call!(context, "hal-c2.readSettings")

    settings = update_in(settings, ["usagePriceOverrides"], &Map.delete(&1, model))

    {_, context} =
      World.call!(context, "hal-c2.writeSettings", %{"settings" => settings, "version" => version})

    context
  end

  step "{string} is priced from the price table again", %{args: [model]} = context do
    context = summary(context)

    assert %{"costSource" => "modelPriced", "costUsd" => cost} =
             bucket(context.usage, "claude", model)

    assert_in_delta cost, 1000 * 1.0e-6 + 1000 * 2.0e-6, 1.0e-12
    context
  end

  # --- homes ------------------------------------------------------------------------------------

  step "two Claude accounts with their own homes, one of them disabled", context do
    work = Path.join(context.mc.home, "claude-work")
    personal = Path.join(context.mc.home, "claude-personal")
    claude(work, "work", [claude_line("work-1", now() - 60_000, output: 111, session: "work")])

    claude(personal, "personal", [
      claude_line("personal-1", now() - 60_000, output: 222, session: "personal")
    ])

    World.merge_settings(%{
      "providerInstances" => %{
        "claude-work" => %{
          "driver" => "claudeAgent",
          "enabled" => false,
          "config" => %{"homePath" => work}
        },
        "claude-personal" => %{"driver" => "claudeAgent", "config" => %{"homePath" => personal}}
      }
    })

    Map.put(context, :account_homes, [work, personal])
  end

  step "both accounts' history is counted", context do
    for home <- context.account_homes do
      assert %{"status" => "ok", "scannedFiles" => 1} =
               source(context.usage, "claude", Path.join(home, "projects"))
    end

    assert output(context.usage, "claude") == 500 + 111 + 222
    context
  end

  step "a Codex account whose CODEX_HOME points at {string}", %{args: [dir]} = context do
    home = home_path(context, dir)
    codex(home, "work", "gpt-5.6-sol", [codex_count(now() - 60_000, input: 10, output: 444)])

    World.merge_settings(%{
      "providerInstances" => %{
        "codex-work" => %{
          "driver" => "codex",
          "environment" => [%{"name" => "CODEX_HOME", "value" => home}]
        }
      }
    })

    context
  end

  step "history under {string} is counted", %{args: [dir]} = context do
    sessions = Path.join(home_path(context, dir), "sessions")
    assert %{"status" => "ok", "scannedFiles" => 1} = source(context.usage, "codex", sessions)
    assert output(context.usage, "codex") == 300 + 444
    context
  end

  step "two accounts that read the same history directory", context do
    {shared, context} = shared_history(context)

    World.merge_settings(%{
      "providerInstances" => %{
        "codex-a" => %{"driver" => "codex", "config" => %{"homePath" => shared}},
        "codex-b" => %{"driver" => "codex", "config" => %{"homePath" => shared}}
      }
    })

    context
  end

  step "two environments on the same machine that read the same history directory", context do
    {shared, context} = shared_history(context)
    # The second environment reaches the directory through a link, as another
    # checkout's server configured differently would.
    link = Path.join(context.mc.home, "codex-link")
    File.ln_s!(shared, link)

    World.merge_settings(%{
      "providerInstances" => %{
        "codex-a" => %{"driver" => "codex", "config" => %{"homePath" => shared}}
      }
    })

    Map.put(context, :second_home, link)
  end

  step "the user opens Usage with both environments selected", context do
    first = summary(context).usage

    World.merge_settings(%{
      "providerInstances" => %{"codex-a" => %{"config" => %{"homePath" => context.second_home}}}
    })

    second = summary(context).usage
    key = &source(&1, "codex", Path.join(context.shared_history.dir, "sessions"))["fingerprint"]
    assert key.(first) == key.(second)
    Map.put(context, :usage_summaries, [first, second])
  end

  # --- Windows and WSL --------------------------------------------------------------------------

  # Windows reads the history from a folder of the scenario's home standing in for the
  # PC's disk. WSL reads the same files through its `/mnt/c` mount, here a copy under
  # another path with other inodes, which a fake `wslpath` names as Windows does. Fake
  # `reg` and `reg.exe` give both the PC's `MachineGuid`.
  step "Windows and a WSL environment both read transcripts from the same underlying provider directory",
       context do
    {shared, context} = shared_history(context)
    mount = Path.join(context.mc.home, "wsl-mnt-c")
    File.cp_r!(shared, mount)
    windows = shared |> Path.join("sessions") |> real_path() |> String.replace("/", "\\")
    seen = mount |> Path.join("sessions") |> real_path()

    bin = Mc.tmp_dir(context.mc, "windows-bin")

    fake_tool(bin, "wslpath", """
    [ "$1" = -w ] && [ "$2" = '#{seen}' ] || exit 1
    printf '%s\\n' '#{windows}'
    """)

    guid = "printf '\\r\\n    MachineGuid    REG_SZ    #{@machine_guid}\\r\\n'"
    fake_tool(bin, "reg", guid)
    fake_tool(bin, "reg.exe", guid)
    World.put_os_env("PATH", bin <> ":" <> System.get_env("PATH", ""))
    :persistent_term.erase({HalC2.Usage, :windows_machine})
    ExUnit.Callbacks.on_exit(fn -> :persistent_term.erase({HalC2.Usage, :windows_machine}) end)

    World.merge_settings(%{
      "providerInstances" => %{
        "codex-a" => %{"driver" => "codex", "config" => %{"homePath" => shared}}
      }
    })

    Map.put(context, :wsl_home, mount)
  end

  step "the user views Usage across environments", context do
    World.put_app_env(:os_type, {:win32, :nt})
    World.put_app_env(:wsl, false)
    World.put_os_env("HAL_C2_HOST_ID", "windows-mc")
    windows = summary(context).usage

    World.put_app_env(:os_type, {:unix, :linux})
    World.put_app_env(:wsl, true)
    World.put_os_env("HAL_C2_HOST_ID", "wsl-mc")

    World.merge_settings(%{
      "providerInstances" => %{"codex-a" => %{"config" => %{"homePath" => context.wsl_home}}}
    })

    wsl = summary(context).usage
    Map.put(context, :usage_summaries, [windows, wsl])
  end

  # Clients merge environments' summaries by source fingerprint: the first environment
  # to list a directory counts it, and the others' copies of it are left out
  # (`fingerprint()` in the desktop's `controllers/usage.rs`).
  step "each shared transcript is counted only once", context do
    %{dir: dir, model: model, output_tokens: tokens} = context.shared_history
    paths = Enum.map([dir, context.wsl_home], &real_path(Path.join(&1, "sessions")))

    shared =
      for usage <- context.usage_summaries do
        [source] =
          for s <- usage["sources"],
              s["fingerprint"]["provider"] == "codex",
              String.replace(s["fingerprint"]["resolvedHomePath"], "\\", "/") in paths,
              do: s

        output =
          Enum.sum(for b <- buckets(usage, "codex", model, nil), do: b["totals"]["outputTokens"])

        assert output == tokens, "each environment reads the whole transcript"
        {source["fingerprint"], output}
      end

    assert [{%{"hostId" => "windows:" <> guid}, _}, _] = shared
    assert guid == String.downcase(@machine_guid)

    {counted, _claimed} =
      Enum.reduce(shared, {0, MapSet.new()}, fn {print, output}, {counted, claimed} ->
        if MapSet.member?(claimed, print),
          do: {counted, claimed},
          else: {counted + output, MapSet.put(claimed, print)}
      end)

    assert counted == tokens
    context
  end

  # --- the scan cache ---------------------------------------------------------------------------

  step "the user opened Usage a minute ago", context do
    summary(context)
  end

  step "one transcript grew since", context do
    [path] = Path.wildcard(Path.join(context.usage_dirs.claude, "projects/*/main.jsonl"))
    context = World.trace_usage_reads(context)

    File.write!(path, JSON.encode!(claude_line("fable-2", now() - 60_000, output: 50)) <> "\n", [
      :append
    ])

    Map.put(context, :grown_transcript, %{path: path, provider: "claude"})
  end

  step "a transcript that was counted last week and has since been deleted by the CLI", context do
    at = noon(6)

    path =
      claude(context.usage_dirs.claude, "old", [
        claude_line("old-1", at, output: 666, session: "old")
      ])

    File.touch!(path, div(at, 1000))
    context = summary(context)
    assert day_output(context.usage, "claude", day(at)) == 666
    File.rm!(path)
    Map.put(context, :deleted_day, day(at))
  end

  step "last week's totals still include it", context do
    refute File.exists?(Path.join(context.usage_dirs.claude, "projects/old/old.jsonl"))
    assert day_output(context.usage, "claude", context.deleted_day) == 666
    context
  end

  step "the transcripts cannot be scanned", context do
    # A history folder the MC may not list.
    dir = Path.join(context.usage_dirs.claude, "projects")
    File.chmod!(dir, 0o000)
    ExUnit.Callbacks.on_exit(fn -> File.chmod(dir, 0o755) end)
    context
  end

  step "a turn recorded only the model family name {string}", %{args: [family]} = context do
    claude(context.usage_dirs.claude, "family", [
      claude_line("family-1", now() - 60_000, model: family, input: 1000, output: 1000)
    ])

    Map.put(context, :family, family)
  end

  step "that model is marked unpriced rather than priced at one generation's rate", context do
    assert %{"costSource" => "unpriced", "costUsd" => 0} =
             bucket(context.usage, "claude", context.family)

    context
  end

  step "a turn on a model recorded with a bracketed context-size suffix such as {string}",
       %{args: [suffix]} = context do
    model = "claude-sonnet" <> suffix

    claude(context.usage_dirs.claude, "wide", [
      claude_line("wide-1", now() - 60_000, model: model, input: 1000, output: 1000)
    ])

    Map.put(context, :wide_model, model)
  end

  step "that model is priced at the rate of its base model", context do
    assert %{"costSource" => "modelPriced", "costUsd" => cost} =
             bucket(context.usage, "claude", context.wide_model)

    assert_in_delta cost, 1000 * 1.0e-6 + 1000 * 2.0e-6, 1.0e-12
    context
  end

  # --- transcripts still being written, rewritten, or outside the window --------------------------

  step "a transcript whose last line has no line ending yet", context do
    path = claude(context.usage_dirs.claude, "partial", [])
    line = JSON.encode!(claude_line("partial-1", now() - 60_000, output: 321, session: "partial"))
    File.write!(path, line)
    Map.merge(context, %{partial: %{path: path, line: line}, expected_output: 500 + 321})
  end

  step "that unfinished line is counted in the totals", context do
    assert output(context.usage, "claude") == context.expected_output
    context
  end

  step "the CLI finishes the line and the user opens Usage again", context do
    File.write!(context.partial.path, "\n", [:append])
    summary(context)
  end

  step "the line is counted once", context do
    assert output(context.usage, "claude") == context.expected_output
    context
  end

  step "the user opened Usage and a transcript was read", context do
    path =
      claude(context.usage_dirs.claude, "rewrite", [
        claude_line("rw-1", now() - 90_000, output: 400, session: "rewrite"),
        claude_line("rw-2", now() - 80_000, output: 100, session: "rewrite")
      ])

    context = summary(context)
    assert output(context.usage, "claude") == 500 + 400 + 100
    Map.put(context, :rewritten, path)
  end

  step ~r/^the transcript was then (?<change>.+)$/, %{args: [change]} = context do
    lines =
      case change do
        # The same first line, the last bytes before the old end of file changed.
        "rewritten with different text but the same start" ->
          [
            claude_line("rw-1", now() - 90_000, output: 400, session: "rewrite"),
            claude_line("rw-3", now() - 70_000, output: 150, session: "rewrite"),
            claude_line("rw-4", now() - 60_000, output: 7, session: "rewrite")
          ]

        "replaced by a shorter file" ->
          [claude_line("rw-5", now() - 50_000, output: 300, session: "rewrite")]
      end

    File.write!(context.rewritten, Enum.map_join(lines, &(JSON.encode!(&1) <> "\n")))
    context = World.trace_usage_reads(context)

    Map.put(
      context,
      :expected_output,
      500 + Enum.sum(for l <- lines, do: l["message"]["usage"]["output_tokens"])
    )
  end

  step "the whole transcript is read again", context do
    path = context[:rewritten]
    # A rewrite that grew is offered to `Transcripts.read/3` with its old position, which
    # refuses it when the bytes before it changed; the totals below prove it read it whole.
    assert {^path, "claude", _resume} = List.keyfind(World.usage_reads(), path, 0)
    context
  end

  step "its earlier lines are not counted twice", context do
    assert output(context.usage, "claude") == context.expected_output
    context
  end

  step "the MC saved its scan of the history before it restarted", context do
    context = summary(context)
    assert File.exists?(HalC2.Usage.cache_path())
    ExUnit.Callbacks.stop_supervised!(HalC2.Usage)
    Mc.ensure(HalC2.Usage)
    World.trace_usage_reads(context)
  end

  step ~r/^the saved scan (?<damage>.+)$/, %{args: [damage]} = context do
    cache = HalC2.Usage.cache_path()
    [main] = Path.wildcard(Path.join(context.usage_dirs.claude, "projects/main/*.jsonl"))

    case damage do
      "was written by an older version of the MC" ->
        saved = cache |> File.read!() |> :erlang.binary_to_term()
        File.write!(cache, :erlang.term_to_binary(%{saved | version: 0}))

      "is not readable" ->
        File.write!(cache, "not a saved scan")

      "has one entry that is damaged" ->
        saved = cache |> File.read!() |> :erlang.binary_to_term()
        files = Map.put(saved.files, main, %{})
        File.write!(cache, :erlang.term_to_binary(%{saved | files: files}))

      "has one entry whose records are damaged" ->
        saved = cache |> File.read!() |> :erlang.binary_to_term()
        files = Map.update!(saved.files, main, &%{&1 | records: [:not_a_record]})
        File.write!(cache, :erlang.term_to_binary(%{saved | files: files}))
    end

    Map.merge(context, %{damaged: damage, claude_main: main})
  end

  step "the affected transcripts are read from the start", context do
    reads = World.usage_reads()

    affected =
      if context.damaged =~ "has one entry",
        do: [context.claude_main],
        else: Path.wildcard(Path.join(context.mc.home, "{claude,codex,grok}/**/*.jsonl"))

    for path <- affected do
      assert {^path, _provider, nil} = List.keyfind(reads, path, 0)
    end

    if context.damaged =~ "has one entry",
      do: assert(length(reads) == 1, "undamaged entries stay cached: #{inspect(reads)}")

    context
  end

  step "the usage page is still shown", context do
    assert {:ok, %{"buckets" => [_ | _]}} = context.reply
    assert output(context.usage, "claude") == 500
    context
  end

  step "an older MC saved its scan of the history", context do
    # The scan as the release before speeds saved it: its own file, six-field records.
    context = summary(context)
    ExUnit.Callbacks.stop_supervised!(HalC2.Usage)
    saved = HalC2.Usage.cache_path() |> File.read!() |> :erlang.binary_to_term()
    narrow = &Enum.map(&1, fn record -> Tuple.delete_at(record, 6) end)

    files =
      Map.new(saved.files, fn {path, entry} ->
        {path, %{entry | records: narrow.(entry.records), tail: narrow.(entry.tail)}}
      end)

    older = Path.join(Path.dirname(HalC2.Usage.cache_path()), "usage-scan-cache.bin")
    bytes = :erlang.term_to_binary(%{saved | version: 3, files: files})
    File.write!(older, bytes)
    File.rm!(HalC2.Usage.cache_path())
    Map.put(context, :older_cache, {older, bytes})
  end

  step "the CLI has since deleted a transcript the older MC counted", context do
    [main] = Path.wildcard(Path.join(context.usage_dirs.claude, "projects/main/*.jsonl"))
    File.rm!(main)
    Mc.ensure(HalC2.Usage)
    context
  end

  step "the deleted transcript still counts", context do
    assert output(context.usage, "claude") == 500
    context
  end

  step "the older MC's saved scan is unchanged, for an MC rolled back to read", context do
    {older, bytes} = context.older_cache
    assert File.read!(older) == bytes
    # The newer MC saved a scan of its own, in another file.
    assert HalC2.Usage.cache_path() != older
    %{version: older_version} = :erlang.binary_to_term(bytes)
    %{version: version} = HalC2.Usage.cache_path() |> File.read!() |> :erlang.binary_to_term()
    assert version > older_version
    context
  end

  # --- advisor calls ----------------------------------------------------------------------------

  step "a Claude turn whose executor consulted an advisor on another model", context do
    advisor = %{
      "type" => "advisor_message",
      "model" => "claude-sonnet",
      "input_tokens" => 3000,
      "output_tokens" => 600
    }

    line =
      claude_line("advised", now() - 60_000, input: 20, output: 70)
      |> put_in(["message", "usage", "iterations"], [
        %{"type" => "message", "input_tokens" => 20, "output_tokens" => 70},
        advisor
      ])

    # Every content block of a message repeats its usage, iterations included.
    tool_use = put_in(line, ["message", "content"], [%{"type" => "tool_use"}])
    claude(context.usage_dirs.claude, "advised", [line, tool_use])
    context
  end

  step "the advisor's tokens are counted and priced under the advisor's model", context do
    assert_advisor_counted(context.usage)
    context
  end

  step "the executor's request is counted once, as before", context do
    # The Background's turn (500) and the advised executor's (70), each once.
    assert %{"records" => 2, "totals" => %{"outputTokens" => 570}} =
             bucket(context.usage, "claude", "claude-fable-5")

    context
  end

  step "transcripts counted before this are read again to pick up their advisor calls",
       context do
    # The scan as an MC from before advisor calls saved it: the executor's records only.
    ExUnit.Callbacks.stop_supervised!(HalC2.Usage)
    cache = HalC2.Usage.cache_path()
    saved = cache |> File.read!() |> :erlang.binary_to_term()

    files =
      Map.new(saved.files, fn {path, entry} ->
        {path, %{entry | records: Enum.reject(entry.records, &(elem(&1, 1) == "claude-sonnet"))}}
      end)

    File.write!(cache, :erlang.term_to_binary(%{saved | version: 2, files: files}))
    Mc.ensure(HalC2.Usage)
    context = summary(context)

    assert_advisor_counted(context.usage)
    assert %{"records" => 2} = bucket(context.usage, "claude", "claude-fable-5")
    context
  end

  # --- speeds ------------------------------------------------------------------------------------

  # LiteLLM's Opus 5.5 and GPT-5.5 entries: Claude's fast mode bills a multiple of every
  # rate, OpenAI's Fast tier its priority rates.
  @speed_rates %{
    "anthropic/claude-opus-5-5" => %{
      "input_cost_per_token" => 4.0e-6,
      "output_cost_per_token" => 2.0e-5,
      "cache_read_input_token_cost" => 2.0e-7,
      "cache_creation_input_token_cost" => 5.0e-6,
      "provider_specific_entry" => %{"fast" => 2, "us" => 1.1}
    },
    "openai/gpt-5.5" => %{
      "input_cost_per_token" => 5.0e-6,
      "output_cost_per_token" => 3.0e-5,
      "cache_read_input_token_cost" => 5.0e-7,
      "input_cost_per_token_priority" => 1.25e-5,
      "output_cost_per_token_priority" => 7.5e-5,
      "cache_read_input_token_cost_priority" => 1.25e-6
    }
  }

  step "a Claude request on Opus 5.5 in fast mode that costs $0.28 at the standard rate",
       context do
    context = rates(context, @speed_rates)

    # 20,000 input tokens at $4/M and 10,000 output tokens at $20/M.
    line =
      claude_line("fast", now() - 60_000, model: "claude-opus-5-5", input: 20_000, output: 10_000)
      |> put_in(["message", "usage", "speed"], "fast")

    claude(context.usage_dirs.claude, "fast", [line])
    context
  end

  step "the request is priced at ${float}", %{args: [usd]} = context do
    bucket = bucket(context.usage, "claude", "claude-opus-5-5")
    assert bucket["costSource"] == "modelPriced"
    assert_in_delta bucket["costUsd"], usd, 1.0e-9
    context
  end

  @fast_thread "Fast Codex work"

  step "a Codex thread was started on the Fast service tier", context do
    context =
      context
      |> rates(@speed_rates)
      |> World.create_project("usage")
      |> World.fake_providers()

    selection = %{
      "instanceId" => "codex",
      "model" => "gpt-5.5",
      "options" => [%{"id" => "serviceTier", "value" => "fast"}]
    }

    context =
      World.launch_on(context, @fast_thread, "codex", "hello", %{"modelSelection" => selection})

    World.await_running(context, @fast_thread)
    native = &get_in(&1, [&2, "nativeId"])
    [provider_thread] = World.entities(context, @fast_thread, "provider-thread")
    [turn] = World.entities(context, @fast_thread, "provider-turn")

    Map.put(
      context,
      :fast_turn,
      {native.(provider_thread, "nativeThreadRef"), native.(turn, "nativeTurnRef")}
    )
  end

  step "Codex's transcript does not record a tier for that turn", context do
    {thread, turn} = context.fast_turn

    # 10,000 input and 1,000 output tokens: $0.08 at Standard, $0.20 at Fast. Noon
    # yesterday, so the turn's later request shares its day and its bucket.
    at = noon(1)

    lines = [
      %{"type" => "session_meta", "payload" => %{"id" => thread}},
      %{"type" => "turn_context", "payload" => %{"turn_id" => turn, "model" => "gpt-5.5"}},
      codex_count(at, input: 10_000, output: 1_000)
    ]

    path =
      Path.join([context.usage_dirs.codex, "sessions", "2026", "09", "26", "rollout-fast.jsonl"])

    File.mkdir_p!(Path.dirname(path))
    File.write!(path, Enum.map_join(lines, &(JSON.encode!(&1) <> "\n")))
    Map.merge(context, %{fast_rollout: path, fast_at: at})
  end

  step "that turn is priced at the Fast rate", context do
    assert_in_delta bucket(context.usage, "codex", "gpt-5.5")["costUsd"], 0.20, 1.0e-9
    context
  end

  step "a tier Codex did record wins over the one the thread asked for", context do
    # Codex records the thread's tier as Standard, then serves another request in the turn
    # that asked for Fast: $0.11 at the standard rate.
    settings = %{
      "type" => "event_msg",
      "payload" => %{
        "type" => "thread_settings_applied",
        "thread_settings" => %{"model" => "gpt-5.5", "service_tier" => "default"}
      }
    }

    File.write!(
      context.fast_rollout,
      Enum.map_join(
        [settings, codex_count(context.fast_at + 30_000, input: 10_000, output: 2_000)],
        &(JSON.encode!(&1) <> "\n")
      ),
      [:append]
    )

    context = summary(context)
    assert_in_delta bucket(context.usage, "codex", "gpt-5.5")["costUsd"], 0.20 + 0.11, 1.0e-9
    context
  end

  # A model whose priority rates are 2x and Ultrafast rates 6x its standard ones. The same
  # 10,000 input and 1,000 output tokens run at each tier, on a day of its own.
  @tier_model "gpt-tier-test"
  @tier_days %{"standard" => 3, "fast" => 2, "ultrafast" => 1}

  step "Codex usage at Fast or Ultrafast speed", context do
    context =
      rates(context, %{
        "openai/#{@tier_model}" => %{
          "input_cost_per_token" => 1.0e-6,
          "output_cost_per_token" => 1.0e-5,
          "input_cost_per_token_priority" => 2.0e-6,
          "output_cost_per_token_priority" => 2.0e-5,
          "input_cost_per_token_ultrafast" => 6.0e-6,
          "output_cost_per_token_ultrafast" => 6.0e-5
        }
      })

    # Each tier's day is kept from when its transcript was written, so a UTC midnight
    # between writing and asserting cannot shift the lookup onto another tier's day.
    days =
      for {tier, days_ago} <- @tier_days, into: %{} do
        at = noon(days_ago)

        settings = %{
          "type" => "event_msg",
          "payload" => %{
            "type" => "thread_settings_applied",
            "thread_settings" => %{"model" => @tier_model, "service_tier" => tier}
          }
        }

        count = codex_count(at, input: 10_000, output: 1_000)
        codex(context.usage_dirs.codex, "tier-#{tier}", @tier_model, [settings, count])
        {tier, day(at)}
      end

    Map.put(context, :tier_days, days)
  end

  step "the Usage tab prices it", context do
    summary(context)
  end

  step "Fast counts at 2x and Ultrafast at 6x the standard rate for models that bill so",
       context do
    cost = fn tier ->
      bucket = hd(buckets(context.usage, "codex", @tier_model, context.tier_days[tier]))
      assert bucket["costSource"] == "modelPriced"
      bucket["costUsd"]
    end

    # $0.02 at the standard rate.
    assert_in_delta cost.("standard"), 0.02, 1.0e-9
    assert_in_delta cost.("fast"), 0.04, 1.0e-9
    assert_in_delta cost.("ultrafast"), 0.12, 1.0e-9
    context
  end

  step "the user refreshed Usage and prices were fetched ten seconds ago", context do
    context = snapshot(context, @rates, 10_000)
    {{:ok, pricing}, context} = World.call(context, "server.refreshUsageRates")
    assert pricing["status"] == "cached"

    # The source now knows another model; it would show if the table were fetched.
    File.write!(
      Path.join(context.mc.home, "rates.json"),
      JSON.encode!(
        Map.put(@rates, "anthropic/claude-new-1", %{
          "input_cost_per_token" => 1.0e-6,
          "output_cost_per_token" => 1.0e-6
        })
      )
    )

    Map.put(context, :pricing_before, pricing)
  end

  step "the user refreshes Usage again", context do
    {reply, context} = World.call(context, "server.refreshUsageRates")
    Map.put(context, :reply, reply)
  end

  step "the price table is not fetched again", context do
    assert {:ok, pricing} = context.reply
    assert pricing == context.pricing_before
    context
  end

  step "an ordinary open of Usage never fetches inside the daily refresh", context do
    context = summary(context)
    assert context.usage["pricing"] == context.pricing_before
    context
  end

  step "a Claude transcript last changed 30 hours before the window began, holding records from before and inside the window",
       context do
    started = window_start()

    path =
      claude(context.usage_dirs.claude, "near", [
        claude_line("near-1", started - 3_600_000, output: 111, session: "near"),
        claude_line("near-2", started + 3_600_000, output: 222, session: "near")
      ])

    File.touch!(path, div(started - 30 * 3_600_000, 1000))
    context = World.trace_usage_reads(context)
    Map.merge(context, %{near: path, expected_output: 500 + 222})
  end

  step "another transcript last changed 40 hours before the window began", context do
    started = window_start()

    path =
      claude(context.usage_dirs.claude, "far", [
        claude_line("far-1", started + 7_200_000, output: 333, session: "far")
      ])

    File.touch!(path, div(started - 40 * 3_600_000, 1000))
    Map.put(context, :far, path)
  end

  step "the user opens Usage for that window", context do
    summary(context)
  end

  step "the first transcript is read and only its records inside the window are counted",
       context do
    assert List.keyfind(World.usage_reads(), context.near, 0)
    assert output(context.usage, "claude") == context.expected_output
    context
  end

  step "the second transcript is not opened", context do
    refute List.keyfind(World.usage_reads(), context.far, 0)
    context
  end

  step "a Codex rollout was copied into another folder", context do
    at = now() - 60_000

    original =
      codex(context.usage_dirs.codex, "moved", "gpt-5.6-sol", [codex_count(at, output: 321)])

    copy = Path.join(context.usage_dirs.codex, "sessions/archive/rollout-moved.jsonl")
    File.mkdir_p!(Path.dirname(copy))
    File.cp!(original, copy)
    context
  end

  step "one rollout has two token counts with identical time, model and totals", context do
    at = now() - 50_000

    codex(context.usage_dirs.codex, "twin", "gpt-5.6-sol", [
      codex_count(at, output: 40),
      codex_count(at + 1000, output: 5),
      codex_count(at, output: 40)
    ])

    context
  end

  step "each event of the copied rollout is counted once", context do
    assert output(context.usage, "codex") == 300 + 321 + 40 + 5 + 40
    context
  end

  step "the two identical events inside a single rollout are both counted", context do
    # The Background's 300 and the copied rollout's 321 are the other contributors.
    codex = output(context.usage, "codex")
    assert codex - 300 - 321 == 40 + 5 + 40
    context
  end

  step "a Grok session folder with {string} and other JSONL files", %{args: [name]} = context do
    folder =
      Path.dirname(
        grok(context.usage_dirs.grok, "folder", [
          grok_completed("p1", now() - 60_000, "grok-4", input: 10, output: 20)
        ])
      )

    assert Path.basename(Path.join(folder, name)) == name

    for other <- ["events.jsonl", "prompts.jsonl"] do
      File.write!(
        Path.join(folder, other),
        JSON.encode!(grok_completed("px", now() - 60_000, "grok-4", input: 10, output: 9999)) <>
          "\n"
      )
    end

    context
  end

  step "only {string} contributes to the totals", context do
    assert output(context.usage, "grok") == 200 + 20
    context
  end

  # --- counting Codex once ----------------------------------------------------------------------

  step "a Codex turn reported 3 requests of 1000 tokens each and a running total of 3000 tokens",
       context do
    at = now() - 60_000

    codex(context.usage_dirs.codex, "both", "gpt-turn", [
      codex_count(at, output: 1000, total: 1000),
      codex_count(at + 1000, output: 1000, total: 2000),
      codex_count(at + 2000, output: 1000, total: 3000)
    ])

    context
  end

  step "the user opens usage", context do
    summary(context)
  end

  step "the turn counts 3000 tokens", context do
    assert bucket(context.usage, "codex", "gpt-turn")["totals"]["outputTokens"] == 3000
    context
  end

  step "a Codex turn was interrupted after a request of 390 tokens finished", context do
    Map.put(context, :codex_lines, [codex_request(now() - 60_000, output: 390)])
  end

  step "the next turn used 120 tokens, its running total counting both", context do
    at = now() - 30_000

    lines =
      context.codex_lines ++
        [codex_request(at, output: 120), codex_count(at, output: 120, total: 510)]

    codex(context.usage_dirs.codex, "interrupted", "gpt-turn", lines)
    context
  end

  step "Codex counts 510 tokens", context do
    assert bucket(context.usage, "codex", "gpt-turn")["totals"]["outputTokens"] == 510
    context
  end

  step "Usage reports no malformed records", context do
    assert Enum.all?(context.usage["sources"], &(&1["malformedRecords"] == 0))
    context
  end

  step "a Codex subagent's transcript starts with its parent's running total of 5000 tokens",
       context do
    Map.put(context, :fork_at, now() - 60_000)
  end

  step "its first request used 800 tokens", context do
    at = context.fork_at

    codex(
      context.usage_dirs.codex,
      "fork",
      "gpt-turn",
      [
        codex_count(at, output: 5000, total: 5000),
        codex_count(at + 5000, output: 800, total: 5800)
      ],
      %{"forked_from_id" => "codex-parent", "timestamp" => iso(at)}
    )

    context
  end

  step "that request counts 800 tokens", context do
    assert bucket(context.usage, "codex", "gpt-turn")["totals"]["outputTokens"] == 800
    context
  end

  step "the inherited 5000 tokens are not counted again", context do
    assert output(context.usage, "codex") == 300 + 800
    context
  end

  step "a Codex session re-sends the same token count at a stream boundary", context do
    at = now() - 60_000

    codex(context.usage_dirs.codex, "repeat", "gpt-turn", [
      codex_count(at, output: 50, total: 50),
      codex_count(at + 1000, output: 50, total: 50),
      codex_count(at + 2000, output: 20, total: 70)
    ])

    context
  end

  step "the repeated count adds nothing to the totals", context do
    assert bucket(context.usage, "codex", "gpt-turn")["totals"]["outputTokens"] == 70
    context
  end

  step "a Codex session reported a request of 120 tokens and then a running total of 240 tokens",
       context do
    at = now() - 60_000

    lines = [
      codex_count(at, output: 120, total: 120),
      codex_count(at + 1000, output: 120, total: 240)
    ]

    Map.merge(context, %{codex_lines: lines, codex_at: at})
  end

  step "it re-sends its first count and then reports a running total of 360 tokens", context do
    at = context.codex_at

    codex(
      context.usage_dirs.codex,
      "resend",
      "gpt-turn",
      context.codex_lines ++
        [
          codex_count(at, output: 120, total: 120),
          codex_count(at + 2000, output: 120, total: 360)
        ]
    )

    summary(context)
  end

  step "the session counts 360 tokens", context do
    assert bucket(context.usage, "codex", "gpt-turn")["totals"]["outputTokens"] == 360
    context
  end

  step "no record is skipped", context do
    codex = source(context.usage, "codex", Path.join(context.usage_dirs.codex, "sessions"))
    assert %{"status" => "ok", "malformedRecords" => 0, "skippedFiles" => 0} = codex
    context
  end

  step "a Codex transcript holds a tool output of several hundred megabytes that records 10,000 tokens",
       context do
    # The line limit is test-sized; the record is the same shape at any size.
    World.put_app_env(:usage_max_line_bytes, 4096)
    at = now() - 60_000

    output = %{
      "type" => "response_item",
      "timestamp" => iso(at),
      "payload" => %{"type" => "function_call_output", "output" => String.duplicate("x", 50_000)}
    }

    codex(context.usage_dirs.codex, "huge", "gpt-turn", [
      output,
      codex_count(at, output: 10_000, total: 10_000)
    ])

    context
  end

  step "a Claude transcript records 2,000 tokens", context do
    claude(context.usage_dirs.claude, "big", [
      claude_line("big-1", now() - 60_000, output: 2000, session: "big")
    ])

    context
  end

  step "the usage counts all 12,000 tokens", context do
    assert output(context.usage, "codex") + output(context.usage, "claude") ==
             300 + 500 + 12_000

    context
  end

  step "a Codex rollout saved compressed as {string}", %{args: [".jsonl.zst"]} = context do
    plain =
      codex(context.usage_dirs.codex, "packed", "gpt-turn", [
        codex_count(now() - 60_000, output: 77, total: 77)
      ])

    File.write!(plain <> ".zst", IO.iodata_to_binary(:zstd.compress(File.read!(plain))))
    File.rm!(plain)
    context
  end

  step "its tokens are counted like an uncompressed rollout's", context do
    assert bucket(context.usage, "codex", "gpt-turn")["totals"]["outputTokens"] == 77
    context
  end

  # --- machine identity -------------------------------------------------------------------------

  step "the MC runs in a container whose HAL-C2 home is kept on a volume", context do
    # The id the container's first scan saved in its HAL-C2 home.
    path = Path.join(HalC2.Paths.data_dir(), "usage-host-id")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "first-container\n")
    context
  end

  step "the container is recreated with a new hostname", context do
    # This machine's hostname is not the saved one: it stands for the new container's.
    {:ok, host} = :net.gethostname()
    refute to_string(host) == "first-container"
    summary(context)
  end

  step "the kept provider history keeps this machine's identity and is counted once", context do
    assert Enum.all?(
             context.usage["sources"],
             &(&1["fingerprint"]["hostId"] == "first-container")
           )

    assert output(context.usage, "codex") == 300
    context
  end

  step "an operator-set host id overrides the saved one", context do
    previous = System.get_env("HAL_C2_HOST_ID")
    System.put_env("HAL_C2_HOST_ID", "operator-host")

    context =
      try do
        summary(context)
      after
        if previous,
          do: System.put_env("HAL_C2_HOST_ID", previous),
          else: System.delete_env("HAL_C2_HOST_ID")
      end

    assert Enum.all?(context.usage["sources"], &(&1["fingerprint"]["hostId"] == "operator-host"))
    assert output(context.usage, "codex") == 300
    context
  end

  # --- incomplete scans -------------------------------------------------------------------------

  step "one Claude transcript cannot be read and the others can", context do
    path =
      claude(context.usage_dirs.claude, "locked", [
        claude_line("locked-1", now() - 60_000, output: 70, session: "locked")
      ])

    # Counted once while readable; then it grows and can no longer be opened.
    context = summary(context)

    File.write!(
      path,
      JSON.encode!(claude_line("locked-2", now() - 50_000, output: 5, session: "locked")) <> "\n",
      [:append]
    )

    File.chmod!(path, 0o000)
    ExUnit.Callbacks.on_exit(fn -> File.chmod(path, 0o644) end)
    Map.put(context, :locked, path)
  end

  step "Claude's usage is marked incomplete, saying how many transcripts could not be read",
       context do
    claude = source(context.usage, "claude", Path.join(context.usage_dirs.claude, "projects"))
    assert claude["status"] == "partial"
    assert claude["message"] =~ "1 transcript could not be read"
    context
  end

  step "it counts the readable transcripts and the usage saved from the unreadable one",
       context do
    assert output(context.usage, "claude") == 500 + 70
    context
  end

  step "a later scan that reads everything is no longer marked incomplete", context do
    File.chmod!(context.locked, 0o644)
    context = summary(context)

    assert source(context.usage, "claude", Path.join(context.usage_dirs.claude, "projects"))[
             "status"
           ] == "ok"

    assert output(context.usage, "claude") == 500 + 70 + 5
    context
  end

  step "a Claude transcript can be read but some of its records could not be understood",
       context do
    path =
      claude(context.usage_dirs.claude, "garbled", [
        claude_line("garbled-1", now() - 60_000, output: 40, session: "garbled")
      ])

    File.write!(path, ~s({"type":"assistant","message":{"usage":{"output_tokens":) <> "\n", [
      :append
    ])

    Map.put(context, :garbled, path)
  end

  step "Claude's usage is marked incomplete", context do
    claude = source(context.usage, "claude", Path.join(context.usage_dirs.claude, "projects"))
    assert %{"status" => "partial", "malformedRecords" => 1} = claude
    assert output(context.usage, "claude") == 500 + 40
    context
  end

  step "it stays marked incomplete after a later scan that reads only what was added since",
       context do
    context = World.trace_usage_reads(context)

    File.write!(
      context.garbled,
      JSON.encode!(claude_line("garbled-2", now() - 30_000, output: 3, session: "garbled")) <>
        "\n",
      [:append]
    )

    context = summary(context)

    reads = World.usage_reads()

    # The MC reads the resolved path; the scratch home may sit behind a symlink.
    garbled = real_path(context.garbled)

    {_, "claude", {offset, _, _, _}} =
      List.keyfind(reads, garbled, 0) || flunk("#{garbled} not read again: #{inspect(reads)}")

    assert offset > 0

    claude = source(context.usage, "claude", Path.join(context.usage_dirs.claude, "projects"))
    assert %{"status" => "partial", "malformedRecords" => 1} = claude
    assert output(context.usage, "claude") == 500 + 40 + 3
    context
  end

  step "an environment where Grok has never written a history folder", context do
    context
  end

  step "the MC counted Grok usage there before", context do
    # Counted while the folder was there; then the folder is gone.
    context = summary(context)
    assert output(context.usage, "grok") == 200
    File.rm_rf!(context.usage_dirs.grok)
    context
  end

  step "the environment says it has no transcript directory for Grok", context do
    grok = source(context.usage, "grok", Path.join(context.usage_dirs.grok, "sessions"))
    assert grok["message"] =~ "No transcript directory"
    context
  end

  step "the Grok usage counted before is still in the totals", context do
    assert output(context.usage, "grok") == 200
    context
  end

  # --- makers and resellers ---------------------------------------------------------------------

  step "the price table lists {string} from Google and at 2.7 times that from a reseller",
       %{args: [model]} = context do
    rates(context, %{
      "gemini/#{model}" => %{"input_cost_per_token" => 1.0e-6, "output_cost_per_token" => 4.0e-6},
      "kyma/#{model}" => %{"input_cost_per_token" => 2.7e-6, "output_cost_per_token" => 1.08e-5}
    })
  end

  step "the price table lists {string} from two model makers at different prices",
       %{args: [model]} = context do
    rates(context, %{
      "openai/#{model}" => %{"input_cost_per_token" => 1.0e-6, "output_cost_per_token" => 4.0e-6},
      "mistral/#{model}" => %{"input_cost_per_token" => 2.0e-6, "output_cost_per_token" => 6.0e-6}
    })
  end

  step "a turn recorded the model {string}", %{args: [model]} = context do
    claude(context.usage_dirs.claude, "maker", [
      claude_line("maker-1", now() - 60_000, model: model, input: 100, output: 10)
    ])

    Map.put(context, :unpriced_model, model)
  end

  step "that model is priced at Google's rate", context do
    assert %{"costSource" => "modelPriced", "costUsd" => cost} =
             bucket(context.usage, "claude", context.unpriced_model)

    assert_in_delta cost, 100 * 1.0e-6 + 10 * 4.0e-6, 1.0e-12
    context
  end

  # --- shared scans -----------------------------------------------------------------------------

  step "the user opened Usage in two clients at the same moment", context do
    context |> hold_scans() |> ask_usage("first") |> scan_started()
  end

  step "both ask for the same window and time zone", context do
    context |> ask_usage("second") |> queued() |> release_scan()
  end

  step "the transcripts are scanned once and both get the same totals", context do
    {first, context} = await_usage(context, "first")
    {second, context} = await_usage(context, "second")
    assert {:ok, %{"buckets" => [_ | _]} = usage} = first
    assert second == {:ok, usage}
    refute_received {:usage_scan, _}
    context
  end

  step "a usage scan is under way", context do
    context |> hold_scans() |> ask_usage("first") |> scan_started()
  end

  step "the user saves a custom price and asks for usage", context do
    context
    |> save_prices(%{
      "gpt-5.6-sol" => %{"inputCostPerMillionTokens" => 1, "outputCostPerMillionTokens" => 1000}
    })
    |> ask_usage("second")
    |> queued()
    |> release_scan()
  end

  step "the new request gets totals priced with the new price", context do
    {{:ok, before}, context} = await_usage(context, "first")
    # The changed price is a different request, so it gets a scan of its own.
    context = context |> scan_started() |> release_scan()
    {{:ok, usage}, context} = await_usage(context, "second")

    assert bucket(before, "codex", "gpt-5.6-sol")["costUsd"] ==
             2000 * 1.0e-6 + 300 * 8.0e-6

    assert_in_delta bucket(usage, "codex", "gpt-5.6-sol")["costUsd"],
                    2000 * 1.0e-6 + 300 * 1.0e-3,
                    1.0e-9

    context
  end

  step "two clients wait on the same usage scan", context do
    test = self()

    # The gate goes in before the first caller exists, or its scan can start ungated.
    context = hold_scans(context)

    # The first caller is a process of its own, so it can leave mid-scan.
    caller =
      spawn(fn -> send(test, {:first_caller, HalC2.Usage.summary(default_input())}) end)

    context
    |> Map.put(:first_caller, caller)
    |> scan_started()
    |> ask_usage("second")
    |> queued()
  end

  step "the client that started it disconnects", context do
    ref = Process.monitor(context.first_caller)
    Process.exit(context.first_caller, :kill)
    assert_receive {:DOWN, ^ref, :process, _, :killed}
    release_scan(context)
  end

  step "the other client still receives the totals", context do
    {reply, context} = await_usage(context, "second")
    assert {:ok, usage} = reply
    assert output(usage, "codex") == 300
    refute_received {:first_caller, _}
    context
  end

  step "the price table has to be fetched and the source is slow", context do
    # A fetch that never finishes, and no time to wait for it: the scan must not wait.
    World.put_app_env(:usage_rates_fetch, fn ->
      receive do: (:never -> {:error, :never})
    end)

    World.put_app_env(:usage_rates_timeout_ms, 0)
    context
  end

  step "the transcripts are scanned while the table is fetched", context do
    # The fetch never finishes, so a reply at all is the scan not waiting on it.
    assert output(context.usage, "codex") == 300
    assert output(context.usage, "claude") == 500
    context
  end

  step "a fetch that takes longer than 10 seconds is treated as failed", context do
    assert context.usage["pricing"]["status"] == "unavailable"
    assert Enum.all?(context.usage["buckets"], &(&1["costSource"] == "unpriced"))
    assert HalC2.Usage.rates_timeout_ms() == 10_000
    context
  end

  # --- helpers ----------------------------------------------------------------------------------

  defp assert_advisor_counted(usage) do
    assert %{"records" => 1, "costSource" => "modelPriced", "costUsd" => cost} =
             advisor = bucket(usage, "claude", "claude-sonnet")

    assert %{"uncachedInputTokens" => 3000, "outputTokens" => 600} = advisor["totals"]
    assert_in_delta cost, 3000 * 1.0e-6 + 600 * 2.0e-6, 1.0e-12
  end

  defp summary(context, input \\ nil) do
    input = input || default_input()

    {reply, context} = World.call(context, "server.getUsageSummary", input)

    case reply do
      {:ok, usage} -> Map.merge(context, %{reply: reply, usage: usage})
      _ -> Map.put(context, :reply, reply)
    end
  end

  defp default_input,
    do: %{
      "sinceDay" => day(now() - 6 * 86_400_000),
      "untilDay" => day(now()),
      "timeZone" => "UTC"
    }

  # Every scan from here on waits at its start for `release_scan/1`, telling the test
  # `{:usage_scan, pid}` when it gets there.
  defp hold_scans(context) do
    test = self()

    World.put_app_env(:usage_scan_gate, fn ->
      send(test, {:usage_scan, self()})

      # A test that failed mid-scenario must not leave the MC stuck.
      receive do
        :usage_scan_go -> :ok
      after
        60_000 -> :ok
      end
    end)

    context
  end

  defp scan_started(context) do
    assert_receive {:usage_scan, usage}, 30_000
    Map.put(context, :held_scan, usage)
  end

  defp release_scan(context) do
    send(context.held_scan, :usage_scan_go)
    context
  end

  # Asks for the default window on socket `name` without waiting for the reply.
  defp ask_usage(context, name) do
    client = World.client(context, name)
    id = System.unique_integer([:positive])
    client = Mc.rpc(client, context.mc.environment, id, "server.getUsageSummary", default_input())

    context
    |> World.put_client(name, client)
    |> Map.update(:asked, %{name => id}, &Map.put(&1, name, id))
  end

  defp await_usage(context, name) do
    id = context.asked[name]
    {frame, client} = Mc.await(World.client(context, name), Mc.reply?(id))

    reply =
      case frame do
        %{"t" => "rpc.result", "result" => result} -> {:ok, result}
        %{"error" => error} -> {:error, error}
      end

    {reply, World.put_client(context, name, client)}
  end

  # Returns once the request just asked has reached the scanning process, so it is
  # waiting behind the scan the test holds.
  defp queued(context) do
    usage = context.held_scan
    :erlang.trace(usage, true, [:receive, {:tracer, self()}])

    try do
      assert_receive {:trace, ^usage, :receive, {:"$gen_call", _, {:summary, _, _}}}, 30_000
    after
      :erlang.trace(usage, false, [:receive])
    end

    context
  end

  defp save_prices(context, prices) do
    {%{"settings" => settings, "version" => version}, context} =
      World.call!(context, "hal-c2.readSettings")

    settings = Map.update(settings, "usagePriceOverrides", prices, &Map.merge(&1, prices))

    {_, context} =
      World.call!(context, "hal-c2.writeSettings", %{"settings" => settings, "version" => version})

    context
  end

  # A Codex history of one turn on "gpt-shared", which the scenario's accounts share
  # (`:shared_history`, read by "that history is counted once").
  defp shared_history(context) do
    dir = Path.join(context.mc.home, "codex-shared")
    codex(dir, "shared", "gpt-shared", [codex_count(now() - 60_000, input: 10, output: 555)])

    {dir,
     Map.put(context, :shared_history, %{
       dir: dir,
       provider: "codex",
       model: "gpt-shared",
       output_tokens: 555
     })}
  end

  defp snapshot(context, rates, age_ms) do
    File.write!(
      Path.join(context.mc.home, "usage-model-rates.json"),
      JSON.encode!(%{"fetchedAtMs" => now() - age_ms, "document" => rates})
    )

    context
  end

  defp rates_url(url), do: World.put_app_env(:usage_rates_url, url)

  defp home_path(context, "~/" <> rest), do: Path.join(context.mc.home, rest)

  defp bucket(usage, provider, model) do
    case buckets(usage, provider, model, nil) do
      [bucket] -> bucket
      other -> flunk("expected one #{provider} #{model} bucket, got #{inspect(other)}")
    end
  end

  defp buckets(usage, provider, model, day) do
    for b <- usage["buckets"],
        b["provider"] == provider,
        b["model"] == model,
        day in [nil, b["day"]],
        do: b
  end

  defp output(usage, provider),
    do:
      Enum.sum(
        for b <- usage["buckets"], b["provider"] == provider, do: b["totals"]["outputTokens"]
      )

  defp day_output(usage, provider, day),
    do:
      Enum.sum(
        for b <- usage["buckets"],
            b["provider"] == provider,
            b["day"] == day,
            do: b["totals"]["outputTokens"]
      )

  defp source(usage, provider, dir) do
    real = real_path(dir)

    Enum.find(
      usage["sources"],
      &(&1["fingerprint"]["provider"] == provider and
          &1["fingerprint"]["resolvedHomePath"] == real)
    ) ||
      flunk("no #{provider} source for #{real}: #{inspect(usage["sources"])}")
  end

  defp fake_tool(bin, name, body) do
    path = Path.join(bin, name)
    File.write!(path, "#!/bin/sh\n" <> body)
    File.chmod!(path, 0o755)
  end

  defp real_path(path) do
    {real, 0} = System.cmd("realpath", ["-m", path])
    String.trim(real)
  end

  defp claude(home, name, lines) do
    path = Path.join([home, "projects", name, "#{name}.jsonl"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, Enum.map_join(lines, &(JSON.encode!(&1) <> "\n")))
    path
  end

  defp claude_line(id, at, opts) do
    %{
      "type" => "assistant",
      "timestamp" => iso(at),
      "requestId" => "req_#{id}",
      "sessionId" => opts[:session] || "main",
      "costUSD" => opts[:cost],
      "message" => %{
        "id" => "msg_#{id}",
        "model" => opts[:model] || "claude-fable-5",
        "content" => [%{"type" => "text"}],
        "usage" => %{
          "input_tokens" => Keyword.get(opts, :input, 10),
          "cache_read_input_tokens" => opts[:cached] || 0,
          "cache_creation_input_tokens" => opts[:created] || 0,
          "output_tokens" => opts[:output]
        }
      }
    }
  end

  defp codex(home, name, model, counts, meta \\ %{}) do
    path = Path.join([home, "sessions", "2026", "09", "26", "rollout-#{name}.jsonl"])
    File.mkdir_p!(Path.dirname(path))
    {at, meta} = Map.pop(meta, "timestamp")

    meta =
      %{"type" => "session_meta", "payload" => Map.put(meta, "id", "codex-#{name}")}
      |> then(&if at, do: Map.put(&1, "timestamp", at), else: &1)

    turn = %{"type" => "turn_context", "payload" => %{"model" => model}}
    File.write!(path, Enum.map_join([meta, turn | counts], &(JSON.encode!(&1) <> "\n")))
    path
  end

  # One request's `last_token_usage`; `total:` adds a running total of that many output
  # tokens (and the request's own input), as Codex reports both.
  defp codex_count(at, opts) do
    last = codex_usage(opts)

    info =
      case opts[:total] do
        nil ->
          %{"last_token_usage" => last}

        total ->
          %{"last_token_usage" => last, "total_token_usage" => %{last | "output_tokens" => total}}
      end

    %{
      "type" => "event_msg",
      "timestamp" => iso(at),
      "payload" => %{"type" => "token_count", "info" => info}
    }
  end

  # A request Codex finished but wrote only as its own record (no `token_count`).
  defp codex_request(at, opts) do
    %{
      "type" => "token_usage_record",
      "timestamp" => iso(at),
      "payload" => %{"usage" => codex_usage(opts)}
    }
  end

  defp codex_usage(opts) do
    %{
      "input_tokens" => opts[:input],
      "cached_input_tokens" => opts[:cached] || 0,
      "output_tokens" => opts[:output]
    }
  end

  # The Background's table plus `entries`, fetched fresh on the next scan.
  defp rates(context, entries) do
    path = Path.join(context.mc.home, "rates.json")
    File.write!(path, JSON.encode!(Map.merge(@rates, entries)))
    context
  end

  defp grok(home, session, lines) do
    path = Path.join([home, "sessions", session, "updates.jsonl"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, Enum.map_join(lines, &(JSON.encode!(&1) <> "\n")))
    path
  end

  defp grok_completed(prompt, at, model, opts) do
    usage = %{"inputTokens" => opts[:input], "outputTokens" => opts[:output]}

    %{
      "params" => %{
        "sessionId" => "grok-#{prompt}-#{at}",
        "update" => %{
          "sessionUpdate" => "turn_completed",
          "prompt_id" => prompt,
          "usage" => Map.put(usage, "modelUsage", %{model => usage})
        },
        "_meta" => %{"agentTimestampMs" => at}
      }
    }
  end

  # Midnight UTC of the first day of the last-seven-days window.
  defp window_start do
    Date.add(Date.utc_today(), -6)
    |> DateTime.new!(~T[00:00:00])
    |> DateTime.to_unix(:millisecond)
  end

  defp now, do: System.system_time(:millisecond)

  defp noon(days_ago),
    do:
      DateTime.new!(Date.add(Date.utc_today(), -days_ago), ~T[12:00:00])
      |> DateTime.to_unix(:millisecond)

  defp day(ms),
    do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_date() |> Date.to_iso8601()

  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
end
