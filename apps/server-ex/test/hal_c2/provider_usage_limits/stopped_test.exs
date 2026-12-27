defmodule HalC2.ProviderUsageLimits.StoppedTest do
  # What a turn that stopped at its usage limit says of the provider (upstream #26234).
  use ExUnit.Case, async: false

  alias HalC2.ProviderUsageLimits, as: Limits
  alias HalC2.ProviderUsageLimits.Spent
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @model "gpt-5.4"
  @codex %{"instanceId" => "codex", "model" => @model}
  @claude %{"instanceId" => "claudeAgent", "model" => "haiku"}
  @later "2099-01-01T00:00:00.000Z"

  setup %{tmp_dir: dir} do
    support = Path.expand("../../support", __DIR__)
    log = Path.join(dir, "codex.log")
    limits = Path.join(dir, "limits.json")
    World.put_app_env(:home, dir)
    World.put_app_env(:codex_command, ["python3", Path.join(support, "fake_codex.py")])
    World.put_app_env(:claude_command, ["python3", Path.join(support, "fake_claude.py")])
    World.put_env("FAKE_CODEX_LOG", log)
    World.put_env("FAKE_CODEX_LIMITS_FILE", limits)
    World.put_env("FAKE_CODEX_CONSUME_LOG", Path.join(dir, "consumed"))
    write(limits, 20)

    start_supervised!(HalC2.Settings)
    start_supervised!(Limits)
    :ok = Limits.refresh([])
    %{limits: limits, checks: fn -> checks(log) end}
  end

  defp write(limits, percent) do
    window = %{"usedPercent" => percent, "windowDurationMins" => 300, "resetsAt" => 4_070_908_800}
    File.write!(limits, JSON.encode!(%{"limitId" => "codex", "primary" => window}))
  end

  defp checks(log) do
    log
    |> File.stream!()
    |> Enum.count(&(JSON.decode!(&1)["method"] == "account/rateLimits/read"))
  end

  # Answers once the casts before it are handled, their checks included.
  defp settled, do: :sys.get_state(Limits, 60_000)

  test "the instance is checked again at once", %{limits: limits, checks: checks} do
    assert Spent.until(@codex) == nil
    before = checks.()
    write(limits, 100)
    Limits.limit_reached("codex", @model, nil)
    settled()
    assert checks.() == before + 1
    assert [%{"usedPercent" => 100}] = Limits.get("codex")["windows"]
    assert Spent.until(@codex) == {:until, @later}

    # An instance that is not read, or gone, checks nothing.
    Limits.limit_reached("codex-gone", @model, nil)
    settled()
    assert checks.() == before + 1
  end

  test "turns that fail together share one check, and a later one has its own",
       %{checks: checks} do
    before = checks.()
    :ok = :sys.suspend(Limits)
    for _ <- 1..5, do: Limits.limit_reached("codex", @model, nil)
    :ok = :sys.resume(Limits)
    settled()
    assert checks.() == before + 1

    Limits.limit_reached("codex", @model, nil)
    settled()
    assert checks.() == before + 2
  end

  test "a reset the failure named holds over a check that still reads 20% or fails",
       %{limits: limits, checks: checks} do
    before = checks.()
    Limits.limit_reached("codex", @model, @later)
    settled()
    assert [%{"usedPercent" => 20}] = Limits.get("codex")["windows"]
    assert Spent.until(@codex) == {:until, @later}

    File.write!(limits, ~s("error"))
    Limits.limit_reached("codex", @model, @later)
    settled()
    assert checks.() == before + 2
    assert Spent.until(@codex) == {:until, @later}

    # Another model, or another instance, has not stopped.
    assert Spent.until(%{@codex | "model" => "gpt-5.5"}) == nil
    assert Spent.until(@claude) == nil
  end

  test "what shows the usage is back ends the stop" do
    stop = fn ->
      Limits.limit_reached("codex", @model, @later)
      settled()
      assert Limits.stopped("codex", @model)
    end

    # Settings watchers are told, so the sidebar's rows change with it.
    :ok = HalC2.Settings.watch(self())

    stop.()
    Limits.turn_completed("codex", "gpt-5.5")
    settled()
    assert Limits.stopped("codex", @model)
    Limits.turn_completed("codex", @model)
    settled()
    assert Limits.stopped("codex", @model) == nil

    stop.()

    assert {:ok, %{"outcome" => "reset"}} =
             Limits.consume_reset_credit(%{"instanceId" => "codex"})

    assert Limits.stopped("codex", @model) == nil

    stop.()

    {:ok, _} =
      HalC2.Settings.update(
        &Map.put(&1, "providerInstances", %{
          "codex" => %{"driver" => "codex", "displayName" => "Work"}
        })
      )

    settled()
    assert Limits.stopped("codex", @model) == nil

    flush()
    stop.()
    assert_receive {:hal_c2_providers_changed, _}, 5_000
  end

  defp flush do
    receive do
      _ -> flush()
    after
      0 -> :ok
    end
  end

  test "a service upgraded in place from before stops were kept checks and keeps them",
       %{checks: checks} do
    :ok = :sys.suspend(Limits)
    :sys.replace_state(Limits, &Map.delete(&1, :probed_at))
    :ok = :sys.change_code(Limits, Limits, 0, nil)
    :ok = :sys.resume(Limits)
    before = checks.()
    Limits.limit_reached("codex", @model, @later)
    settled()
    assert checks.() == before + 1
    assert Limits.stopped("codex", @model)
  end
end
