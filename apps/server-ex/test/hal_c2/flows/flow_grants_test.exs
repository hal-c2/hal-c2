defmodule HalC2.Flows.FlowGrantsTest do
  # The grant hold against the writes a plugin's update makes: a rebase goes through
  # `HalC2.Flows.Shipped.write/2`, and `Shipped.refresh/0` works out every flow's hold
  # again, which must keep a node's missing grant.
  use ExUnit.Case, async: false

  alias HalC2.Flows
  alias HalC2.Flows.Shipped

  @moduletag :tmp_dir
  @moduletag :capture_log

  @read "aws:read"
  @ops ["ce:GetCostAndUsage"]

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, dir)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, :home, previous),
        else: Application.delete_env(:hal_c2, :home)
    end)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Flows.Supervisor)

    {:ok, flow} = Flows.create("AWS costs")

    {:ok, node} =
      Flows.add_node(%{
        "flowId" => flow["id"],
        "type" => "aws.billing",
        "position" => %{"x" => 0, "y" => 0},
        "config" => %{"connections" => ["prod"], "ops" => @ops}
      })

    {:ok, _} =
      Flows.grant(%{
        "flowId" => flow["id"],
        "nodeId" => node["id"],
        "permission" => @read,
        "scope" => %{"connections" => ["prod"], "ops" => @ops}
      })

    assert Flows.get(flow["id"])["held"] == nil
    %{flow: flow["id"], node: node["id"]}
  end

  test "an update that makes the node need more holds the flow, and a refresh keeps it",
       %{flow: flow, node: node} do
    {:ok, _} =
      Shipped.write(flow, fn graph ->
        put_in(graph, [:nodes, node, "config", "connections"], ["prod", "staging"])
      end)

    assert %{"code" => "awaitingGrant", "missing" => [%{"nodeId" => ^node} = need]} =
             Flows.get(flow)["held"]

    assert need["scope"]["connections"] == ["prod", "staging"]

    :ok = Shipped.refresh()
    assert %{"code" => "awaitingGrant"} = Flows.get(flow)["held"]
  end

  test "a refresh lets go of a flow whose nodes have their grants", %{flow: flow} do
    :ok = Shipped.refresh()
    assert Flows.get(flow)["held"] == nil
  end

  test "removing the node takes its grant and the hold with it", %{flow: flow, node: node} do
    {:ok, _} = Flows.revoke(%{"flowId" => flow, "nodeId" => node, "permission" => @read})
    assert %{"code" => "awaitingGrant"} = Flows.get(flow)["held"]

    {:ok, _} = Flows.remove_nodes(%{"flowId" => flow, "nodeIds" => [node]})
    assert Flows.get(flow)["held"] == nil
    refute Flows.allowed?(flow, node, @read, "connections", "prod")
  end

  test "removing the node takes its billing meter with it", %{flow: flow, node: node} do
    limits = %{"billed" => @ops, "requests" => 3, "windowMinutes" => 60}
    :ok = Flows.bill(flow, node, "run-1", limits, true)
    assert %{^node => _} = meters(flow)

    {:ok, _} = Flows.remove_nodes(%{"flowId" => flow, "nodeIds" => [node]})
    assert meters(flow) == %{}
  end

  defp meters(flow),
    do: HalC2.StreamState.get(HalC2.Streams.state(Flows.stream_id(flow)), "flowMeter")

  # Found by HalC2.FlowGrantsStreamPropTest: an edit to the config the node already has
  # was committed as an `:unchanged` patch, which crashed the flow's stream.
  test "an edit that changes nothing leaves the node and its grant as they are",
       %{flow: flow, node: node} do
    config = %{"connections" => ["prod"], "ops" => @ops}

    assert {:ok, %{"config" => ^config}} =
             Flows.update_node(%{"flowId" => flow, "nodeId" => node, "config" => config})

    assert Flows.get(flow)["held"] == nil
    assert Flows.allowed?(flow, node, @read, "connections", "prod")
  end
end
