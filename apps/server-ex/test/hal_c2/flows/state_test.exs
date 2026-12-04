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
      assert {:error, _} = State.write(bad, "k", 1)
      assert State.read(bad) == %{}
      assert {:error, _} = State.put_outputs(bad, "run", "n", %{})
      assert State.remove(bad) == nil
    end

    flow_id = HalC2.Environment.uuid4()
    on_exit(fn -> State.remove(flow_id) end)
    :ok = State.write(flow_id, "k", 1)

    for bad <- ["../state", "../../x", "a/b", "", ".", ".."] do
      assert {:error, _} =
               State.put_outputs(flow_id, bad, "n", %{"p" => %{"type" => "text", "value" => "v"}})

      assert State.output(flow_id, bad, "n", "p") == nil
      assert State.drop_run(flow_id, bad) == nil
    end

    refute File.exists?(Path.join(HalC2.Paths.data_dir(), "x.json"))
    assert File.ls!(Path.join(flows(), flow_id)) == ["state.json"]
    assert State.read(flow_id) == %{"k" => 1}
  end

  test "a write keeps what was kept, and leaves no part of a file behind" do
    flow_id = HalC2.Environment.uuid4()
    on_exit(fn -> State.remove(flow_id) end)

    :ok = State.write(flow_id, "a", 1)
    :ok = State.write(flow_id, "b", 2)

    assert State.read(flow_id) == %{"a" => 1, "b" => 2}
    assert File.ls!(Path.join(flows(), flow_id)) == ["state.json"]
  end

  test "values it cannot read are left as they are, not written over" do
    flow_id = HalC2.Environment.uuid4()
    on_exit(fn -> State.remove(flow_id) end)
    file = Path.join([flows(), flow_id, "state.json"])
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, ~s({"a": 1, "b":))

    assert {:error, _} = State.write(flow_id, "c", 3)
    assert File.read!(file) == ~s({"a": 1, "b":)
  end

  test "an output too big is cut until its JSON fits, escapes and all" do
    flow_id = HalC2.Environment.uuid4()
    on_exit(fn -> State.remove(flow_id) end)
    big = String.duplicate(~s(\"), 200 * 1024)

    :ok = State.put_outputs(flow_id, "run", "n", %{"p" => %{"type" => "text", "value" => big}})

    value = State.output(flow_id, "run", "n", "p")["value"]
    assert byte_size(JSON.encode!(value)) <= 256 * 1024
    assert byte_size(JSON.encode!(value)) > 250 * 1024
  end
end
