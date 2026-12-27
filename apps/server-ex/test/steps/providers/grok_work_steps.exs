defmodule HalC2.Steps.Providers.GrokWork do
  @moduledoc """
  Steps for `features/providers/grok.feature`: Grok's background commands, monitors and
  subagents (`HalC2.Acp.GrokWork`), on the scripted fake (`HalC2.Test.FakeAcp`).

  A turn that must stay open hangs in the fake; `answered/1` completes its answer with
  Grok's own notice. The waits of such a turn are an hour here: a step ends one itself,
  after checking how long it is by default.
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions

  alias HalC2.Acp.GrokWork
  alias HalC2.Steps.Orchestration.ReattachAfterRestart
  alias HalC2.StreamState
  alias HalC2.Subprocess.Orphans
  alias HalC2.Test.FakeAcp
  alias HalC2.Test.FakeSystemd
  alias HalC2.Test.Mc.World

  @config %{
    "configOptions" => [
      %{
        "id" => "model",
        "name" => "Model",
        "type" => "select",
        "currentValue" => "grok-code-fast-1",
        "options" => [%{"value" => "grok-code-fast-1", "name" => "Grok Code Fast"}]
      }
    ]
  }

  @child "0f8e2a4c-5b6d-4e7f-8a9b-1c2d3e4f5a6b"
  @other_child "1f8e2a4c-5b6d-4e7f-8a9b-1c2d3e4f5a6b"
  @watch "2f8e2a4c-5b6d-4e7f-8a9b-1c2d3e4f5a6b"
  @other_watch "3f8e2a4c-5b6d-4e7f-8a9b-1c2d3e4f5a6b"
  @hour 3_600_000

  # --- what Grok sends ---------------------------------------------------------------

  defp call(id, title, input),
    do: %{
      "sessionUpdate" => "tool_call",
      "toolCallId" => id,
      "title" => title,
      "kind" => "other",
      "status" => "in_progress",
      "rawInput" => input
    }

  defp done(id, text, output \\ nil) do
    update = %{
      "sessionUpdate" => "tool_call_update",
      "toolCallId" => id,
      "status" => "completed",
      "content" => [%{"type" => "content", "content" => %{"type" => "text", "text" => text}}]
    }

    if output, do: Map.put(update, "rawOutput", output), else: update
  end

  defp command(id, task, line),
    do: [
      call(id, line, %{"command" => line}) |> Map.put("kind", "execute"),
      done(id, "Started.", %{"type" => "BackgroundTaskStarted", "task_id" => task})
    ]

  defp monitor(id, task, input \\ %{"command" => "tail -f log/dev.log"}),
    do: [
      call(id, "monitor", input),
      done(id, "Started.", %{"type" => "Monitor", "task_id" => task, "persistent" => false})
    ]

  defp subagent(id, session, description),
    do: [
      call(id, "task", %{"description" => description, "prompt" => description}),
      done(id, "Subagent started in background.\nsubagent_id: #{session}")
    ]

  defp check(id, tasks, results),
    do: [
      call(id, "get_command_or_subagent_output", %{"task_ids" => tasks}),
      done(id, "", %{"type" => "TaskOutput", "MultiResult" => %{"results" => results}})
    ]

  # --- turns -------------------------------------------------------------------------

  # Grok runs a turn of `updates` and completes it.
  defp grok(context, updates) do
    context = send_turn(context, "launch it", updates ++ [%{"text" => "They are running."}])
    FakeAcp.await_run(context, "completed")
    context
  end

  # A later turn, up to its end.
  defp again(context, updates) do
    count = context |> list("run") |> length()
    context = send_turn(context, "go on", updates ++ [%{"text" => "I looked."}])
    FakeAcp.await_runs(context, count + 1)
    context
  end

  # A turn of `updates` that stays open, once the last background task in it started.
  defp open_turn(context, updates, last) do
    context =
      send_turn(context, "launch it", [%{"text" => "On it."} | updates] ++ [%{"hang" => true}])

    World.await_stream(id(context), fn _ -> (item(context, last)["output"] || "") =~ "Started" end)

    :sys.replace_state(runtime(context), fn state ->
      put_in(state.grok_work.ms, Map.new(state.grok_work.ms, fn {wait, _} -> {wait, @hour} end))
    end)

    Map.put(context, :grok_open, true)
  end

  defp send_turn(context, text, steps) do
    turn = %{
      "match" => text,
      "steps" => Enum.map(steps, &if(&1["sessionUpdate"], do: %{"update" => &1}, else: &1))
    }

    context =
      if context[:fakes],
        do: FakeAcp.configure(context, &Map.update!(&1, "turns", fn turns -> [turn | turns] end)),
        else:
          context
          |> FakeAcp.install("grok", Map.put(@config, "turns", [turn | FakeAcp.turns()]),
            enabled: true
          )
          |> FakeAcp.thread()

    FakeAcp.send_message(context, text)
  end

  @doc "Completes the answer of the turn a scenario holds open."
  def answered(context) do
    %{"params" => %{"_meta" => %{"promptId" => prompt}}} =
      List.last(FakeAcp.received(context, "session/prompt"))

    notify(context, "x.ai/session/prompt_complete", %{
      "promptId" => prompt,
      "stopReason" => "end_turn"
    })
  end

  # Grok sends `updates` now; back once the runtime has taken them.
  defp says(context, updates) do
    for update <- List.wrap(updates),
        do: notify(context, "session/update", %{"update" => update})

    context
  end

  # A reminder Grok feeds itself.
  defp reminds(context, text),
    do:
      says(context, %{
        "sessionUpdate" => "user_message_chunk",
        "content" => %{"type" => "text", "text" => text}
      })

  defp notify(context, method, params) do
    pid = runtime(context)
    %{conn: conn, session_id: session} = :sys.get_state(pid)
    params = Map.put(params, "sessionId", session)
    send(pid, {:json_rpc, conn, {:notification, method, params}})
    :sys.get_state(pid)
    context
  end

  # The end of a wait the runtime asked for, that by default comes after `ms`.
  defp passes(context, kind, ms, event) do
    assert GrokWork.new().ms[kind] == ms
    send(runtime(context), {:grok_wait, event})
    :sys.get_state(runtime(context))
    context
  end

  # --- what the thread shows ---------------------------------------------------------

  defp id(context), do: World.thread_id(context, context[:thread] || "Work")

  defp runtime(context) do
    [{pid, _}] = Registry.lookup(HalC2.Acp.Registry, id(context))
    pid
  end

  defp work(context), do: :sys.get_state(runtime(context)).grok_work

  defp list(context, kind),
    do: id(context) |> HalC2.Streams.state() |> StreamState.list(kind)

  defp item(context, native),
    do: Enum.find(list(context, "turn-item"), &(&1["nativeItemRef"]["nativeId"] == native))

  defp await_item(context, native, status) do
    World.await_stream(id(context), fn _ -> item(context, native)["status"] == status end)
    context
  end

  defp run_status(context), do: List.last(list(context, "run"))["status"]

  # The background work the thread's row lists, once it is `types`.
  defp listed(context, types) do
    World.await_row(id(context), fn row ->
      Enum.sort(Enum.map(row["runningBackgroundTasks"] || [], & &1["taskType"])) == types
    end)
  end

  # --- commands ----------------------------------------------------------------------

  step "Grok reads the finished command's output and the subagent's progress together",
       context do
    again(
      context,
      check("check-1", ["task-sh", @child], [
        %{
          "task_id" => "task-sh",
          "command" => "npm run dev",
          "status" => "completed",
          "exit_code" => 0,
          "output" => "done\n"
        },
        %{
          "task_id" => @child,
          "command" => "[subagent: general] Survey the repo",
          "status" => "running",
          "output" => "Status: completed for 3 of 9 folders"
        }
      ])
    )
    |> Map.put(:background, "spawn-1")
  end

  step "Grok checks on that command", context do
    again(
      context,
      check("check-1", ["task-sh"], [
        %{
          "task_id" => "task-sh",
          "command" => "npm run dev",
          "status" => "running",
          "output" => "compiling\nready on port 5173\n"
        }
      ])
    )
  end

  step "the check shows the command's latest line of output", context do
    assert item(context, "check-1")["output"] =~ "ready on port 5173"
    assert item(context, "sh-1")["output"] =~ "ready on port 5173"
    assert item(context, "sh-1")["status"] == "running"
    context
  end

  step "Grok moves a command of several lines to the background", context do
    first = "npm run dev -- " <> String.duplicate("x", 300)

    grok(
      context,
      command("sh-1", "task-sh", first <> "\necho ready") ++
        monitor("mon-1", @watch, %{"command" => "tail -f a", "description" => "Dev errors"}) ++
        monitor("mon-2", @other_watch, %{"command" => "tail -f b"})
    )
    |> Map.put(:first_line, first)
  end

  step "the background work is listed by the command's first line, cut at 200 characters",
       context do
    row = listed(context, ["command_execution", "monitor", "monitor"])
    names = Map.new(row["runningBackgroundTasks"], &{&1["taskId"], &1["description"]})
    assert names["sh-1"] == String.slice(context.first_line, 0, 200)
    Map.put(context, :names, names)
  end

  step "a background monitor is listed by its description, or as {string} when it has none",
       %{args: [name]} = context do
    assert %{"mon-1" => "Dev errors", "mon-2" => ^name} = context.names
    context
  end

  step "a Grok turn is running a long command", context do
    # Its output is what the command printed so far.
    call = call("sh-1", "npm run dev", %{"command" => "npm run dev"})

    open_turn(
      context,
      [
        Map.put(call, "kind", "execute"),
        %{done("sh-1", "Started.") | "status" => "in_progress"}
      ],
      "sh-1"
    )
  end

  step "Grok moves the command to the background before the tool call finishes", context do
    context
    |> notify("x.ai/task_backgrounded", %{
      "update" => %{"task_id" => "task-sh", "tool_call_id" => "sh-1"}
    })
    |> answered()
  end

  step "the command is listed as background work", context do
    row = World.await_row(id(context), &match?([_], &1["runningBackgroundTasks"]))
    assert [%{"taskType" => type, "description" => "npm run dev"}] = row["runningBackgroundTasks"]
    assert type in ["command", "command_execution"]
    context
  end

  step "HAL-C2 never saw Grok start a background command", context do
    grok(context, [])
  end

  step "Grok checks on that command and it is running", context do
    again(
      context,
      check("check-1", ["task-lost"], [
        %{"task_id" => "task-lost", "command" => "npm run dev", "status" => "running"}
      ])
    )
  end

  step "it is not counted as work of the turn that checked on it", context do
    assert run_status(context) == "completed"
    assert World.row(context, context.thread)["pendingBackgroundTasks"] == []
    refute Enum.any?(list(context, "turn-item"), &(&1["type"] == "command_execution"))

    # Its end takes it off the list again.
    notify(context, "x.ai/task_completed", %{
      "update" => %{"task_snapshot" => %{"task_id" => "task-lost", "status" => "completed"}}
    })

    listed(context, [])
    context
  end

  step "Grok left two commands running in the background", context do
    context =
      grok(
        context,
        command("sh-1", "task-1", "npm run dev") ++ command("sh-2", "task-2", "npm run docs")
      )

    listed(context, ["command_execution", "command_execution"])
    context
  end

  step "Grok kills both and only the first is reported killed", context do
    again(context, [
      call("kill-1", "kill_command_or_subagent", %{"task_ids" => ["task-1", "task-2"]}),
      done("kill-1", "", %{
        "type" => "KillTask",
        "MultiResult" => %{
          "results" => [
            %{"task_id" => "task-1", "outcome" => "killed"},
            %{"task_id" => "task-2", "outcome" => "failed"}
          ]
        }
      })
    ])
  end

  step "the first command is stopped", context do
    await_item(context, "sh-1", "cancelled")
  end

  step "the second is still listed as background work", context do
    row = listed(context, ["command_execution"])
    assert [%{"taskId" => "sh-2"}] = row["runningBackgroundTasks"]
    assert item(context, "sh-2")["status"] == "running"
    context
  end

  step "Grok finishes a background command with a failure before its turn ends", context do
    context
    |> open_turn(command("sh-1", "task-sh", "npm run dev"), "sh-1")
    |> notify("x.ai/task_completed", %{
      "update" => %{
        "task_snapshot" => %{"task_id" => "task-sh", "status" => "failed", "exit_code" => 1}
      }
    })
  end

  step "Grok then sends an update for the command without a result", context do
    says(context, %{
      "sessionUpdate" => "tool_call_update",
      "toolCallId" => "sh-1",
      "status" => "completed"
    })
  end

  step "the command reads as failed, not running and not succeeded", context do
    FakeAcp.await_run(context, "completed")
    assert item(context, "sh-1")["status"] == "failed"
    listed(context, [])
    context
  end

  # --- monitors ----------------------------------------------------------------------

  step "{string} lists the monitor as a monitor in its background work", context do
    Map.put(context, :listed_row, listed(context, ["monitor"]))
  end

  step "the note after a restart names it as a monitor", context do
    pid = runtime(context)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}, HalC2.Test.Wait.ms()
    context = %{context | mc: HalC2.Test.Mc.restart(context.mc), clients: %{}}

    [thread] = Enum.filter(list(context, "thread"), &(&1["id"] == id(context)))
    assert thread["restartNote"] =~ "had left running: the monitor "
    context
  end

  step "{string} does not stay Working for it", context do
    assert context.listed_row["pendingBackgroundTasks"] == []
    assert context.listed_row["activityRunStatus"] == nil
    context
  end

  step "Grok reports a monitor update during a turn", context do
    context
    |> open_turn(monitor("mon-1", @watch), "mon-1")
    |> reminds(event("first line"))
  end

  step "the monitor reports progress again", context do
    reminds(context, event("second line"))
  end

  step "the run is still working", context do
    assert run_status(context) == "running"
    assert item(context, "mon-1")["output"] =~ "first line\nsecond line\n"
    context
  end

  step "Grok reports the turn finished while the monitor keeps reporting", context do
    context |> answered() |> reminds(event("third line"))
  end

  step "the run is settled", context do
    FakeAcp.await_run(context, "completed")
    context
  end

  step "the monitor is not part of the run", context do
    row = listed(context, ["monitor"])
    assert row["pendingBackgroundTasks"] == []
    assert item(context, "mon-1")["status"] == "running"
    assert item(context, "mon-1")["output"] =~ "third line"
    context
  end

  step "a Grok monitor is watching a command", context do
    context = grok(context, monitor("mon-1", @watch) ++ monitor("mon-2", @other_watch))
    listed(context, ["monitor", "monitor"])
    context
  end

  step "the monitor ends because the command finished", context do
    context
    |> reminds(~s(Monitor "#{@watch}" ended: the command exited \(code 0\).))
    |> Map.put(:ended, ["mon-1"])
  end

  step "the monitor ends saying it failed or timed out", context do
    context
    |> reminds(~s(Monitor "#{@watch}" ended: the command failed.))
    |> reminds(~s(Monitor "#{@other_watch}" ended: timed out after 60s.))
    |> Map.put(:ended, ["mon-1", "mon-2"])
  end

  step ~r/^the monitor is shown as (?<status>completed|failed)$/,
       %{args: [status]} = context do
    Enum.reduce(context.ended, context, &await_item(&2, &1, status))
  end

  step "Grok starts a monitor and the starting tool call returns", context do
    grok(context, monitor("mon-1", @watch))
  end

  step "the monitor is shown as running, not as finished", context do
    assert %{"status" => "running", "completedAt" => nil} = item(context, "mon-1")
    context
  end

  step "Grok sends two monitor updates and the monitor's end in one piece of text", context do
    reminds(
      context,
      event("first line") <>
        "\n" <>
        event("second line") <> ~s(\nMonitor "#{@watch}" ended cleanly.)
    )
  end

  step "both updates are added to the monitor's output", context do
    assert item(context, "mon-1")["output"] =~ "Started.\nfirst line\nsecond line\n"
    context
  end

  step "the monitor ends", context do
    await_item(context, "mon-1", "completed")
    assert item(context, "mon-2")["status"] == "running"
    context
  end

  step "a Grok monitor whose last lines of output mention an error", context do
    context
    |> grok(monitor("mon-1", @watch))
    |> reminds(event("ERROR: the build failed, exited \(code 1\)"))
  end

  step "Grok says the monitor ended cleanly", context do
    context
    |> reminds(event("ERROR: it timed out") <> ~s(\nMonitor "#{@watch}" ended cleanly.))
    |> Map.put(:ended, ["mon-1"])
  end

  step "Grok started a monitor in the same turn", context do
    Map.put(context, :before_end, monitor("mon-1", @watch))
  end

  step "Grok started a monitor in an earlier turn", context do
    context |> grok(monitor("mon-1", @watch)) |> listed_monitor()
  end

  step "Grok says the monitor ended and then fetches what it printed", context do
    ended = %{
      "sessionUpdate" => "user_message_chunk",
      "content" => %{"type" => "text", "text" => ~s(Monitor "#{@watch}" ended cleanly.)}
    }

    result = %{"task_id" => @watch, "command" => "[monitor] tail -f", "status" => "completed"}
    fetched = check("check-1", [@watch], [Map.put(result, "output", "line 1\nline 2\n")])

    if before = context[:before_end],
      do: grok(context, before ++ [ended | fetched]),
      else: again(context, [ended | fetched])
  end

  step "the monitor shows all it printed", context do
    assert %{"status" => "completed", "output" => "line 1\nline 2\n"} = item(context, "mon-1")
    context
  end

  step "Grok says the monitor ended and gives no summary", context do
    reminds(context, ~s(Monitor "#{@watch}" ended))
  end

  step "the monitor's output ends with {string}", %{args: [text]} = context do
    await_item(context, "mon-1", "completed")
    assert String.ends_with?(item(context, "mon-1")["output"], "\n" <> text)
    context
  end

  defp listed_monitor(context) do
    listed(context, ["monitor"])
    context
  end

  defp event(line), do: ~s(<monitor-event task_id="#{@watch}">#{line}</monitor-event>)

  # --- subagents ---------------------------------------------------------------------

  step "a Grok subagent finishes and its result carries Grok's machine tags", context do
    grok(context, [
      call("spawn-1", "task", %{"description" => "Survey", "prompt" => "List the modules"}),
      done(
        "spawn-1",
        "<subagent_meta>\ntokens: 1200\n</subagent_meta>\n" <>
          "<subagent_result>\nlib has three modules\n</subagent_result>"
      )
    ])
  end

  step "the subagent's thread shows the result text without those tags", context do
    [%{"status" => "completed", "childThreadId" => child}] = list(context, "subagent")

    assert "lib has three modules" in for(
             message <- StreamState.list(HalC2.Streams.state(child), "message"),
             message["role"] == "assistant",
             do: message["text"]
           )

    context
  end

  step "Grok left a monitor and a subagent running in the background", context do
    context =
      grok(context, monitor("mon-1", @watch) ++ subagent("spawn-1", @child, "Survey the repo"))

    listed(context, ["monitor", "subagent"])
    context
  end

  step "Grok checks on them and the answer gives no final status", context do
    again(
      context,
      check("check-1", [@watch, @child], [
        %{"task_id" => @watch, "command" => "[monitor] tail -f", "output" => "tests failed"},
        %{"task_id" => @child, "command" => "[subagent: general]", "output" => "completed 2 of 9"}
      ])
    )
  end

  step "both are still running", context do
    listed(context, ["monitor", "subagent"])
    assert item(context, "mon-1")["status"] == "running"
    assert [%{"status" => "running"}] = list(context, "subagent")
    context
  end

  step "Grok left two subagents running in the background", context do
    context =
      grok(
        context,
        subagent("spawn-1", @child, "Survey the repo") ++
          subagent("spawn-2", @other_child, "Read the docs")
      )

    listed(context, ["subagent", "subagent"])
    context
  end

  step "Grok checks on both and the answer reports the first one finished", context do
    text = """
    === Task #{@child} ===
    Status: completed
    Exit Code: 0
    === Output ===
    Subagent #{@other_child} is next.
    Status: completed
    """

    again(context, [
      call("check-1", "get_command_or_subagent_output", %{"task_ids" => [@child, @other_child]}),
      done("check-1", text)
    ])
  end

  step "the first subagent is finished", context do
    await_item(context, "spawn-1", "completed")
  end

  step "the second is still running although the answer's text mentions it", context do
    row = listed(context, ["subagent"])
    assert [%{"description" => "Read the docs"}] = row["runningBackgroundTasks"]
    assert item(context, "spawn-2")["status"] == "running"
    context
  end

  step "{string} runs a turn telling Grok its background work finished", context do
    FakeAcp.await_runs(context, 2)
    told = JSON.encode!(List.last(FakeAcp.received(context, "session/prompt")))
    assert told =~ "Background work you started has finished"
    assert told =~ "npm run dev (completed)"
    assert told =~ "Survey the repo (completed)"
    assert length(list(context, "run")) == 2
    context
  end

  # --- what holds a turn ---------------------------------------------------------------

  step "a Grok turn ran a command, started a monitor and started a subagent", context do
    ls = Map.put(call("ls-1", "ls", %{"command" => "ls"}), "kind", "execute")

    open_turn(
      context,
      [ls | subagent("spawn-1", @child, "Survey the repo")] ++ monitor("mon-1", @watch),
      "mon-1"
    )
  end

  step "the turn's answer is complete", context do
    context = answered(context)
    FakeAcp.await_run(context, "completed")
    context
  end

  step "the command is shown as finished", context do
    assert item(context, "ls-1")["status"] == "completed"
    context
  end

  step "the monitor and the subagent stay running", context do
    listed(context, ["monitor", "subagent"])
    assert item(context, "mon-1")["status"] == "running"
    assert item(context, "spawn-1")["status"] == "running"
    context
  end

  step "Grok said a background task ended but never sent its result", context do
    context
    |> open_turn(monitor("mon-1", @watch), "mon-1")
    |> reminds(~s(Monitor "#{@watch}" ended cleanly.))
    |> answered()
    |> held()
  end

  @doc "The end of the wait for a finished task's result, `seconds` after Grok named it."
  def waited(context, seconds),
    do: passes(context, :result, seconds * 1_000, {:waited, @watch, :result})

  step "the task is shown as finished", context do
    await_item(context, "mon-1", "completed")
  end

  step "the turn is no longer held open for it", context do
    FakeAcp.await_run(context, "completed")
    refute GrokWork.held?(work(context))
    context
  end

  step "a Grok turn whose answer is complete is held open for background work", context do
    context
    |> open_turn(monitor("mon-1", @watch), "mon-1")
    |> reminds(~s(Monitor "#{@watch}" ended cleanly.))
    |> answered()
    |> held()
  end

  step "the last of that work has reported and nothing more arrives for 3 seconds", context do
    context = says(context, result(@watch))
    first = work(context).quiet
    assert is_integer(first)

    context =
      says(context, %{
        "sessionUpdate" => "agent_message_chunk",
        "messageId" => "summary",
        "content" => %{"type" => "text", "text" => "The log is clean."}
      })

    # The summary starts the wait again, so the first one's end no longer ends the turn.
    context = context |> passes(:quiet, 3_000, {:quiet, first}) |> held()
    passes(context, :quiet, 3_000, {:quiet, work(context).quiet})
  end

  step "a summary Grok sends within those 3 seconds stays in the same turn", context do
    assert [%{"id" => run}] = list(context, "run")

    assert [%{"runId" => ^run}] =
             Enum.filter(list(context, "message"), &(&1["text"] =~ "The log is clean."))

    context
  end

  step "a Grok turn whose answer is complete is held open for Grok's report on a background task that ended",
       context do
    context =
      context
      |> open_turn(monitor("mon-1", @watch) ++ monitor("mon-2", @other_watch), "mon-2")
      |> reminds(~s(Monitor "#{@watch}" ended cleanly.))
      |> answered()
      |> notify("x.ai/task_completed", %{
        "update" => %{"task_snapshot" => %{"task_id" => @other_watch, "status" => "completed"}}
      })
      |> says(result(@watch))
      |> held()

    assert Map.keys(work(context).owed) == [@other_watch]
    context
  end

  step "25 seconds pass without that report", context do
    passes(context, :report, 25_000, {:waited, @other_watch, :report})
  end

  # --- a Stop --------------------------------------------------------------------------

  # One helper shares Grok's process group, the other left it: Grok runs in a systemd
  # scope of its own, as it does outside the tests, and the scope holds both.
  step "a Grok turn is running with background work it started earlier", context do
    ReattachAfterRestart.durable(context)
    FakeSystemd.install!(probe: :ok)

    ExUnit.Callbacks.on_exit(fn ->
      FakeSystemd.set_stop(:ok)
      FakeSystemd.uninstall!()
    end)

    context =
      context
      |> grok([%{"helpers" => "helpers"} | command("sh-1", "task-sh", "npm run dev")])
      |> send_turn("go on", [%{"text" => "Going on."}, %{"waitCancel" => true}])

    World.await_stream(id(context), fn state ->
      [_, %{"id" => run}] = StreamState.list(state, "run")
      items = StreamState.list(state, "turn-item")
      Enum.any?(items, &(&1["runId"] == run and &1["type"] == "assistant_message"))
    end)

    [%{"pid" => grok}] = FakeAcp.starts(context)
    helpers = FakeAcp.fake(context).dir |> Path.join("helpers") |> File.read!() |> String.split()
    pids = [grok | Enum.map(helpers, &String.to_integer/1)]
    assert length(pids) == 3
    refute Enum.any?(pids, &Orphans.gone?/1)
    Map.put(context, :grok_pids, pids)
  end

  step "the Grok process and every process it started are ended", context do
    FakeAcp.await_run(context, "interrupted")
    :sys.get_state(runtime(context))
    assert Enum.reject(context.grok_pids, &Orphans.gone?/1) == []
    listed(context, [])
    await_item(context, "sh-1", "interrupted")
  end

  step "the next message starts a fresh Grok process on the same conversation", context do
    context = send_turn(context, "carry on", [%{"text" => "Carrying on."}])
    FakeAcp.await_run(context, "completed")
    assert [%{"pid" => first}, %{"pid" => second}] = FakeAcp.starts(context)
    assert first != second
    same_session(context)
  end

  # Every prompt went to the one session Grok opened.
  defp same_session(context) do
    prompts = FakeAcp.received(context, "session/prompt")
    assert length(prompts) == length(list(context, "run"))
    assert [_] = Enum.uniq_by(prompts, & &1["params"]["sessionId"])
    assert length(FakeAcp.received(context, "session/new")) == 1
    context
  end

  defp held(context) do
    assert GrokWork.held?(work(context))
    assert run_status(context) == "running"
    context
  end

  # The result of a task, read by checking on it.
  defp result(task),
    do:
      check("check-1", [task], [
        %{"task_id" => task, "command" => "[monitor] tail -f", "status" => "completed"}
      ])
end
