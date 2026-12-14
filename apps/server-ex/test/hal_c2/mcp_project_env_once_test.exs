defmodule HalC2.McpProjectEnvOnceTest do
  # #2367: a turn on a trusted project whose `.mcp.json` uses `${VAR}` loads the
  # project environment once, for the provider's variables and the connectors both
  # (`HalC2.ProjectEnvironment.once/1`), and keeps none of it in the runtime.
  use ExUnit.Case, async: false

  alias HalC2.Test.{FakeAcp, Mc}
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Work"
  # Set by the project environment and used by no server: it must not outlive the turn.
  @unused "zz-project-only-2367"

  setup %{tmp_dir: dir} do
    count = Path.join(dir, "mise-runs")
    mise = Path.join(dir, "fake-mise")

    File.write!(mise, """
    #!/bin/sh
    echo run >> '#{count}'
    printf '%s' '{"LINT_BIN":"lint-mcp","UNUSED_SECRET":"#{@unused}"}'
    """)

    File.chmod!(mise, 0o755)

    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))

    %{id: id, root: root} = World.project(context, "shop")
    File.write!(Path.join(root, "mise.toml"), "")

    File.write!(
      Path.join(root, ".mcp.json"),
      JSON.encode!(%{"mcpServers" => %{"lint" => %{"command" => "${LINT_BIN}"}}})
    )

    World.put_app_env(:project_environment_commands, %{"mise" => mise})

    context =
      World.update_settings(context, %{
        "projectSettingsOverrides" => %{id => %{"projectEnvironment" => "auto"}}
      })

    %{context: context, count: count}
  end

  defp runs(count), do: count |> File.read!() |> String.split("\n", trim: true) |> length()

  # The params of the last `method` request the fake `name` read.
  defp sent(context, name, method) do
    context
    |> World.provider_log(name)
    |> Enum.map(& &1["in"])
    |> Enum.filter(&(is_map(&1) and &1["method"] == method))
    |> List.last()
    |> Map.fetch!("params")
  end

  # Nothing of the project environment stays in the runtime: not in its state, which
  # `HalC2.Subprocess.Durable` snapshots on hand-over, nor in its process.
  defp keeps_nothing(registry, context) do
    assert [{pid, _}] = Registry.lookup(registry, World.thread_id(context, @thread))
    refute inspect(:sys.get_state(pid), limit: :infinity, printable_limit: :infinity) =~ @unused
    {:dictionary, dictionary} = Process.info(pid, :dictionary)
    refute inspect(dictionary, limit: :infinity, printable_limit: :infinity) =~ @unused
  end

  test "a Codex turn loads it once", %{context: context, count: count} do
    context = context |> World.fake_providers() |> World.run_turns(@thread, "codex", ["hello"])

    assert runs(count) == 1

    assert get_in(sent(context, "codex", "thread/start"), [
             "config",
             "mcp_servers",
             "lint",
             "command"
           ]) ==
             "lint-mcp"

    keeps_nothing(HalC2.Codex.Registry, context)
  end

  test "an ACP turn loads it once", %{context: context, count: count} do
    context = context |> World.fake_providers() |> World.run_turns(@thread, "opencode", ["hello"])

    assert runs(count) == 1
    servers = sent(context, "acp", "session/new")["mcpServers"]
    assert [%{"command" => "lint-mcp"}] = Enum.filter(servers, &(&1["name"] == "lint"))
    keeps_nothing(HalC2.Acp.Registry, context)
  end

  test "a Muse turn loads it once", %{context: context, count: count} do
    Mc.ensure(HalC2.Mcp)

    context =
      context
      |> FakeAcp.install_muse(%{}, enabled: true)
      |> World.run_turns(@thread, "muse", ["hello"])

    assert runs(count) == 1
    keeps_nothing(HalC2.Muse.Registry, context)
  end
end
