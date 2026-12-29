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

  # A model `@rates` leaves out, once its price is published.
  @new_model %{
    "anthropic/claude-new-1" => %{
      "input_cost_per_token" => 1.0e-6,
      "output_cost_per_token" => 1.0e-6
    }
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
    # The source did not list it either when the MC looked, minutes ago.
    context = context |> new_model_turn() |> snapshot(@rates, 2 * 3_600_000) |> summary()
    assert bucket(context.usage, "claude", "claude-new-1")["costSource"] == "unpriced"
    age_rates(2 * 60_000)
    rates(context, @new_model)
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

    assert_new_model_priced(context.usage)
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
    narrow = &Enum.map(&1, fn record -> record |> Tuple.delete_at(7) |> Tuple.delete_at(6) end)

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
    rates(context, @new_model)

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

  # --- counted once ------------------------------------------------------------------------------

  # A subagent's own transcript; the model tells its request from the Background's.
  step "a Claude subagent transcript has two copies of one request", context do
    dir = Path.join(context.usage_dirs.claude, "projects/main/main/subagents")
    Map.put(context, :copies, Path.join(dir, "agent-1.jsonl"))
  end

  step "the first copy reports {int} output tokens and the second {int}",
       %{args: [first, second]} = context do
    copy = &claude_line("copied", now() - 60_000, model: "claude-sonnet", input: 10, output: &1)
    File.mkdir_p!(Path.dirname(context.copies))
    lines = Enum.map_join([copy.(first), copy.(second)], &(JSON.encode!(&1) <> "\n"))
    File.write!(context.copies, lines)
    context
  end

  step "that request counts {int} output tokens, once", %{args: [output]} = context do
    assert %{"records" => 1, "totals" => totals, "costUsd" => cost} =
             bucket(context.usage, "claude", "claude-sonnet")

    assert %{"outputTokens" => ^output, "uncachedInputTokens" => 10} = totals
    assert_in_delta cost, 10 * 1.0e-6 + output * 2.0e-6, 1.0e-12
    context
  end

  # Upstream #35497's shape: the totals of a resumed process went back, and leave out what
  # compacting used, which only the records say.
  step "a Codex transcript contains identified per-request ledger records across a resume and compaction",
       context do
    at = now() - 60_000
    compacting = codex_request(at + 3000, input: 90, output: 15, id: "compaction")

    codex(context.usage_dirs.codex, "ledger", "gpt-ledger", [
      codex_request(at, input: 100, output: 20, id: "response-1"),
      codex_count(at, input: 100, output: 20, total: 200),
      # Resumed: the totals start again.
      codex_request(at + 1000, input: 80, output: 10, id: "response-2"),
      codex_count(at + 1000, input: 80, output: 10, total: 10),
      codex_count(at + 2000, input: 80, output: 10, total: 10),
      compacting,
      codex_count(at + 4000, input: 0, output: 0, total: 10),
      codex_request(at + 5000, input: 30, output: 5, id: "response-3"),
      codex_count(at + 5000, input: 30, output: 5, total: 15)
    ])

    # Resuming wrote the history into a rollout of its own as well.
    resumed = [
      codex_request(at + 5000, input: 30, output: 5, id: "response-3"),
      codex_request(at + 6000, input: 60, output: 7, id: "response-4")
    ]

    codex(context.usage_dirs.codex, "resumed", "gpt-ledger", resumed, %{"id" => "codex-ledger"})

    context
  end

  step "an older uncompressed transcript was later archived", context do
    path =
      codex(context.usage_dirs.codex, "old", "gpt-old", [
        codex_request(now() - 120_000, input: 40, output: 400, id: "old-1")
      ])

    whole = File.read!(path)
    # Read while it held a line that could not be understood.
    File.write!(path, ~s({"type":"token_usage_record","payload"\n), [:append])
    context = summary(context)

    assert %{"status" => "partial", "malformedRecords" => 1} =
             source(context.usage, "codex", Path.join(context.usage_dirs.codex, "sessions"))

    File.rm!(path)
    File.write!(path <> ".zst", IO.iodata_to_binary(:zstd.compress(whole)))
    Map.put(context, :archived_rollout, path)
  end

  step "the MC scans Codex usage", context do
    summary(context)
  end

  step "tokens are counted from the per-request ledger deduplicated by response ID with no dropped tokens",
       context do
    assert %{"records" => 5, "totals" => totals} = bucket(context.usage, "codex", "gpt-ledger")

    assert %{"uncachedInputTokens" => 360, "outputTokens" => 57} = totals
    context
  end

  step "once the archived transcript is read, its stale uncompressed cache entry is replaced with no stale warning",
       context do
    path = context.archived_rollout

    assert %{"records" => 1, "totals" => %{"outputTokens" => 400}} =
             bucket(context.usage, "codex", "gpt-old")

    assert %{"status" => "ok", "malformedRecords" => 0} =
             source(context.usage, "codex", Path.join(context.usage_dirs.codex, "sessions"))

    ExUnit.Callbacks.stop_supervised!(HalC2.Usage)
    saved = HalC2.Usage.cache_path() |> File.read!() |> :erlang.binary_to_term()

    assert [path <> ".zst"] ==
             for(
               {file, _} <- saved.files,
               String.starts_with?(Path.basename(file), Path.basename(path)),
               do: file
             )

    context
  end

  step "Codex repeats an earlier cumulative total after newer usage records", context do
    at = now() - 60_000
    first = codex_count(at, input: 0, output: 20, total: 20)

    # Upstream's shape: the newer records carry no totals, so the repeat is the first time
    # its total is seen.
    codex(context.usage_dirs.codex, "repeated", "gpt-repeated", [
      first,
      codex_count(at + 1000, input: 0, output: 4),
      codex_count(at + 2000, input: 0, output: 6),
      codex_count(at + 1000, input: 0, output: 4, total: 24),
      first,
      codex_count(at + 3000, input: 0, output: 8, total: 38)
    ])

    context
  end

  step "the user checks the usage report", context do
    summary(context)
  end

  step "the repeated snapshot adds no tokens and later increases count only once", context do
    assert %{"records" => 4, "totals" => %{"outputTokens" => 38}} =
             bucket(context.usage, "codex", "gpt-repeated")

    context
  end

  step "the provider's default home contains usage history", context do
    at = now() - 60_000
    [claude, codex, grok] = default_homes()
    claude(claude, "default", [claude_line("default", at, model: "claude-default", output: 11)])
    codex(codex, "default", "gpt-default", [codex_count(at, input: 5, output: 22)])
    grok(grok, "default", [grok_completed("p1", at, "grok-default", input: 5, output: 33)])
    context
  end

  # The Background's accounts are at other homes already; this moves the default Claude and
  # Codex accounts again, as Settings does.
  step "the user changes the default account to use another home", context do
    {%{"settings" => settings, "version" => version}, context} =
      World.call!(context, "hal-c2.readSettings")

    moved = &Path.join(context.mc.home, "moved-#{&1}")

    settings =
      settings
      |> put_in(["providers", "claudeAgent", "homePath"], moved.("claude"))
      |> put_in(["providers", "codex", "homePath"], moved.("codex"))

    {_, context} =
      World.call!(context, "hal-c2.writeSettings", %{"settings" => settings, "version" => version})

    codex(moved.("codex"), "moved", "gpt-moved", [codex_count(now(), input: 5, output: 44)])
    context
  end

  step "the usage report still includes the original home's history", context do
    context = summary(context)

    for {provider, model, output} <- [
          {"claude", "claude-default", 11},
          {"codex", "gpt-default", 22},
          {"grok", "grok-default", 33},
          {"codex", "gpt-moved", 44}
        ] do
      assert %{"records" => 1, "totals" => %{"outputTokens" => ^output}} =
               bucket(context.usage, provider, model)
    end

    context
  end

  step "a Grok session ran turns, resumed in a new process, and ran additional turns whose prompt counter restarted",
       context do
    at = now() - 60_000

    turn = fn prompt, seconds, output ->
      grok_completed(prompt, at + seconds * 1000, "grok-resumed",
        session: "resumed",
        input: 10,
        output: output
      )
    end

    again = turn.("p1", 10, 400)
    first = [turn.("p1", 0, 100), turn.("p2", 5, 200)]
    grok(context.usage_dirs.grok, "resumed", first ++ [again, turn.("p2", 15, 800), again])
    # The first process's events once more, in a copy of the session.
    grok(context.usage_dirs.grok, "copied", first)
    context
  end

  step "the MC aggregates Grok usage", context do
    summary(context)
  end

  step "turns from both the original and resumed processes are counted while exact duplicate events are still deduplicated",
       context do
    assert %{"records" => 4, "totals" => %{"outputTokens" => 1500, "uncachedInputTokens" => 40}} =
             bucket(context.usage, "grok", "grok-resumed")

    context
  end

  # --- the price of a request ---------------------------------------------------------------------

  # Bedrock's own id and its dearer regional ones, with the figures of upstream's test: the
  # model has no other entry.
  step "a thread's usage includes Mythos 5.2 tokens", context do
    rate = fn times ->
      %{
        "input_cost_per_token" => 8.0e-6 * times,
        "output_cost_per_token" => 4.0e-5 * times,
        "cache_read_input_token_cost" => 2.0e-7 * times,
        "cache_creation_input_token_cost" => 1.0e-5 * times
      }
    end

    rates(context, %{
      "anthropic.claude-mythos-5-2" => rate.(1),
      "us.anthropic.claude-mythos-5-2" => rate.(1.1),
      "bedrock/us-gov-west-1/anthropic.claude-mythos-5-2" => rate.(1.2)
    })

    usage = [model: "claude-mythos-5-2", input: 100, cached: 2000, created: 300, output: 40]
    claude(context.usage_dirs.claude, "mythos", [claude_line("mythos", now() - 60_000, usage)])
    summary(context)
  end

  step "their cost uses Mythos 5.2's Bedrock price", context do
    assert %{"costSource" => "modelPriced", "costUsd" => cost, "unpricedRecords" => 0} =
             bucket(context.usage, "claude", "claude-mythos-5-2")

    assert_in_delta cost, 100 * 8.0e-6 + 2000 * 2.0e-7 + 300 * 1.0e-5 + 40 * 4.0e-5, 1.0e-12
    context
  end

  step "the price table charges {string} more per token above 272,000 input tokens",
       %{args: [model]} = context do
    rates(context, %{
      "openai/#{model}" => %{
        "input_cost_per_token" => 2.0e-6,
        "output_cost_per_token" => 1.0e-5,
        "cache_read_input_token_cost" => 2.0e-7,
        "input_cost_per_token_above_272k_tokens" => 4.0e-6,
        "output_cost_per_token_above_272k_tokens" => 1.5e-5,
        "cache_read_input_token_cost_above_272k_tokens" => 4.0e-7
      }
    })
  end

  step "a turn on {string} sends 300,000 input tokens", %{args: [model]} = context do
    codex(context.usage_dirs.codex, "long", model, [
      codex_count(now() - 60_000, input: 300_000, cached: 100_000, output: 1000)
    ])

    context |> summary() |> Map.put(:long_model, model)
  end

  step "that request is priced at the long-context rate", context do
    assert %{"costSource" => "modelPriced", "costUsd" => cost} =
             bucket(context.usage, "codex", context.long_model)

    assert_in_delta cost, 200_000 * 4.0e-6 + 100_000 * 4.0e-7 + 1000 * 1.5e-5, 1.0e-9
    context
  end

  # A turn that says its own cost, beside one that does not, of a model without a price.
  step "a model has a small priced turn of 100 tokens and a large unpriced turn of 9,900 tokens",
       context do
    turn = &claude_line(&1, now() - 60_000, [model: "claude-mystery-9"] ++ &2)

    claude(context.usage_dirs.claude, "mixed", [
      turn.("small", input: 60, output: 40, cost: 0.0005),
      turn.("large", input: 900, cached: 8000, output: 1000)
    ])

    context
  end

  step "the user opens Usage and inspects that model's details", context do
    context = summary(context)
    Map.put(context, :inspected, bucket(context.usage, "claude", "claude-mystery-9"))
  end

  step "the unpriced token count is 9,900 rather than a record-share estimate", context do
    assert %{"unpricedTokens" => 9900, "unpricedRecords" => 1, "records" => 2} = context.inspected
    context
  end

  step "the cost per million tokens reflects only the 100 priced tokens", context do
    %{"costUsd" => cost, "totals" => totals, "unpricedTokens" => unpriced} = context.inspected

    # Reasoning is part of the output.
    tokens = totals |> Map.delete("reasoningTokens") |> Map.values() |> Enum.sum()
    assert tokens - unpriced == 100
    assert_in_delta cost / (tokens - unpriced) * 1_000_000, 5.0, 1.0e-9
    context
  end

  step "a Claude transcript records 400,000 five-minute cache-write tokens and 600,000 one-hour cache-write tokens",
       context do
    line =
      claude_line("cached", now() - 60_000,
        model: "claude-opus-4-5",
        input: 0,
        created: 1_000_000,
        output: 0
      )

    split = %{"ephemeral_5m_input_tokens" => 400_000, "ephemeral_1h_input_tokens" => 600_000}
    line = put_in(line, ["message", "usage", "cache_creation"], split)
    claude(context.usage_dirs.claude, "cached", [line])
    context
  end

  step "the model has a distinct 1-hour cache-write rate", context do
    rates(context, %{
      "anthropic/claude-opus-4-5" => %{
        "input_cost_per_token" => 5.0e-6,
        "output_cost_per_token" => 2.5e-5,
        "cache_creation_input_token_cost" => 6.25e-6,
        "cache_creation_input_token_cost_above_1hr" => 1.0e-5
      }
    })
  end

  step "the user views Claude Code usage cost", context do
    summary(context)
  end

  step "the 600,000 one-hour cache-write tokens are billed at the 1-hour rate and the 400,000 at the 5-minute rate",
       context do
    assert %{"costUsd" => cost, "totals" => %{"cacheCreationTokens" => 1_000_000}} =
             bucket(context.usage, "claude", "claude-opus-4-5")

    assert_in_delta cost, 600_000 * 1.0e-5 + 400_000 * 6.25e-6, 1.0e-9
    context
  end

  step "the cached daily rates omit a model that now has a published price", context do
    context |> snapshot(@rates, 2 * 3_600_000) |> rates(@new_model)
  end

  step "the MC scans usage of that model", context do
    context |> new_model_turn() |> summary()
  end

  step "the same scan uses the newly fetched price", context do
    assert_new_model_priced(context.usage)
    assert context.usage["pricing"]["status"] == "fresh"
    context
  end

  step "the MC refreshed prices for a missing model and still found no rate", context do
    fetches = :counters.new(1, [])

    World.put_app_env(:usage_rates_fetch, fn ->
      :counters.add(fetches, 1, 1)
      {:ok, @rates}
    end)

    context = context |> snapshot(@rates, 2 * 3_600_000) |> new_model_turn() |> summary()
    assert :counters.get(fetches, 1) == 1
    assert bucket(context.usage, "claude", "claude-new-1")["costSource"] == "unpriced"
    Map.put(context, :price_fetches, fetches)
  end

  step "another scan finds the same model before the next daily refresh", context do
    age_rates(23 * 3_600_000)

    claude(context.usage_dirs.claude, "newer", [
      claude_line("new-2", now() - 30_000, model: "claude-new-1", output: 10)
    ])

    summary(context)
  end

  step "it reuses the table without requesting it again", context do
    assert %{"records" => 2, "costSource" => "unpriced"} =
             bucket(context.usage, "claude", "claude-new-1")

    assert :counters.get(context.price_fetches, 1) == 1
    context
  end

  # --- saved totals -----------------------------------------------------------------------------

  step "the MC has saved usage records and prices", context do
    context = summary(context)
    assert Enum.all?(context.usage["buckets"], &(&1["costSource"] == "modelPriced"))

    # As after a restart, with a turn since that only a scan can find.
    ExUnit.Callbacks.stop_supervised!(HalC2.Usage)
    claude(context.usage_dirs.claude, "since", [claude_line("since", now(), output: 70)])
    Mc.ensure(HalC2.Usage)
    Map.put(context, :saved_usage, context.usage)
  end

  step "the user opens Usage during a history scan", context do
    context = context |> hold_scans() |> ask_usage("exact") |> scan_started()
    summary(context, Map.put(default_input(), "provisional", true))
  end

  # The scan is held until the next step, so an answer here is one that did not wait.
  step "the saved totals appear marked as refreshing", context do
    %{usage: usage, saved_usage: saved} = context
    assert usage["buckets"] == saved["buckets"]
    assert usage["pricing"] == saved["pricing"]
    assert [_, _, _] = usage["sources"]
    assert Enum.all?(usage["sources"], &(&1["refreshing"] == true))
    refute Enum.any?(saved["sources"], & &1["refreshing"])
    context
  end

  step "current totals replace them when the scan finishes", context do
    {{:ok, usage}, context} = context |> release_scan() |> await_usage("exact")
    assert output(usage, "claude") == output(context.saved_usage, "claude") + 70
    refute Enum.any?(usage["sources"], & &1["refreshing"])

    context = summary(context, Map.put(default_input(), "provisional", true))
    assert context.usage["buckets"] == usage["buckets"]
    context
  end

  # --- which models count -----------------------------------------------------------------------

  # The environment's whole history, in place of the Background's: "orbit-1" also ran in
  # Codex, so that naming its provider matters.
  step "turns on {string}, {string} and {string} in one environment",
       %{args: [first, second, third]} = context do
    for {_provider, dir} <- context.usage_dirs, do: File.rm_rf!(dir)
    at = now() - 60_000

    claude(context.usage_dirs.claude, "models", [
      claude_line("m1", at, model: first, input: 1, output: 10),
      claude_line("m2", at, model: second, input: 2, output: 20),
      claude_line("m3", at, model: third, input: 4, output: 40)
    ])

    codex(context.usage_dirs.codex, "models", first, [codex_count(at, input: 8, output: 80)])

    context
  end

  step "that environment's settings include only {string} from Claude",
       %{args: [model]} = context do
    write_settings(context, %{
      "usageModelFilter" => %{"include" => [%{"provider" => "claude", "model" => model}]}
    })
  end

  step "that environment's settings exclude {string}", %{args: [model]} = context do
    write_settings(context, %{"usageModelFilter" => %{"exclude" => [%{"model" => model}]}})
  end

  step "Usage excludes {string}", %{args: [model]} = context do
    write_settings(context, %{"usageModelFilter" => %{"exclude" => [%{"model" => model}]}})
  end

  step "the totals count only {string} from Claude", %{args: [model]} = context do
    assert counted(context.usage) == %{{"claude", model} => {1, 10}}
    context
  end

  step "the totals count only {string} and {string}", %{args: [first, second]} = context do
    assert counted(context.usage) == %{
             {"claude", first} => {1, 10},
             {"claude", second} => {2, 20},
             {"codex", first} => {8, 80}
           }

    context
  end

  step "one session ran turns on {string} and {string}", %{args: [kept, other]} = context do
    at = now() - 60_000

    claude(context.usage_dirs.claude, "mixed", [
      claude_line("x1", at, session: "mixed", model: kept, input: 100, output: 10),
      claude_line("x2", at + 1, session: "mixed", model: other, input: 1000, output: 100),
      claude_line("x3", at + 2, session: "mixed", model: kept, input: 200, output: 20)
    ])

    rates(context, %{
      "anthropic/#{kept}" => %{"input_cost_per_token" => 1.0e-3, "output_cost_per_token" => 1.0},
      "anthropic/#{other}" => %{"input_cost_per_token" => 5.0, "output_cost_per_token" => 5.0}
    })
  end

  step "the session's {string} tokens and cost are counted in full",
       %{args: [model]} = context do
    kept = bucket(context.usage, "claude", model)

    assert %{"records" => 2, "sessions" => 1, "costSource" => "modelPriced"} = kept
    assert %{"uncachedInputTokens" => 300, "outputTokens" => 30} = kept["totals"]
    assert_in_delta kept["costUsd"], 300 * 1.0e-3 + 30 * 1.0, 1.0e-9
    context
  end

  step "none of its {string} tokens are", %{args: [model]} = context do
    refute Enum.any?(context.usage["buckets"], &(&1["model"] == model))
    # The Background's Claude turn (500) and the kept ones.
    assert output(context.usage, "claude") == 500 + 30
    context
  end

  step "the model prices map {string} to {string}", %{args: [preview, model]} = context do
    at = now() - 60_000

    claude(context.usage_dirs.claude, "preview", [
      claude_line("v1", at, session: "a", model: preview, input: 100, output: 10),
      claude_line("v2", at, session: "b", model: model, input: 200, output: 20)
    ])

    context
    |> rates(%{
      "anthropic/#{preview}" => %{"input_cost_per_token" => 7.0, "output_cost_per_token" => 7.0},
      "anthropic/#{model}" => %{"input_cost_per_token" => 1.0e-3, "output_cost_per_token" => 1.0}
    })
    |> write_settings(%{"usageModelAliases" => %{preview => model}})
    |> Map.put(:preview, preview)
  end

  step("usage is summed", context, do: summary(context))

  step "the preview model's tokens and cost count under {string} at that model's price",
       %{args: [model]} = context do
    both = bucket(context.usage, "claude", model)
    assert %{"records" => 2, "sessions" => 2, "costSource" => "modelPriced"} = both
    assert %{"uncachedInputTokens" => 300, "outputTokens" => 30} = both["totals"]
    assert_in_delta both["costUsd"], 300 * 1.0e-3 + 30 * 1.0, 1.0e-9
    refute Enum.any?(context.usage["buckets"], &(&1["model"] == context.preview))
    Map.put(context, :mapped_to, model)
  end

  step "clearing the mapping lists the preview model on its own row again", context do
    context = context |> write_settings(%{"usageModelAliases" => %{}}) |> summary()
    own = bucket(context.usage, "claude", context.preview)
    assert %{"uncachedInputTokens" => 100, "outputTokens" => 10} = own["totals"]
    assert_in_delta own["costUsd"], 110 * 7.0, 1.0e-9

    assert %{"uncachedInputTokens" => 200, "outputTokens" => 20} =
             bucket(context.usage, "claude", context.mapped_to)["totals"]

    context
  end

  # --- helpers ----------------------------------------------------------------------------------

  # `{input, output}` of every provider's model in the totals.
  defp counted(usage) do
    Map.new(usage["buckets"], fn %{"totals" => totals} = bucket ->
      {{bucket["provider"], bucket["model"]},
       {totals["uncachedInputTokens"], totals["outputTokens"]}}
    end)
  end

  # Replaces top-level settings, as a client or an edited settings file does.
  defp write_settings(context, values) do
    {%{"settings" => settings, "version" => version}, context} =
      World.call!(context, "hal-c2.readSettings")

    {_, context} =
      World.call!(context, "hal-c2.writeSettings", %{
        "settings" => Map.merge(settings, values),
        "version" => version
      })

    context
  end

  defp new_model_turn(context) do
    claude(context.usage_dirs.claude, "new", [
      claude_line("new-1", now() - 60_000, model: "claude-new-1", output: 10)
    ])

    context
  end

  defp assert_new_model_priced(usage) do
    assert %{"costSource" => "modelPriced", "costUsd" => cost} =
             bucket(usage, "claude", "claude-new-1")

    assert_in_delta cost, (10 + 10) * 1.0e-6, 1.0e-12
  end

  # The prices the running MC holds, as if fetched `ms` earlier.
  defp age_rates(ms) do
    :sys.replace_state(HalC2.Usage, fn state ->
      update_in(state.rates.fetched_at_ms, &(&1 - ms))
    end)
  end

  # Where Claude, Codex and Grok keep their history unless an account says otherwise: the
  # scenario's own `~` (`HalC2.Test.Mc.provider_homes/1`).
  defp default_homes,
    do: for(name <- ~w(CLAUDE_CONFIG_DIR CODEX_HOME GROK_HOME), do: System.fetch_env!(name))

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
  # waiting behind the scan the test holds. One that came before the trace did is in the
  # mailbox, since the held scan reads none.
  defp queued(context) do
    usage = context.held_scan
    :erlang.trace(usage, true, [:receive, {:tracer, self()}])

    try do
      {:messages, waiting} = Process.info(usage, :messages)

      if not Enum.any?(waiting, &match?({:"$gen_call", _, {:summary, _, _}}, &1)),
        do:
          assert_receive({:trace, ^usage, :receive, {:"$gen_call", _, {:summary, _, _}}}, 30_000)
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
      JSON.encode!(%{
        # The MC compares it with the real clock, which `now/0` leaves around midnight.
        "fetchedAtMs" => System.system_time(:millisecond) - age_ms,
        "document" => rates
      })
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
      %{"type" => "session_meta", "payload" => Map.put_new(meta, "id", "codex-#{name}")}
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

  # A request's own record: with `id:` its response's id, and without one a request Codex
  # finished but wrote no `token_count` for.
  defp codex_request(at, opts) do
    %{
      "type" => "token_usage_record",
      "timestamp" => iso(at),
      "payload" => %{"response_id" => opts[:id], "usage" => codex_usage(opts)}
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
        "sessionId" => opts[:session] || "grok-#{prompt}-#{at}",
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
    Date.add(today(), -6) |> DateTime.new!(~T[00:00:00]) |> DateTime.to_unix(:millisecond)
  end

  defp now, do: System.system_time(:millisecond) - from_midnight()

  # Usage is counted per day, so records minutes apart belong to two days around midnight
  # UTC. A scenario that starts within ten minutes of one tells its time as before it:
  # whatever it calls minutes ago, and the scenario itself, then fall on one day.
  @day_ms 86_400_000
  @margin_ms 10 * 60_000
  defp from_midnight do
    with nil <- Process.get({__MODULE__, :from_midnight}) do
      into_day = rem(System.system_time(:millisecond), @day_ms)

      back =
        cond do
          into_day < @margin_ms -> into_day + @margin_ms
          into_day > @day_ms - @margin_ms -> into_day - (@day_ms - 2 * @margin_ms)
          true -> 0
        end

      Process.put({__MODULE__, :from_midnight}, back)
      back
    end
  end

  defp today, do: now() |> DateTime.from_unix!(:millisecond) |> DateTime.to_date()

  defp noon(days_ago) do
    Date.add(today(), -days_ago) |> DateTime.new!(~T[12:00:00]) |> DateTime.to_unix(:millisecond)
  end

  defp day(ms),
    do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_date() |> Date.to_iso8601()

  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
end
