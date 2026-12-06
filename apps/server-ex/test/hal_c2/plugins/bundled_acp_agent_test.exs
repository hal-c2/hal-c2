defmodule HalC2.Plugins.BundledAcpAgentTest do
  use ExUnit.Case, async: true

  # Records each call so the test sees which runtime the stand-in reached.
  defmodule StubRuntime do
    def start_turn(thread_id, turn), do: {:start_turn, thread_id, turn}
    def interrupt(thread_id, run_id), do: {:interrupt, thread_id, run_id}
    def steer(thread_id, run_id, text), do: {:steer, thread_id, run_id, text}
    def respond(thread_id, request_id, response), do: {:respond, thread_id, request_id, response}
    def rollback(thread_id, plan), do: {:rollback, thread_id, plan}
  end

  defmodule StandIn do
    use HalC2.Plugins.Bundled.AcpAgent, id: "grok", runtime: StubRuntime
  end

  test "a stand-in delegates its turns to the runtime it was given" do
    assert StandIn.start_turn("t", %{}) == {:start_turn, "t", %{}}
    assert StandIn.interrupt("t", "r") == {:interrupt, "t", "r"}
    assert StandIn.steer("t", "r", "go") == {:steer, "t", "r", "go"}
    assert StandIn.respond("t", "q", %{}) == {:respond, "t", "q", %{}}
    assert StandIn.rollback("t", %{}) == {:rollback, "t", %{}}
  end

  test "a stand-in's manifest is its package's" do
    assert StandIn.manifest().id == "grok"
  end
end
