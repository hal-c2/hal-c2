defmodule HalC2.CodexLaunchBesideTest do
  # What Codex's launch arguments set stays beside what HAL-C2 gives a thread, and their
  # values are not kept in the thread's runtime, whose state is saved for the next MC.
  use ExUnit.Case, async: false

  alias HalC2.Codex.ThreadRuntime
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Launch"
  @args ~s(-c 'mcp_servers.launched={command="launched-mcp",env={KEY="sk-launch-1"}}' ) <>
          "--enable memories"
  @launched %{"command" => "launched-mcp", "env" => %{"KEY" => "sk-launch-1"}}

  defp hello(dir, settings) do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()

    Mc.ensure(HalC2.Mcp)

    context =
      context
      |> World.put_settings(
        Map.merge(%{"providers" => %{"codex" => %{"launchArgs" => @args}}}, settings)
      )
      |> World.launch_on(@thread, "codex", "hello")

    World.await_runs(context, @thread, ["completed"])
    context
  end

  defp connector(name),
    do: %{"id" => "c1", "name" => name, "transport" => "stdio", "command" => "docs-mcp"}

  defp opened(context) do
    for %{"in" => %{"method" => method}, "opened" => opened} <-
          World.provider_log(context, "codex"),
        do: {method, opened}
  end

  # An MCP app's request opens the thread again, with the settings kept from the first time.
  defp opened_twice(context) do
    assert ThreadRuntime.mcp_resume(World.thread_id(context, @thread)) == :ok
    assert [{"thread/start", opened}, {"thread/resume", opened}] = opened(context)
    opened
  end

  defp refute_kept(context) do
    {_pid, runtime} = World.codex_runtime(context, @thread)
    refute inspect(runtime, limit: :infinity, printable_limit: :infinity) =~ "sk-launch-1"
  end

  test "servers and features of the launch arguments are Codex's, and not kept", %{tmp_dir: dir} do
    context =
      hello(dir, %{"mcpConnectors" => [connector("docs")], "nativeSubagents" => "hal-c2"})

    assert %{"mcp_servers" => servers, "features" => features} = opened_twice(context)
    assert %{"launched" => @launched, "docs" => _, "hal-c2" => %{"url" => _}} = servers

    assert features ==
             %{
               "memories" => true,
               "multi_agent" => false,
               "multi_agent_v2" => false,
               "concurrent_reasoning_summaries" => true
             }

    refute_kept(context)
  end

  # Codex reads a dot in a key as a table within a table.
  test "a connector whose name has a dot is beside the launch arguments' servers",
       %{tmp_dir: dir} do
    context = hello(dir, %{"mcpConnectors" => [connector("do.cs")]})

    assert %{"mcp_servers" => servers} = opened_twice(context)
    assert servers |> Map.keys() |> Enum.sort() == ~w(do.cs hal-c2 hal-c2-direct launched)
    assert servers["launched"] == @launched
    refute_kept(context)
  end
end
