defmodule HalC2.Steps.Providers.AcpRegistryQuirks do
  @moduledoc """
  Steps for `features/providers/acp-registry.feature`: what the registry agents Devin and
  Mistral Vibe add to plain ACP, which of an agent's choices an approval is answered with,
  and how a turn the agent cancels ends. The agent is the scripted "acme"
  (`HalC2.Test.AcpScript`), as the registry agent the scenario names.
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions
  import HalC2.Test.AcpScript

  alias HalC2.StreamState
  alias HalC2.Test.AcpFixtures, as: Acp
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  # --- helpers -----------------------------------------------------------------------

  # The instance "acme" is the registry agent `agent`, run as the scripted fake.
  defp registry_agent(ctx, agent, mode \\ "full-access") do
    ctx =
      if Map.has_key?(ctx.clients, "ops"),
        do: ctx,
        else: World.put_client(ctx, "ops", Mc.connect(ctx.mc))

    ctx = Acp.serve_registry(ctx)
    ctx = Acp.publish(ctx, [Acp.acme_agent(ctx), Acp.acme_agent(ctx, id: agent)])
    Acp.run_as(ctx, "acme", "acme")
    Acp.add_registry_instance("acme", agent)
    Mc.ensure(HalC2.Orchestration.CommandTail)
    Map.merge(ctx, %{scripted: true, mode: mode})
  end

  defp entities(thread_id, kind), do: thread_id |> Acp.stream() |> StreamState.list(kind)

  defp of_type(items, type), do: Enum.filter(items, &(&1["type"] == type))

  # --- Devin -------------------------------------------------------------------------

  @task "Count the modules and say how many there are."

  defp says(text, meta) do
    update(%{
      "sessionUpdate" => "agent_message_chunk",
      "content" => %{"type" => "text", "text" => text},
      "_meta" => meta
    })
  end

  defp devin_started do
    update(%{
      "sessionUpdate" => "tool_call",
      "toolCallId" => "spawn-1",
      "title" => "Tool",
      "status" => "completed",
      "_meta" => %{
        "cognition.ai/subagent_started" => %{
          "agentId" => "helper",
          "title" => "Count modules",
          "task" => @task
        }
      }
    })
  end

  # Another call than the one that started it.
  defp devin_ended(ended) do
    update(%{
      "sessionUpdate" => "tool_call",
      "toolCallId" => "report-1",
      "title" => "Tool",
      "status" => "completed",
      "_meta" => %{"cognition.ai/subagent_completed" => Map.put(ended, "agentId", "helper")}
    })
  end

  defp child(ctx) do
    assert [%{"childThreadId" => child} = subagent] = entities(thread(ctx), "subagent")
    assert is_binary(child)
    {child, subagent}
  end

  step "a thread runs on the registry agent {string}", %{args: [agent]} = context do
    registry_agent(context, agent)
  end

  step "Devin starts a subagent with a task", context do
    child = %{"cognition.ai/subagent_context" => %{"parentAgentId" => "helper"}}
    root = %{"cognition.ai/subagent_context" => %{"parentAgentId" => "root"}}

    run(context, [
      devin_started(),
      says("There are three.", child),
      update(%{
        "sessionUpdate" => "tool_call",
        "toolCallId" => "ls-1",
        "title" => "List",
        "kind" => "execute",
        "status" => "completed",
        "rawInput" => %{"command" => "ls lib"},
        "_meta" => child
      }),
      says("A helper is counting.", root)
    ])
  end

  step "the subagent appears as a child thread whose first message is the task", context do
    {child, subagent} = child(context)
    assert subagent["title"] == "Count modules"
    assert [%{"role" => "user", "text" => @task} | _] = entities(child, "message")
    Map.put(context, :child, child)
  end

  step "what the subagent says and does is shown in that child thread, not the parent",
       context do
    assert Acp.assistant_text(context.child) == "There are three."

    assert [%{"input" => "ls lib"}] =
             context.child |> entities("turn-item") |> of_type("command_execution")

    assert Acp.assistant_text(thread(context)) =~ "A helper is counting."
    refute Acp.assistant_text(thread(context)) =~ "There are three."
    assert context |> items() |> of_type("command_execution") == []
    context
  end

  step "Devin started a subagent", context do
    context |> registry_agent("devin") |> Map.put(:script, [devin_started()])
  end

  step ~r/^the subagent (?<ends>finishes with a summary|reports that it did not succeed)$/,
       %{args: [ends]} = context do
    ended =
      case ends do
        "finishes with a summary" -> %{"success" => true, "summary" => "Three modules."}
        "reports that it did not succeed" -> %{"success" => false}
      end

    # The turn is left open: the subagent ends by its own report, not with the turn.
    hold(context, context.script ++ [devin_ended(ended)])
  end

  step ~r/^the child thread is shown as (?<shown>completed, with the summary as its result|failed)$/,
       %{args: [shown]} = context do
    {child, subagent} = child(context)

    status = if shown == "failed", do: "failed", else: "completed"
    assert subagent["status"] == status
    assert subagent["completedAt"]
    # The parent's row for it, which opens the child thread.
    assert [%{"status" => ^status, "childThreadId" => ^child}] =
             context |> items() |> of_type("subagent")

    if status == "completed" do
      assert subagent["result"] == "Three modules."
      assert Acp.assistant_text(child) == "Three modules."
    end

    interrupt(context)
    context
  end

  step "Devin streams two messages in one turn", context do
    message = &%{"cognition.ai/streamingMessageId" => &1}

    context
    |> registry_agent("devin")
    |> run([
      says("First ", message.("m1")),
      says("paragraph.", message.("m1")),
      says("Second paragraph.", message.("m2"))
    ])
  end

  step "the thread shows them as two separate messages", context do
    # The script's own last words come after.
    assert ["First paragraph.", "Second paragraph." | _] =
             context |> items() |> of_type("assistant_message") |> Enum.map(& &1["text"])

    context
  end

  step "Devin calls a tool it titles only {string}", %{args: [title]} = context do
    call = %{"toolCallId" => "tool-1", "title" => title}
    meta = %{"cognition.ai/inferenceToolName" => "find_symbol"}

    context
    |> registry_agent("devin")
    |> run([
      update(
        Map.merge(call, %{
          "sessionUpdate" => "tool_call",
          "status" => "in_progress",
          "kind" => "other",
          "_meta" => meta
        })
      ),
      # An update that names no more than "Tool" leaves the name as it is.
      update(Map.merge(call, %{"sessionUpdate" => "tool_call_update", "status" => "completed"}))
    ])
  end

  step "the thread shows the tool under the name Devin gave it internally", context do
    assert [%{"toolName" => "find_symbol", "status" => "completed"}] =
             context |> items() |> of_type("dynamic_tool")

    context
  end

  step "the thread lets Devin run commands", context do
    registry_agent(context, "devin")
  end

  step "Devin asks the client to run {string} as one command line",
       %{args: [line]} = context do
    # An `npm` of the test's own, which says what it was given.
    bin = Path.join(Acp.dir(context), "npm-bin")
    File.mkdir_p!(bin)
    File.write!(Path.join(bin, "npm"), "#!/bin/sh\necho \"npm got: $*\"\n")
    File.chmod!(Path.join(bin, "npm"), 0o755)
    env = [%{"name" => "PATH", "value" => "#{bin}:/usr/bin:/bin"}]

    context
    |> Map.merge(%{line: line, npm_env: env})
    |> run([
      ask("line", "terminal/create", %{"command" => line, "env" => env}),
      on("exit", "wait_for_exit", "line"),
      on("output", "output", "line")
    ])
  end

  step "the command line runs in a shell", context do
    assert result(context, "exit")["exitCode"] == 0
    assert result(context, "output")["output"] == "npm got: test\nnpm got: run lint\n"
    context
  end

  step "another registry agent's command runs as a program with its arguments", context do
    Acp.run_as(context, "other", "other")
    Acp.add_registry_instance("other", "acme")

    script = [
      ask("line", "terminal/create", %{"command" => context.line, "env" => context.npm_env}),
      ask("program", "terminal/create", %{
        "command" => "npm",
        "args" => ["test", "&&", "npm", "run", "lint"],
        "env" => context.npm_env
      }),
      on("exit", "wait_for_exit", "program"),
      on("output", "output", "program")
    ]

    ctx = Acp.launch(context, "Other", "other", "script " <> JSON.encode!(script))
    assert [%{"status" => "completed"}] = Acp.await_runs(ctx.threads["Other"], 1)
    [answers] = for %{"event" => "script", "answers" => a} <- Acp.log(ctx, "other"), do: a
    ctx = Map.put(ctx, :answers, answers)

    # No program has the whole line as its name.
    assert error(ctx, "line")["message"] == "Could not start terminal command '#{ctx.line}'."
    assert result(ctx, "output")["output"] == "npm got: test && npm run lint\n"
    ctx
  end

  # --- Mistral Vibe ------------------------------------------------------------------

  @vibe_retries %{
    "it was rate limited" => "rate_limited",
    "the server failed" => "server_error",
    "the request timed out" => "timed_out",
    "the connection dropped" => "connection",
    "of something it cannot name" => "unknown"
  }

  step "a turn is running on the registry agent {string}", %{args: [agent]} = context do
    # What it does in the turn comes with the step after.
    registry_agent(context, agent)
  end

  step ~r/^Vibe reports that it is retrying because (?<reason>.+)$/,
       %{args: [reason]} = context do
    params = %{"category" => @vibe_retries[reason], "detail" => "Vibe says: #{reason}"}
    # The agent waits at the pipe, so nothing it does next ends the retry.
    pipe = pipe(context, "retried")
    retry = %{"notify" => "_session/retrying", "params" => params}

    context
    |> start([retry, %{"hear" => pipe}])
    |> Map.merge(%{detail: params["detail"], retried: pipe})
  end

  step "the thread shows a retry with Vibe's explanation", context do
    item =
      Acp.await_stream(thread(context), fn state ->
        state |> StreamState.list("turn-item") |> of_type("error") |> List.first()
      end)

    assert %{"status" => "running", "title" => "Provider retry"} = item
    assert %{"message" => message, "retryable" => true} = item["failure"]
    assert message == context.detail
    assert item["retry"]["attempt"] == 1
    assert %{"status" => "running"} = List.last(Acp.runs(thread(context)))
    Map.put(context, :failure, item["failure"])
  end

  step ~r/^it is classed as a (?<class>usage limit|connection problem|provider error)$/,
       %{args: [class]} = context do
    classes = %{
      "usage limit" => "usage_limit",
      "connection problem" => "transport_error",
      "provider error" => "provider_error"
    }

    assert context.failure["class"] == classes[class]
    File.write!(context.retried, "\n")
    assert [%{"status" => "completed"}] = Acp.await_runs(thread(context), 1)
    context
  end

  step "Vibe refuses a prompt with its rate limit error", context do
    error = %{"code" => -31_001, "message" => "Rate limit exceeded. Try again in a minute."}
    ctx = registry_agent(context, "mistral-vibe")
    ctx = Acp.launch(ctx, "Acme", "acme", "refuse " <> JSON.encode!(error))
    Map.put(ctx, :refusal, error["message"])
  end

  step "the turn fails as a usage limit with Vibe's message", context do
    assert [%{"status" => "failed"}] = Acp.await_runs(thread(context), 1)
    assert [%{"failure" => failure}] = context |> items() |> of_type("error")
    assert %{"class" => "usage_limit", "code" => "-31001"} = failure
    assert failure["message"] == context.refusal
    context
  end

  # --- approvals ---------------------------------------------------------------------

  @run_it %{"kind" => "execute", "title" => "Run", "rawInput" => %{"command" => "make"}}

  step "{string} asks for an approval and offers the choices allow once, allow always and reject once",
       %{args: [_]} = context do
    # "the user approves it" and "the user cancels it" are steps of `common_steps.exs`.
    context
    |> acme("approval-required")
    |> Map.merge(%{approve: &decide(&1, "accept"), cancel: &decide(&1, "cancel")})
  end

  defp decide(ctx, decision), do: run(ctx, [permit("asked", @run_it)], [decision])

  step "the user approves it for the session", context do
    decide(context, "acceptForSession")
  end

  step "the user declines it", context do
    decide(context, "decline")
  end

  step ~r/^"acme" is told (?<choice>its allow once choice|its allow always choice|its reject once choice|that the request was cancelled)$/,
       %{args: [choice]} = context do
    option = %{
      "its allow once choice" => "once",
      "its allow always choice" => "always",
      "its reject once choice" => "no"
    }

    outcome =
      if id = option[choice],
        do: %{"outcome" => "selected", "optionId" => id},
        else: %{"outcome" => "cancelled"}

    assert result(context, "asked") == %{"outcome" => outcome}
    context
  end

  step "the thread's mode approves what {string} asks for without asking the user",
       %{args: [_]} = context do
    acme(context, "full-access")
  end

  step "{string} offers both allow once and allow always", %{args: [_]} = context do
    run(context, [permit("asked", @run_it)])
  end

  # --- a turn the agent cancels ------------------------------------------------------

  step "the user did not stop the turn", context do
    acme(context)
  end

  step "{string} ends its prompt saying it was cancelled", %{args: [_]} = context do
    context
    |> Acp.launch("Acme", "acme", "stop because cancelled")
    |> Map.merge(%{turns: 1, current_thread: "Acme"})
  end

  step "the turn ends as cancelled", context do
    assert [%{"status" => "cancelled"} = run] = Acp.await_runs(thread(context), 1)
    assert run["startedAt"]
    assert run["completedAt"]

    # What the user asked stays in the conversation.
    assert ["stop because cancelled"] =
             for(%{"role" => "user"} = m <- entities(thread(context), "message"), do: m["text"])

    context
  end

  step "a turn the user stopped ends as interrupted instead", context do
    assert %{"status" => "interrupted"} = context |> hold([]) |> interrupt()
    context
  end

  # --- files the client cannot read or write -----------------------------------------

  step "the thread lets {string} read and edit files", %{args: [_]} = context do
    acme(context, "auto-accept-edits")
  end

  # "/w" is the thread's workspace.
  step ~r/^"acme" asks the client to (?<operation>read|write) "\/w\/(?<file>[^"]+)" and the file system refuses$/,
       %{args: [operation, file]} = context do
    path = Path.join(root(context), file)
    File.write!(path, "kept\n")
    File.chmod!(path, 0)

    step =
      if operation == "read",
        do: ask("asked", "fs/read_text_file", %{"path" => path}),
        else: write("asked", path)

    ctx = run(context, [step])
    File.chmod!(path, 0o600)
    assert File.read!(path) == "kept\n"
    Map.put(ctx, :at, root(context))
  end

  # "is answered" is a step of `acp_client_terminals_steps.exs`.
  step "the thread lets {string} edit only the workspace", %{args: [_]} = context do
    acme(context, "auto-accept-edits")
  end

  step "the workspace holds a link whose target no longer exists", context do
    link = Path.join(root(context), "link.txt")
    File.ln_s!(Path.join(Acp.dir(context), "gone.txt"), link)
    Map.put(context, :link, link)
  end

  # "the request is denied" is a step of `acp_client_policy_steps.exs`.
  step "{string} asks to write through that link", %{args: [_]} = context do
    inside = Path.join(root(context), "notes.txt")
    outside = Path.join(Acp.dir(context), "notes.txt")
    for file <- [inside, outside], do: File.write!(file, "as it was\n")
    ctx = run(context, [write("asked", context.link)])
    refute File.exists?(Path.join(Acp.dir(ctx), "gone.txt"))

    Map.merge(ctx, %{
      checked: {:write, context.link},
      files: {inside, outside},
      before: %{inside: "as it was\n", outside: "as it was\n"}
    })
  end
end
