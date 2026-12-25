defmodule HalC2.Plugins.PackageFlowsTest do
  use ExUnit.Case, async: true

  alias HalC2.Plugins.Package

  @moduletag :tmp_dir

  defp write(dir, contributes, files \\ %{}) do
    dir = Path.join(dir, "shipper")
    File.mkdir_p!(dir)

    File.write!(
      Path.join(dir, "plugin.json"),
      JSON.encode!(%{
        "id" => "shipper",
        "name" => "Shipper",
        "version" => "1",
        "description" => "Ships a flow.",
        "apiVersion" => 1,
        "permissions" => [%{"id" => "threads:create", "reason" => "The test."}],
        "contributes" => contributes
      })
    )

    for {path, text} <- files do
      File.mkdir_p!(Path.dirname(Path.join(dir, path)))
      File.write!(Path.join(dir, path), text)
    end

    dir
  end

  @flow JSON.encode!(%{
          "nodes" => [
            %{"id" => "go", "type" => "trigger.manual"},
            %{"id" => "ask", "type" => "agent.run", "config" => %{"prompt" => "Hi"}}
          ],
          "edges" => [
            %{
              "from" => %{"nodeId" => "go", "port" => "event"},
              "to" => %{"nodeId" => "ask", "port" => "in"}
            }
          ]
        })

  test "a manifest and a flow saved with a byte-order mark are read", %{tmp_dir: tmp} do
    flow = %{"id" => "hello", "name" => "Hello", "path" => "flows/hello.json"}
    dir = write(tmp, %{"flows" => [flow]}, %{"flows/hello.json" => "\uFEFF" <> @flow})
    manifest = Path.join(dir, "plugin.json")
    File.write!(manifest, "\uFEFF" <> File.read!(manifest))

    assert {:ok, %{package: %{"version" => "1"}}, _, _} = Package.read(dir)
    assert {:ok, _} = Package.read_flow(dir, "flows/hello.json")
  end

  test "a package ships flows and node types, read from its files", %{tmp_dir: tmp} do
    dir =
      write(
        tmp,
        %{
          "flows" => [%{"id" => "actions", "name" => "Actions", "path" => "flows/actions.json"}],
          "nodeTypes" => [
            %{"type" => "action", "label" => "Action", "permissions" => ["threads:create"]}
          ]
        },
        %{"flows/actions.json" => @flow}
      )

    assert {:ok, manifest, _, _} = Package.read(dir)
    assert [%{"id" => "actions"}] = manifest.package["contributes"]["flows"]
    assert {:ok, base} = Package.read_flow(dir, "flows/actions.json")
    assert Map.keys(base.nodes) == ["ask", "go"]
    assert [edge] = Map.values(base.edges)
    assert edge["to"] == %{"nodeId" => "ask", "port" => "in"}
  end

  test "a shipped flow that is missing, not JSON, or outside the package is refused", %{
    tmp_dir: tmp
  } do
    flows = fn path -> %{"flows" => [%{"id" => "a", "name" => "A", "path" => path}]} end

    assert {:error, message, _} = Package.read(write(tmp, flows.("flows/a.json")))
    assert message =~ "ships the flow \"a\""

    assert {:error, message, _} =
             Package.read(write(tmp, flows.("flows/a.json"), %{"flows/a.json" => "{"}))

    assert message =~ "not valid JSON"

    assert {:error, _, _} = Package.read(write(tmp, flows.("../a.json")))
  end

  test "a shipped flow whose own edges make a loop is refused, naming its file", %{tmp_dir: tmp} do
    loop =
      JSON.encode!(%{
        "nodes" => [
          %{"id" => "a", "type" => "text.template"},
          %{"id" => "b", "type" => "text.template"}
        ],
        "edges" => [
          %{
            "from" => %{"nodeId" => "a", "port" => "text"},
            "to" => %{"nodeId" => "b", "port" => "variables"}
          },
          %{
            "from" => %{"nodeId" => "b", "port" => "text"},
            "to" => %{"nodeId" => "a", "port" => "variables"}
          }
        ]
      })

    flows = %{
      "flows" => [%{"id" => "actions", "name" => "Actions", "path" => "flows/actions.json"}]
    }

    assert {:error, message, _} =
             Package.read(write(tmp, flows, %{"flows/actions.json" => loop}))

    assert message =~ ~s(ships the flow "actions", but flows/actions.json: Its edges make a loop)
  end

  test "a flow or node type declared twice is refused", %{tmp_dir: tmp} do
    twice = %{"id" => "a", "name" => "A", "path" => "a.json"}

    assert {:error, _, _} =
             Package.read(write(tmp, %{"flows" => [twice, twice]}, %{"a.json" => @flow}))

    type = %{"type" => "action", "label" => "Action"}
    assert {:error, _, _} = Package.read(write(tmp, %{"nodeTypes" => [type, type]}))
  end

  test "a global shortcut declared twice is refused, as the contract refuses it", %{tmp_dir: tmp} do
    shortcut = %{"id" => "capture", "label" => "Capture", "action" => "capture"}

    assert {:error, message, _} =
             Package.read(write(tmp, %{"globalShortcuts" => [shortcut, shortcut]}))

    assert message =~ "contributes.globalShortcuts[1].id must differ from the others"
  end

  test "a node type needing a permission the plugin does not ask for is refused", %{tmp_dir: tmp} do
    type = %{"type" => "post", "label" => "Post", "permissions" => ["slack:write"]}
    assert {:error, message, _} = Package.read(write(tmp, %{"nodeTypes" => [type]}))
    assert message =~ "slack:write"
  end

  # Regression: the plugin "trigger"'s node type "manual" was named as the core's
  # trigger.manual, which every flow then ran instead of the plugin's.
  test "a node type named as one of the core's is refused", %{tmp_dir: tmp} do
    dir = write(tmp, %{"nodeTypes" => [%{"type" => "manual", "label" => "Manual"}]})
    json = dir |> Path.join("plugin.json") |> File.read!() |> JSON.decode!()
    trigger = Path.join(tmp, "trigger")
    File.rename!(dir, trigger)
    File.write!(Path.join(trigger, "plugin.json"), JSON.encode!(%{json | "id" => "trigger"}))

    assert {:error, message, _} = Package.read(trigger)
    assert message =~ "trigger.manual"
  end

  test "a node type's name is a dotted identifier", %{tmp_dir: tmp} do
    assert {:error, _, _} =
             Package.read(write(tmp, %{"nodeTypes" => [%{"type" => "Bad Name", "label" => "X"}]}))
  end
end
