defmodule HalC2.Orchestration.SubagentWaitsTest do
  use ExUnit.Case, async: false

  alias HalC2.Orchestration.SubagentWaits
  alias HalC2.StreamState

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(SubagentWaits)
    :ok
  end

  # The first task, which ended, was the one looked at, so the follow-up read as running.
  test "a follow-up's item says what its child waits on, and the ended task's does not" do
    commit("parent", task("first", "completed") ++ task("follow-up", "running"))
    child("running")
    commit("child", [{"runtime-request", request("pending")}])

    assert %{"status" => "waiting", "waitingOn" => "question"} = item("follow-up")
    assert item("first")["status"] == "completed"

    commit("child", [{"runtime-request", request("resolved")}])

    assert item("follow-up")["status"] == "running"
    refute Map.has_key?(item("follow-up"), "waitingOn")
  end

  test "a child that goes on after an MC restart reads as running again" do
    commit("parent", task("task", "running"))
    child("running")
    commit("child", [{"runtime-request", request("pending")}])
    assert item("task")["status"] == "waiting"

    # A restart ends the request and its run before the service starts again.
    :ok = stop_supervised(SubagentWaits)
    ended = [{"runtime-request", request("expired")}, {"run", run(1, "interrupted")}]
    {:ok, _} = HalC2.Streams.commit("child", :thread, patches(ended))
    :ok = HalC2.Streams.flush_shell("child")
    :ok = HalC2.Shell.sync()
    start_supervised!(SubagentWaits)

    commit("child", [{"run", run(2, "running")}])
    assert item("task")["status"] == "running"
    refute Map.has_key?(item("task"), "waitingOn")
  end

  defp child(status) do
    lineage = %{"relationshipToParent" => "subagent", "parentThreadId" => "parent"}
    thread = %{"id" => "child", "lineage" => lineage}
    commit("child", [{"thread", thread}, {"run", run(1, status)}])
  end

  defp run(n, status), do: %{"id" => "run-#{n}", "ordinal" => n, "status" => status}

  defp request(status),
    do: %{"id" => "request", "kind" => "user_input", "runId" => "run-1", "status" => status}

  defp task(id, status) do
    task = %{"id" => id, "origin" => "app_owned", "childThreadId" => "child", "status" => status}
    item = %{"id" => "turn-item:subagent:#{id}", "type" => "subagent", "status" => status}
    [{"subagent", task}, {"turn-item", item}]
  end

  defp commit(thread, entities) do
    {:ok, _} = HalC2.Streams.commit(thread, :thread, patches(entities))
    :ok = HalC2.Streams.flush_shell(thread)
    :ok = HalC2.Shell.sync()
    :ok = SubagentWaits.sync()
  end

  defp patches(entities),
    do: for({kind, entity} <- entities, do: {kind, entity["id"], %{"s" => entity}})

  defp item(task) do
    StreamState.get(HalC2.Streams.state("parent"), "turn-item")["turn-item:subagent:#{task}"]
  end
end
