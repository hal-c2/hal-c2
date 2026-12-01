defmodule HalC2.Flows.StateTest do
  use ExUnit.Case, async: true

  alias HalC2.Flows.State

  defp flows, do: Path.join(HalC2.Paths.data_dir(), "flows")

  test "a state key that looks like a path stays a key in the flow's file" do
    flow_id = HalC2.Environment.uuid4()
    on_exit(fn -> State.remove(flow_id) end)

    :ok = State.write(flow_id, "../../x", 1)

    assert State.read(flow_id) == %{"../../x" => 1}
    assert File.ls!(Path.join(flows(), flow_id)) == ["state.json"]
    refute File.exists?(Path.join(HalC2.Paths.data_dir(), "x"))
  end

  test "a flow or run id that is not one plain file name reaches no file" do
    for bad <- ["..", ".", "", "../../x", "a/b", "/abs", "a\\b", "a\0b"] do
      assert State.write(bad, "k", 1) == :error
      assert State.read(bad) == %{}
      assert State.put_outputs(bad, "run", "n", %{}) == :error
      assert State.remove(bad) == nil
    end

    flow_id = HalC2.Environment.uuid4()
    on_exit(fn -> State.remove(flow_id) end)
    :ok = State.write(flow_id, "k", 1)

    for bad <- ["../state", "../../x", "a/b"] do
      assert State.put_outputs(flow_id, bad, "n", %{"p" => %{"type" => "text", "value" => "v"}}) ==
               :error

      assert State.output(flow_id, bad, "n", "p") == nil
      assert State.drop_run(flow_id, bad) == nil
    end

    refute File.exists?(Path.join(HalC2.Paths.data_dir(), "x.json"))
    assert State.read(flow_id) == %{"k" => 1}
  end
end
