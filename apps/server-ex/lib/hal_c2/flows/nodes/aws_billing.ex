defmodule HalC2.Flows.Nodes.AwsBilling do
  @moduledoc """
  `aws.billing`, the connector a flow reads AWS billing through: the five read-only
  operations of `HalC2.Aws.Billing`, with the MC's AWS connections
  (Settings → Integrations → AWS). Credentials never travel on an edge; its `requests`
  name a connection by id and the node signs in with it.

  Its settings name the connections and operations it may use; that is what it needs
  under `aws:read`, and the flow is held (`awaitingGrant`) until the user grants it
  (`flow.grant`). The grant is asked again before every call, so a revoke stops it at
  its next one, and a node refused anything fails rather than answer in part. What it
  asked AWS is counted on the run (`ctx.counts`): Cost Explorer charges $0.01 a request.

  So each node is held to a floor (`limits`, `HalC2.Flows.Meter`), asked before every
  Cost Explorer request, pages included: at most 60 requests an hour, and on its own (a
  schedule, an event) at most once every 30 minutes, the old AWS Budget plugin's least
  `pollMinutes`. The budget leaves an agent about a request a minute. Budgets and STS
  do not bill, and are not held.
  """
  @behaviour HalC2.Flows.NodeType
  import HalC2.Flows.NodeType

  alias HalC2.Aws.Billing

  @permission "aws:read"
  @billed ~w(ce:GetCostAndUsage ce:GetCostForecast ce:GetAnomalies)

  @impl true
  def spec do
    spec(%{
      "type" => "aws.billing",
      "label" => "AWS Cost Explorer",
      "description" =>
        "Reads AWS costs, forecasts, anomalies and budgets with the AWS connections it was granted.",
      "category" => "read",
      "role" => "step",
      "inputs" => [input("requests", "Requests", "list")],
      "outputs" => [
        output("answers", "Answers", "json"),
        output("identities", "Who it signed in as", "json")
      ],
      "config" => [
        setting("connections", "AWS connections", "list", %{
          "description" => "The AWS connections it may read with, by id."
        }),
        setting("ops", "Operations", "list", %{
          "description" => "The read-only operations it may ask.",
          "default" => Billing.ops()
        })
      ],
      "permissions" => [@permission],
      "limits" => %{
        "billed" => @billed,
        "unit" => "Cost Explorer requests",
        "requests" => 60,
        "windowMinutes" => 60,
        "minIntervalMinutes" => 30
      }
    })
  end

  @impl true
  def needs(config) do
    case strings(config["connections"]) do
      [] ->
        %{}

      connections ->
        ops =
          strings(Map.get(config, "ops", Billing.ops())) |> Enum.filter(&(&1 in Billing.ops()))

        %{@permission => %{"connections" => connections, "ops" => ops}}
    end
  end

  @impl true
  def consent(label, @permission, scope) do
    with_ = scope |> Map.get("connections", []) |> Enum.map(&HalC2.Aws.name/1) |> Enum.join(", ")
    "#{label || "AWS Cost Explorer"} may read billing data with #{with_}"
  end

  @impl true
  def run(%{"requests" => requests}, _config, ctx) when is_list(requests) do
    # Counted across the processes the requests are asked from.
    refused = :counters.new(1, [:atomics])
    # The first refusal past the node's floor, which the node fails with.
    {:ok, floor} = Agent.start_link(fn -> nil end)

    allowed? = fn connection, op ->
      ok? =
        ctx.allowed?.(@permission, "connections", connection) and
          ctx.allowed?.(@permission, "ops", op)

      unless ok?, do: :counters.add(refused, 1, 1)
      ok?
    end

    bill = fn op ->
      with {:error, why} = refused <- ctx.bill.(op) do
        Agent.update(floor, &(&1 || why))
        refused
      end
    end

    result = HalC2.Aws.billing(requests, allowed?, bill)
    if result["counts"] != %{}, do: ctx.counts.(result["counts"])
    past_floor = Agent.get(floor, & &1)
    Agent.stop(floor)

    cond do
      result["error"] ->
        {:error, result["error"]}

      past_floor ->
        {:error, past_floor}

      :counters.get(refused, 1) > 0 ->
        {:error, "This node is not granted all it asked for; grant it in the flow."}

      true ->
        {:ok, Map.take(result, ["answers", "identities"])}
    end
  end

  def run(_inputs, _config, _ctx), do: {:error, "Give it a list of requests."}

  defp strings(values) when is_list(values),
    do: values |> Enum.filter(&is_binary/1) |> Enum.uniq()

  defp strings(_), do: []
end
