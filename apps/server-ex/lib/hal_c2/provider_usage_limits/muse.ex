defmodule HalC2.ProviderUsageLimits.Muse do
  @moduledoc """
  Muse Code's quota (upstream #33800). There is no request that reads it: `muse serve`
  tells it to each thread it serves, as a `usage/changed` notification about the account:
  `%{"observedAtMs", "tier", "window" => %{"usedPercent", "windowDurationMins",
  "resetsAtMs"}, "weekly" => %{"usedPercent", "resetsAtMs"}}`.
  """

  @doc "The enabled Muse instances, whose reported limits are kept."
  def instances do
    for id <- HalC2.Acp.instances(),
        HalC2.Acp.driver(id) == "muse",
        HalC2.Acp.enabled?(id),
        do: id
  end

  @doc "A notification's `[ServerProviderUsageWindow]`: those it gives a percentage for."
  def windows(params) do
    window(params["window"], "session", "Session", params["window"]["windowDurationMins"]) ++
      window(params["weekly"], "weekly", "Weekly", 7 * 24 * 60)
  end

  defp window(%{"usedPercent" => used} = given, id, label, minutes) when is_number(used) do
    window = %{"id" => id, "kind" => id, "label" => label, "usedPercent" => used}

    window =
      if is_integer(minutes), do: Map.put(window, "windowDurationMins", minutes), else: window

    with ms when is_integer(ms) <- given["resetsAtMs"],
         {:ok, at} <- DateTime.from_unix(ms, :millisecond) do
      [Map.put(window, "resetsAt", DateTime.to_iso8601(at))]
    else
      _ -> [window]
    end
  end

  defp window(_given, _id, _label, _minutes), do: []
end
