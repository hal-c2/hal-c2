defmodule HalC2.Steps.Providers.OpencodeUsage do
  @moduledoc """
  Steps for what OpenCode's own history adds to usage totals, in
  `features/providers/usage.feature`, `features/providers/opencode.feature` and
  `features/settings/usage.feature`, read by the
  OpenCode plugin the MC comes with (`plugins/opencode`). The histories are databases
  written as OpenCode writes them (`HalC2.Test.OpencodeHistory`), under the scenario's
  home.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Steps.Plugins.Fixtures
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World
  alias HalC2.Test.OpencodeHistory

  # The bare name has its maker's rate and a reseller's of its own beside OpenCode Go's.
  @model "deepseek-v9"
  @go_rates %{
    "deepseek/#{@model}" => %{"input_cost_per_token" => 1.0e-3, "output_cost_per_token" => 1.0e-3},
    "azure/#{@model}" => %{"input_cost_per_token" => 2.0e-3, "output_cost_per_token" => 2.0e-3},
    "opencode_go/#{@model}" => %{"input_cost_per_token" => 0.5, "output_cost_per_token" => 0.25}
  }

  step ~s(OpenCode recorded usage under providerID "opencode-go" for a model whose bare name has different reseller rates),
       context do
    rates(context, @go_rates)
    at = System.system_time(:millisecond)

    write(default_folder(), [
      {"go", at, reply("opencode-go", 100, 10)},
      # The same model from its maker, at the bare name's rate.
      {"maker", at, reply("deepseek", 1000, 100)}
    ])

    start(context)
  end

  step ~s(the MC prices that usage using the "opencode_go" rates rather than the bare model's rates),
       context do
    assert [%{"model" => @model, "records" => 2} = bucket] = opencode(context.usage)
    assert %{"uncachedInputTokens" => 1100, "outputTokens" => 110} = bucket["totals"]
    assert bucket["costSource"] == "modelPriced"
    assert_in_delta bucket["costUsd"], 100 * 0.5 + 10 * 0.25 + 1100 * 1.0e-3, 1.0e-9
    context
  end

  step "an OpenCode 2 session performed automatic or manual compaction with recorded token and cost usage",
       context do
    at = System.system_time(:millisecond)

    spent = fn input, output, cost ->
      %{
        "model" => %{"id" => @model, "providerID" => "deepseek"},
        "cost" => cost,
        "tokens" => %{
          "input" => input,
          "output" => output,
          "reasoning" => 0,
          "cache" => %{"read" => 0, "write" => 0}
        }
      }
    end

    OpencodeHistory.write(default_folder(), [
      {"session_message", "reply", "assistant", at, spent.(100, 10, 0.5)},
      {"session_message", "auto", "compaction", at + 1,
       Map.put(spent.(2000, 200, 0.25), "reason", "auto")},
      {"session_message", "manual", "compaction", at + 2,
       Map.put(spent.(40_000, 4000, 0.125), "reason", "manual")}
    ])

    start(context)
  end

  step("the MC computes usage totals for that session", context, do: summary(context))

  step "the compaction tokens and cost are included alongside assistant message usage",
       context do
    assert [%{"model" => @model, "records" => 3, "sessions" => 1} = bucket] =
             opencode(context.usage)

    assert %{"uncachedInputTokens" => 42_100, "outputTokens" => 4210} = bucket["totals"]
    assert bucket["costSource"] == "providerReported"
    assert_in_delta bucket["costUsd"], 0.5 + 0.25 + 0.125, 1.0e-12
    context
  end

  step "two OpenCode instances whose environments point at different data folders", context do
    rates(context, %{})
    at = System.system_time(:millisecond)
    home = Path.join(context.mc.home, "work")
    folders = %{home: Path.join(home, "opencode"), other: Path.join(context.mc.home, "other")}
    write(folders.home, [{"work", at, reply("deepseek", 1, 10)}])
    write(folders.other, [{"other", at, reply("deepseek", 2, 20)}])

    context
    |> instances(%{"XDG_DATA_HOME" => home}, %{"OPENCODE_DATA_DIR" => folders.other})
    |> start()
    |> Map.put(:opencode_folders, folders)
  end

  step "the history of both folders is counted", context do
    assert [%{"records" => 2, "totals" => totals}] = opencode(context.summary)
    assert %{"uncachedInputTokens" => 3, "outputTokens" => 30} = totals
    assert length(sources(context.summary)) == 2
    context
  end

  step "a folder both instances share is counted once", context do
    folder = context.opencode_folders.home

    context =
      context
      |> instances(
        %{"XDG_DATA_HOME" => Path.dirname(folder)},
        %{"OPENCODE_DATA_DIR" => folder, "XDG_DATA_HOME" => nil}
      )
      |> summary()

    assert [%{"records" => 1, "totals" => %{"outputTokens" => 10}}] = opencode(context.usage)
    assert [_] = sources(context.usage)
    context
  end

  # OpenCode's fork writes the earlier replies again, as they were, under ids of its own.
  step "an OpenCode fork copied earlier replies under new message IDs", context do
    rates(context, %{})
    now = System.system_time(:millisecond)

    said = fn id, session, at, input, cost ->
      data =
        Map.merge(reply("deepseek", input, 10), %{"cost" => cost, "time" => %{"created" => at}})

      {"message", id, nil, at, data, session}
    end

    OpencodeHistory.write(default_folder(), [
      said.("msg_1", "ses_original", now - 3000, 100, 0.5),
      said.("msg_2", "ses_original", now - 2000, 200, 0.25),
      said.("msg_3", "ses_fork", now - 3000, 100, 0.5),
      said.("msg_4", "ses_fork", now - 2000, 200, 0.25),
      said.("msg_5", "ses_fork", now - 1000, 4000, 0.125)
    ])

    start(context)
  end

  step("the user checks usage across both threads", context, do: summary(context))

  step "only requests after the fork add tokens and cost to the original totals", context do
    assert [%{"records" => 3, "sessions" => 2} = bucket] = opencode(context.usage)

    assert %{"uncachedInputTokens" => 4300, "outputTokens" => 30} = bucket["totals"]
    assert_in_delta bucket["costUsd"], 0.5 + 0.25 + 0.125, 1.0e-12
    context
  end

  # --- helpers ----------------------------------------------------------------------------

  # Where OpenCode keeps its history unless an instance says otherwise: the scenario's own
  # `~` (`HalC2.Test.Mc.Host.provider_homes/1`).
  defp default_folder, do: System.fetch_env!("OPENCODE_DATA_DIR")

  defp write(folder, replies),
    do:
      OpencodeHistory.write(
        folder,
        for({id, at, data} <- replies, do: {"message", id, nil, at, data})
      )

  # OpenCode writes a zero cost where it knows of none.
  defp reply(provider, input, output),
    do: %{
      "role" => "assistant",
      "providerID" => provider,
      "modelID" => @model,
      "cost" => 0,
      "tokens" => %{
        "input" => input,
        "output" => output,
        "reasoning" => 0,
        "cache" => %{"read" => 0, "write" => 0}
      }
    }

  defp rates(context, rates) do
    path = Path.join(context.mc.home, "opencode-rates.json")
    File.write!(path, JSON.encode!(rates))
    World.put_app_env(:usage_rates_url, path)
  end

  defp instances(context, first, second) do
    environment = &for({name, value} <- &1, value, do: %{"name" => name, "value" => value})

    World.update_settings(context, %{
      "providerInstances" => %{
        "opencode" => %{"driver" => "opencode", "environment" => environment.(first)},
        "opencode-two" => %{"driver" => "opencode", "environment" => environment.(second)}
      }
    })
  end

  # The plugin comes with the MC and is on until the user turns it off.
  defp start(context) do
    context = Fixtures.ensure(context)

    # Still listed as the provider it is first.
    assert %{"status" => "running", "kind" => "providerAdapter", "kinds" => kinds} =
             Fixtures.entry("opencode")

    assert "usageSource" in kinds
    Mc.ensure(HalC2.Usage)
    context
  end

  defp summary(context) do
    today = Date.utc_today()

    {usage, context} =
      World.call!(context, "server.getUsageSummary", %{
        "sinceDay" => Date.to_iso8601(Date.add(today, -3)),
        "untilDay" => Date.to_iso8601(Date.add(today, 1)),
        "timeZone" => "UTC"
      })

    Map.put(context, :usage, usage)
  end

  defp opencode(usage), do: Enum.filter(usage["buckets"], &(&1["provider"] == "opencode"))

  defp sources(usage),
    do: Enum.filter(usage["sources"], &(&1["fingerprint"]["provider"] == "opencode"))
end
