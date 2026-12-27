defmodule HalC2.Steps.Providers.AcpRegistryTurns do
  @moduledoc """
  Steps for `features/providers/acp-registry.feature`: how an ACP agent's turns start and
  fail. The agents are the scripted "acme", as the registry agents "acme" and Copilot.
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions
  import HalC2.Test.AcpScript, only: [create: 2, on: 3]

  alias HalC2.StreamState
  alias HalC2.Test.AcpFixtures, as: Acp
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  # --- helpers -----------------------------------------------------------------------

  defp acme(ctx, control \\ %{}) do
    ctx = ctx |> ops() |> Acp.publish() |> Acp.run_as("acme", "acme")
    Acp.control(ctx, "acme", control)
    Acp.add_registry_instance("acme", "acme")
    Map.merge(ctx, %{auth_instance: "acme", provider: "acme", thread: "Acme"})
  end

  # The registry instance "copilot" (GitHub Copilot CLI), run as the fake agent "copilot".
  defp copilot(ctx, control \\ %{}) do
    ctx = ctx |> ops() |> Acp.serve_registry()
    ctx = Acp.publish(ctx, [Acp.acme_agent(ctx), Acp.acme_agent(ctx, id: "github-copilot-cli")])
    Acp.run_as(ctx, "copilot", "copilot")
    Acp.control(ctx, "copilot", control)
    Acp.add_registry_instance("copilot", "github-copilot-cli")
    Map.merge(ctx, %{provider: "copilot", thread: "Copilot"})
  end

  defp ops(ctx) do
    if Map.has_key?(ctx.clients, "ops"),
      do: ctx,
      else: World.put_client(ctx, "ops", Mc.connect(ctx.mc))
  end

  defp thread(ctx), do: ctx.threads[ctx.thread]

  defp launch(ctx, text, opts \\ []), do: Acp.launch(ctx, ctx.thread, ctx.provider, text, opts)

  defp say(ctx, text), do: Acp.follow_up(ctx, ctx.thread, text)

  defp items(ctx), do: ctx |> thread() |> Acp.stream() |> StreamState.list("turn-item")

  defp interrupt(ctx) do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => thread(ctx)
      })

    ctx
  end

  # The turn failed with `message` and `code`, on the session and in the conversation.
  defp failed_with!(ctx, message, code) do
    assert [%{"status" => "failed"}] = Acp.await_runs(thread(ctx), 1)

    assert [%{"lastError" => ^message}] =
             ctx |> thread() |> Acp.stream() |> StreamState.list("provider-session")

    assert [%{"message" => ^message, "code" => ^code}] =
             for(%{"type" => "error", "failure" => failure} <- items(ctx), do: failure)

    ctx
  end

  # What went to the agent for the user, oldest first: each prompt as `{session, text}` and
  # each `session/cancel`. Title generation's prompts are left out.
  defp sent(log) do
    Enum.flat_map(log, fn
      %{"event" => "request", "method" => "session/prompt", "params" => params} ->
        text = Enum.map_join(params["prompt"], "\n", &(&1["text"] || ""))
        if text =~ "Return a JSON object", do: [], else: [{params["sessionId"], text}]

      %{"event" => "request", "method" => "session/cancel"} ->
        [:cancel]

      _ ->
        []
    end)
  end

  defp prompts(ctx), do: ctx |> Acp.log(ctx.provider) |> sent()

  defp await_prompts(ctx, count) do
    Acp.await_log(ctx, ctx.provider, fn log ->
      sent = sent(log)
      if length(sent) >= count, do: sent
    end)
  end

  # --- an agent still busy with its last turn -------------------------------------------

  defp busy_file(ctx), do: Path.join(Acp.dir(ctx), "acme.busy")

  step "an ACP agent finished its turn but briefly rejects new prompts as {string}",
       %{args: [_error]} = context do
    World.put_app_env(:acp_busy_retry_ms, 20)
    ctx = context |> acme() |> launch("hello")
    [run] = Acp.await_runs(thread(ctx), 1)
    File.write!(busy_file(ctx), "")
    Map.put(ctx, :running, %{thread: thread(ctx), run: run["id"]})
  end

  step "the MC retries the prompt until the agent accepts it and completes the turn", context do
    # It keeps being asked, and the turn goes on meanwhile.
    await_prompts(context, 4)
    assert [%{"status" => "completed"}, %{"status" => "running"}] = Acp.runs(thread(context))
    File.rm!(busy_file(context))

    assert [_, %{"status" => "completed"}] = Acp.await_runs(thread(context), 2)
    assert [_first | tries] = prompts(context)
    assert [{_session, text}] = Enum.uniq(tries)
    assert text =~ "look here instead"
    assert [_] = Acp.launches(context, "acme")
    assert Acp.assistant_text(thread(context)) == "Hello from acme\nHello from acme"
    assert for(%{"type" => "error"} = item <- items(context), do: item) == []
    context
  end

  step "if the user stops the turn while waiting to retry, no further prompt is sent after cancel",
       context do
    File.write!(busy_file(context), "")
    before = length(prompts(context))
    say(context, "stop this one")
    await_prompts(context, before + 2)
    interrupt(context)
    assert [_, _, %{"status" => "interrupted"}] = Acp.await_runs(thread(context), 3)
    File.rm!(busy_file(context))

    # A retry that was still to come would reach the agent before the next message.
    say(context, "after the stop")
    assert [_, _, _, %{"status" => "completed"}] = Acp.await_runs(thread(context), 4)
    assert [:cancel, {_session, text}] = Enum.drop_while(prompts(context), &(&1 != :cancel))
    assert text =~ "after the stop"
    context
  end

  # --- a refused prompt -------------------------------------------------------------------

  step "{string} refuses a prompt with the error {string} and the code {int}",
       %{args: [_, message, code]} = context do
    error = %{"code" => code, "message" => message, "data" => %{"trace" => "at quota.js:12"}}
    context |> acme() |> launch("refuse " <> JSON.encode!(error))
  end

  step "the turn fails with {string} and the code {int}", %{args: [message, code]} = context do
    failed_with!(context, message, "#{code}")
  end

  step "nothing else of the agent's answer is shown", context do
    # Beside the user's message and the turn's checkpoint.
    shown = for %{"type" => type} <- items(context), type != "checkpoint", do: type
    assert Enum.sort(shown) == ["error", "user_message"]
    assert Acp.assistant_text(thread(context)) == ""
    refute inspect(for %{"type" => "error"} = item <- items(context), do: item) =~ "quota.js"
    context
  end

  # --- an agent that goes idle on an error ------------------------------------------------

  step "{string} accepted a prompt", %{args: [_]} = context do
    pipe = Path.join(Acp.dir(Acp.ready(context)), "cues")
    {_, 0} = System.cmd("mkfifo", [pipe])
    ctx = context |> acme(%{"cues" => pipe}) |> Map.put(:cues, pipe) |> launch("wait")
    Acp.await_request(ctx, "acme", "session/prompt")
    ctx
  end

  # Writes to the pipe that directs the "wait" turn.
  defp cue(ctx, cues) do
    lines = Enum.map_join(cues, &(JSON.encode!(&1) <> "\n"))
    write = ~S(printf %s "$2" > "$1")
    {_, 0} = System.cmd("timeout", ["20", "sh", "-c", write, "sh", ctx.cues, lines])
    ctx
  end

  defp command(id, status) do
    %{
      "sessionUpdate" => "tool_call",
      "toolCallId" => id,
      "title" => "Run it",
      "kind" => "execute",
      "status" => status,
      "rawInput" => %{"command" => id}
    }
  end

  defp goes_idle(ctx, error) do
    idle =
      Map.merge(
        %{"sessionUpdate" => "state_update", "state" => "idle", "stopReason" => "error"},
        error
      )

    # The prompt's own answer comes after, and says nothing of the error.
    cue(ctx, [[command("done", "completed"), command("open", "in_progress"), idle], "end"])
  end

  step "{string} goes idle reporting the error {string} and the code {int}",
       %{args: [_, message, code]} = context do
    goes_idle(context, %{"error" => %{"code" => code, "message" => message}})
  end

  step "{string} goes idle reporting an error without details", %{args: [_]} = context do
    goes_idle(context, %{})
  end

  step "commands that had already finished in the turn are kept as finished", context do
    assert %{"done" => "completed", "open" => "failed"} =
             for(
               %{"type" => "command_execution"} = item <- items(context),
               into: %{},
               do: {item["input"], item["status"]}
             )

    context
  end

  step "the user's next message reaches {string} in the same session", %{args: [_]} = context do
    say(context, "are you there")
    assert [_, %{"status" => "completed"}] = Acp.await_runs(thread(context), 2)
    assert [{session, _}, {session, text}] = prompts(context)
    assert text =~ "are you there"
    assert [_] = Acp.launches(context, "acme")
    assert Acp.assistant_text(thread(context)) =~ "Hello from acme"
    context
  end

  # --- the thread a command runs for -------------------------------------------------------

  step "the ACP threads {string} and {string} on {string} work in the same folder",
       %{args: [one, two, _]} = context do
    ctx = acme(context, %{"logEnv" => ["HAL_C2_THREAD_ID"]})
    ctx = Enum.reduce([one, two], ctx, &Acp.launch(&2, &1, "acme", "hello"))
    for title <- [one, two], do: Acp.await_runs(ctx.threads[title], 1)
    root = World.project(ctx).root
    assert [_, _] = Enum.filter(Acp.launches(ctx, "acme"), &(&1["cwd"] == root))
    ctx
  end

  # The other thread runs them too, so an id both share shows.
  step "the agent of {string} runs a command in its shell or terminal",
       %{args: [title]} = context do
    titles = [title | Map.keys(context.threads) -- [title]]

    # Read by the shared "the command's environment names {string} as its thread".
    named =
      for title <- titles, {_where, id} <- named_in(context, title), do: {title, id}

    assert length(named) == 4
    Map.put(context, :named_threads, named)
  end

  # The thread the agent's own shell commands inherit, as "report" answers, and the one a
  # command in a terminal it asks for prints.
  defp named_in(ctx, title) do
    script = [
      create("t", ~S(printf %s "$HAL_C2_THREAD_ID")),
      on("exit", "wait_for_exit", "t"),
      on("out", "output", "t")
    ]

    before = length(scripts(ctx))
    Acp.follow_up(ctx, title, "report")
    Acp.follow_up(ctx, title, "script " <> JSON.encode!(script))
    assert [_, _, %{"status" => "completed"}] = Acp.await_runs(ctx.threads[title], 3)
    assert [answers] = Enum.drop(scripts(ctx), before)
    said = Acp.assistant_text(ctx.threads[title])
    [_, shell] = Regex.run(~r/"HAL_C2_THREAD_ID": "([^"]*)"/, said)
    %{shell: shell, terminal: answers["out"]["result"]["output"]}
  end

  defp scripts(ctx),
    do: for(%{"event" => "script", "answers" => answers} <- Acp.log(ctx, "acme"), do: answers)

  # --- runtime notes ------------------------------------------------------------------------

  @notes "interaction mode: "

  defp notes(ctx), do: for({_, text} <- prompts(ctx), do: text =~ @notes)

  step "an ACP agent received the runtime notes with its first prompt", context do
    Mc.ensure(HalC2.Mcp)
    ctx = context |> acme() |> launch("hello")
    assert [%{"status" => "completed"}] = Acp.await_runs(thread(ctx), 1)
    assert notes(ctx) == [true]
    ctx
  end

  step "another prompt arrives in that session", context do
    say(context, "and again")
    Acp.await_runs(thread(context), 2)
    context
  end

  step "the agent receives the notes again only if they changed", context do
    assert notes(context) == [true, false]

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.interaction-mode.set",
        "commandId" => "cmd-mode-#{System.unique_integer([:positive])}",
        "threadId" => thread(context),
        "interactionMode" => "plan"
      })

    for {text, count} <- [{"now think", 3}, {"think on", 4}] do
      say(context, text)
      Acp.await_runs(thread(context), count)
    end

    assert notes(context) == [true, false, true, false]
    # All in the one session.
    assert [_] = context |> prompts() |> Enum.uniq_by(&elem(&1, 0))
    context
  end

  # --- Copilot losing its session --------------------------------------------------------------

  step "Copilot CLI runs over ACP in a thread", context do
    copilot(context)
  end

  defp fails_a_prompt(ctx, message) do
    ctx = launch(ctx, "refuse " <> JSON.encode!(%{"code" => -32603, "message" => message}))
    Acp.await_runs(thread(ctx), 1)
    Map.put(ctx, :copilot_error, message)
  end

  # What Copilot 1.0.x wraps these in (upstream #26651).
  step "Copilot fails a prompt with an internal error saying {string}",
       %{args: [cause]} = context do
    case cause do
      "session not found" ->
        fails_a_prompt(
          context,
          "Internal error: session event delivery failed: #{cause}: copilot-1"
        )

      _ ->
        fails_a_prompt(context, "Internal error: #{cause}")
    end
  end

  step "that turn fails with Copilot's error and is not retried", context do
    failed_with!(context, context.copilot_error, "-32603")
    assert [_] = prompts(context)
    context
  end

  step "a new Copilot process reloads the thread's saved session and runs the message", context do
    assert [_, %{"status" => "completed"}] = Acp.await_runs(thread(context), 2)
    assert [first, second] = Acp.launches(context, "copilot")
    assert first["pid"] != second["pid"]

    assert [%{"pid" => pid, "params" => params}] =
             Acp.requests(context, "copilot", "session/resume")

    assert pid == second["pid"]
    assert [{session, _}, {session, "hello"}] = prompts(context)
    assert params["sessionId"] == session
    assert Acp.assistant_text(thread(context)) =~ "Hello from copilot"
    context
  end

  step "Copilot fails a prompt with any other internal error", context do
    fails_a_prompt(context, "Internal error: the model gave no answer")
  end

  step "the next message is sent to the same Copilot process", context do
    failed_with!(context, context.copilot_error, "-32603")
    say(context, "hello")
    assert [_, %{"status" => "completed"}] = Acp.await_runs(thread(context), 2)
    assert [_] = Acp.launches(context, "copilot")
    assert [{session, _}, {session, "hello"}] = prompts(context)
    context
  end
end
