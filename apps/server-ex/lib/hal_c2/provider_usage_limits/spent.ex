defmodule HalC2.ProviderUsageLimits.Spent do
  @moduledoc """
  Whether a model selection's provider is out of usage, from what
  `HalC2.ProviderUsageLimits` last read and from turns stopped at their limit. Text
  generation skips such a provider, and new threads use the fallback model
  (`HalC2.Orchestration.NewThread`). Never waits on a reading, so any process may ask.
  """

  alias HalC2.ProviderUsageLimits

  @doc """
  Nil while the selection's model has usage left, or when nothing is known of it; else
  `{:until, resets_at}`: when it has usage again if nothing else is read before, an ISO
  time, or nil when no reading says.
  """
  @spec until(map | nil, DateTime.t()) :: nil | {:until, String.t() | nil}
  def until(selection, now \\ DateTime.utc_now())

  def until(%{"instanceId" => id} = selection, now) when is_binary(id) do
    windows = (ProviderUsageLimits.get(id) || %{})["windows"] || []
    stopped = ProviderUsageLimits.stopped(id, selection["model"])
    driver = HalC2.TextGeneration.driver(id)
    model = selection["model"] || ""

    spent? = fn at ->
      used_up?(stopped, at) or
        windows |> Enum.filter(&used_up?(&1, at)) |> blocks?(windows, driver, model)
    end

    # Two windows can be used up at once: usage is back at the first reset after which
    # none of those left stops the model.
    if spent?.(now) do
      free = [stopped | windows] |> resets(now) |> Enum.find(&(not spent?.(&1)))
      {:until, free && DateTime.to_iso8601(free)}
    end
  end

  def until(_selection, _now), do: nil

  @doc "The first time after `now` that a used-up window of any provider resets, or nil."
  @spec next_reset(DateTime.t()) :: DateTime.t() | nil
  def next_reset(now \\ DateTime.utc_now()),
    do: ProviderUsageLimits.windows() |> resets(now) |> List.first()

  defp resets(windows, now) do
    for(window <- windows, used_up?(window, now), at = reset(window), do: at)
    |> Enum.sort(DateTime)
  end

  defp used_up?(nil, _now), do: false

  # Windows that cannot be read say nothing.
  defp used_up?(window, now) do
    (window["usedPercent"] || 0) >= 100 and
      case reset(window) do
        nil -> true
        at -> DateTime.after?(at, now)
      end
  end

  defp reset(window) do
    case DateTime.from_iso8601((window || %{})["resetsAt"] || "") do
      {:ok, at, _} -> at
      _ -> nil
    end
  end

  # Which used-up windows stop `model`, as `exhaustedUsageWindow` upstream does.
  # The total decides only for a plan that does not report both of its pools.
  defp blocks?(exhausted, windows, "cursor", model) do
    ids = MapSet.new(exhausted, & &1["id"])
    reported = MapSet.new(windows, & &1["id"])
    pooled? = "apiPercentUsed" in reported and "autoPercentUsed" in reported
    api? = "apiPercentUsed" in ids

    # A unified plan's one allowance is read as the auto pool alone.
    unified? = MapSet.equal?(reported, MapSet.new(["autoPercentUsed"]))

    (not pooled? and "totalPercentUsed" in ids) or (unified? and "autoPercentUsed" in ids) or
      if model =~ ~r/^(auto|default|grok|composer)/,
        do: api? and "autoPercentUsed" in ids,
        else: api?
  end

  defp blocks?(exhausted, _windows, "antigravity", model) do
    family = pool(model)

    Enum.any?(exhausted, fn window ->
      pool = pool(window["id"])

      pool == nil or family == nil or pool == family or
        (pool == "3p" and family in ["claude", "gpt"])
    end)
  end

  # A plan spends credits (Codex) or extra usage (Claude) only past its plan windows,
  # so that cap stops only an account without them. A window scoped to one Claude
  # model stops only that model.
  defp blocks?(exhausted, windows, "codex", _model),
    do: blocks_past_plan?(exhausted, windows, "individual", ["primary", "secondary"])

  defp blocks?(exhausted, windows, "claudeAgent", model) do
    name = String.replace(model, ~r/[^a-z0-9]+/i, "_")

    exhausted
    |> Enum.reject(fn
      %{"id" => "seven_day_" <> scope} -> not String.contains?(name, scope)
      _ -> false
    end)
    |> blocks_past_plan?(windows, "monthly_spending", ["five_hour", "seven_day"])
  end

  defp blocks?(exhausted, _windows, "opencode", model) do
    go? = String.starts_with?(model, "opencode-go/")
    Enum.any?(exhausted, &(go? or not String.starts_with?(&1["id"], "go_")))
  end

  defp blocks?(exhausted, _windows, _driver, _model), do: exhausted != []

  defp blocks_past_plan?(exhausted, windows, cap, plan) do
    planned? = Enum.any?(windows, &(&1["id"] in plan))
    Enum.any?(exhausted, &(&1["id"] != cap or not planned?))
  end

  defp pool(name) do
    case Regex.run(~r/^(gemini|claude|gpt|3p)-/, name) do
      [_, pool] -> pool
      nil -> nil
    end
  end
end
