defmodule HalC2.Flows.GrantsTest do
  use ExUnit.Case, async: true

  alias HalC2.Flows.Grants

  @read "aws:read"
  @prod %{"connections" => ["prod"], "ops" => ["ce:GetCostAndUsage"]}

  defp consent(node, _permission, %{"connections" => connections}),
    do: "#{node} may read billing data with #{Enum.join(connections, " and ")}"

  test "a new node that needs a grant holds the flow, with consent naming it" do
    needs = %{{"billing", @read} => @prod}

    assert [{"billing", @read, @prod}] = Grants.missing(needs, %{})

    assert %{"code" => "awaitingGrant", "reason" => reason} =
             Grants.hold(Grants.missing(needs, %{}), &consent/3)

    assert reason =~ "billing may read billing data with prod"
  end

  test "a grant covers a need that asks for no more" do
    grants =
      Grants.grant(%{}, "billing", @read, %{
        "connections" => ["staging", "prod"],
        "ops" => ["ce:GetCostAndUsage", "ce:GetAnomalies"]
      })

    assert Grants.missing(%{{"billing", @read} => @prod}, grants) == []
    assert Grants.hold([], &consent/3) == nil

    more = %{{"billing", @read} => %{@prod | "connections" => ["prod", "dev"]}}
    assert [{"billing", @read, _}] = Grants.missing(more, grants)
  end

  test "revoking a grant makes the node ask again and refuses what it does" do
    grants = Grants.grant(%{}, "billing", @read, @prod)
    assert Grants.allowed?(grants, "billing", @read, "connections", "prod")
    refute Grants.allowed?(grants, "billing", @read, "connections", "staging")

    grants = Grants.revoke(grants, "billing", @read)
    refute Grants.allowed?(grants, "billing", @read, "connections", "prod")
    assert [_] = Grants.missing(%{{"billing", @read} => @prod}, grants)
  end

  test "a node removed takes its grant with it" do
    grants = Grants.grant(%{}, "billing", @read, @prod)
    assert Grants.keep_nodes(grants, ["other"]) == %{}
  end

  test "scopes compare as sets" do
    assert Grants.scope(%{"ops" => ["b", "a", "a"], "none" => [], "connections" => "prod"}) ==
             %{"ops" => ["a", "b"], "connections" => ["prod"]}
  end
end
