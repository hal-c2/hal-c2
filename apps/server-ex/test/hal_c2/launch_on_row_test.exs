defmodule HalC2.LaunchOnRowTest do
  # `World.launch_on/5` hands a scenario step a thread MCP thread tools can find: they
  # look a thread up by its sidebar row, which the stream writes a debounce after launch.
  use ExUnit.Case, async: false

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir

  test "a thread launched with launch_on is readable over MCP straight away", %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()
      |> World.create_thread("Reader", "shop")
      |> World.launch_on("Subject", "codex", "wait for the forecast")

    id = World.thread_id(context, "Subject")

    # Not awaited: the row is there the moment the launch returns, not a debounce later.
    assert {_kind, _row} = HalC2.Shell.row(node(), id)

    assert {:ok, %{"items" => [%{"text" => "wait for the forecast"} | _]}} =
             World.mcp_tool(context, "Reader", "hal_c2_thread_read", %{
               "threadId" => id,
               "view" => "activity"
             })
  end
end
