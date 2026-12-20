defmodule HalC2.Steps.Flows.Cluster do
  @moduledoc """
  Steps for `features/flows/cluster.feature`. The cluster is the one
  `HalC2.Steps.Connections.Cluster` starts ("a client connected to the first member"):
  this MC, the first member, and a peer running the whole MC, the second
  (`context.second`). The client follows each member's `flows` stream and names each
  call by the environment of the member it goes to, as the Flows page does. Flows the
  scenario made are `context.cluster_flows` (name → {member, id}); what the client
  holds of each member's `flows` is `context.flow_lists` (member → names).
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Flows
  alias HalC2.Test.{Mc, WsClient}
  alias HalC2.Test.Mc.World

  # The subscription ids of each member's `flows` and of the one flow followed.
  @lists %{first: 61, second: 62}
  @flow 63

  step "the flow {string} on the first member", %{args: [name]} = context do
    Mc.ensure(HalC2.Flows.Supervisor)
    {:ok, %{"id" => id}} = Flows.create(name)
    put_flow(context, name, :first, id)
  end

  step "the flow {string} on the second member", %{args: [name]} = context do
    {:ok, %{"id" => id}} = on_second(context, Flows, :create, [name])
    put_flow(context, name, :second, id)
  end

  step "the flow {string} on the second member, started by hand", %{args: [name]} = context do
    {:ok, %{"id" => id}} = on_second(context, Flows, :create, [name])

    {:ok, trigger} =
      on_second(context, Flows, :add_node, [
        %{"flowId" => id, "type" => "trigger.manual", "position" => %{"x" => 0, "y" => 0}}
      ])

    {:ok, _} = on_second(context, Flows, :set_enabled, [id, true])
    context |> put_flow(name, :second, id) |> Map.put(:trigger, trigger["id"])
  end

  step "it follows the flows of both members by their environments", context do
    context |> follow_list(:first) |> follow_list(:second)
  end

  step "it follows the second member's flows again", context do
    follow_list(context, :second)
  end

  step "the first member's flows hold {string} and not {string}",
       %{args: [held, not_held]} = context do
    assert held in context.flow_lists.first
    refute not_held in context.flow_lists.first
    context
  end

  step "the second member's flows hold {string} and not {string}",
       %{args: [held, not_held]} = context do
    assert held in context.flow_lists.second
    refute not_held in context.flow_lists.second
    context
  end

  step "it renames the flow {string} to {string} by the second member's environment",
       %{args: [name, new_name]} = context do
    {:second, id} = context.cluster_flows[name]
    payload = %{"flowId" => id, "name" => new_name}

    {_, client} =
      Mc.call!(World.client(context), context.second.environment, "flow.rename", payload)

    World.put_client(context, client)
  end

  step "it creates the flow {string} by the second member's environment",
       %{args: [name]} = context do
    {result, client} =
      Mc.call!(World.client(context), context.second.environment, "flow.create", %{
        "name" => name
      })

    context |> World.put_client(client) |> put_flow(name, :second, result["flowId"])
  end

  step "the second member has the flow {string}", %{args: [name]} = context do
    assert name in names(on_second(context, Flows, :list, []))
    context
  end

  step "the first member has no flow {string}", %{args: [name]} = context do
    refute name in names(Flows.list())
    context
  end

  step "it follows the flow {string} by the second member's environment",
       %{args: [name]} = context do
    {:second, id} = context.cluster_flows[name]

    {_rows, client} =
      follow(World.client(context), @flow, context.second.environment, Flows.stream_id(id))

    World.put_client(context, client)
  end

  step "it runs the flow {string} by the second member's environment",
       %{args: [name]} = context do
    {:second, id} = context.cluster_flows[name]
    payload = %{"flowId" => id, "nodeId" => context.trigger, "inputs" => %{}}

    {result, client} =
      Mc.call!(World.client(context), context.second.environment, "flow.runNow", payload)

    context |> World.put_client(client) |> Map.put(:run, result["runId"])
  end

  step "the run shows on the flow it follows", context do
    run = context.run

    shows? = fn frame ->
      frame["t"] == "events" and frame["id"] == @flow and
        Enum.any?(frame["events"], &match?([_, "flowRun", ^run, _, _], &1))
    end

    {_, client} = Mc.await(World.client(context), shows?, 30_000)
    World.put_client(context, client)
  end

  step "the client is told the second member's flows are unavailable", context do
    id = @lists.second
    lost? = &(&1 == %{"t" => "error", "id" => id, "reason" => "MC unavailable: noconnection"})
    {_, client} = Mc.await(World.client(context), lost?, 30_000)
    World.put_client(context, client)
  end

  step "the first member's flows still stream", context do
    {:ok, _} = Flows.create("Still here")
    id = @lists.first

    named? = fn frame ->
      frame["t"] == "events" and frame["id"] == id and
        Enum.any?(
          frame["events"],
          &match?([_, "flow", _, %{"s" => %{"name" => "Still here"}}, _], &1)
        )
    end

    {_, client} = Mc.await(World.client(context), named?, 30_000)
    World.put_client(context, client)
  end

  # --- helpers -------------------------------------------------------------------------

  defp put_flow(context, name, member, id),
    do: put_in(context, [Access.key(:cluster_flows, %{}), name], {member, id})

  defp on_second(context, module, fun, args),
    do: :erpc.call(context.second.mc, module, fun, args, 30_000)

  defp names(flows), do: Enum.map(flows, & &1["name"])

  defp environment(context, :first), do: context.mc.environment
  defp environment(context, :second), do: context.second.environment

  # Follows a member's `flows` by its environment and keeps the names it lists.
  defp follow_list(context, member) do
    {rows, client} =
      follow(World.client(context), @lists[member], environment(context, member), Flows.index())

    names = for ["flow", _id, %{"name" => name}] <- rows, do: name

    context
    |> World.put_client(client)
    |> put_in([Access.key(:flow_lists, %{}), member], names)
  end

  # Subscribes `id` to `stream` on the member serving `environment`, up to `live`.
  # Answers the rows its snapshot carried.
  defp follow(client, id, environment, stream) do
    shape = %{"type" => "stream", "environment" => environment, "stream" => stream}
    client = Mc.sub(client, id, shape)
    ended? = &(&1["id"] == id and &1["t"] in ["live", "error"])
    {last, before, client} = WsClient.recv_until(client, ended?, 30_000)
    assert last["t"] == "live", "the follow of #{stream} failed: #{inspect(last)}"
    rows = for %{"t" => "snapshot", "id" => ^id, "rows" => rows} <- before, row <- rows, do: row
    {rows, client}
  end
end
