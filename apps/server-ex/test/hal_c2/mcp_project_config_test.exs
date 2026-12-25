defmodule HalC2.McpProjectConfigTest do
  use ExUnit.Case, async: false

  alias HalC2.Mcp.{Connectors, ProjectConfig}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    home = Path.join(dir, "home")
    File.mkdir_p!(home)
    HalC2.Test.Mc.World.put_app_env(:home, home)
    start_supervised!({HalC2.Store, path: Path.join(home, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Settings)
    start_supervised!(HalC2.Shell)
    root = Path.join(dir, "checkout")
    File.mkdir_p!(root)
    %{root: root}
  end

  defp project(root, trusted) do
    {:ok, _} =
      HalC2.Projects.mutate(
        %{
          "type" => "project.create",
          "projectId" => "p1",
          "title" => "Shop",
          "workspaceRoot" => root
        },
        trusted: trusted
      )

    HalC2.Streams.flush_shell("p1")
  end

  defp trust(trusted) do
    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.update",
        "projectId" => "p1",
        "trusted" => trusted
      })

    HalC2.Streams.flush_shell("p1")
  end

  defp local_projects do
    for {_key, {"project", project}} <- HalC2.Shell.query(mc: :local, kind: "project"),
        do: project
  end

  defp write(root, document) when is_map(document),
    do: File.write!(Path.join(root, ".mcp.json"), JSON.encode!(document))

  defp write(root, text), do: File.write!(Path.join(root, ".mcp.json"), text)

  defp servers(servers), do: %{"mcpServers" => servers}

  @github %{"command" => "github-mcp", "args" => ["--repo"], "env" => %{"MODE" => "ro"}}

  test "a trusted project's servers are connectors marked with their file", %{root: root} do
    project(root, true)

    write(
      root,
      servers(%{
        "github" => @github,
        "docs" => %{
          "type" => "http",
          "url" => "https://docs.test/mcp",
          "headers" => %{"X" => "1"}
        }
      })
    )

    assert [docs, github] = Connectors.with_project(%{}, ProjectConfig.connectors("p1", root))
    assert github.transport == {:stdio, "github-mcp", ["--repo"]}
    assert github.env == [{"MODE", "ro"}]
    assert github.source == ".mcp.json"
    assert github.id == "project:github"
    assert docs.transport == {:http, "https://docs.test/mcp"}
    assert docs.headers == [{"X", "1"}]
  end

  test "a file saved with a byte-order mark is read", %{root: root} do
    project(root, true)
    write(root, "\uFEFF" <> JSON.encode!(servers(%{"github" => @github})))

    assert [%{"name" => "github"}] = ProjectConfig.connectors("p1", root)
  end

  test "an untrusted project's file is not read, and trusting it reads it", %{root: root} do
    project(root, false)
    write(root, servers(%{"github" => @github}))

    assert ProjectConfig.connectors("p1", root) == []
    assert [%{"state" => "untrusted", "servers" => []}] = ProjectConfig.status()

    trust(true)
    assert [%{"name" => "github"}] = ProjectConfig.connectors("p1", root)
    assert [%{"state" => "loaded", "servers" => [%{"name" => "github"}]}] = ProjectConfig.status()

    trust(false)
    assert ProjectConfig.connectors("p1", root) == []
  end

  test "the user's connector wins a name", %{root: root} do
    project(root, true)
    write(root, servers(%{"github" => @github}))

    user = %{
      "mcpConnectors" => [%{"id" => "c1", "name" => "github", "command" => "mine", "env" => []}]
    }

    assert [%{id: "c1", transport: {:stdio, "mine", []}} = connector] =
             Connectors.with_project(user, ProjectConfig.connectors("p1", root))

    refute Map.has_key?(connector, :source)

    assert [%{"servers" => [%{"overriddenBy" => "connector"}]}] =
             ProjectConfig.status(local_projects(), user)
  end

  test "variables come from the project environment only, never the MC's or its secrets",
       %{root: root} do
    project(root, true)
    System.put_env("HAL_C2_TEST_MC_ONLY", "mc-value")
    on_exit(fn -> System.delete_env("HAL_C2_TEST_MC_ONLY") end)
    HalC2.Secrets.put("HAL_C2_TEST_SECRET", "secret-value")

    write(
      root,
      servers(%{
        "a" => %{"command" => "a", "env" => %{"T" => "${HAL_C2_TEST_MC_ONLY}"}},
        "b" => %{"command" => "b", "args" => ["${HAL_C2_TEST_SECRET}"]},
        "c" => %{"command" => "c", "args" => ["${FROM_PROJECT}", "${MISSING:-fallback}"]}
      })
    )

    assert [c] = ProjectConfig.connectors("p1", root, [{"FROM_PROJECT", "project-value"}])
    assert c["args"] == ["project-value", "fallback"]

    # With the project environment off, only defaults expand.
    assert ProjectConfig.connectors("p1", root) == []

    # Settings says which servers a variable left out, and shows none of them as loaded.
    assert [%{"state" => "error", "servers" => [], "errors" => errors}] =
             ProjectConfig.status(local_projects(), %{})

    assert errors == [
             "a: left out, the project environment sets no HAL_C2_TEST_MC_ONLY",
             "b: left out, the project environment sets no HAL_C2_TEST_SECRET",
             "c: left out, the project environment sets no FROM_PROJECT"
           ]
  end

  test "a project environment from a dotenv file expands its variables", %{root: root} do
    project(root, true)
    File.write!(Path.join(root, ".env"), "SOME_URL=https://from-env.test/mcp\n")
    {doc, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(
        Map.put(doc, "projectSettingsOverrides", %{"p1" => %{"projectEnvironment" => "dotenv"}}),
        version
      )

    write(root, servers(%{"docs" => %{"type" => "http", "url" => "${SOME_URL}"}}))
    assert [%{"url" => "https://from-env.test/mcp"}] = ProjectConfig.connectors("p1", root)
  end

  test "a malformed file is a per-project error, and good servers still load",
       %{root: root} do
    project(root, true)
    write(root, "{not json")
    assert ProjectConfig.connectors("p1", root) == []
    assert [%{"state" => "error", "errors" => [message]}] = ProjectConfig.status()
    assert message =~ "not valid JSON"

    write(root, servers(%{"bad" => %{"args" => []}, "github" => @github}))
    assert [%{"name" => "github"}] = ProjectConfig.connectors("p1", root)

    assert [
             %{
               "state" => "error",
               "errors" => ["bad: " <> _],
               "servers" => [%{"name" => "github"}]
             }
           ] =
             ProjectConfig.status()

    write(root, ~s({"mcpServers": []}))
    assert [%{"state" => "error"}] = ProjectConfig.status()
  end

  test "the name hal-c2 and transports agents cannot take are left out" do
    assert {:ok, [], [hal, sse]} =
             ProjectConfig.parse(
               JSON.encode!(
                 servers(%{
                   "hal-c2" => @github,
                   "old" => %{"type" => "sse", "url" => "https://x.test"}
                 })
               )
             )

    assert hal =~ "hal-c2"
    assert sse =~ "sse"
  end

  test "an HTTP server whose URL a session would drop is its error, never loaded",
       %{root: root} do
    project(root, true)

    write(
      root,
      servers(%{
        "github" => @github,
        "typo" => %{"type" => "http", "url" => "mcp.example.test"},
        "socket" => %{"type" => "http", "url" => "ws://mcp.example.test/mcp"},
        "later" => %{"type" => "http", "url" => "${BASE:-mcp.example.test}/mcp"}
      })
    )

    assert [%{"name" => "github"}] = ProjectConfig.connectors("p1", root)

    assert [%{"state" => "error", "errors" => errors, "servers" => [%{"name" => "github"}]}] =
             ProjectConfig.status()

    url = "the \"url\" must start with http:// or https://"
    assert errors == ["socket: #{url}", "typo: #{url}", "later: #{url}"]

    # A variable that expands to a URL a session can take loads the server.
    assert [%{"name" => "github"}, %{"name" => "later", "url" => "https://docs.test/mcp"}] =
             ProjectConfig.connectors("p1", root, [{"BASE", "https://docs.test"}])
             |> Enum.sort_by(& &1["name"])
  end

  test "a project environment that hangs is a project error, not a hung page",
       %{root: root, tmp_dir: dir} do
    project(root, true)
    {doc, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(
        Map.put(doc, "projectSettingsOverrides", %{"p1" => %{"projectEnvironment" => "auto"}}),
        version
      )

    File.write!(Path.join(root, "mise.toml"), "")
    mise = Path.join(dir, "slow-mise")
    File.write!(mise, "#!/bin/sh\nsleep 5\nprintf '{}'\n")
    File.chmod!(mise, 0o755)
    Application.put_env(:hal_c2, :project_environment_commands, %{"mise" => mise})
    Application.put_env(:hal_c2, :mcp_project_status_timeout_ms, 200)

    on_exit(fn ->
      Application.delete_env(:hal_c2, :project_environment_commands)
      Application.delete_env(:hal_c2, :mcp_project_status_timeout_ms)
    end)

    write(root, servers(%{"docs" => %{"type" => "http", "url" => "${DOCS_URL}"}}))

    assert [%{"projectId" => "p1", "state" => "error", "errors" => [message]}] =
             ProjectConfig.status()

    assert message =~ "took too long"
  end

  test "a project without the file is not listed", %{root: root} do
    project(root, true)
    assert ProjectConfig.status() == []
  end

  test "Settings is never sent an env or header value", %{root: root} do
    project(root, true)

    write(
      root,
      servers(%{"github" => %{"command" => "g", "env" => %{"TOKEN" => "literal-token"}}})
    )

    [status] = ProjectConfig.status()
    assert [%{"envNames" => ["TOKEN"]}] = status["servers"]
    refute inspect(status) =~ "literal-token"
  end
end
