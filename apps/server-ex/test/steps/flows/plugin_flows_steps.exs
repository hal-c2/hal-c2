defmodule HalC2.Steps.Flows.PluginFlows do
  @moduledoc """
  Steps for `features/flows/plugin-flows.feature`: plugin packages that declare flow
  node types (`contributes.nodeTypes`) and ship flows (`contributes.flows`), written
  into the MC's plugins directory. A scenario builds the package up in
  `context.flow_package` and each step that changes it writes it again.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Steps.Plugins.Fixtures
  alias HalC2.Test.Mc.World

  # --- packages ------------------------------------------------------------------------

  defp package(context, id), do: get_in(context, [:flow_packages, id]) || blank(id)

  defp blank(id),
    do: %{id: id, permissions: [], declared: [], code: [], flows: [], files: %{}}

  defp put(context, %{id: id} = package) do
    context
    |> Map.update(:flow_packages, %{id => package}, &Map.put(&1, id, package))
    |> write(package)
  end

  defp write(context, package) do
    dir = Path.join([context.mc.home, "plugins", package.id])
    File.rm_rf!(dir)
    File.mkdir_p!(Path.join(dir, "mc"))

    manifest = %{
      "id" => package.id,
      "name" => package.id,
      "version" => "1",
      "description" => "Ships flow node types.",
      "apiVersion" => 1,
      "permissions" => for(p <- package.permissions, do: %{"id" => p, "reason" => "The test."}),
      "contributes" => %{
        "nodeTypes" =>
          for(
            {type, permissions} <- package.declared,
            do: %{
              "type" => type,
              "label" => String.capitalize(type),
              "permissions" => permissions
            }
          ),
        "flows" =>
          for(
            {id, path} <- package.flows,
            do: %{"id" => id, "name" => String.capitalize(id), "path" => path}
          )
      }
    }

    File.write!(Path.join(dir, "plugin.json"), JSON.encode!(manifest))
    File.write!(Path.join([dir, "mc", "#{package.id}.ex"]), source(package))

    for {path, text} <- package.files do
      File.mkdir_p!(Path.dirname(Path.join(dir, path)))
      File.write!(Path.join(dir, path), text)
    end

    Fixtures.rescan(Fixtures.ensure(context))
  end

  # One `HalC2.Flows.NodeType` module per type its code offers, and the extension
  # listing them.
  defp source(package) do
    base = "HalC2FlowPluginFixture.#{Macro.camelize(package.id)}"

    types =
      for {type, permissions} <- package.code do
        """
        defmodule #{base}.#{Macro.camelize(type)} do
          def spec, do: %{"type" => #{inspect(type)}, "label" => #{inspect(type)}, "permissions" => #{inspect(permissions)}}
          def run(inputs, _config, _ctx), do: {:ok, inputs}
        end
        """
      end

    modules =
      Enum.map_join(package.code, ", ", fn {type, _} -> "#{base}.#{Macro.camelize(type)}" end)

    Enum.join(types) <>
      """
      defmodule #{base} do
        @behaviour HalC2.Plugins.Extension
        def node_types, do: [#{modules}]
      end
      """
  end

  defp declare(context, id, type, permissions) do
    package = package(context, id)

    put(context, %{
      package
      | permissions: Enum.uniq(package.permissions ++ permissions),
        declared: package.declared ++ [{type, permissions}],
        code: package.code ++ [{type, permissions}]
    })
  end

  defp enable(context, id, accepted) do
    {_, context} =
      World.call!(context, "plugins.enable", %{"id" => id, "acceptPermissions" => accepted})

    assert %{"status" => "running"} = Fixtures.entry(id)
    context
  end

  # --- node types ----------------------------------------------------------------------

  step "a plugin {string} whose package declares the node type {string}",
       %{args: [id, type]} = context do
    declare(context, id, type, [])
  end

  step "a plugin {string} whose package declares the node type {string} needing {string}",
       %{args: [id, type, permission]} = context do
    declare(context, id, type, [permission])
  end

  step "a plugin {string} whose code offers the node type {string} without declaring it",
       %{args: [id, type]} = context do
    package = package(context, id)
    put(context, %{package | code: package.code ++ [{type, []}]})
  end

  step "its code says the node type {string} needs {string} and {string}",
       %{args: [type, a, b]} = context do
    [id] = Map.keys(context.flow_packages)
    package = package(context, id)
    code = Enum.map(package.code, fn {t, p} -> if t == type, do: {t, [a, b]}, else: {t, p} end)
    put(context, %{package | code: code})
  end

  step "the package asks for no {string} permission", %{args: [permission]} = context do
    [id] = Map.keys(context.flow_packages)
    package = package(context, id)
    put(context, %{package | permissions: package.permissions -- [permission]})
  end

  step "the plugin {string} offering the node type {string} is running",
       %{args: [id, type]} = context do
    context |> declare(id, type, []) |> enable(id, [])
  end

  step "the user enables the plugin {string}", %{args: [id]} = context do
    enable(context, id, package(context, id).permissions)
  end

  step "the user enables the plugin {string} accepting {string}",
       %{args: [id, permission]} = context do
    enable(context, id, [permission])
  end

  step "the user disables the plugin {string}", %{args: [id]} = context do
    {_, context} = World.call!(context, "plugins.disable", %{"id" => id})
    context
  end

  step "the MC looks for plugins", context do
    Fixtures.rescan(Fixtures.ensure(context))
  end

  step "the node type {string} is offered by the plugin {string}",
       %{args: [type, id]} = context do
    assert %{plugin_id: ^id, spec: %{"type" => ^type, "pluginId" => ^id}} =
             HalC2.Plugins.node_type(type)

    assert type in Enum.map(HalC2.Plugins.node_types(), & &1.spec["type"])
    context
  end

  step "no node type {string} is offered", %{args: [type]} = context do
    assert HalC2.Plugins.node_type(type) == nil
    refute type in Enum.map(HalC2.Plugins.node_types(), & &1.spec["type"])
    context
  end

  step "the node type {string} needs only {string}", %{args: [type, permission]} = context do
    assert %{spec: %{"permissions" => [^permission]}} = HalC2.Plugins.node_type(type)
    context
  end

  # --- shipped flows -------------------------------------------------------------------

  step "a plugin {string} whose package ships the flow {string} and the node type {string}",
       %{args: [id, flow, type]} = context do
    package = package(context, id)
    path = "flows/#{flow}.json"
    file = JSON.encode!(%{"nodes" => [%{"id" => "one", "type" => "#{id}.#{type}"}]})

    put(context, %{
      package
      | declared: package.declared ++ [{type, []}],
        code: package.code ++ [{type, []}],
        flows: package.flows ++ [{flow, path}],
        files: Map.put(package.files, path, file)
    })
  end

  step "the user lists the MC's plugins", context do
    {%{"plugins" => plugins}, context} = World.call!(context, "plugins.list", %{})
    Map.put(context, :listed_plugins, plugins)
  end

  step "the plugin {string} lists the flow {string} and the node type {string}",
       %{args: [id, flow, type]} = context do
    plugin = Enum.find(context.listed_plugins, &(&1["id"] == id))
    assert %{"flows" => flows, "nodeTypes" => types} = plugin["contributes"]
    assert flow in Enum.map(flows, & &1["name"])
    assert type in Enum.map(types, & &1["label"])
    context
  end

  step "a plugin {string} whose package ships the flow {string} from a file that is not there",
       %{args: [id, flow]} = context do
    package = package(context, id)
    put(context, %{package | flows: package.flows ++ [{flow, "flows/#{flow}.json"}]})
  end

  step "the plugin {string} is listed as not loading, naming the flow {string}",
       %{args: [id, flow]} = context do
    assert %{"status" => "error", "error" => error} = Fixtures.entry(id)
    assert error =~ ~s(the flow "#{flow}")
    context
  end

  step "the plugin {string} is listed as not loading, naming {string}",
       %{args: [id, fragment]} = context do
    assert %{"status" => "error", "error" => error} = Fixtures.entry(id)
    assert error =~ fragment
    context
  end
end
