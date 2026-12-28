defmodule HalC2.CodexMcpNoticeTest do
  use ExUnit.Case, async: false

  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Search"

  # Found by prop/hal_c2/codex_mcp_notice_prop_test.exs: the second failure took the id of
  # the first one's notice, and was never shown.
  test "a server tried again in the same turn that fails again is said again", %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()
      |> World.launch_on(@thread, "codex", "wait for me")

    World.await_running(context, @thread)

    for {status, error} <- [
          {"failed", "timed out"},
          {"failed", "timed out"},
          {"starting", nil},
          {"failed", "no such command"}
        ] do
      World.codex_notify(context, @thread, "mcpServer/startupStatus/updated", %{
        "name" => "docs",
        "status" => status,
        "error" => error
      })
    end

    {pid, _} = World.codex_runtime(context, @thread)
    :ok = GenServer.call(pid, :settle)

    said =
      for %{"type" => "system_notice"} = item <-
            StreamState.list(World.state(context, @thread), "turn-item"),
          do: {item["title"], item["message"]}

    title = "MCP server docs failed to start"
    assert Enum.sort(said) == [{title, "no such command"}, {title, "timed out"}]
  end
end
