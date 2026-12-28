defmodule HalC2.Steps.Providers.PermissionModes do
  @moduledoc """
  Steps for `features/providers/permission-modes.feature`: how a thread's runtime and
  interaction modes reach each provider (read from what the fakes were started with
  and sent, `HalC2.Test.Mc.World.provider_log/2`), approvals, and delegated children.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.FakeAcp
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @thread "Work"
  @instances %{
    "Codex" => "codex",
    "Claude" => "claudeAgent",
    "Grok" => "grok",
    "OpenCode" => "opencode",
    "Cursor" => "cursor"
  }
  @modes %{
    "supervised" => "approval-required",
    "auto-accept edits" => "auto-accept-edits",
    "auto" => "auto",
    "full access" => "full-access"
  }

  # --- defaults for new threads ---------------------------------------------------------------

  step "no default permission mode is set", context do
    {settings, _} = HalC2.Settings.get()
    refute settings["defaultRuntimeMode"]
    context
  end

  step "the environment default is full access", context do
    World.merge_settings(%{"defaultRuntimeMode" => "full-access"})
    context
  end

  step "the project {string} defaults to supervised", %{args: [project]} = context do
    id = World.project(context, project).id

    World.merge_settings(%{
      "projectSettingsOverrides" => %{id => %{"defaultRuntimeMode" => "approval-required"}}
    })

    context
  end

  # Said before the scenario has a thread, it is the mode of the one to come.
  step ~r/^the thread (?:is in|is) (?<mode>full access|supervised)$/, %{args: [mode]} = context do
    if context[:current_thread] == nil and context[:thread] == nil do
      Map.put(context, :mode, @modes[mode])
    else
      id = World.thread_id(context, World.current_thread(context))
      assert World.await_row(id, & &1)["runtimeMode"] == @modes[mode]
      context
    end
  end

  # --- each mode on each provider ---------------------------------------------------------------

  step ~r/^an? (?<provider>Claude|Codex|Grok|Cursor|OpenCode) thread in (?<mode>supervised|auto-accept edits|auto|full access)$/,
       %{args: [provider, mode]} = context do
    context
    |> World.fake_providers()
    |> Map.put(:pending_launch, %{
      instance: @instances[provider],
      fields: %{"runtimeMode" => @modes[mode]}
    })
  end

  step "Claude runs with the {string} permission mode", %{args: [mode]} = context do
    argv = launch_argv(context, "claude")
    assert ["--permission-mode", mode] in Enum.chunk_every(argv, 2, 1)
    # One permission flag only: a launch argument's flag is not passed again.
    assert Enum.count(argv, &(&1 == "--permission-mode")) == 1
    refute "--dangerously-skip-permissions" in argv
    context
  end

  step "Codex runs with the {string} approval policy and the {string} sandbox",
       %{args: [policy, sandbox]} = context do
    params = last_turn_start(context)
    assert params["approvalPolicy"] == policy
    assert params["sandboxPolicy"] == %{"type" => sandbox}
    context
  end

  step ~r/^Grok starts with (?:the (?<mode>\w+) permission mode|(?<all>every action approved))$/,
       %{args: args} = context do
    argv = launch_argv(context, "acp")

    case args do
      [mode | _] when mode not in [nil, ""] ->
        assert ["--permission-mode", mode] in Enum.chunk_every(argv, 2, 1)
        refute "--always-approve" in argv

      _ ->
        assert "--always-approve" in argv
        refute "--permission-mode" in argv
    end

    context
  end

  step "Cursor starts in auto-accept edits", context do
    assert ["--mode", "auto-accept-edits"] in Enum.chunk_every(launch_argv(context, "acp"), 2, 1)
    context
  end

  # --- auto -----------------------------------------------------------------------------------

  step "the agent runs a routine action", context do
    %{instance: instance, fields: fields} = context.pending_launch
    context = context |> Map.delete(:pending_launch) |> Map.put(:instance, instance)

    case instance do
      # Cursor's own agent program, whose sandbox stops the command first.
      "cursor" ->
        context
        |> HalC2.Steps.Providers.Cursor.signed_in()
        |> World.launch_on(@thread, instance, "run it sandboxed", fields)

      _ ->
        World.launch_on(context, @thread, instance, "approve", fields)
    end
  end

  step "the provider's automatic reviewer approves it", context do
    World.await_runs(context, @thread, ["completed"])
    assert StreamState.list(World.stream(context, @thread), "runtime-request") == []

    case context.instance do
      "codex" ->
        assert %{"approvalsReviewer" => "auto_review"} = last_turn_start(context)

        refute Enum.any?(
                 World.provider_log(context, "codex"),
                 &(get_in(&1, ["in", "id"]) == "approval-1")
               )

      "claudeAgent" ->
        assert ["--permission-mode", "auto"] in Enum.chunk_every(
                 launch_argv(context, "claude"),
                 2,
                 1
               )

        refute Enum.any?(
                 World.provider_log(context, "claude"),
                 &(get_in(&1, ["in", "type"]) == "control_response")
               )

      # Cursor reviews what its sandbox stopped, and then runs it.
      "cursor" ->
        assert %{"autoReview" => true, "sandbox" => true, "agentRetries" => true} =
                 context |> HalC2.Test.AcpFixtures.log("cursor-cursor") |> agent_made()

        assert %{"output" => output} =
                 context
                 |> World.entities(@thread, "turn-item")
                 |> Enum.filter(&(&1["type"] == "command_execution"))
                 |> List.last()

        assert output =~ "200 ok"
    end

    context
  end

  defp agent_made(log), do: log |> Enum.filter(&(&1["event"] == "agent")) |> List.last()

  step "the user is asked, as in supervised", context do
    assert %{"kind" => "command", "status" => "pending"} = World.await_request(context, @thread)
    context
  end

  # --- modes a provider offers --------------------------------------------------------------

  step "a Pi thread", context do
    context = World.fake_providers(context)

    World.merge_settings(%{
      "providers" => %{"pi" => %{"enabled" => true, "binaryPath" => context.fakes.acp}}
    })

    Map.put(context, :instance, "pi")
  end

  step "the user opens the permission mode choices", context do
    entry = World.provider(context, context.instance)
    assert entry, "#{context.instance} is not offered"
    # Clients offer every mode unless the provider names the ones it supports.
    Map.put(context, :permission_modes, entry["supportedRuntimeModes"] || Map.values(@modes))
  end

  step "the request is allowed without asking the user", context do
    World.await_runs(context, @thread, ["completed"])
    assert "Hello from acp" in World.replies(context, @thread)
    assert StreamState.list(World.stream(context, @thread), "runtime-request") == []
    assert %{"optionId" => "allow"} = acp_permission_answer(context)
    context
  end

  step "the user is asked to approve the command", context do
    request = World.await_request(context, @thread)
    assert request["kind"] == "command"
    context
  end

  # --- approval decisions -----------------------------------------------------------------------

  step ~r/^an? (?<provider>Codex|Claude|Grok) thread waiting on a command approval$/,
       %{args: [provider]} = context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, @instances[provider], "approve", %{
        "runtimeMode" => "approval-required"
      })

    request = World.await_request(context, @thread)
    assert request["kind"] == "command"
    Map.put(context, :request, request)
  end

  # Claude withdraws a request: its CLI's `control_cancel_request`, which the
  # session forwards to the runtime as `{:permission_cancelled, id}`.
  defp claude_withdraws(context) do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))
    native = String.replace_prefix(context.request["id"], "runtime-request:claudeAgent:", "")
    send(pid, {:claude, :sys.get_state(pid).session, {:permission_cancelled, native}})
    context
  end

  step "Claude withdraws the request before the user answers", context do
    claude_withdraws(context)
  end

  step "the thread no longer says it needs approval", context do
    World.await_value(context, @thread, fn state ->
      not Enum.any?(StreamState.list(state, "runtime-request"), &(&1["status"] == "pending"))
    end)

    context
  end

  # --- approval feedback that cannot be delivered ----------------------------------------------

  # The approval is gone by the time the reply arrives: Claude withdrew it.
  step "the user's feedback for the approval cannot be delivered", context do
    context = claude_withdraws(context)

    World.await_value(context, @thread, fn state ->
      match?(
        %{"status" => "cancelled"},
        StreamState.get(state, "runtime-request")[context.request["id"]]
      )
    end)

    refusal = respond_with_feedback(context, "run it in a safer manner")
    Map.merge(context, %{feedback: "run it in a safer manner", refusal: refusal})
  end

  # The client keeps its draft when the MC refuses the reply, so the MC must refuse
  # with a reason the client can show, and nothing of the reply may land anywhere.
  step "the composer still holds the reply", context do
    assert {:error, "This approval is no longer pending."} = context.refusal

    request = StreamState.get(World.stream(context, @thread), "runtime-request")
    refute Map.has_key?(request[context.request["id"]], "feedback")

    refute Enum.any?(
             World.entities(context, @thread, "turn-item"),
             &(&1["requestId"] == context.request["id"] and Map.has_key?(&1, "feedback"))
           )

    refute Enum.any?(
             World.provider_log(context, "claude"),
             &(inspect(&1) =~ context.feedback)
           )

    context
  end

  # Feedback is text: a reply carrying the draft's attachments is refused, so they
  # never leave the draft.
  step "attachments in the draft stay there, since feedback is text only", context do
    reply = %{"text" => context.feedback, "attachments" => [%{"type" => "image"}]}
    assert {:error, "Feedback must be text."} = respond_with_feedback(context, reply)
    context
  end

  defp respond_with_feedback(context, feedback) do
    HalC2.Orchestration.dispatch(%{
      "type" => "runtime-request.respond",
      "threadId" => World.thread_id(context, @thread),
      "requestId" => context.request["id"],
      "feedback" => feedback
    })
  end

  step "the user allows it as Claude stops waiting for the answer", context do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "runtime-request.respond",
        "threadId" => World.thread_id(context, @thread),
        "requestId" => context.request["id"],
        "decision" => "accept"
      })

    context = claude_withdraws(context)
    # The withdrawal is in the runtime's hands before the outcome is read.
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))
    :sys.get_state(pid)
    context
  end

  step "the approval is closed as allowed", context do
    World.await_value(context, @thread, fn state ->
      match?(
        [%{"status" => "resolved", "decision" => "accept"}],
        StreamState.list(state, "runtime-request")
      )
    end)

    context
  end

  step ~r/^the provider receives (?<received>accept|decline|allow|a denial saying "(?<message>[^"]*)"|its allow-always option|its reject-once option)$/,
       %{args: [received | rest]} = context do
    World.await_idle(context, @thread)

    case received do
      "accept" ->
        assert codex_decision(context) == "accept"

      "decline" ->
        assert codex_decision(context) == "decline"

      "allow" ->
        assert %{"behavior" => "allow"} = claude_answer(context)

      "its allow-always option" ->
        assert %{"optionId" => "always"} = acp_permission_answer(context)

      "its reject-once option" ->
        assert %{"optionId" => "deny"} = acp_permission_answer(context)

      _denial ->
        assert %{"behavior" => "deny", "message" => message} = claude_answer(context)
        assert message == hd(rest)
    end

    context
  end

  # Closed as cancelled however it came about: an interrupted turn (whose run
  # other steps see interrupted) or a request the provider withdrew, whose
  # turn carries on.
  step "the approval is closed as cancelled", context do
    World.await_value(context, @thread, fn state ->
      match?(
        %{"status" => "cancelled"},
        StreamState.get(state, "runtime-request")[context.request["id"]]
      )
    end)

    context
  end

  # --- questions and plans ----------------------------------------------------------------------

  step "Claude asked the user a question", context do
    context =
      context |> World.fake_providers() |> World.launch_on(@thread, "claudeAgent", "ask me")

    Map.put(context, :request, World.await_request(context, @thread))
  end

  step "Claude is told {string}", %{args: [message]} = context do
    World.await_idle(context, @thread)
    assert %{"behavior" => "deny", "message" => ^message} = claude_answer(context)
    context
  end

  step "a Claude thread in plan mode", context do
    context |> World.fake_providers() |> Map.put(:interaction_mode, "plan")
  end

  step "Claude proposes a plan", context do
    context =
      World.launch_on(context, @thread, "claudeAgent", "make a plan", %{
        "interactionMode" => context.interaction_mode
      })

    World.await_idle(context, @thread)
    context
  end

  step "the plan is shown to the user", context do
    assert [%{"kind" => "proposed_plan", "status" => "active", "markdown" => "# Plan\n- do it"}] =
             StreamState.list(World.stream(context, @thread), "plan")

    context
  end

  step "Claude stops to wait for the user's feedback", context do
    assert %{"behavior" => "deny", "message" => message} = claude_answer(context)
    assert message =~ "Stop here and wait for the user's feedback"
    assert ["completed"] = Enum.map(World.runs(context, @thread), & &1["status"])
    context
  end

  step "a resumed Codex thread that last ran in plan mode", context do
    context
    |> World.fake_providers()
    |> World.run_turns(@thread, "codex", ["make a plan"], %{"interactionMode" => "plan"})
  end

  step "the user sends a message in default mode", context do
    set_mode(context, "thread.interaction-mode.set", %{"interactionMode" => "default"})
    run_turn(context, "hello")
  end

  step "Codex runs in default mode", context do
    starts = turn_starts(context)
    assert Enum.map(starts, & &1["collaborationMode"]["mode"]) == ["plan", "default"]
    # Both turns ran on the same Codex thread, which would keep plan mode otherwise.
    assert starts |> Enum.map(& &1["threadId"]) |> Enum.uniq() |> length() == 1
    context
  end

  # --- delegated children -----------------------------------------------------------------------

  step "a supervised thread", context do
    running(context, %{"runtimeMode" => "approval-required"})
  end

  step "a thread in plan mode", context do
    running(context, %{"interactionMode" => "plan"})
  end

  step "an auto-accept edits thread in plan mode", context do
    running(context, %{"runtimeMode" => "auto-accept-edits", "interactionMode" => "plan"})
  end

  step "the agent delegates a task in full access", context do
    delegate(context, %{"runtimeMode" => "full-access"})
  end

  step "the agent delegates a task in default mode", context do
    delegate(context, %{"interactionMode" => "default"})
  end

  step "the agent delegates a task without naming modes", context do
    delegate(context, %{})
  end

  step "the delegation is refused with {string}", %{args: [message]} = context do
    assert {:error, text} = context.delegation
    assert text =~ message
    context
  end

  step "the delegation is refused because the child mode is broader than plan", context do
    assert {:error, text} = context.delegation
    assert text =~ "Child interaction mode default is broader than parent mode plan."
    context
  end

  step "the child thread runs in auto-accept edits and plan mode", context do
    assert {:ok, %{"childThreadId" => child}} = context.delegation
    row = World.await_row(child, & &1)
    assert {row["runtimeMode"], row["interactionMode"]} == {"auto-accept-edits", "plan"}
    context
  end

  # --- changing the mode mid-thread (the TUI's toggles) --------------------------------------

  step "a supervised thread with a running turn", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "codex", "wait for me", %{
        "runtimeMode" => "approval-required"
      })

    World.await_running(context, @thread)
    context
  end

  step "the running turn keeps supervised", context do
    assert [%{"approvalPolicy" => "untrusted"}] = turn_starts(context)
    # The running turn ends as it started; the next one picks up the change.
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, @thread)
      })

    World.await_idle(context, @thread)
    context
  end

  step "the next turn runs in full access", context do
    run_turn(context, "hello")
    assert %{"approvalPolicy" => "never"} = last_turn_start(context)
    context
  end

  step "the user switches the thread to auto-accept edits on desktop or mobile", context do
    set_mode(context, "thread.runtime-mode.set", %{"runtimeMode" => "auto-accept-edits"})
    context
  end

  step "the thread is in auto-accept edits at once", context do
    assert World.thread(context, @thread)["runtimeMode"] == "auto-accept-edits"
    context
  end

  step "the next turn runs in auto-accept edits", context do
    # The delegating turn that "a supervised thread" left running ends first.
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, @thread)
      })

    World.await_idle(context, @thread)
    run_turn(context, "hello")

    assert %{"approvalPolicy" => "on-request", "sandboxPolicy" => %{"type" => "workspaceWrite"}} =
             last_turn_start(context)

    context
  end

  step "a full access Claude thread with a running turn", context do
    running_claude(context, "full-access")
  end

  # The can_use_tool fields Claude Code (2.1.322) sends for each reason it asks.
  @ask_causes %{
    "an ask rule in the user's Claude permissions" => %{
      "decision_reason" =>
        "Permission rule 'Bash(git push:*)' from user settings requires approval",
      "decision_reason_type" => "rule"
    },
    "a hook in the user's Claude settings" => %{
      "decision_reason" => "Hook PreToolUse:Bash asked for approval: pushes need a second look",
      "decision_reason_type" => "hook"
    },
    "a safety check Claude never bypasses" => %{
      "decision_reason" => "The permission check for this command did not finish",
      "decision_reason_type" => "safetyCheck",
      "suppress_always_allow_rule" => true
    },
    "the organisation's ask ceiling for the tool" => %{
      "decision_reason_type" => "other",
      "decision_reason_code" => "org_ask_ceiling"
    },
    "an ask rule Claude reports by another reason" => %{
      "decision_reason_type" => "other",
      "matched_ask_rule" => %{
        "source" => "userSettings",
        "tool_name" => "Bash",
        "rule_content" => "git push:*"
      }
    },
    "a tool that needs the user" => %{
      "decision_reason_type" => "other",
      "requires_user_interaction" => true
    },
    "a sandbox override under the read block" => %{"decision_reason_type" => "sandboxOverride"},
    "a compound command under the read block" => %{
      "decision_reason_type" => "subcommandResults",
      "decision_reason_code" => "outside_reads_blocked"
    },
    "a kind of ask a newer Claude Code added" => %{"decision_reason_type" => "futureCheck"},
    "a reason code a newer Claude Code added" => %{
      "decision_reason_type" => "other",
      "decision_reason_code" => "memory_paused"
    },
    "a safety check inside a compound command" => %{
      "decision_reason" => "rm -rf on a path Claude could not verify always asks",
      "decision_reason_type" => "subcommandResults",
      "classifier_approvable" => false
    },
    "a compound command" => %{"decision_reason_type" => "subcommandResults"},
    "a path outside the working directories" => %{
      "decision_reason_type" => "workingDir",
      "blocked_path" => "/srv/elsewhere"
    },
    "a shell operator Claude asks about" => %{
      "decision_reason" => "This command uses shell operators that require approval for safety",
      "decision_reason_type" => "other"
    },
    "the permission mode itself" => %{"decision_reason_type" => "mode"},
    "the auto-mode classifier" => %{
      "decision_reason" => "Auto mode held this command for review",
      "decision_reason_type" => "classifier"
    }
  }

  defp running_claude(context, mode) do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "wait for me", %{"runtimeMode" => mode})

    World.await_running(context, @thread)
    context
  end

  defp claude_runtime(context) do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))
    pid
  end

  # What `session` hands the runtime for Claude's `can_use_tool` under `control_id`,
  # and the request it opens.
  defp claude_ask(pid, session, control_id, context_fields) do
    send(
      pid,
      {:claude, session,
       {:permission, control_id, "Bash", %{"command" => "git push"},
        Map.put(context_fields, "title", "Claude wants to run git push")}}
    )

    %{"id" => "runtime-request:claudeAgent:#{control_id}"}
  end

  step ~r/^a supervised Claude turn asks to run a command because of (?<cause>.+)$/,
       %{args: [cause]} = context do
    fields = Map.fetch!(@ask_causes, cause)
    context = running_claude(context, "approval-required")
    pid = claude_runtime(context)

    request =
      claude_ask(pid, :sys.get_state(pid).session, "perm-why", fields)

    World.await_value(context, @thread, fn state ->
      match?(%{"status" => "pending"}, StreamState.get(state, "runtime-request")[request["id"]])
    end)

    Map.put(context, :request, request)
  end

  step "Claude's approval still waits on the user", context do
    # The runtime has handled the switch once it answers a state read.
    _ = :sys.get_state(claude_runtime(context))

    assert %{"status" => "pending"} =
             StreamState.get(World.state(context, @thread), "runtime-request")[
               context.request["id"]
             ]

    context
  end

  step "a supervised Claude thread with a running turn", context do
    running_claude(context, "approval-required")
  end

  # The ask reaches the runtime after the switch and before the switch is done: the
  # order the session hands on an ask Claude wrote before it read the switch.
  step "Claude asks to run a command just before it takes a switch to full access", context do
    pid = claude_runtime(context)
    session = :sys.get_state(pid).session
    :ok = :sys.suspend(pid)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.runtime-mode.set",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, @thread),
        "runtimeMode" => "full-access"
      })

    request = claude_ask(pid, session, "perm-race", %{})
    :ok = :sys.resume(pid)
    Map.put(context, :request, request)
  end

  step "Claude's asked command is approved without the user", context do
    World.await_value(context, @thread, fn state ->
      match?(
        %{"status" => "resolved", "decision" => "accept"},
        StreamState.get(state, "runtime-request")[context.request["id"]]
      )
    end)

    context
  end

  step "Claude's running session switches to the {string} permission mode",
       %{args: [mode]} = context do
    World.await_provider_log(
      context,
      "claude",
      &(get_in(&1, ["in", "request"]) == %{"subtype" => "set_permission_mode", "mode" => mode})
    )

    context
  end

  step "Claude's waiting command is approved without the user", context do
    assert %{"behavior" => "allow"} = claude_answer(context)

    World.await_value(context, @thread, fn state ->
      match?(
        %{"status" => "resolved", "decision" => "accept"},
        StreamState.get(state, "runtime-request")[context.request["id"]]
      )
    end)

    World.await_idle(context, @thread)
    assert "allowed" in World.replies(context, @thread)
    context
  end

  step "a full access thread", context do
    context |> World.fake_providers() |> World.run_turns(@thread, "codex", ["hello"])
  end

  step "the user switches the thread to supervised", context do
    set_mode(context, "thread.runtime-mode.set", %{"runtimeMode" => "approval-required"})
    context
  end

  step "the next turn asks before commands and file changes", context do
    context = World.post_message(context, @thread, "approve")
    assert %{"kind" => "command"} = World.await_request(context, @thread)

    assert %{"approvalPolicy" => "untrusted", "sandboxPolicy" => %{"type" => "readOnly"}} =
             last_turn_start(context)

    context
  end

  # --- what an approval covers ------------------------------------------------------------------

  step "Claude asks to run a command", context do
    %{instance: instance, fields: fields} = context.pending_launch

    context
    |> Map.delete(:pending_launch)
    |> World.launch_on(@thread, instance, "approve", fields)
  end

  # Claude Code in acceptEdits still asks about commands, and the MC passes the
  # question on instead of answering it as full access would.
  step "the command is not approved as if the thread had full access", context do
    assert ["--permission-mode", "acceptEdits"] in Enum.chunk_every(
             launch_argv(context, "claude"),
             2,
             1
           )

    refute Enum.any?(
             World.provider_log(context, "claude"),
             &(get_in(&1, ["in", "type"]) == "control_response")
           )

    assert [%{"status" => "pending"}] =
             StreamState.list(World.stream(context, @thread), "runtime-request")

    assert [%{"status" => status}] = World.runs(context, @thread)
    assert status in ["running", "waiting"]
    context
  end

  step "a supervised thread runs on an ACP agent such as OpenCode or Cursor", context do
    context
    |> World.fake_providers()
    |> Map.put(:instance, "opencode")
  end

  step "the user allows a command once", context do
    ask_and_answer(context, context.instance, "accept")
  end

  step "the command runs", context do
    World.await_runs(context, @thread, ["completed"])
    assert %{"outcome" => "selected", "optionId" => "allow"} = acp_permission_answer(context)
    assert "Hello from acp" in World.replies(context, @thread)
    context
  end

  step "the agent asks to run the same command again", context do
    World.post_message(context, @thread, "approve")
  end

  # Shared with timeline/approvals-and-questions.feature, whose Claude scenario counts
  # the Claude processes started (`:claude_starts`).
  step "the user is asked again", context do
    cond do
      Map.has_key?(context, :claude_starts) ->
        HalC2.Steps.Timeline.ApprovalsAndQuestions.asked_again_by_new_claude_session(context)

      # An ACP agent's edit through the client (`acp_client_policy_steps.exs`).
      check = context[:asked_again] ->
        check.()
        context

      context[:provider] == "pi" ->
        request = HalC2.Test.FakeAcp.await_request(context)
        assert request["status"] == "pending"
        assert request["id"] != context.request["id"]
        context

      true ->
        asked_again_by_acp_agent(context)
    end
  end

  defp asked_again_by_acp_agent(context) do
    request = World.await_request(context, @thread)
    assert request["kind"] == "command"
    assert request["id"] != context.request["id"]
    # The agent's second question is still open: nobody answered it for the user.
    assert acp_answers(context, "perm-2") == []
    context
  end

  # Grok is the scripted agent here (`HalC2.Test.FakeAcp`): "run a command" asks about
  # `npm test`, "list the files" about `ls -la`.
  @list_files %{
    "match" => "list the files",
    "steps" => [
      %{
        "permission" => %{
          "toolCallId" => "cmd-9",
          "title" => "ls -la",
          "kind" => "execute",
          "rawInput" => %{"command" => "ls -la"}
        }
      },
      %{"text" => "Listed them."}
    ]
  }

  step ~r/^the user chose "Always allow this session" for a Grok command$/, context do
    context =
      context
      |> FakeAcp.install("grok", %{"turns" => [@list_files | FakeAcp.turns()]}, enabled: true)
      |> FakeAcp.thread(@thread, "approval-required")
      |> FakeAcp.send_message("run a command")

    request = FakeAcp.await_request(context)
    assert %{"kind" => "command"} = request
    context = FakeAcp.respond(context, request["id"], %{"decision" => "acceptForSession"})
    FakeAcp.await_runs(context, 1)

    assert [%{"result" => %{"outcome" => %{"outcome" => "selected", "optionId" => "always"}}}] =
             FakeAcp.answers(context)

    Map.put(context, :request, request)
  end

  step "Grok runs the same command again", context do
    FakeAcp.send_message(context, "run a command")
  end

  step "a different command still asks", context do
    # The second `npm test` raised no approval: the first is the thread's only one.
    assert [context.request["id"]] ==
             for(
               r <- StreamState.list(World.stream(context, @thread), "runtime-request"),
               do: r["id"]
             )

    context = FakeAcp.send_message(context, "list the files")
    request = FakeAcp.await_request(context)
    assert %{"kind" => "command", "status" => "pending"} = request
    assert request["id"] != context.request["id"]
    # Grok's question about it is still open.
    assert length(FakeAcp.answers(context)) == 2
    context
  end

  # The same command, asked about by Grok in a thread of another project.
  step "a thread in another project asks Grok to run the same command", context do
    context =
      context
      |> World.create_project("blog")
      |> World.create_thread("Other", "blog", %{
        "modelSelection" => %{"instanceId" => "grok", "model" => "fake/one"},
        "runtimeMode" => "approval-required"
      })

    context
    |> FakeAcp.send_message("run a command", "Other")
    |> Map.put(:current_thread, "Other")
  end

  # --- a Codex session's allowances ------------------------------------------------------

  # Each command is another one, so none is allowed for being the one the user answered.
  step "a supervised Codex thread", context do
    supervised_codex(context)
  end

  step "the user chooses {string} for a command", %{args: [choice]} = context do
    assert choice == "Always allow this session"
    always_allow(context, "approve running `ls lib`", "command")
  end

  step "later commands in that Codex session run without asking", context do
    context
    |> runs_unasked("approve running `ls test`")
    |> runs_unasked("approve running `mix compile`")
  end

  step "a file change still asks until the user always allows file changes too", context do
    context
    |> always_allow("approve file again", "file-change")
    |> runs_unasked("approve file again")
    |> runs_unasked("approve running `ls prop`")
  end

  step "the user always allowed commands in a supervised Codex thread", context do
    context
    |> supervised_codex()
    |> always_allow("approve running `ls lib`", "command")
    |> runs_unasked("approve running `ls test`")
  end

  step "a turn runs in another access mode and the thread returns to supervised", context do
    set_mode(context, "thread.runtime-mode.set", %{"runtimeMode" => "auto-accept-edits"})
    context = run_turn(context, "hello")
    assert %{"sandboxPolicy" => %{"type" => "workspaceWrite"}} = last_turn_start(context)
    set_mode(context, "thread.runtime-mode.set", %{"runtimeMode" => "approval-required"})
    context
  end

  step "the next command asks again", context do
    {context, request} = asks(context, "approve running `ls docs`", "command")
    answer(context, request, "accept")
    context
  end

  step "changing the access mode away and back between turns ends the allowance", context do
    context =
      context
      |> always_allow("approve running `ls src`", "command")
      |> runs_unasked("approve running `ls lib/src`")

    away_and_back(context)
    {context, request} = asks(context, "approve running `ls docs/user`", "command")
    Map.put(context, :request, request)
  end

  # The approval still open is answered once the user has moved the thread to another mode,
  # and another once they have moved it back as well.
  step "an approval answered after the mode changed does not bring the allowance back",
       context do
    set_mode(context, "thread.runtime-mode.set", %{"runtimeMode" => "full-access"})
    answer(context, context.request, "acceptForSession")
    set_mode(context, "thread.runtime-mode.set", %{"runtimeMode" => "approval-required"})
    {context, request} = asks(context, "approve running `ls config`", "command")
    away_and_back(context)
    answer(context, request, "acceptForSession")
    {context, request} = asks(context, "approve running `ls config/dev`", "command")
    answer(context, request, "accept")
    context
  end

  # The very same request each time: the one Codex could remember by itself.
  @codex_acts %{
    "run one command" => {"approve running `ls lib`", "command"},
    "change one file" => {"approve file again", "file-change"}
  }

  step ~r/^the user always allows Codex to (?<act>run one command|change one file)$/,
       %{args: [act]} = context do
    {text, kind} = @codex_acts[act]
    always_allow(context, text, kind)
  end

  step ~r/^Codex may (?<act>run one command|change one file) again without asking$/,
       %{args: [act]} = context do
    runs_unasked(context, elem(@codex_acts[act], 0))
  end

  step ~r/^once the access mode was changed away and back, Codex asks to (?<act>run one command|change one file) again$/,
       %{args: [act]} = context do
    away_and_back(context)
    {text, kind} = @codex_acts[act]
    {context, request} = asks(context, text, kind)
    answer(context, request, "accept")
    context
  end

  defp away_and_back(context) do
    for mode <- ~w(full-access approval-required),
        do: set_mode(context, "thread.runtime-mode.set", %{"runtimeMode" => mode})
  end

  step "the allowance is forgotten when the thread's Codex session is released", context do
    context =
      context
      |> always_allow("approve running `ls priv`", "command")
      |> runs_unasked("approve running `ls rel`")

    :ok = HalC2.Orchestration.release_session(World.thread_id(context, @thread))
    {context, request} = asks(context, "approve running `ls apps`", "command")
    answer(context, request, "accept")
    context
  end

  defp supervised_codex(context) do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "codex", "hello", %{"runtimeMode" => "approval-required"})

    World.await_runs(context, @thread, ["completed"])
    context
  end

  # The agent is told `text`, asks the user about it, and the user always allows it.
  defp always_allow(context, text, kind) do
    {context, request} = asks(context, text, kind)
    answer(context, request, "acceptForSession")
    context
  end

  # The agent is told `text` and waits on the user: the open request.
  defp asks(context, text, kind) do
    known = approvals(context)
    context = World.post_message(context, @thread, text)
    request = World.await_request(context, @thread)
    assert request["kind"] == kind
    refute request["id"] in known
    {context, request}
  end

  # The agent is told `text`, and its request is accepted without the user seeing one.
  defp runs_unasked(context, text) do
    known = approvals(context)
    decisions = codex_decisions(context)
    context = World.post_message(context, @thread, text)

    World.await_value(context, @thread, fn state ->
      assert Enum.map(StreamState.list(state, "runtime-request"), & &1["id"]) -- known == [],
             "the user was asked about #{text}"

      match?(
        %{"status" => "completed"},
        state |> StreamState.list("run") |> Enum.max_by(& &1["ordinal"])
      ) and length(StreamState.list(state, "run")) == length(turn_starts(context))
    end)

    # For this one time: Codex keeps nothing of it past the mode it was allowed in.
    assert codex_decisions(context) == decisions ++ ["accept"]
    context
  end

  defp approvals(context),
    do: for(r <- World.entities(context, @thread, "runtime-request"), do: r["id"])

  # What the MC answered each of Codex's approvals with, oldest first.
  defp codex_decisions(context) do
    for %{"in" => %{"id" => "approval-1", "result" => %{"decision" => decision}}} <-
          World.provider_log(context, "codex"),
        do: decision
  end

  defp answer(context, request, decision) do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "runtime-request.respond",
        "threadId" => World.thread_id(context, @thread),
        "requestId" => request["id"],
        "decision" => decision
      })

    World.await_idle(context, @thread)
  end

  # --- Antigravity ------------------------------------------------------------------------------

  # Antigravity is the scripted agent, which asks about a command when told "approve".
  @antigravity_approve %{
    "match" => "approve",
    "steps" => [
      %{
        "permission" => %{
          "toolCallId" => "cmd-1",
          "title" => "ls",
          "kind" => "execute",
          "rawInput" => %{"command" => "ls"}
        }
      },
      %{"text" => "Ran it."}
    ]
  }

  step ~r/^an? Antigravity thread in (?<mode>auto-accept edits|auto|full access)$/,
       %{args: [mode]} = context do
    antigravity_thread(context, mode)
  end

  # `HalC2.Steps.Providers.AntigravityShows` has the supervised step.
  @doc false
  def antigravity_thread(context, mode) do
    context
    |> HalC2.Steps.Providers.AntigravityFixture.install([@antigravity_approve | FakeAcp.turns()])
    |> Map.put(:pending_launch, %{
      instance: "antigravity",
      fields: %{"runtimeMode" => @modes[mode], "model" => "fake/one"}
    })
  end

  # The mode the session is set to before its first message.
  step ~r/^Antigravity runs in its (?<mode>default|auto_edit|yolo) mode$/,
       %{args: [mode]} = context do
    sent =
      for %{"recv" => %{"method" => method} = message} <- FakeAcp.log(context, "antigravity"),
          method in ["session/set_mode", "session/prompt"],
          do: {method, message["params"]["modeId"]}

    assert sent == [{"session/set_mode", mode}, {"session/prompt", nil}]
    context
  end

  step "Antigravity sends its own approval request", context do
    %{instance: instance, fields: fields} = context.pending_launch

    context
    |> Map.delete(:pending_launch)
    |> World.launch_on(@thread, instance, "approve", fields)
  end

  # A supervised thread on `instance` whose agent asks about a command, answered with
  # `decision`; the request stays in the context.
  defp ask_and_answer(context, instance, decision) do
    context =
      World.launch_on(context, @thread, instance, "approve", %{
        "runtimeMode" => "approval-required"
      })

    request = World.await_request(context, @thread)
    assert request["kind"] == "command"

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "runtime-request.respond",
        "threadId" => World.thread_id(context, @thread),
        "requestId" => request["id"],
        "decision" => decision
      })

    Map.put(context, :request, request)
  end

  # What the MC answered the fake agent's permission request `id` with.
  defp acp_answers(context, id) do
    for entry <- World.provider_log(context, "acp"),
        get_in(entry, ["in", "id"]) == id,
        outcome = get_in(entry, ["in", "result", "outcome"]),
        do: outcome
  end

  # --- helpers ----------------------------------------------------------------------------------

  defp launch_argv(context, log) do
    %{"argv" => argv} = World.await_provider_log(context, log, &Map.has_key?(&1, "argv"))
    argv
  end

  defp turn_starts(context) do
    for entry <- World.provider_log(context, "codex"),
        get_in(entry, ["in", "method"]) == "turn/start",
        do: entry["in"]["params"]
  end

  defp last_turn_start(context) do
    World.await_provider_log(context, "codex", &(get_in(&1, ["in", "method"]) == "turn/start"))
    List.last(turn_starts(context))
  end

  defp codex_decision(context) do
    World.await_provider_log(context, "codex", &(get_in(&1, ["in", "id"]) == "approval-1"))
    |> get_in(["in", "result", "decision"])
  end

  defp claude_answer(context) do
    World.await_provider_log(
      context,
      "claude",
      &(get_in(&1, ["in", "type"]) == "control_response")
    )
    |> get_in(["in", "response", "response"])
  end

  defp acp_permission_answer(context) do
    World.await_provider_log(context, "acp", &(get_in(&1, ["in", "id"]) == "perm-1"))
    |> get_in(["in", "result", "outcome"])
  end

  defp set_mode(context, type, fields) do
    {:ok, _} =
      HalC2.Orchestration.dispatch(
        Map.merge(
          %{
            "type" => type,
            "commandId" => "cmd-#{System.unique_integer([:positive])}",
            "threadId" => World.thread_id(context, World.current_thread(context))
          },
          fields
        )
      )
  end

  defp run_turn(context, text) do
    count = length(World.runs(context, @thread))
    context = World.post_message(context, @thread, text)
    World.await_value(context, @thread, &(length(StreamState.list(&1, "run")) > count))
    World.await_idle(context, @thread)
    context
  end

  # A Codex thread whose turn is running, so its agent can call HAL-C2's tools.
  defp running(context, fields) do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "codex", "wait for me", fields)

    World.await_running(context, @thread)
    Mc.ensure(HalC2.Mcp)
    :ok = HalC2.Shell.subscribe(self())
    World.await_row(World.thread_id(context, @thread), & &1)
    context
  end

  defp delegate(context, modes) do
    %{authorization: auth} = HalC2.Mcp.server(World.thread_id(context, @thread), "codex")

    body =
      JSON.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{
          "name" => "delegate_task",
          "arguments" => Map.merge(%{"task" => "Look into the tests"}, modes)
        }
      })

    result =
      case HalC2.Mcp.handle(auth, body) do
        {200, %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}}} ->
          {:error, text}

        {200, %{"result" => %{"structuredContent" => result}}} ->
          {:ok, result}
      end

    Map.put(context, :delegation, result)
  end
end
