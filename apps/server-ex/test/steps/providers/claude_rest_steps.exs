defmodule HalC2.Steps.Providers.ClaudeRest do
  @moduledoc """
  Steps for `features/providers/claude.feature`: the user's own "/compact" (which the fake
  CLI leaves to the test with `FAKE_CLAUDE_HOLD_COMPACT`), the compaction size in Claude's
  own settings, Anthropic's own tools, what a subagent shows of itself, what Claude writes just before
  a tool call, and the context meter over a usage limit.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Orchestration.LimitRecovery
  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @thread "Claude work"
  # A model whose window (1,000,000 tokens) is larger than any size a scenario sets.
  @model "claude-opus-5-5"

  # --- the user's own "/compact" (upstream #19583, #25122) ------------------------------

  step ~r{^the user sent "/compact" to a Claude thread with a queued message after it$},
       context do
    context = compacting(context, @thread)
    context = World.post_message(context, @thread, "Then run the tests")
    assert [{"Then run the tests", run}] = World.queued(context, @thread)
    refute run["queueHeld"]
    context
  end

  step "Claude stops the compaction because the usage limit was reached", context do
    resets = System.system_time(:second) + 3600

    says(context, [
      %{
        "type" => "rate_limit_event",
        "rate_limit_info" => %{
          "status" => "rejected",
          "rateLimitType" => "five_hour",
          "resetsAt" => resets
        }
      },
      %{
        "type" => "system",
        "subtype" => "status",
        "status" => nil,
        "compact_result" => "failed",
        "compact_error" => "Error during compaction: You've hit your session limit."
      },
      compact_result()
    ])

    Map.put(context, :limit_reset, resets * 1000)
  end

  step "the turn ends failed on a usage limit", context do
    state = World.await_runs(context, @thread, ["completed", "failed", "queued"])

    assert [
             %{
               "class" => "usage_limit",
               "message" => "Error during compaction: You've hit your session limit."
             }
           ] = for(%{"failure" => failure} <- StreamState.list(state, "turn-item"), do: failure)

    World.await_row(
      World.thread_id(context, @thread),
      &(&1["lastErrorClass"] == "usage_limit" and
          HalC2.Projection.JS.epoch_ms(&1["usageLimitResetAt"]) == context.limit_reset)
    )

    context
  end

  # The user has the thread resume at the reset: until then nothing starts the message,
  # and at the reset the queue goes on with it.
  step "the queued message stays held until the limit resets", context do
    id = World.thread_id(context, @thread)
    held = &match?([{"Then run the tests", %{"queueHeld" => true}}], World.queued(&1, @thread))
    assert held.(context)

    {{:ok, _}, context} =
      World.dispatch(context, %{
        "type" => "thread.metadata.update",
        "threadId" => id,
        "limitRecovery" => %{
          "runId" => World.row(context, @thread)["latestRunId"],
          "resetAt" => HalC2.Projection.JS.iso(context.limit_reset),
          "autoResume" => true
        }
      })

    World.await_row(id, &(&1["limitRecovery"]["autoResume"] == true))
    sweep = &for(%{"threadId" => ^id} = command <- LimitRecovery.sweep(&1), do: command["type"])
    assert sweep.(context.limit_reset - 1) == []
    assert held.(context)

    assert sweep.(context.limit_reset + 60_000) == ["queue.resume"]
    World.await_runs(context, @thread, ["completed", "failed", "completed"])
    context
  end

  step ~r{^the user sends "/compact" to the idle Claude thread "(?<thread>[^"]+)"$},
       %{args: [thread]} = context do
    compacting(context, thread)
  end

  step "{string} shows as Working until the compaction ends", %{args: [thread]} = context do
    id = World.thread_id(context, thread)
    run = List.last(World.runs(context, thread))["id"]
    World.await_row(id, &(&1["status"] == "running" and &1["latestRunId"] == run))

    says(context, thread, [
      %{
        "type" => "system",
        "subtype" => "compact_boundary",
        "uuid" => "compacted-1",
        "compact_metadata" => %{
          "trigger" => "manual",
          "pre_tokens" => 27_445,
          "post_tokens" => 1192
        }
      }
    ])

    # Compacted, and Claude has yet to end the command.
    assert ["completed", "running"] = Enum.map(World.runs(context, thread), & &1["status"])
    :ok = HalC2.Streams.flush_shell(id)
    assert World.row(context, thread)["status"] == "running"

    says(context, thread, [compact_result()])
    World.await_runs(context, thread, ["completed", "completed"])
    Map.put(context, :compacted, run)
  end

  # As after any turn: the row is the compaction's, with its end and the user's message.
  step "{string} is listed with its finished turn as usual", %{args: [thread]} = context do
    [first, compaction] = World.runs(context, thread)
    assert compaction["id"] == context.compacted

    row =
      World.await_row(
        World.thread_id(context, thread),
        &(&1["status"] == context.idle_row["status"])
      )

    assert context.idle_row["latestRunId"] == first["id"]
    assert row["latestRunId"] == compaction["id"]
    assert row["latestRunCompletedAt"] == compaction["completedAt"]
    assert row["latestRunCompletedAt"] > context.idle_row["latestRunCompletedAt"]
    assert row["latestUserMessageAt"] > context.idle_row["latestUserMessageAt"]
    context
  end

  # --- the compaction size in Claude's own settings (upstream #29220, #36417) -----------

  step "Claude has automatic compaction turned off", context do
    {context, home} = claude_home(context)
    settings = %{"autoCompactEnabled" => false, "autoCompactWindow" => 500_000}
    File.write!(Path.join(home, "settings.json"), JSON.encode!(settings))
    context
  end

  step "the user checks context usage", context do
    usage_turn(context)
  end

  step "the user sees the current usage without a predicted compaction point", context do
    usage = usage(context)
    assert %{"usedTokens" => 1050, "maxTokens" => 1_000_000} = usage
    assert usage["autoCompactThreshold"] == nil
    context
  end

  step "HAL-C2 sets no compaction size for Claude", context do
    {context, _home} = claude_home(context)
    claude = HalC2.Settings.settings()["providers"]["claudeAgent"]
    assert claude["autoCompactWindow"] in [nil, ""]
    context
  end

  step ~r/^Claude's (?<place>user settings|project settings|launch settings) set it to compact at (?<size>[\d,]+) tokens on a model with a larger window$/,
       %{args: [place, size]} = context do
    tokens = size |> String.replace(",", "") |> String.to_integer()
    settings = JSON.encode!(%{"autoCompactWindow" => tokens})

    case place do
      "user settings" ->
        File.write!(Path.join(context.claude_home, "settings.json"), settings)
        context

      "project settings" ->
        file = Path.join([World.project(context).root, ".claude", "settings.json"])
        File.mkdir_p!(Path.dirname(file))
        File.write!(file, settings)
        context

      "launch settings" ->
        World.put_settings(context, %{
          "providers" => %{"claudeAgent" => %{"launchArgs" => "--settings '#{settings}'"}}
        })
    end
  end

  step "a Claude turn runs and the user looks at the context meter", context do
    usage_turn(context)
  end

  # --- a tool Anthropic runs for Claude (upstream #24254) -------------------------------

  step "Claude is set up with an advisor model", context do
    running(context)
  end

  step "Claude consults the advisor and the advisor answers that it is overloaded", context do
    says(context, [
      advisor_call("srvtoolu_down"),
      advisor_result("srvtoolu_down", %{
        "type" => "advisor_tool_result_error",
        "error_code" => "overloaded"
      })
    ])

    context
  end

  step "the advisor tool call shows as failed", context do
    assert [%{"toolName" => "advisor", "status" => "failed", "output" => "overloaded"}] =
             items(World.stream(context, @thread), "dynamic_tool")

    context
  end

  step "an advisor call that answers shows as completed", context do
    says(context, [advisor_call("srvtoolu_up")])

    assert [_, %{"toolName" => "advisor", "status" => "running"}] =
             items(World.stream(context, @thread), "dynamic_tool")

    says(context, [
      advisor_result("srvtoolu_up", %{"type" => "advisor_result", "text" => "Looks right."})
    ])

    assert [
             %{"status" => "failed"},
             %{"toolName" => "advisor", "status" => "completed", "output" => "Looks right."}
           ] = items(World.stream(context, @thread), "dynamic_tool")

    context
  end

  # --- reasoning before a tool call (upstream #18887) -----------------------------------

  step "Claude writes a block of reasoning and then a second block before calling a tool",
       context do
    context = running(context)

    says(
      context,
      for block <- [
            %{"type" => "thinking", "thinking" => "The totals are rounded twice."},
            %{"type" => "thinking", "thinking" => "I'll check the tests next."},
            tool_use("toolu_tests", "Bash", %{"command" => "mix test"})
          ] do
        said("m-thinking", [block])
      end
    )

    context
  end

  step "both blocks show as collapsed thoughts with the tool calls", context do
    shown =
      for %{"type" => type} = item <- items(World.stream(context, @thread)),
          type in ["reasoning", "command_execution"],
          do: {type, item["text"] || item["input"]}

    assert shown == [
             {"reasoning", "The totals are rounded twice."},
             {"reasoning", "I'll check the tests next."},
             {"command_execution", "mix test"}
           ]

    context
  end

  step "neither shows as text addressed to the user", context do
    state = World.stream(context, @thread)
    assert items(state, "assistant_message") == []
    assert World.replies(context, @thread) == []
    context
  end

  # --- what a subagent shows of itself (upstream #17097, #16486) ------------------------

  step "a Claude subagent is running on {string}", %{args: [model]} = context do
    context = running(context)

    says(context, [
      said("m-agent", [
        tool_use("agent-1", "Agent", %{
          "description" => "Survey the repo",
          "prompt" => "List what is in the repo",
          "model" => model
        })
      ]),
      task("task_started", %{"prompt" => "List what is in the repo"})
    ])

    assert shown_models(context) == {model, model}
    context
  end

  # As Claude Code reports it: the limit, then a notice of its own in the subagent's name.
  step "Claude reports a usage limit while the subagent runs", context do
    says(context, [
      %{
        "type" => "rate_limit_event",
        "rate_limit_info" => %{"status" => "rejected", "rateLimitType" => "five_hour"}
      },
      "m-limit"
      |> said([%{"type" => "text", "text" => "You've hit your session limit"}])
      |> put_in(["message", "model"], "<synthetic>")
      |> Map.merge(%{"error" => "rate_limit", "parent_tool_use_id" => "agent-1"})
    ])

    # The notice got there.
    assert ["You've hit your session limit"] =
             Enum.map(items(child(context), "assistant_message"), & &1["text"])

    context
  end

  step "the subagent's row and thread still show {string}", %{args: [model]} = context do
    assert [%{"status" => "running"}] = World.entities(context, @thread, "subagent")
    assert shown_models(context) == {model, model}
    context
  end

  step "a Claude turn started a background subagent and ended", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "survey in the background")

    World.await_runs(context, @thread, ["completed"])
    assert [%{"status" => "running"}] = World.entities(context, @thread, "subagent")
    context
  end

  # What the thread and the card show is read after each of Claude's messages.
  step "the subagent runs tools and writes its answer", context do
    side = &Map.put(&1, "parent_tool_use_id", "agent-1")

    seen =
      for {name, message} <- [
            call: side.(said("s1", [tool_use("sub-ls", "Bash", %{"command" => "ls"})])),
            progress: task("task_progress", %{"description" => "Listing the repo"}),
            result:
              side.(%{
                "type" => "user",
                "message" => %{
                  "role" => "user",
                  "content" => [
                    %{
                      "type" => "tool_result",
                      "tool_use_id" => "sub-ls",
                      "content" => "README.md"
                    }
                  ]
                }
              }),
            answer: side.(said("s2", [%{"type" => "text", "text" => "One file, a README."}]))
          ],
          into: %{} do
        says(context, [message])
        {name, shown(context)}
      end

    Map.put(context, :seen, seen)
  end

  step "its thread and its card show that work as it happens", context do
    %{call: call, progress: progress, result: result, answer: answer} = context.seen
    assert [%{"input" => "ls", "status" => "running"}] = call.commands
    assert call.said == []
    assert %{"status" => "running", "progress" => "Listing the repo"} = progress.card
    assert [%{"status" => "completed", "output" => "README.md"}] = result.commands
    assert result.said == []
    assert answer.said == ["One file, a README."]
    # The card's row in the parent's timeline reads the same.
    assert [%{"progress" => "Listing the repo"}] = progress.rows
    context
  end

  step "not all at once when Claude wakes the parent", context do
    for {_, shown} <- context.seen, do: assert(shown.runs == ["completed"])

    says(context, [
      task("task_notification", %{"status" => "completed", "summary" => "One file, a README."}),
      %{"type" => "system", "subtype" => "init"},
      said("m-wake", [%{"type" => "text", "text" => "The repo holds one file."}]),
      %{
        "type" => "result",
        "subtype" => "success",
        "is_error" => false,
        "result" => "The repo holds one file.",
        "origin" => %{"kind" => "task-notification"}
      }
    ])

    World.await_runs(context, @thread, ["completed", "completed"])
    assert "The repo holds one file." in World.replies(context, @thread)
    woken = shown(context)
    assert %{"status" => "completed"} = woken.card

    assert Map.take(woken, [:commands, :said]) ==
             Map.take(context.seen.answer, [:commands, :said])

    context
  end

  # The subagent's commands and words in its own thread, its card and row in the
  # parent's, and how the parent's runs stand.
  defp shown(context) do
    state = World.stream(context, @thread)
    child = child(context)
    [card] = StreamState.list(state, "subagent")

    %{
      card: card,
      rows: items(state, "subagent"),
      runs: Enum.map(World.runs(context, @thread), & &1["status"]),
      commands:
        Enum.map(
          items(child, "command_execution"),
          &Map.take(&1, ["input", "status", "output"])
        ),
      said: Enum.map(items(child, "assistant_message"), & &1["text"])
    }
  end

  # The model on the subagent's row in its parent, and on its own thread.
  defp shown_models(context) do
    [subagent] = World.entities(context, @thread, "subagent")
    id = subagent["childThreadId"]
    {subagent["model"], StreamState.get(child(context), "thread")[id]["modelSelection"]["model"]}
  end

  defp child(context) do
    [%{"childThreadId" => id}] = World.entities(context, @thread, "subagent")
    HalC2.Streams.Server.state(HalC2.Streams.ensure(id))
  end

  # A turn that stays open for the test to play.
  defp running(context) do
    context =
      context |> World.fake_providers() |> World.launch_on(@thread, "claudeAgent", "wait for me")

    World.await_running(context, @thread)
    World.await_provider_log(context, "claude", &(get_in(&1, ["in", "type"]) == "user"))
    context
  end

  # An idle thread whose user sent "/compact": Claude has started, and is at it.
  defp compacting(context, thread) do
    World.put_env("FAKE_CLAUDE_HOLD_COMPACT", "1")
    context = context |> World.fake_providers() |> World.launch_on(thread, "claudeAgent", "hello")
    World.await_runs(context, thread, ["completed"])
    :ok = HalC2.Streams.flush_shell(World.thread_id(context, thread))
    context = Map.put(context, :idle_row, World.row(context, thread))
    context = World.post_message(context, thread, "/compact")

    World.await_state(context, thread, fn state ->
      match?([%{"status" => "running"}], items(state, "compaction"))
    end)

    context
  end

  # A Claude home of the scenario's own.
  defp claude_home(context) do
    context = World.fake_providers(context, claude_version: "999.0.0")
    home = Mc.tmp_dir(context.mc, "claude-home")
    World.put_os_env("CLAUDE_CONFIG_DIR", home)
    {Map.put(context, :claude_home, home), home}
  end

  defp usage_turn(context) do
    context =
      World.launch_on(context, @thread, "claudeAgent", "report your usage", %{
        "modelSelection" => %{"instanceId" => "claudeAgent", "model" => @model}
      })

    World.await_runs(context, @thread, ["completed"])
    context
  end

  defp usage(context) do
    [%{"tokenUsage" => usage}] = World.entities(context, @thread, "provider-turn")
    usage
  end

  defp items(state),
    do: state |> StreamState.list("turn-item") |> Enum.sort_by(& &1["ordinal"])

  defp items(state, type), do: Enum.filter(items(state), &(&1["type"] == type))

  defp said(id, content),
    do: %{
      "type" => "assistant",
      "message" => %{"id" => id, "role" => "assistant", "content" => content}
    }

  defp tool_use(id, name, input),
    do: %{"type" => "tool_use", "id" => id, "name" => name, "input" => input}

  defp advisor_call(id),
    do:
      said("m-#{id}", [
        %{"type" => "server_tool_use", "id" => id, "name" => "advisor", "input" => %{}}
      ])

  defp advisor_result(id, content),
    do:
      said("r-#{id}", [
        %{"type" => "advisor_tool_result", "tool_use_id" => id, "content" => content}
      ])

  defp task(subtype, fields),
    do:
      Map.merge(
        %{
          "type" => "system",
          "subtype" => subtype,
          "task_id" => "task-agent-1",
          "tool_use_id" => "agent-1",
          "task_type" => "local_agent"
        },
        fields
      )

  defp compact_result,
    do: %{
      "type" => "result",
      "subtype" => "success",
      "is_error" => false,
      "num_turns" => 0,
      "result" => "",
      "local_command" => "compact"
    }

  # --- what Claude writes just before a tool call (upstream #18364) ----------------------

  step ~r/^the thread runs on (?<model>Opus 5\.5|Fable 5\.1|Opus 5)$/,
       %{args: [model]} = context do
    World.put_os_env("FAKE_CLAUDE_VERSION", "2.1.354")

    context
    |> World.fake_providers(claude_version: "2.1.354")
    |> Map.put(
      :model,
      "claude-" <> (model |> String.downcase() |> String.replace([" ", "."], "-"))
    )
  end

  step "Claude thinks, then writes {string}, then asks the user a question",
       %{args: [text]} = context do
    context =
      World.launch_on(context, @thread, "claudeAgent", "think, then ask: #{text}", %{
        "modelSelection" => %{"instanceId" => "claudeAgent", "model" => context.model}
      })

    # The CLI writes as the model it runs does, so it must run the scenario's.
    assert %{"kind" => "user_input"} = World.await_request(context, @thread)
    launch = World.await_provider_log(context, "claude", & &1["argv"])["argv"]
    assert launch |> Enum.join(" ") |> String.contains?("--model " <> context.model)
    context
  end

  step "{string} is shown as Claude's answer ahead of the question", %{args: [text]} = context do
    items = World.entities(context, @thread, "turn-item")
    assert [answer] = Enum.filter(items, &(&1["type"] == "assistant_message"))
    assert [question] = Enum.filter(items, &(&1["type"] == "user_input_request"))
    assert %{"text" => ^text, "streaming" => false, "status" => "completed"} = answer
    assert answer["ordinal"] < question["ordinal"]

    assert [%{"text" => ^text, "streaming" => false} = message] =
             for(
               m <- World.entities(context, @thread, "message"),
               m["role"] == "assistant",
               do: m
             )

    assert message["id"] == answer["messageId"]
    context
  end

  step "only the earlier thinking is shown as thinking", context do
    assert ["Two files match."] ==
             for(
               i <- World.entities(context, @thread, "turn-item"),
               i["type"] == "reasoning",
               do: i["text"]
             )

    context
  end

  # --- the context meter over a usage limit ---------------------------------------------

  step ~r/^a Claude thread's context meter shows (?<used>[\d,]+) tokens used$/,
       %{args: [used]} = context do
    used = tokens(used)
    # Mostly read from the prompt cache, as a long conversation's request is.
    spent = "spending 10 in, #{used - 1050} read, 940 written, 100 out, 0 thinking"

    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "hello, #{spent}")

    World.await_runs(context, @thread, ["completed"])
    assert [%{"usedTokens" => ^used}] = reported_usage(context)
    context
  end

  step "the next turn is stopped by a usage limit", context do
    context = World.post_message(context, @thread, "usage limit until unknown")
    World.await_runs(context, @thread, ["completed", "failed"])

    World.await_row(
      World.thread_id(context, @thread),
      &(&1["lastErrorClass"] == "usage_limit")
    )

    context
  end

  # A client's meter is the thread's latest report, out of the model's window.
  step ~r/^the context meter still shows (?<used>[\d,]+) tokens used, not 0%$/,
       %{args: [used]} = context do
    used = tokens(used)
    assert %{"usedTokens" => ^used, "maxTokens" => max} = List.last(reported_usage(context))
    assert max > used
    context
  end

  # The offer is the client's, made from the same reports: the stopped turn adds none of
  # its own, so there is no other count it could take.
  step "the offer to continue with less context still counts those tokens", context do
    assert [%{"usedTokens" => 244_541}] = reported_usage(context)
    assert [_, stopped] = turns(context)
    refute stopped["tokenUsage"]
    context
  end

  defp tokens(text), do: text |> String.replace(",", "") |> String.to_integer()

  defp turns(context),
    do: context |> World.entities(@thread, "provider-turn") |> Enum.sort_by(& &1["ordinal"])

  # Each context size Claude reported in the thread, oldest first.
  defp reported_usage(context) do
    for(%{"tokenUsage" => %{} = usage} <- turns(context), do: usage)
    |> Enum.sort_by(& &1["updatedAt"])
  end

  # Claude's messages, handled once this returns.
  defp says(context, thread \\ @thread, messages) do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, thread))
    session = :sys.get_state(pid, :infinity).session
    for message <- messages, do: send(pid, {:claude, session, {:message, message}})
    :sys.get_state(pid, :infinity)
  end
end
