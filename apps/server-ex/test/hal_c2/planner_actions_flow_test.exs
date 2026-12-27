defmodule HalC2.PlannerActionsFlowTest do
  @moduledoc """
  The planner keeps its actions from its `actions` flow and learns of the flow's changes
  from the flow's stream (`HalC2.Plugins.Host.watch_flow/2`): a canvas edit reaches the
  Planner page without the planner reading the flow for each plan it gives, and actions
  an older planner kept in its settings move to the flow when the flow is made, with no
  timer asking until then.
  """
  use ExUnit.Case, async: false

  alias HalC2.{Flows, Plugins}
  alias HalC2.Flows.{Rpc, Shipped}

  @moduletag :tmp_dir
  @moduletag capture_log: true

  @id "planner"
  @server HalC2Plugins.Planner
  @package Path.expand("../../../../plugins/planner", __DIR__)
  @flow Shipped.id(@id, "actions")

  setup %{tmp_dir: dir} do
    saved =
      Map.new(
        [:home, :settings_check_ms, :bundled_plugins, :bundled_packages],
        &{&1, Application.fetch_env(:hal_c2, &1)}
      )

    on_exit(fn ->
      for {key, value} <- saved do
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
    File.mkdir_p!(Path.join(HalC2.Paths.data_dir(), "plugins"))
    File.cp_r!(@package, Path.join([HalC2.Paths.data_dir(), "plugins", @id]))
    :ok
  end

  test "a canvas edit of an action reaches the Planner page, which is planned without reading the flow" do
    start_supervised!(Plugins)
    start_flows()
    enable()
    {:ok, _} = Plugins.subscribe_topic(self(), @id, "plan")

    {:ok, _} =
      Rpc.handle("node.update", %{
        "flowId" => @flow,
        "nodeId" => "validate",
        "label" => "Double-check",
        "config" => %{"scope" => "plan"}
      })

    plan = await_plan(&(action(&1, "validate")["label"] == "Double-check"))
    assert action(plan, "validate")["scope"] == "plan"

    # The planner answers from what it holds: its flow's stream, suspended, is not read.
    [{stream, _}] = Registry.lookup(HalC2.Streams.Registry, Flows.stream_id(@flow))
    :ok = :sys.suspend(stream)

    try do
      assert %{"label" => "Double-check", "scope" => "plan"} =
               action(GenServer.call(@server, :plan), "validate")
    after
      :sys.resume(stream)
    end
  end

  test "actions kept in the settings move to the flow when it is made, with no timer until then" do
    # An older planner, enabled, kept its actions in its settings.
    config = %{
      "enabled" => true,
      "granted" => permissions(),
      "settings" => %{"actions" => %{"validate" => %{"label" => "Old check"}}}
    }

    {settings, version} = HalC2.Settings.get()
    plugins = Map.put(settings["plugins"] || %{}, @id, config)
    {:ok, _} = HalC2.Settings.put(Map.put(settings, "plugins", plugins), version, :host)

    # Every timer a process started from here sets, the planner's among them.
    :erlang.trace_pattern({:erlang, :send_after, :_}, true, [:local])
    :erlang.trace(:new_processes, true, [:call])

    on_exit(fn ->
      :erlang.trace(:all, false, [:call])
      :erlang.trace_pattern({:erlang, :send_after, :_}, false, [:local])
    end)

    # The MC starts as it does: the plugins, then flows.
    start_supervised!(Plugins)
    :sys.get_state(Plugins, 60_000)
    planner = Process.whereis(@server)
    :sys.get_state(planner)
    :erlang.trace(:new_processes, false, [:call])
    {:ok, _} = Plugins.subscribe_topic(self(), @id, "plan")

    # No flow yet: the planner offers the old actions and watches for the flow.
    held = :sys.get_state(@server)
    assert held.actions == nil
    assert is_reference(held.actions_watch)
    assert held.actions_moved == false

    start_flows()
    # The plan offers the flow's actions, the old label among them.
    await_plan(&(action(&1, "validate")["label"] == "Old check" and length(&1["actions"]) > 1))

    {:ok, nodes} = HalC2.Plugins.Host.flow_nodes(@id, "actions")
    assert nodes["validate"]["label"] == "Old check"
    assert nodes["validate"]["overrides"] == ["label"]
    assert :sys.get_state(@server).actions_moved

    # The only timer the planner set is its poll.
    ref = :erlang.trace_delivered(planner)
    assert_receive {:trace_delivered, ^planner, ^ref}
    assert timers(planner) |> Enum.reject(&(&1 == :poll)) == []
  end

  test "a flow made but not yet written leaves the old actions to move once its nodes are there" do
    legacy(%{"validate" => %{"label" => "Old check"}})
    start_supervised!(Plugins)
    :sys.get_state(Plugins, 60_000)
    :sys.get_state(@server)
    {:ok, _} = Plugins.subscribe_topic(self(), @id, "plan")

    # The MC has made the flow's row, as `Shipped` does first, and not its nodes yet,
    # when the planner reads it.
    at = HalC2.Orchestration.Entities.now()

    row = %{
      "id" => @flow,
      "name" => "Actions",
      "enabled" => false,
      "concurrency" => 1,
      "owner" => %{
        "type" => "plugin",
        "pluginId" => @id,
        "flowId" => "actions",
        "revision" => nil
      },
      "held" => nil,
      "createdAt" => at,
      "updatedAt" => at
    }

    HalC2.Streams.transact(Flows.index(), :flow, fn _ ->
      {[{"flow", @flow, HalC2.Patch.diff(nil, row)}], :ok}
    end)

    send(@server, {:hal_c2_stream, "flow:plugin:planner:actions", {:changed, 0}})
    read = :sys.get_state(@server)
    assert read.actions == %{}
    refute read.actions_moved

    # Writing the nodes is a change of the flow: the old label moves then.
    start_flows()
    await_plan(&(action(&1, "validate")["label"] == "Old check" and length(&1["actions"]) > 1))
    {:ok, nodes} = HalC2.Plugins.Host.flow_nodes(@id, "actions")
    assert nodes["validate"]["overrides"] == ["label"]
    assert :sys.get_state(@server).actions_moved
  end

  test "a canvas edit written while the old actions move is kept" do
    legacy(%{"validate" => %{"prompt" => "Old prompt"}})
    start_supervised!(Plugins)
    :sys.get_state(Plugins, 60_000)
    planner = Process.whereis(@server)
    :sys.get_state(planner)

    # The flow is written while the planner waits, so the move comes after.
    :ok = :sys.suspend(planner)
    start_flows()
    [{stream, _}] = Registry.lookup(HalC2.Streams.Registry, Flows.stream_id(@flow))
    :erlang.trace(stream, true, [:receive])
    on_exit(fn -> :erlang.trace(:all, false, [:receive]) end)
    :ok = :sys.suspend(stream)

    # The planner reads the flow; before the stream answers, the user's canvas edit of
    # the same prompt is next in line, ahead of the planner's write.
    :ok = :sys.resume(planner)
    assert_receive {:trace, ^stream, :receive, {:"$gen_call", {^planner, _}, :state}}, 5_000

    canvas =
      Task.async(fn ->
        Rpc.handle("node.update", %{
          "flowId" => @flow,
          "nodeId" => "validate",
          "config" => %{"prompt" => "Canvas prompt"}
        })
      end)

    canvas_pid = canvas.pid
    assert_receive {:trace, ^stream, :receive, {:"$gen_call", {^canvas_pid, _}, _}}, 5_000
    :ok = :sys.resume(stream)
    assert {:ok, _} = Task.await(canvas)
    assert :sys.get_state(planner).actions_moved

    {:ok, nodes} = HalC2.Plugins.Host.flow_nodes(@id, "actions")
    assert nodes["validate"]["config"]["prompt"] == "Canvas prompt"
  end

  test "an action the canvas left without a prompt does not keep the settings from saving others" do
    start_supervised!(Plugins)
    start_flows()
    enable()

    {:ok, _} =
      Rpc.handle("node.update", %{
        "flowId" => @flow,
        "nodeId" => "validate",
        "config" => %{"prompt" => ""}
      })

    assert {:ok, _} = save_actions(%{"actions" => %{"reschedule" => %{"label" => "Replan"}}})
    {:ok, nodes} = HalC2.Plugins.Host.flow_nodes(@id, "actions")
    assert nodes["reschedule"]["label"] == "Replan"

    # The action the save touches is still checked.
    assert {:error, %{"message" => error}} =
             save_actions(%{"actions" => %{"validate" => %{"label" => "Double-check"}}})

    assert error =~ "the prompt of Double-check cannot be empty"
  end

  # An older planner, enabled, kept `actions` in its settings.
  defp legacy(actions) do
    config = %{
      "enabled" => true,
      "granted" => permissions(),
      "settings" => %{"actions" => actions}
    }

    {settings, version} = HalC2.Settings.get()
    plugins = Map.put(settings["plugins"] || %{}, @id, config)
    {:ok, _} = HalC2.Settings.put(Map.put(settings, "plugins", plugins), version, :host)
  end

  defp save_actions(input),
    do: Plugins.handle("call", %{"id" => @id, "method" => "saveActions", "input" => input}, [])

  # Flows start, and their boot, which makes the running plugins' flows, ends: the boot
  # step answers a call only once it has started them.
  defp start_flows do
    start_supervised!(Flows.Supervisor)

    {_, boot, _, _} =
      List.keyfind(Supervisor.which_children(Flows.Supervisor), {Flows.Boot, :start}, 0)

    :sys.get_state(boot)
  end

  defp enable do
    {:ok, _} = Plugins.handle("rescan", %{})
    {:ok, _} = Plugins.handle("enable", %{"id" => @id, "acceptPermissions" => permissions()})
    :sys.get_state(@server)
  end

  defp permissions do
    Path.join(@package, "plugin.json")
    |> File.read!()
    |> JSON.decode!()
    |> Map.fetch!("permissions")
    |> Enum.map(& &1["id"])
  end

  # The plans the planner publishes until one is `fun`'s.
  defp await_plan(fun) do
    assert_receive {:hal_c2_plugin_topic, _, @id, "plan", plan}, 5_000
    if fun.(plan), do: plan, else: await_plan(fun)
  end

  defp action(plan, id), do: Enum.find(plan["actions"], &(&1["id"] == id))

  # The messages of the timers `pid` set, from the trace.
  defp timers(pid) do
    receive do
      {:trace, ^pid, :call, {:erlang, :send_after, [_time, _dest, message | _]}} ->
        [message | timers(pid)]

      {:trace, _, :call, _} ->
        timers(pid)
    after
      0 -> []
    end
  end
end
