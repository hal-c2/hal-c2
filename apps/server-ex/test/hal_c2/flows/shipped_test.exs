defmodule HalC2.Flows.ShippedTest do
  @moduledoc """
  A plugin's flow on a running MC, driven as clients drive it (`HalC2.Flows.Rpc`): made
  when its plugin starts, rebased when the plugin's package changes, held while a change
  no longer fits, and put back by `flow.node.reset`, `flow.reset` and `flow.duplicate`.
  """
  use ExUnit.Case, async: false

  alias HalC2.{Flows, Plugins, Streams}
  alias HalC2.Flows.{Rpc, Shipped}

  @moduletag :tmp_dir
  @moduletag capture_log: true

  @flow "plugin:shipper:actions"

  setup %{tmp_dir: dir} do
    bundled =
      Map.new([:bundled_plugins, :bundled_packages], &{&1, Application.fetch_env(:hal_c2, &1)})

    on_exit(fn ->
      for {key, value} <- bundled do
        case value do
          {:ok, value} -> Application.put_env(:hal_c2, key, value)
          :error -> Application.delete_env(:hal_c2, key)
        end
      end
    end)

    Application.put_env(:hal_c2, :home, Path.join(dir, "home"))
    Application.put_env(:hal_c2, :settings_check_ms, nil)
    Application.put_env(:hal_c2, :bundled_plugins, [])
    Application.put_env(:hal_c2, :bundled_packages, [])
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Settings)
    start_supervised!(Plugins)
    start_supervised!(Flows.Supervisor)
    :ok
  end

  test "a plugin's flow is made, rebased onto its update, held, and put back over the wire" do
    package(actions(ask("m1", "Answer in full.")))
    assert {:ok, _} = Plugins.handle("enable", %{"id" => "shipper", "acceptPermissions" => []})

    assert %{"enabled" => false, "held" => nil, "owner" => %{"pluginId" => "shipper"}} =
             Flows.get(@flow)

    assert {:ok, _} = rpc("node.update", %{"nodeId" => "ask", "config" => %{"prompt" => "Mine."}})
    assert stored("ask")["overrides"] == ["config.prompt"]
    # The plugin's value rides beside the user's, for the editor's ghost.
    assert stored("ask")["base"] == %{"config.prompt" => "Answer in full."}

    # An update keeps what the user changed and takes the rest.
    package(actions(ask("m2", "Answer briefly.")))
    assert %{"model" => "m2", "prompt" => "Mine."} = stored("ask")["config"]
    assert stored("ask")["base"] == %{"config.prompt" => "Answer briefly."}

    assert {:ok, %{"flowId" => copy}} = rpc("duplicate", %{"name" => "Mine"})

    # An update without the node the user changed holds the flow until it is reset.
    package(%{"nodes" => [vertex("go", "trigger.manual")], "edges" => []})
    assert %{"code" => "overrideConflict", "reason" => reason} = Flows.get(@flow)["held"]
    assert reason =~ "node ask"
    assert Flows.get(@flow)["held"]["nodeId"] == "ask"
    assert {:error, %{"_tag" => "FlowHeld"}} = rpc("runNow", %{})

    assert {:ok, _} = rpc("node.reset", %{"nodeIds" => ["ask"]})
    assert stored("ask") == nil
    assert Flows.get(@flow)["held"] == nil

    # A reset forgets every change; the copy is the user's and keeps theirs.
    package(actions(ask("m3", "Answer in full.")))
    assert {:ok, _} = rpc("node.update", %{"nodeId" => "ask", "label" => "Mine"})
    assert {:ok, _} = rpc("reset", %{})
    assert %{"label" => nil, "overrides" => [], "config" => %{"model" => "m3"}} = stored("ask")
    refute Map.has_key?(stored("ask"), "base")
    assert %{"config" => %{"prompt" => "Mine.", "model" => "m2"}} = stored("ask", copy)
    refute Map.has_key?(stored("ask", copy), "base")

    assert {:error, message} = Rpc.handle("reset", %{"flowId" => copy})
    assert message =~ "Only a plugin's flow"
  end

  # Regression: only a reset or a plugin's change worked a hold out again, so removing the
  # wire a hold named left the flow held.
  test "removing the wire a hold names lets the flow run" do
    package(%{
      "nodes" => [vertex("go", "trigger.manual"), ask("m1", "Answer in full.")],
      "edges" => [edge("go", "event", "ask", "prompt")]
    })

    assert {:ok, _} = Plugins.handle("enable", %{"id" => "shipper", "acceptPermissions" => []})
    assert %{"code" => "overrideConflict", "reason" => reason} = Flows.get(@flow)["held"]
    assert reason =~ "The plugin's wire from the trigger.manual node go"
    # A wire's conflict names no node, so the editor offers no node reset for it.
    refute Map.has_key?(Flows.get(@flow)["held"], "nodeId")

    [edge] = Map.keys(Shipped.full_graph(Streams.state(Flows.stream_id(@flow))).edges)
    assert {:ok, _} = rpc("edge.disconnect", %{"edgeIds" => [edge]})
    assert Flows.get(@flow)["held"] == nil
  end

  # Regression: a removed plugin's flows stayed, held as if the plugin were only off.
  test "removing a plugin deletes the flows it shipped and keeps the user's copy" do
    package(actions(ask("m1", "Answer in full.")))
    assert {:ok, _} = Plugins.handle("enable", %{"id" => "shipper", "acceptPermissions" => []})
    assert {:ok, %{"flowId" => copy}} = rpc("duplicate", %{"name" => "Mine"})

    assert {:ok, _} = Plugins.handle("disable", %{"id" => "shipper"})
    assert %{"code" => "pluginOff"} = Flows.get(@flow)["held"]

    # Regression: the refusal to put a flow back while its plugin is off had no tag.
    for {method, input} <- [{"reset", %{}}, {"node.reset", %{"nodeIds" => ["ask"]}}] do
      assert {:error, %{"_tag" => "FlowHeld", "hold" => %{"code" => "pluginOff"}}} =
               rpc(method, input)
    end

    File.rm_rf!(dir())
    assert {:ok, _} = Plugins.handle("rescan", %{})
    assert Flows.get(@flow) == nil
    assert %{"name" => "Mine"} = Flows.get(copy)
  end

  # Regression: the host's scan runs before flows start, so it prunes nothing, and flows'
  # boot did not either: a plugin removed while the MC was down left its flows, held.
  test "a plugin removed while the MC was down takes its flows with it as flows start" do
    package(actions(ask("m1", "Answer in full.")))
    assert {:ok, _} = Plugins.handle("enable", %{"id" => "shipper", "acceptPermissions" => []})
    assert {:ok, %{"flowId" => copy}} = rpc("duplicate", %{"name" => "Mine"})

    :ok = stop_supervised(Flows.Supervisor)
    :ok = stop_supervised(Plugins)
    File.rm_rf!(dir())

    # The host scans with no flows running: the flow is still here.
    start_supervised!(Plugins)
    assert "shipper" not in Plugins.installed()
    assert Flows.get(@flow)

    flows = start_supervised!(Flows.Supervisor)
    await_boot(flows)

    assert Flows.get(@flow) == nil
    assert %{"name" => "Mine"} = Flows.get(copy)
  end

  # A new flow's row takes its revision only once its graph is written, so a write the
  # store refuses leaves it without one, and the next refresh writes the graph.
  test "a plugin's flow whose graph was never written gets it on the next refresh" do
    package(actions(ask("m1", "Answer in full.")))
    assert {:ok, _} = Plugins.handle("enable", %{"id" => "shipper", "acceptPermissions" => []})
    shipped = stored("ask")

    assert {:ok, _} = Shipped.write(@flow, fn _ -> HalC2.Flows.Overrides.empty() end)

    Streams.transact(Flows.index(), :flow, fn state ->
      now = HalC2.StreamState.get(state, "flow")[@flow]
      next = put_in(now, ["owner", "revision"], nil)
      {[{"flow", @flow, HalC2.Patch.diff(now, next)}], :ok}
    end)

    assert stored("ask") == nil
    assert Shipped.refresh() == :ok
    # Written anew, so a node of its own revision (`HalC2.Flows.Live.bind/2`).
    assert %{"revision" => revision} = stored("ask")
    assert revision != shipped["revision"]
    assert Map.delete(stored("ask"), "revision") == Map.delete(shipped, "revision")
    assert is_binary(Flows.get(@flow)["owner"]["revision"])
  end

  # A plugin's own page (the planner's settings) edits the nodes its flow has, as the
  # canvas does: a change is the user's override, only what differs counts, and a reset
  # from either puts the plugin's value back.
  test "a plugin's page edits its flow's nodes as the user's changes" do
    package(actions(ask("m1", "Answer in full.")))
    assert {:ok, _} = Plugins.handle("enable", %{"id" => "shipper", "acceptPermissions" => []})
    host = HalC2.Plugins.Host

    edit = fn edits -> host.edit_flow("shipper", "actions", edits) end

    # The unchanged model is not a change.
    assert {:ok, _} =
             edit.([{:update, "ask", %{"config" => %{"model" => "m1", "prompt" => "Mine."}}}])

    assert %{"config" => %{"prompt" => "Mine."}, "overrides" => ["config.prompt"]} =
             stored("ask")

    assert {:ok, %{"ask" => %{"config" => %{"prompt" => "Mine."}}}} =
             host.flow_nodes("shipper", "actions")

    # An update of the plugin keeps it; the canvas's reset and the page's agree.
    package(actions(ask("m2", "Answer briefly.")))
    assert %{"model" => "m2", "prompt" => "Mine."} = stored("ask")["config"]
    assert {:ok, _} = edit.([{:reset, ["ask"]}])
    assert %{"config" => %{"prompt" => "Answer briefly."}, "overrides" => []} = stored("ask")

    # A node of the page's own, and its removal; a missing node refuses the whole edit.
    node = %{"id" => "mine", "type" => "shipper.x", "label" => "Mine", "config" => %{}}

    assert {:error, "A plugin adds only nodes of its own types" <> _} =
             edit.([{:add, %{node | "type" => "text.template"}}])

    assert {:error, %{"_tag" => "FlowNotFound"}} =
             edit.([{:update, "ask", %{"label" => "A"}}, {:update, "gone", %{"label" => "B"}}])

    assert stored("ask")["label"] == nil
    assert {:ok, _} = edit.([{:remove, ["brief"]}])
    assert {:ok, nodes} = host.flow_nodes("shipper", "actions")
    refute Map.has_key?(nodes, "brief")
    assert {:ok, _} = rpc("node.reset", %{"nodeIds" => ["brief"]})
    assert {:ok, %{"brief" => _}} = host.flow_nodes("shipper", "actions")

    # Edits decided from the nodes as the write finds them: the user's change is there
    # to keep, an answered error writes nothing, and the page still adds only its types.
    assert {:ok, _} = rpc("node.update", %{"nodeId" => "ask", "config" => %{"prompt" => "Hers."}})

    assert {:ok, _} =
             edit.(fn nodes ->
               if "config.prompt" in nodes["ask"]["overrides"],
                 do: [{:update, "ask", %{"label" => "Kept"}}],
                 else: [{:update, "ask", %{"config" => %{"prompt" => "Old."}}}]
             end)

    assert %{"label" => "Kept", "config" => %{"prompt" => "Hers."}} = stored("ask")
    assert {:error, "no"} = edit.(fn _nodes -> {:error, "no"} end)

    assert {:error, "A plugin adds only nodes of its own types" <> _} =
             edit.(fn _nodes -> [{:add, %{node | "type" => "text.template"}}] end)

    # Off, the plugin's flow is not put back from its page either.
    assert {:ok, _} = Plugins.handle("disable", %{"id" => "shipper"})
    assert {:error, %{"_tag" => "FlowHeld"}} = edit.([{:reset, ["ask"]}])
  end

  # Waits for flows' boot to end; a temporary child that ended is no longer listed.
  # The boot step starts the flows as it starts, and answers a call only once it has.
  defp await_boot(flows) do
    {_, start, _, _} = List.keyfind(Supervisor.which_children(flows), {Flows.Boot, :start}, 0)
    :sys.get_state(start)
  end

  defp rpc(method, input), do: Rpc.handle(method, Map.put_new(input, "flowId", @flow))

  defp stored(id, flow \\ @flow),
    do: Shipped.full_graph(Streams.state(Flows.stream_id(flow))).nodes[id]

  defp vertex(id, type, config \\ %{}),
    do: %{"id" => id, "type" => type, "config" => config, "position" => %{"x" => 0, "y" => 0}}

  defp ask(model, prompt),
    do: vertex("ask", "agent.run", %{"model" => model, "prompt" => prompt})

  defp edge(a, pa, b, pb),
    do: %{"from" => %{"nodeId" => a, "port" => pa}, "to" => %{"nodeId" => b, "port" => pb}}

  # A manual trigger feeding a template feeding `ask`.
  defp actions(ask) do
    %{
      "nodes" => [
        vertex("go", "trigger.manual"),
        vertex("brief", "text.template", %{"template" => "Plan."}),
        ask
      ],
      "edges" => [
        edge("go", "event", "brief", "variables"),
        edge("brief", "text", "ask", "prompt")
      ]
    }
  end

  defp dir, do: Path.join([HalC2.Paths.data_dir(), "plugins", "shipper"])

  # Writes the package `shipper` shipping `graph` as its flow `actions`, and rescans; a
  # changed file is a new revision.
  defp package(graph) do
    File.mkdir_p!(Path.join(dir(), "flows"))
    File.mkdir_p!(Path.join(dir(), "mc"))

    File.write!(Path.join([dir(), "mc", "shipper.ex"]), """
    defmodule HalC2FlowsShippedTest.Shipper do
      @behaviour HalC2.Plugins.Extension
      def node_types, do: []
    end
    """)

    File.write!(Path.join([dir(), "flows", "actions.json"]), JSON.encode!(graph))

    File.write!(
      Path.join(dir(), "plugin.json"),
      JSON.encode!(%{
        "id" => "shipper",
        "name" => "shipper",
        "version" => "1",
        "description" => "Ships a flow.",
        "apiVersion" => 1,
        "permissions" => [],
        "contributes" => %{
          "flows" => [%{"id" => "actions", "name" => "Actions", "path" => "flows/actions.json"}]
        }
      })
    )

    assert {:ok, _} = Plugins.handle("rescan", %{})
  end
end
