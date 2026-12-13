defmodule HalC2.Flows.Meter do
  @moduledoc """
  The floor of a node type that bills by the request, and the meter that holds each of
  its nodes to it. `aws.billing` is the first: Cost Explorer charges $0.01 a request.

  A type declares its floor as `limits` in its spec (`FlowNodeLimits`):

    * `"billed"`, what it asks that bills, by the names `ctx.counts` puts on the run;
    * `"requests"`, how many of those it may make in any `"windowMinutes"`;
    * `"minIntervalMinutes"`, how soon after the node last billed a run nobody asked
      for (a schedule, an event) may bill again.

  A run a person asked for (by hand) or an agent did (`trigger.mcpTool`) is held to
  the budget only, so an agent looking into a cost is not kept half an hour from its
  next call; it still moves the interval on, so a schedule right after it waits.

  The node asks `ctx.bill.(what)` before each request it makes, each page included,
  and the run refuses past the floor with a reason the run shows. The meter is a
  `flowMeter` entity on the flow's stream, one per node, decided there (`take/5` in
  `HalC2.Flows.bill/5`): the requests of one batch asked at once see each other's,
  every run after it does whatever fired it, and an MC restart keeps it.
  """

  @type limits :: %{optional(String.t()) => term}
  @type meter :: %{optional(String.t()) => term}

  @minute 60_000

  @doc "Now, in ms since the epoch: the clock the meter keeps (`:flow_meter_clock` in tests)."
  def now do
    case Application.get_env(:hal_c2, :flow_meter_clock) do
      nil -> System.os_time(:millisecond)
      clock -> clock.()
    end
  end

  @doc "Whether `what` bills under `limits`."
  def billed?(nil, _what), do: false
  def billed?(limits, what), do: what in Map.get(limits, "billed", [])

  @doc """
  Takes one billed request for run `run_id` at `now` (ms) from `meter` (nil before the
  node first billed): `{:ok, meter}` with the request counted, or `{:error, why}`.
  `asked?` is whether a person or an agent asked for the run, which the interval spares.
  The interval is checked on the run's first billed request only: the rest of its
  batch belongs to the same look.
  """
  @spec take(meter | nil, limits, String.t(), integer, boolean) ::
          {:ok, meter} | {:error, String.t()}
  def take(meter, limits, run_id, now, asked?) do
    meter = meter || %{}
    window = minutes(limits["windowMinutes"])
    at = Enum.filter(meter["at"] || [], &(&1 > now - window))
    first? = meter["runId"] != run_id
    interval = minutes(limits["minIntervalMinutes"])
    last = meter["lastAt"]
    budget = limits["requests"]

    cond do
      first? and not asked? and is_integer(last) and interval > 0 and now - last < interval ->
        {:error,
         "It last billed at #{clock(last)}; on its own it may bill at most every " <>
           "#{span(limits["minIntervalMinutes"])}, so not before #{clock(last + interval)}."}

      is_integer(budget) and budget > 0 and window > 0 and length(at) >= budget ->
        {:error,
         "It made its #{budget} #{unit(limits)} of the last " <>
           "#{span(limits["windowMinutes"])}; the next may go at #{clock(hd(at) + window)}."}

      true ->
        {:ok,
         %{
           "runId" => run_id,
           "lastAt" => if(first?, do: now, else: last),
           "at" => at ++ [now]
         }}
    end
  end

  @doc """
  The floor as the user reads it beside a grant's consent, or nil for a type without
  one: "At most 60 Cost Explorer requests an hour, and on its own at most once every
  30 minutes."
  """
  def sentence(nil), do: nil

  def sentence(limits) do
    budget =
      if is_integer(limits["requests"]) and is_integer(limits["windowMinutes"]),
        do: "at most #{limits["requests"]} #{unit(limits)} #{per(limits["windowMinutes"])}"

    interval =
      if is_integer(limits["minIntervalMinutes"]) and limits["minIntervalMinutes"] > 0,
        do: "on its own at most once every #{span(limits["minIntervalMinutes"])}"

    case Enum.reject([budget, interval], &is_nil/1) do
      [] -> nil
      parts -> (parts |> Enum.join(", and ") |> upcase_first()) <> "."
    end
  end

  defp minutes(n) when is_integer(n) and n > 0, do: n * @minute
  defp minutes(_), do: 0

  defp unit(limits), do: limits["unit"] || "billed requests"

  defp per(60), do: "an hour"
  defp per(minutes), do: "every #{span(minutes)}"

  defp span(60), do: "hour"
  defp span(1), do: "minute"
  defp span(minutes), do: "#{minutes} minutes"

  defp clock(ms) do
    ms |> DateTime.from_unix!(:millisecond) |> Calendar.strftime("%H:%M UTC")
  end

  defp upcase_first(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest
end
