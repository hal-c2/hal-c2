defmodule HalC2.Steps.Providers.ClaudeWork do
  @moduledoc """
  Steps for `features/providers/claude.feature`: what the thread shows of the work Claude
  runs. A command's output as Claude Code writes it to its file, the launch of a monitor
  and of a background command, the model and effort of a subagent, which only its
  transcript tells, what the agents of a workflow do, which only theirs tell, and why
  Claude refused full access as root.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @thread "Claude work"
  # Both take an effort.
  @model "claude-opus-5-5"

  # --- live output of a command (upstream #24176) ----------------------------------------

  step ~r{^the MC runs on Linux with TMPDIR set to a folder other than "/tmp"$}, context do
    # A short path: the helpers' sockets are made in it too, and those paths are bounded.
    dir = Path.join(System.tmp_dir!(), "o#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(dir) end)
    World.put_os_env("TMPDIR", dir)
    context
  end

  step "Claude is running a foreground Bash command that prints as it goes", context do
    context = printing(context, "print as it goes")
    refute String.starts_with?(context.output_file, "/tmp/claude-")
    await_printed(context, "Compiling\n")
    context
  end

  step "the output printed so far is shown while the command runs", context do
    assert %{"running" => true, "output" => "Compiling\n"} = context.shown

    print(context, "Linking\n")
    await_printed(context, "Compiling\nLinking\n")
    assert %{"running" => true, "output" => "Compiling\nLinking\n"} = output(context)

    # What Claude reports as the output replaces it once the command ends.
    claude_says(context, tool_result("print-1", "Compiling\nLinking\nDone\n"))
    claude_says(context, result())
    World.await_runs(context, @thread, ["completed"])
    assert %{"running" => false, "output" => "Compiling\nLinking\nDone\n"} = output(context)
    context
  end

  step ~r/^Claude runs a long command as a background task whose last output ended with "(?<last>[^"]+)"$/,
       %{args: [last]} = context do
    context = printing(context, "print in the background")
    World.await_runs(context, @thread, ["completed"])

    # Read with half of the character still to come.
    <<half::binary-size(1), _::binary>> = last
    print(context, "Caf" <> half)
    await_printed(context, "Compiling\nCaf")
    context
  end

  step "the task's output file is truncated and written again from {string}",
       %{args: [text]} = context do
    # In place, as a shell's `>` does it.
    File.write!(context.output_file, text)
    context
  end

  step "the command's output continues with {string}, with no replacement character",
       %{args: [text]} = context do
    await_printed(context, "Compiling\nCaf" <> text)
    assert %{"running" => true, "output" => shown} = output(context)
    assert shown == "Compiling\nCaf" <> text
    refute shown =~ "\uFFFD"

    # Its end keeps what it printed.
    claude_says(context, %{
      "type" => "system",
      "subtype" => "task_notification",
      "task_id" => "task-print-1",
      "tool_use_id" => "print-1",
      "status" => "completed",
      "summary" => "Build finished"
    })

    await_command(context, &(&1["status"] == "completed"))
    assert %{"running" => false, "output" => ^shown} = output(context)
    context
  end

  step "a Claude command prints more than 256 KiB of text with accented letters between two reads",
       context do
    context = printing(context, "print as it goes")
    await_printed(context, "Compiling\n")

    # Two bytes a letter, and one odd byte before the last 256 KiB, where a reader that
    # skips what it is behind lands inside a letter.
    text = String.duplicate("é", 200 * 1024) <> "."
    print(context, text)
    Map.put(context, :printed, text)
  end

  step "the user opens the command's details while it runs", context do
    await_command(context, &((&1["outputSize"] || 0) > 256 * 1024))
    Map.put(context, :shown, output(context))
  end

  step "the output shown starts on a whole character", context do
    assert %{"running" => true, "output" => shown} = context.shown
    assert String.valid?(shown)
    refute shown =~ "\uFFFD"
    assert String.starts_with?(shown, "é")
    assert String.ends_with?(context.printed, shown)

    # Nor did the read that skipped print half a letter: the size counts whole ones, after
    # what came before and the line it starts.
    skipped_to = 256 * 1024 - 1
    size = byte_size("Compiling\n\n") + skipped_to
    assert %{"outputSize" => ^size} = command(context)
    context
  end

  # --- what a background command and a monitor were launched with (#26668, #37019) ---------

  step "the user checks a command Claude is running in the background", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "background commands: build")

    World.await_runs(context, @thread, ["completed"])
    context
  end

  # A client counts from when the command it lists started.
  step "the user sees how long it has been running", context do
    row =
      World.await_row(World.thread_id(context, @thread), &(&1["runningBackgroundTasks"] != []))

    assert [%{"taskId" => task, "description" => "run build"}] = row["runningBackgroundTasks"]
    assert %{"status" => "running", "startedAt" => started} = launch(context, task)
    assert {:ok, started, 0} = DateTime.from_iso8601(started)
    [run] = World.runs(context, @thread)
    {:ok, sent, 0} = DateTime.from_iso8601(run["requestedAt"])
    assert DateTime.compare(started, sent) in [:gt, :eq]
    assert DateTime.compare(started, DateTime.utc_now()) in [:lt, :eq]
    context
  end

  step "Claude started a monitor with a description and a shell command", context do
    context =
      context
      |> World.fake_providers()
      |> World.providers()
      |> World.launch_on(@thread, "claudeAgent", "start a monitor")

    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "the user inspects its background work after newer monitors finish", context do
    context =
      Enum.reduce(2..3, context, fn turn, context ->
        context = World.post_message(context, @thread, "start a monitor")
        World.await_runs(context, @thread, List.duplicate("completed", turn))

        claude_says(context, %{
          "type" => "system",
          "subtype" => "task_notification",
          "task_id" => "task-mon-#{turn}",
          "tool_use_id" => "mon-#{turn}",
          "status" => "completed",
          "summary" => "Monitor ended"
        })

        World.await_value(context, @thread, fn state ->
          Enum.any?(
            StreamState.list(state, "turn-item"),
            &(native(&1) == "mon-#{turn}" and &1["status"] == "completed")
          )
        end)

        context
      end)

    row =
      World.await_row(
        World.thread_id(context, @thread),
        &match?([_], &1["runningBackgroundTasks"])
      )

    Map.put(context, :background, row["runningBackgroundTasks"])
  end

  step "the full command and a link to the launch are still available", context do
    assert [%{"taskId" => task, "taskType" => "monitor", "description" => "Watch the dev log"}] =
             context.background

    # The task's id is the launch's own, in the run that made it.
    item = launch(context, task)
    [first | _] = World.runs(context, @thread)
    assert item["runId"] == first["id"]
    assert item["input"]["command"] == "tail -f log/dev.log"
    context
  end

  # --- what a subagent runs on (upstream #29651, #35333, #34848) ---------------------------

  step ~r/^the agent of "(?<title>[^"]+)" starts a Claude subagent whose agent definition sets its own effort$/,
       %{args: [title]} = context do
    # Started by the step that says what the thread runs with.
    Map.put(context, :starts_subagent, title)
  end

  step ~r/^"(?<title>[^"]+)" runs with effort "(?<effort>[^"]+)"$/,
       %{args: [title, effort]} = context do
    assert context.starts_subagent == title
    context = subagent_turn(context, title, effort, %{"subagent_type" => "careful"})
    Map.put(context, :open_subagent, subagent(context, title)["childThreadId"])
  end

  step "it shows no effort until Claude reports the one it uses", context do
    title = context.starts_subagent
    assert %{"model" => @model} = selection = selection(context.child)
    assert effort(selection) == nil

    transcript(context, title, "task-agent-1", [reply(@model, "low")])
    end_subagent(context, title)
    assert %{"model" => @model} = await_child(context, title, &(effort(&1) != nil))
    assert effort(selection(child(context, title))) == "low"
    context
  end

  step "a Claude subagent uses a different effort from its parent without an explicit effort in the Agent call",
       context do
    context = subagent_turn(context, @thread, "high", %{})
    transcript(context, @thread, "task-agent-1", [reply(@model, "medium")])
    end_subagent(context, @thread)
    context
  end

  step "the user inspects the completed subagent", context do
    assert %{"status" => "completed"} = subagent(context, @thread)
    Map.put(context, :shown, await_child(context, @thread, &(effort(&1) != nil)))
  end

  step "its reported effort appears alongside its model", context do
    assert %{"model" => @model} = context.shown
    assert effort(context.shown) == "medium"
    # The thread's own effort is as it was.
    assert effort(World.thread(context, @thread)["modelSelection"]) == "high"
    context
  end

  step "a Claude turn ran a forked skill whose subagent transcript records the model it used",
       context do
    HalC2.Test.LogTap.attach()
    context = open_turn(context, @thread, "high")

    transcript(context, @thread, "task-skill-1", [
      %{"type" => "user", "message" => %{"role" => "user", "content" => "Review it"}},
      # As the API names it: the model the app lists as Haiku 4.5.
      reply("claude-haiku-4-5-20251001", "low")
    ])

    fork_skill(context, "task-skill-1")

    # "the turn finishes" waits for this thread's one run.
    Map.merge(context, %{turn_thread: @thread, turn_runs: ["completed"]})
    |> tap(&claude_says(&1, result()))
  end

  step "the subagent and its child thread record that model while leaving effort blank",
       context do
    selection = await_child(context, @thread, &(&1["model"] == "claude-haiku-4-5"))
    assert effort(selection) == nil

    World.await_value(context, @thread, fn state ->
      match?([%{"model" => "claude-haiku-4-5"}], StreamState.list(state, "subagent"))
    end)

    context
  end

  step "if the transcript cannot be read, a warning is logged and the model stays blank",
       context do
    context = World.post_message(context, @thread, "wait again")
    World.await_running(context, @thread)
    await_prompt(context, "wait again")
    fork_skill(context, "task-skill-2")
    claude_says(context, result())
    World.await_runs(context, @thread, ["completed", "completed"])

    line = await_log("task-skill-2")
    assert line =~ "no model in the transcript"

    assert [%{"model" => nil, "status" => "completed"} = subagent] =
             context
             |> World.entities(@thread, "subagent")
             |> Enum.filter(&(&1["nativeTaskId"] == "task-skill-2"))

    child = HalC2.Streams.Server.state(HalC2.Streams.ensure(subagent["childThreadId"]))
    assert effort(selection(child)) == nil
    context
  end

  # --- full access as root (upstream #23804) ------------------------------------------------

  # Claude Code itself refuses there; the fake does as it does.
  step "the MC runs as root on Linux", context do
    context = World.fake_providers(context)
    World.put_env("FAKE_CLAUDE_AS_ROOT", "(node:4242) Warning: a deprecated API is used")
    context
  end

  step "the user sends a message in a Claude thread in full access", context do
    context =
      World.launch_on(context, @thread, "claudeAgent", "hello", %{
        "runtimeMode" => "full-access"
      })

    World.await_runs(context, @thread, ["failed"])
    context
  end

  step "the turn fails saying full access cannot be used with root or sudo privileges",
       context do
    assert failure(context) =~ "Full access cannot be used with root or sudo privileges"
    context
  end

  step "nothing else Claude printed is shown with it", context do
    refute failure(context) =~ "Warning"
    refute inspect(World.stream(context, @thread), limit: :infinity) =~ "deprecated API"
    context
  end

  # --- the agents of a workflow (upstream #20856) ------------------------------------------

  step ~r/^a Claude workflow is running with an agent "(?<agent>[^"]+)"$/,
       %{args: [agent]} = context do
    workflow(context, agent)
  end

  step ~r/^"(?<agent>[^"]+)" thinks, calls tools and replies$/, %{args: [agent]} = context do
    work = [
      said("w1", %{"type" => "thinking", "thinking" => "Where are the tests?"}),
      said("w2", bash("find", "ls test")),
      returned("w3", "find", "a_test.exs"),
      said("w4", %{"type" => "text", "text" => "There is one. Running it."}),
      said("w5", bash("run", "mix test")),
      returned("w6", "run", "1 passed"),
      said("w7", %{"type" => "text", "text" => "It passes"})
    ]

    # Some of it is read while it works, the rest as it ends.
    {early, late} = Enum.split(work, 4)
    agent_writes(context, early)
    await_member(context, agent, &(length(&1) == 4))
    agent_writes(context, late)
    agent_reports(context, agent, "done")
    context
  end

  step ~r/^the thread of "(?<agent>[^"]+)" shows its thinking, its tool calls with their results and its replies in the order they happened$/,
       %{args: [agent]} = context do
    await_member_end(context, agent, "completed")

    assert context |> member(agent) |> Map.fetch!("childThreadId") |> member_work() == [
             {"user_message", "Check the tests", nil, "completed"},
             {"reasoning", "Where are the tests?", nil, "completed"},
             {"command_execution", "ls test", "a_test.exs", "completed"},
             {"assistant_message", "There is one. Running it.", nil, "completed"},
             {"command_execution", "mix test", "1 passed", "completed"},
             {"assistant_message", "It passes", nil, "completed"}
           ]

    context
  end

  step ~r/^the Claude workflow agent "(?<agent>[^"]+)" has a tool call that has not returned$/,
       %{args: [agent]} = context do
    context = workflow(context, agent)
    agent_writes(context, [said("w1", bash("run", "mix test"))])
    await_member(context, agent, &match?([_, {_, "mix test", _, "running"}], &1))
    context
  end

  step ~r/^"(?<agent>[^"]+)" finishes$/, %{args: [agent]} = context do
    agent_reports(context, agent, "done")
    await_member_end(context, agent, "completed")
    context
  end

  step "that tool call is shown as interrupted, not as still running", context do
    assert [_, {"command_execution", "mix test", _, "interrupted"}] =
             context |> member("researcher") |> Map.fetch!("childThreadId") |> member_work()

    context
  end

  # --- helpers --------------------------------------------------------------------------

  defp failure(context) do
    [%{"failure" => failure}] = World.runs(context, @thread)
    failure
  end

  # A turn whose command writes to the file Claude Code keeps its output in.
  defp printing(context, prompt) do
    files = Path.join(context.mc.home, "claude-outputs")
    World.put_os_env("FAKE_CLAUDE_OUTPUTS", files)
    World.put_app_env(:claude_output_poll_ms, 20)

    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", prompt)

    await_command(context, &(&1["status"] == "running"))
    [file] = files |> File.read!() |> String.split("\n", trim: true)
    Map.put(context, :output_file, file)
  end

  defp print(context, text), do: File.write!(context.output_file, text, [:append])

  defp await_printed(context, text),
    do: await_command(context, &(&1["outputSize"] == byte_size(text)))

  defp await_command(context, pred) do
    World.await_value(context, @thread, fn state ->
      item = Enum.find(StreamState.list(state, "turn-item"), &(&1["type"] == "command_execution"))
      item != nil and pred.(item)
    end)
  end

  defp command(context) do
    context
    |> World.entities(@thread, "turn-item")
    |> Enum.find(&(&1["type"] == "command_execution"))
  end

  defp output(context) do
    {output, _} =
      World.call!(context, "orchestration.getCommandOutput", %{
        "threadId" => World.thread_id(context, @thread),
        "itemId" => command(context)["id"]
      })

    output
  end

  # The thread's item for the call that started background task `task`.
  defp launch(context, task) do
    [item] =
      context |> World.entities(@thread, "turn-item") |> Enum.filter(&(native(&1) == task))

    item
  end

  defp native(item), do: get_in(item, ["nativeItemRef", "nativeId"])

  # A running turn of a thread at `effort`, whose Claude keeps its files in the scenario's.
  defp open_turn(context, title, effort) do
    World.put_os_env("CLAUDE_CONFIG_DIR", Mc.tmp_dir(context.mc, "claude-config"))

    context =
      context
      |> World.fake_providers(claude_version: "999.0.0")
      |> World.launch_on(title, "claudeAgent", "wait for me", %{
        "modelSelection" => %{
          "instanceId" => "claudeAgent",
          "model" => @model,
          "options" => [%{"id" => "effort", "value" => effort}]
        }
      })

    World.await_running(context, title)
    await_prompt(context, "wait for me")

    # The session it names, which its transcripts are under.
    World.await_value(context, title, fn state ->
      Enum.any?(StreamState.list(state, "provider-thread"), & &1["nativeThreadRef"])
    end)

    context
  end

  defp await_prompt(context, text) do
    World.await_provider_log(
      context,
      "claude",
      &(inspect(get_in(&1, ["in", "message", "content"])) =~ text)
    )
  end

  # A turn in which Claude called a subagent, without an effort in the call.
  defp subagent_turn(context, title, effort, input) do
    context = open_turn(context, title, effort)
    input = Map.merge(%{"description" => "Survey", "prompt" => "Check the tests"}, input)

    claude_says(
      context,
      %{
        "type" => "assistant",
        "message" => %{
          "id" => "m-agent",
          "content" => [
            %{"type" => "tool_use", "id" => "agent-1", "name" => "Agent", "input" => input}
          ]
        }
      },
      title
    )

    claude_says(
      context,
      %{
        "type" => "system",
        "subtype" => "task_started",
        "task_id" => "task-agent-1",
        "tool_use_id" => "agent-1",
        "task_type" => "local_agent",
        "prompt" => "Check the tests"
      },
      title
    )

    World.await_value(context, title, fn state ->
      match?([%{"nativeTaskId" => "task-agent-1"}], StreamState.list(state, "subagent"))
    end)

    context
  end

  defp end_subagent(context, title) do
    claude_says(context, tool_result("agent-1", "The tests pass"), title)
    claude_says(context, result(), title)
    World.await_runs(context, title, ["completed"])
  end

  # A skill that runs in a subagent of its own: a task with no call, named by its command.
  defp fork_skill(context, task) do
    fields = %{"type" => "system", "task_id" => task}

    claude_says(
      context,
      Map.merge(fields, %{
        "subtype" => "task_started",
        "task_type" => "local_agent",
        "description" => "/review",
        "prompt" => "Review it",
        "is_backgrounded" => false
      })
    )

    claude_says(
      context,
      Map.merge(fields, %{
        "subtype" => "task_notification",
        "status" => "completed",
        "summary" => "Reviewed"
      })
    )
  end

  defp transcript(context, title, task, entries) do
    dir =
      Path.join([
        System.fetch_env!("CLAUDE_CONFIG_DIR"),
        "projects",
        "-work-shop",
        :sys.get_state(runtime(context, title)).session_id,
        "subagents"
      ])

    File.mkdir_p!(dir)

    File.write!(
      Path.join(dir, "agent-#{task}.jsonl"),
      Enum.map(entries, &[JSON.encode!(&1), "\n"])
    )
  end

  defp reply(model, effort) do
    %{
      "type" => "assistant",
      "isSidechain" => true,
      "effort" => effort,
      "message" => %{
        "id" => "msg-1",
        "model" => model,
        "role" => "assistant",
        "content" => [%{"type" => "text", "text" => "On it"}]
      }
    }
  end

  defp subagent(context, title) do
    [subagent] = World.entities(context, title, "subagent")
    subagent
  end

  defp child(context, title),
    do:
      HalC2.Streams.Server.state(HalC2.Streams.ensure(subagent(context, title)["childThreadId"]))

  defp selection(child) do
    [thread] = StreamState.list(child, "thread")
    thread["modelSelection"]
  end

  # The selection of the subagent's thread once `pred` holds for it.
  defp await_child(context, title, pred) do
    World.await_stream(subagent(context, title)["childThreadId"], fn state ->
      selection = selection(state)
      pred.(selection) && selection
    end)
  end

  defp effort(selection),
    do: Enum.find_value(selection["options"] || [], &(&1["id"] == "effort" && &1["value"]))

  defp await_log(text) do
    receive do
      {:logged, :warning, line} -> if line =~ text, do: line, else: await_log(text)
    after
      HalC2.Test.Wait.ms() -> flunk("nothing was logged about #{text}")
    end
  end

  # A workflow Claude launched, with `agent` at work. What it does is read often.
  defp workflow(context, agent) do
    World.put_app_env(:claude_members_poll_ms, 20)
    World.put_app_env(:claude_transcript_flush_ms, 20)
    context = open_turn(context, @thread, "high")
    session = :sys.get_state(runtime(context, @thread)).session_id

    folder =
      Path.join([
        System.fetch_env!("CLAUDE_CONFIG_DIR"),
        "projects",
        "-work-shop",
        session,
        "subagents/workflows/wf-1"
      ])

    File.mkdir_p!(folder)
    call = %{"type" => "tool_use", "id" => "flow-1", "name" => "Workflow", "input" => %{}}

    claude_says(context, %{
      "type" => "assistant",
      "message" => %{"id" => "m", "content" => [call]}
    })

    claude_says(
      context,
      Map.merge(workflow_task("task_started"), %{
        "task_type" => "local_workflow",
        "workflow_name" => "review-all",
        "description" => "Review every module",
        "is_backgrounded" => true
      })
    )

    launched = %{"taskType" => "local_workflow", "runId" => "wf-1", "transcriptDir" => folder}
    ack = tool_result("flow-1", "Workflow launched in background. Task ID: task-flow-1")
    claude_says(context, Map.put(ack, "tool_use_result", launched))
    agent_reports(context, agent, "progress")
    context = Map.put(context, :agent_transcript, Path.join(folder, "agent-a1.jsonl"))
    await_member(context, agent, &match?([_], &1))
    context
  end

  defp workflow_task(subtype) do
    %{
      "type" => "system",
      "subtype" => subtype,
      "task_id" => "task-flow-1",
      "tool_use_id" => "flow-1"
    }
  end

  defp agent_reports(context, agent, state) do
    entry = %{
      "type" => "workflow_agent",
      "index" => 0,
      "label" => agent,
      "state" => state,
      "agentId" => "a1",
      "attempt" => 1,
      "promptPreview" => "Check the tests"
    }

    claude_says(context, Map.put(workflow_task("task_progress"), "workflow_progress", [entry]))
  end

  defp agent_writes(context, entries) do
    lines = Enum.map(entries, &[JSON.encode!(&1), "\n"])
    File.write!(context.agent_transcript, lines, [:append])
  end

  defp said(uuid, block) do
    message = %{"role" => "assistant", "content" => [block]}
    %{"type" => "assistant", "uuid" => uuid, "message" => message}
  end

  defp returned(uuid, id, output), do: Map.put(tool_result(id, output), "uuid", uuid)

  defp bash(id, command),
    do: %{"type" => "tool_use", "id" => id, "name" => "Bash", "input" => %{"command" => command}}

  # The subagent `agent` is in the workflow's own thread.
  defp member(context, agent) do
    World.await_stream(subagent_thread(context), &find_member(&1, agent))
  end

  defp subagent_thread(context) do
    World.await_value(context, @thread, fn state ->
      Enum.find_value(StreamState.list(state, "subagent"), & &1["childThreadId"])
    end)
  end

  defp find_member(state, agent),
    do: Enum.find(StreamState.list(state, "subagent"), &(&1["title"] == agent))

  defp await_member(context, agent, pred) do
    child = member(context, agent)["childThreadId"]
    World.await_stream(child, &pred.(work_of(&1)))
  end

  defp await_member_end(context, agent, status) do
    World.await_stream(subagent_thread(context), fn state ->
      match?(%{"status" => ^status}, find_member(state, agent))
    end)
  end

  defp member_work(child), do: child |> HalC2.Streams.state() |> work_of()

  defp work_of(state) do
    for item <- Enum.sort_by(StreamState.list(state, "turn-item"), & &1["ordinal"]) do
      {item["type"], item["text"] || item["input"], item["output"], item["status"]}
    end
  end

  defp tool_result(id, content) do
    %{
      "type" => "user",
      "message" => %{
        "role" => "user",
        "content" => [
          %{
            "type" => "tool_result",
            "tool_use_id" => id,
            "content" => content,
            "is_error" => false
          }
        ]
      }
    }
  end

  defp result, do: %{"type" => "result", "subtype" => "success", "is_error" => false}

  defp claude_says(context, message, title \\ @thread) do
    pid = runtime(context, title)
    send(pid, {:claude, :sys.get_state(pid).session, {:message, message}})
  end

  defp runtime(context, title) do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, title))
    pid
  end
end
