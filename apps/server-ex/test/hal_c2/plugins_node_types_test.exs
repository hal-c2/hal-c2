defmodule HalC2.PluginsNodeTypesTest do
  use ExUnit.Case, async: false

  alias HalC2.Plugins

  @moduletag :tmp_dir
  @moduletag capture_log: true

  setup %{tmp_dir: dir} do
    bundled = Application.fetch_env(:hal_c2, :bundled_plugins)

    on_exit(fn ->
      case bundled do
        {:ok, value} -> Application.put_env(:hal_c2, :bundled_plugins, value)
        :error -> Application.delete_env(:hal_c2, :bundled_plugins)
      end
    end)

    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :settings_check_ms, nil)
    Application.put_env(:hal_c2, :bundled_plugins, [])
    start_supervised!(HalC2.Settings)
    start_supervised!(Plugins)
    :ok
  end

  test "a running plugin's declared node types are named for it, and go when it stops" do
    package("typer")
    assert Plugins.node_types() == []

    assert {:ok, _} =
             Plugins.handle("enable", %{"id" => "typer", "acceptPermissions" => ["agentTools"]})

    assert [%{plugin_id: "typer", module: module, spec: spec}] = Plugins.node_types()
    assert module == HalC2PluginsNodeTypesTest.Typer.Echo
    assert spec["type"] == "typer.echo"
    assert spec["pluginId"] == "typer"
    # Cut to what its manifest declares for it.
    assert spec["permissions"] == ["agentTools"]
    assert Plugins.node_type("typer.echo") == hd(Plugins.node_types())
    # Listed by the module but not declared: not offered.
    assert Plugins.node_type("typer.hidden") == nil

    assert {:ok, _} = Plugins.handle("disable", %{"id" => "typer"})
    assert Plugins.node_types() == []
    assert Plugins.node_type("typer.echo") == nil
  end

  test "a running plugin's node type runs through the MC, and fails alone when it raises or its plugin is off" do
    package("typer")

    assert {:ok, _} =
             Plugins.handle("enable", %{"id" => "typer", "acceptPermissions" => ["agentTools"]})

    assert Plugins.run_node("typer.echo", %{"in" => 1}, %{}, %{}) == {:ok, %{"in" => 1}}

    assert {:error, reason} = Plugins.run_node("typer.echo", %{"raise" => true}, %{}, %{})
    assert reason =~ "echo broke"

    assert {:ok, _} = Plugins.handle("disable", %{"id" => "typer"})
    assert {:error, reason} = Plugins.run_node("typer.echo", %{"in" => 1}, %{}, %{})
    assert reason =~ "typer.echo"
  end

  test "a manifest declaring a node type with a permission the plugin does not ask for is refused" do
    package("greedy", ["slack:write"])
    assert {:ok, %{"plugins" => plugins}} = Plugins.handle("list", %{})
    plugin = Enum.find(plugins, &(&1["id"] == "greedy"))
    assert plugin["status"] == "error"
    assert plugin["error"] =~ "slack:write"
  end

  defp package(id, type_permissions \\ ["agentTools"]) do
    dir = Path.join([HalC2.Paths.data_dir(), "plugins", id])
    File.mkdir_p!(Path.join(dir, "mc"))

    File.write!(
      Path.join(dir, "plugin.json"),
      JSON.encode!(%{
        "id" => id,
        "name" => id,
        "version" => "1",
        "description" => "A package offering flow node types.",
        "apiVersion" => 1,
        "permissions" => [%{"id" => "agentTools", "reason" => "The test."}],
        "contributes" => %{
          "nodeTypes" => [
            %{"type" => "echo", "label" => "Echo", "permissions" => type_permissions}
          ]
        }
      })
    )

    File.write!(Path.join([dir, "mc", "typer.ex"]), """
    defmodule HalC2PluginsNodeTypesTest.#{Macro.camelize(id)}.Echo do
      def spec, do: %{"type" => "echo", "label" => "Echo", "permissions" => ["agentTools", "slack:write"]}
      def run(%{"raise" => true}, _config, _ctx), do: raise("echo broke")
      def run(inputs, _config, _ctx), do: {:ok, inputs}
    end

    defmodule HalC2PluginsNodeTypesTest.#{Macro.camelize(id)}.Hidden do
      def spec, do: %{"type" => "hidden", "label" => "Hidden"}
    end

    defmodule HalC2PluginsNodeTypesTest.#{Macro.camelize(id)} do
      @behaviour HalC2.Plugins.Extension
      def node_types, do: [__MODULE__.Echo, __MODULE__.Hidden]
    end
    """)

    Plugins.handle("rescan", %{})
  end
end
