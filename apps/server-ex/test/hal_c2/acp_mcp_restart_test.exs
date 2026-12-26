defmodule HalC2.Acp.McpRestartTest do
  # An agent that reaches the HAL-C2 tools over its own connection (MCP over ACP) outlives
  # an MC that stops, and no socket closes on it: a tool call the restart cut off went
  # unanswered, and the agent waited on it for good (upstream #24538).
  use ExUnit.Case, async: false

  alias HalC2.Orchestration.Recovery
  alias HalC2.Test.AcpFixtures, as: Acp
  alias HalC2.Test.{Env, Mc, StateWait}
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir

  test "a call the restart cut off is answered once, and its connection goes on",
       %{tmp_dir: dir} do
    ctx =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> Acp.ready()
      |> Acp.publish()
      |> Acp.run_as("acme", "acme")
      |> Acp.run_as("other", "other")
      |> Acp.control("acme", %{"mcpOverAcp" => true, "mcpGoesOn" => true})

    start_supervised!(HalC2.Mcp)
    Env.put_app(:durable_programs, true)
    Env.put_app(:durable_look_seconds, 1)
    on_exit(fn -> Recovery.leaving(false) end)

    for id <- ~w(acme other), do: Acp.add_registry_instance(id, "acme")
    ctx = Acp.launch(ctx, "Waited on", "other", "wait")
    waited_on = ctx.threads["Waited on"]
    started(waited_on)

    heard = Path.join(dir, "heard.json")
    call = "wait: HAL-C2 waits for #{waited_on} into #{heard}"
    ctx = Acp.launch(ctx, "Acme", "acme", call)
    thread = ctx.threads["Acme"]
    started(thread)
    [{runtime, _}] = Registry.lookup(HalC2.Acp.Registry, thread)
    conn = :sys.get_state(runtime).conn
    # The MC has its call: a snapshot of the connection says so.
    StateWait.until(conn, &("mcp/message" in Map.values(&1.asked)), HalC2.Test.Wait.ms())
    refute File.exists?(heard)

    ref = Process.monitor(conn)
    Recovery.leaving(true)
    GenServer.stop(runtime, :shutdown)
    assert_receive {:DOWN, ^ref, _, _, _}, 5_000
    # What watches the program has seen its helper go: in a running MC it would end it.
    :sys.get_state(HalC2.Subprocess.Orphans)
    Recovery.leaving(false)

    survivor = Map.fetch!(HalC2.Subprocess.Durable.survivors_peek(), thread)
    :ok = HalC2.Acp.ThreadRuntime.adopt(thread, survivor)
    assert [%{"status" => "completed"}] = Acp.await_runs(thread, 1)

    # Told what became of the call, not that it failed or worked.
    assert %{"failed" => %{"message" => message}} = heard |> File.read!() |> JSON.decode!()
    assert message =~ "restarted"
    assert message =~ "may have taken effect"

    answers =
      for %{"event" => "response"} = answer <- Acp.log(ctx, "acme"),
          String.starts_with?(to_string(answer["id"]), "mcp-"),
          do: {answer["id"], if(answer["error"], do: :error, else: :ok)}

    # It lists the tools over the connection it had, closes it, and is refused after.
    assert answers == [
             {"mcp-connect", :ok},
             {"mcp-call", :error},
             {"mcp-on", :ok},
             {"mcp-off", :ok},
             {"mcp-gone", :error}
           ]

    for id <- [thread, waited_on], do: stop(id)
  end

  defp started(thread) do
    Acp.await_stream(thread, fn state ->
      Enum.any?(HalC2.StreamState.list(state, "run"), &(&1["status"] == "running"))
    end)
  end

  # The MC is not leaving, so its program goes with it.
  defp stop(thread) do
    [{pid, _}] = Registry.lookup(HalC2.Acp.Registry, thread)
    ref = Process.monitor(:sys.get_state(pid).conn)
    GenServer.stop(pid, :shutdown)
    assert_receive {:DOWN, ^ref, _, _, _}, 5_000
  end
end
