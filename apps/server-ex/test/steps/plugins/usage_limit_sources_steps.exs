defmodule HalC2.Steps.Plugins.UsageLimitSources do
  @moduledoc """
  The generic usage-limit-source kind: fixture plugins (`acme-limits`,
  `other-limits`, `broken-limits` in `HalC2.Steps.Plugins.Fixtures`) report
  canned sources, and Limits shows what the aggregator pooled.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Steps.Plugins.Fixtures
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World
  alias HalC2.UsageLimitSources

  step "a running plugin that reports a usage limit source with a Codex account", context do
    context |> ensure() |> start("acme-limits")
  end

  step "a running plugin that reports a usage limit source", context do
    start_next(context)
  end

  step "two running plugins that each report a usage limit source", context do
    context |> ensure() |> start("acme-limits") |> start("other-limits")
  end

  step "a running plugin whose limits cannot be read", context do
    context |> ensure() |> start("broken-limits")
  end

  step "a running plugin that reports an account with a banked reset credit", context do
    Fixtures.probe()
    context = context |> ensure() |> start("acme-limits")
    :ok = UsageLimitSources.refresh()
    drain_reads(context)
  end

  step "no plugin that reports usage limit sources is running", context do
    context |> ensure()
  end

  step "the plugin's Codex account appears in limits", context do
    assert [%{"kind" => "acme-limits", "accounts" => [account]}] = context.sources

    assert %{
             "id" => "acme-limits-account",
             "driver" => "codex",
             "email" => "acme-limits@example.com"
           } =
             account

    assert [_ | _] = account["usageLimits"]["windows"]
    context
  end

  step "both sources appear in limits", context do
    ids = Enum.map(context.sources, & &1["id"])
    assert "acme-limits-source" in ids
    assert "other-limits-source" in ids
    context
  end

  step "the working plugin's source appears in limits", context do
    assert [%{"id" => "acme-limits-source"}] = context.sources
    context
  end

  step "the user uses that plugin account's reset credit", context do
    {reply, context} =
      World.call(context, "provider.consumeResetCredit", %{
        "sourceId" => "acme-limits-source",
        "accountId" => "acme-limits-account",
        "creditId" => "credit-1"
      })

    Map.put(context, :reply, reply)
  end

  step "the plugin redeems it", context do
    assert {:ok, %{"outcome" => "reset"}} = context.reply

    assert_received {:credit_redeemed, "acme-limits", "acme-limits-source", "acme-limits-account",
                     "credit-1"}

    context
  end

  step "its source is read again", context do
    assert_received {:limits_read, "acme-limits"}
    context
  end

  step "the user turns one plugin off", context do
    {_, context} = World.call!(context, "plugins.disable", %{"id" => "acme-limits"})
    # The plugin list changed; read again as the aggregator does on that news.
    :ok = UsageLimitSources.refresh()
    context
  end

  step "only the other plugin's source remains in limits", context do
    assert [%{"id" => "other-limits-source"}] = UsageLimitSources.current()
    context
  end

  defp ensure(context) do
    context = Fixtures.ensure(context)
    Mc.ensure(UsageLimitSources)
    context
  end

  defp start(context, id) do
    context = Fixtures.install(context, id)
    context = Fixtures.enable(context, id)
    Map.update(context, :limit_plugins, [id], &[id | &1])
  end

  # The first working source plugin a scenario has not started yet.
  defp start_next(context) do
    started = Map.get(context, :limit_plugins, [])
    id = if "acme-limits" in started, do: "other-limits", else: "acme-limits"
    context |> ensure() |> start(id)
  end

  defp drain_reads(context) do
    receive do
      {:limits_read, _} -> drain_reads(context)
    after
      0 -> context
    end
  end
end
