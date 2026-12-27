defmodule HalC2.Acp.GrokWorkTest do
  use ExUnit.Case, async: true

  alias HalC2.Acp.GrokWork

  @task "2f8e2a4c-5b6d-4e7f-8a9b-1c2d3e4f5a6b"
  @command %{monitor: false, persistent: false}

  # The changes each event made, and the work after them all.
  defp run(events, work \\ GrokWork.new()) do
    Enum.map_reduce(events, work, fn event, work ->
      {work, changes} = GrokWork.handle(work, event)
      {changes, work}
    end)
  end

  defp call(fields),
    do: Map.merge(%{"title" => "tool", "status" => "completed", "content" => []}, fields)

  defp said(text), do: [%{"type" => "content", "content" => %{"type" => "text", "text" => text}}]

  describe "handle/2" do
    test "work that ended is listed once, ended once, and never listed again" do
      {changes, work} =
        run([
          :turn,
          {:started, "a", @command},
          {:started, "a", @command},
          {:ended, "a", "failed", %{}},
          {:ended, "a", "completed", %{}},
          {:checked, "a", "running", %{command: "ls", monitor: false, output: "x"}},
          {:printed, "a", "late\n"}
        ])

      assert changes == [
               [],
               [{:listed, "a", @command}],
               [],
               [{:ended, "a", "failed", %{}}],
               [],
               [],
               []
             ]

      assert work.running == MapSet.new()
    end

    test "an end that comes ahead of its start ends the work as it starts" do
      {changes, _work} = run([:turn, {:ended, "a", "failed", %{}}, {:started, "a", @command}])
      assert List.last(changes) == [{:listed, "a", @command}, {:ended, "a", "failed", %{}}]
    end

    test "a turn that is owed nothing ends with its answer, whatever still runs" do
      {changes, work} = run([:turn, {:started, "a", @command}, :answered])
      assert List.last(changes) == [:settle]
      refute GrokWork.held?(work)
      assert MapSet.member?(work.running, "a")
    end

    test "a result Grok owes holds the answered turn until it is read and Grok is quiet" do
      ended = {:told_ended, "a", "completed", %{}}
      {[_, _, [_, wait], []], work} = run([:turn, {:started, "a", @command}, ended, :answered])
      assert wait == {:wait, "a", :result, 60_000}
      assert GrokWork.held?(work)

      {[_ended, quiet, stale, settled], work} =
        run([{:checked, "a", "completed", %{}}, :heard, {:quiet, 1}, {:quiet, 2}], work)

      assert quiet == [{:quiet, 2, 3_000}]
      assert stale == []
      assert settled == [:settle]
      refute GrokWork.held?(work)
    end

    test "a report that never comes stops holding the turn when its wait is over" do
      ended = {:told_ended, "a", "completed", %{}}
      later = {:ended, "b", "completed", %{}}

      {changes, _work} =
        run([
          :turn,
          ended,
          :answered,
          later,
          {:waited, "a", :result},
          {:waited, "a", :result},
          {:waited, "b", :report}
        ])

      assert Enum.drop(changes, 3) == [[{:wait, "b", :report, 25_000}], [], [], [:settle]]
    end

    test "what Grok says is its report on every task it owes one, and no task's result" do
      {_changes, work} =
        run([
          :turn,
          {:told_ended, "a", "completed", %{}},
          :said,
          :answered,
          {:ended, "b", "completed", %{}},
          {:told_ended, "c", "completed", %{}},
          {:ended, "d", "completed", %{}}
        ])

      {changes, work} = run([:said, {:checked, "a", "completed", %{}}], work)
      assert changes == [[], []]
      assert GrokWork.waits(work) == [{:wait, "c", :result, 60_000}]

      assert {[[{:quiet, 1, 3_000}]], _work} = run([{:checked, "c", "completed", %{}}], work)
    end

    test "a reminder has the turn wait for a result, also after a notice of the same end" do
      ended = {:ended, "a", "failed", %{}}
      told = {:told_ended, "a", "completed", %{}}
      {changes, work} = run([:turn, {:started, "a", @command}, ended, told, :answered])
      assert Enum.drop(changes, 3) == [[{:wait, "a", :result, 60_000}], []]
      assert GrokWork.held?(work)

      # Said again, or once the wait for it is over, it is not waited for again.
      {changes, work} = run([told, {:waited, "a", :result}, :turn, told, :answered], work)
      assert changes == [[], [:settle], [], [], [:settle]]
      refute GrokWork.held?(work)
    end

    test "the wait for a report does not end the wait for the result that replaced it" do
      {_changes, work} =
        run([
          :turn,
          {:told_ended, "b", "completed", %{}},
          :answered,
          {:ended, "a", "completed", %{}},
          {:told_ended, "a", "completed", %{}},
          {:waited, "b", :result}
        ])

      assert {[[], [:settle]], _work} =
               run([{:waited, "a", :report}, {:waited, "a", :result}], work)
    end

    test "a result Grok fetched, or a kill, leaves a later reminder nothing to wait for" do
      for word <- [{:checked, "a", "completed", %{}}, {:killed, "a", "cancelled", %{}}],
          first <- [[], [{:ended, "a", "completed", %{}}], [{:told_ended, "a", "failed", %{}}]] do
        told = {:told_ended, "a", "cancelled", %{}}
        events = [:turn, {:started, "a", @command}] ++ first ++ [word, told, :answered]
        {changes, _work} = run(events)
        assert Enum.take(changes, -2) == [[], [:settle]]
      end
    end

    test "a result fetched after the end is the task's output, once" do
      result = {:checked, "a", "completed", %{output: "all of it"}}

      for ended <- [{:ended, "a", "failed", %{}}, {:told_ended, "a", "failed", %{}}] do
        {changes, _work} = run([:turn, {:started, "a", @command}, ended, result, result])
        assert Enum.take(changes, -2) == [[{:output, "a", "all of it"}], []]
      end

      {changes, _work} = run([:turn, {:started, "a", @command}, result, result])
      assert [[{:ended, "a", "completed", %{output: "all of it"}}], []] = Enum.take(changes, -2)
    end

    test "a Stop ends what runs, and later word of it changes nothing" do
      {_changes, work} = run([:turn, {:started, "a", @command}, :over, :stopped])
      refute GrokWork.held?(work)

      told = {:told_ended, "a", "completed", %{}}
      late = [told, :said, :answered, {:quiet, 1}, {:waited, "a", :result}]
      assert {[[], [], [], [], []], work} = run(late, work)
      assert {[[], [], [:settle]], _work} = run([:turn, told, :answered], work)
    end

    test "a turn that replaces the Grok before it still ends with its answer" do
      {_changes, work} = run([:turn, {:started, "a", @command}, :answered, :turn, :stopped])
      assert {[[:settle]], _work} = run([:answered], work)
    end

    test "the waits still due are known to a runtime that takes the turn over" do
      ended = {:told_ended, "a", "completed", %{}}
      {_changes, work} = run([:turn, ended, :answered])
      assert GrokWork.waits(work) == [{:wait, "a", :result, 60_000}]
      {_changes, work} = run([{:checked, "a", "completed", %{}}], work)
      assert GrokWork.waits(work) == [{:quiet, 1, 3_000}]
    end
  end

  test "started/1 reads the task from a result, or a monitor's from its text" do
    started = %{"type" => "BackgroundTaskStarted", "taskId" => "t"}
    assert GrokWork.started(call(%{"rawOutput" => started})) == {"t", @command}

    monitor =
      call(%{
        "title" => "monitor",
        "rawInput" => %{"persistent" => true},
        "content" => said("Monitor started (task #{@task}, timeout 60s)")
      })

    assert GrokWork.started(monitor) == {@task, %{monitor: true, persistent: true}}
    assert GrokWork.started(%{monitor | "title" => "read"}) == nil
    assert GrokWork.started(call(%{"rawOutput" => "text"})) == nil
  end

  test "asks/1 names what a call checks on or kills" do
    ids = %{"task_ids" => ["a", "b"], "task_id" => "c"}

    assert GrokWork.asks(call(%{"title" => "kill_command_or_subagent", "rawInput" => ids})) ==
             {:kills, ["a", "b", "c"]}

    assert GrokWork.asks(call(%{"rawInput" => Map.put(ids, "variant", "TaskOutput")})) ==
             {:checks, ["a", "b", "c"]}

    assert GrokWork.asks(call(%{"rawInput" => ids})) == nil
  end

  test "checked/2 gives each task the status of its own section" do
    text = """
    === Task a ===
    Status: running
    === Output ===
    Status: failed
    === Task b ===
    Exit Code: 2
    === Output ===
    boom
    """

    assert [{:checked, "a", "running", %{output: a}}, {:checked, "b", "failed", %{output: b}}] =
             GrokWork.checked(call(%{"content" => said(text)}), ["a", "b"])

    assert a =~ "Status: failed"
    assert b =~ "boom"
  end

  test "checked/2 takes a header a task printed for its output" do
    other = "=== Task b ===\nStatus: completed\nExit Code: 0"
    text = "=== Task a ===\nStatus: running\n=== Output ===\n#{other}\n"
    checked = fn text, asked -> GrokWork.checked(call(%{"content" => said(text)}), asked) end

    # Of a task that was not asked for, or of the task itself.
    assert [{:checked, "a", "running", %{output: output}}] = checked.(text, ["a"])
    assert output =~ other
    assert [{:checked, "a", "running", _}] = checked.(text <> "=== Task a ===\n", ["a"])

    # Of another one asked for: two of its headers say nothing of it.
    own = "=== Task b ===\nStatus: running\n"
    assert [{:checked, "a", "running", _}] = checked.(text <> own, ["a", "b"])

    # In an answer that names no task.
    unnamed = "Status: running\n=== Output ===\n#{other}\n"
    assert [{:checked, "a", "running", _}] = checked.(unnamed, ["a"])

    # A header is a line of its own.
    inline = "=== Task a ===\nStatus: running\n=== Output ===\nsee === Task b === exit code: 0\n"
    assert [{:checked, "a", "running", _}] = checked.(inline, ["a", "b"])
  end

  test "checked/2 lets an answer that names no task speak only for a single one" do
    done = call(%{"content" => said("Status: completed")})
    assert [{:checked, "a", "completed", _info}] = GrokWork.checked(done, ["a"])
    assert GrokWork.checked(done, ["a", "b"]) == []
  end

  test "killed/2 leaves what the result says it did not kill" do
    results = [
      %{"task_id" => "a", "outcome" => "killed"},
      %{"task_id" => "b", "outcome" => "not_found"}
    ]

    output = %{"type" => "KillTask", "MultiResult" => %{"results" => results}}
    assert GrokWork.killed(call(%{"rawOutput" => output}), ["a", "b"]) == ["a"]
    assert GrokWork.killed(call(%{"rawOutput" => %{}}), ["a", "b"]) == ["a", "b"]
  end

  test "told/1 reads how a monitor ended from the notice, not from what it printed" do
    text = ~s(<monitor-event task_id="#{@task}">error: exited \(code 1\)</monitor-event>\n)

    assert GrokWork.told(text <> ~s(Monitor "#{@task}" ended)) == [
             {:printed, @task, "error: exited (code 1)\n"},
             {:told_ended, @task, "completed", %{said: "Monitor ended."}}
           ]

    for {how, status} <- [
          {" cleanly", "completed"},
          {": exited (code 0)", "completed"},
          {": exited (code 3)", "failed"},
          {": timed out after 60s", "failed"},
          {": killed", "cancelled"}
        ] do
      assert [{:told_ended, @task, ^status, _}] =
               GrokWork.told(~s(Monitor "#{@task}" ended#{how}.))
    end
  end
end
