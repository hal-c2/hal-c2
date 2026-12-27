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

  # --- models and options -----------------------------------------------------------------

  # A `configOptions` entry for a model's reasoning, at the last of `levels`.
  defp effort(levels) do
    %{
      "id" => "effort",
      "name" => "Effort",
      "category" => "thought_level",
      "type" => "select",
      "currentValue" => List.last(levels),
      "options" => for(level <- levels, do: %{"value" => level, "name" => level})
    }
  end

  # The levels of reasoning offered with a model, and the one shown as picked.
  defp offered(instance, slug) do
    model = Enum.find(Acp.provider(instance)["models"], &(&1["slug"] == slug))
    options = get_in(model, ["capabilities", "optionDescriptors"]) || []

    with %{} = option <- Enum.find(options, &(&1["id"] == "effort")),
         do: {Enum.map(option["options"], & &1["id"]), option["currentValue"]}
  end

  defp picks(options), do: for({id, value} <- options, do: %{"id" => id, "value" => value})

  # Sends `text` on the thread with a model and options picked for it.
  defp say_on(ctx, text, model, options) do
    selection = %{"instanceId" => ctx.provider, "model" => model, "options" => picks(options)}
    Acp.follow_up(ctx, ctx.thread, text, %{"modelSelection" => selection})
  end

  # What the session that was last sent `text` was told, oldest first: each option set as
  # `{option, value}`, and each prompt.
  defp told(ctx, text) do
    log = Acp.log(ctx, ctx.provider)
    {session, _} = log |> sent() |> Enum.reverse() |> Enum.find(&(elem(&1, 1) =~ text))

    for %{"event" => "request", "params" => %{"sessionId" => ^session}} = request <- log,
        told = told_by(request["method"], request["params"]),
        do: told
  end

  defp told_by("session/set_config_option", set), do: {set["configId"], set["value"]}
  defp told_by("session/set_mode", set), do: {"mode", set["modeId"]}
  defp told_by("session/prompt", _), do: :prompt
  defp told_by(_method, _), do: nil

  defp notices(ctx),
    do: for(%{"type" => "system_notice", "message" => message} <- items(ctx), do: message)

  # An agent answers an unknown model as invalid parameters.
  step "the user sends a message with {string} and {string} refuses that model",
       %{args: [model, _]} = context do
    ctx = Acp.control(context, "acme", %{"refuseModels" => [model], "refuseCode" => -32602})
    ctx |> Map.merge(%{provider: "acme", thread: "Acme"}) |> launch("which model", model: model)
  end

  step "the thread says {string} would not use {string} and to pick another model and retry",
       %{args: [_, model]} = context do
    assert [%{"status" => "failed"}] = Acp.await_runs(thread(context), 1)

    assert [%{"lastError" => said}] =
             context |> thread() |> Acp.stream() |> StreamState.list("provider-session")

    assert said =~ ~r/^acme would not use the model #{Regex.escape(model)} \(/i
    assert said =~ "Pick another model and try again."

    assert [%{"message" => ^said}] =
             for(%{"type" => "error"} = i <- items(context), do: i["failure"])

    assert prompts(context) == []
    Map.put(context, :said, said)
  end

  step "the agent's own error is kept with it", context do
    assert context.said =~ "(model not available)"
    context
  end

  defp option_error(ctx), do: Path.join(Acp.dir(ctx), "acme.option-error")

  defp efforts(ctx), do: for({"effort", value} <- told(ctx, "hello"), do: value)

  step "writing a session config option to an ACP agent fails with a transient error",
       context do
    # The option is offered once a session was open.
    ctx = context |> acme(%{"sessionOptions" => [effort(["low", "medium"])]}) |> launch("hello")
    Acp.await_runs(thread(ctx), 1)
    File.write!(option_error(ctx), "-32603")
    say_on(ctx, "low is enough", "default", %{"effort" => "low"})
    assert [_, %{"status" => "failed"}] = Acp.await_runs(thread(ctx), 2)
    assert efforts(ctx) == ["low"]
    ctx
  end

  step "the next turn starts in that session", context do
    File.rm!(option_error(context))
    say_on(context, "still low", "default", %{"effort" => "low"})
    context
  end

  step "the MC retries writing that config option", context do
    assert [_, _, %{"status" => "completed"}] = Acp.await_runs(thread(context), 3)
    assert efforts(context) == ["low", "low"]
    assert [:prompt, {"effort", "low"}, {"effort", "low"}, :prompt] = told(context, "still low")
    assert notices(context) == []
    context
  end

  step "if the agent explicitly refuses the option as invalid parameters, the MC stops retrying it",
       context do
    File.write!(option_error(context), "-32602")

    for {text, count} <- [{"now medium", 4}, {"medium again", 5}] do
      say_on(context, text, "default", %{"effort" => "medium"})
      assert %{"status" => "completed"} = List.last(Acp.await_runs(thread(context), count))
    end

    assert efforts(context) == ["low", "low", "medium"]
    # The thread says what the turn ran without, once.
    assert [notice] = notices(context)
    assert notice =~ "would not set Effort to medium (option not set)"
    assert [_] = Acp.launches(context, "acme")
    context
  end

  @efforts %{"gpt-5.4" => ["low", "medium"], "opus" => ["high", "xhigh", "max"]}

  # An agent on whose sessions each of `efforts`' models has its own levels.
  defp efforts_by_model(efforts \\ @efforts) do
    %{
      "models" => [["gpt-5.4", "GPT-5.4"], ["opus", "Opus"], ["lite", "Lite"]],
      "modelOptions" => Map.new(efforts, fn {model, levels} -> {model, [effort(levels)]} end)
    }
  end

  step "an ACP registry agent offers different reasoning options for Opus and GPT-5.4",
       context do
    acme(context, efforts_by_model())
  end

  step "the user runs a session on Opus, then a session on GPT-5.4, and refreshes the provider",
       context do
    ctx = launch(context, "hello", model: "opus", options: picks(%{"effort" => "xhigh"}))
    assert [%{"status" => "completed"}] = Acp.await_runs(thread(ctx), 1)
    ctx = launch(%{ctx | thread: "GPT"}, "hello", model: "gpt-5.4")
    assert [%{"status" => "completed"}] = Acp.await_runs(thread(ctx), 1)
    assert Acp.check("acme")["status"] == "ready"
    ctx
  end

  step "selecting Opus in a new thread still shows Opus's own reasoning options rather than GPT-5.4's",
       context do
    assert offered("acme", "opus") == {["high", "xhigh", "max"], "xhigh"}
    assert offered("acme", "gpt-5.4") == {["low", "medium"], "medium"}

    # And the thread runs with one that only Opus has.
    ctx = %{context | thread: "New"}
    ctx = launch(ctx, "which model", model: "opus", options: picks(%{"effort" => "max"}))
    assert [%{"status" => "completed"}] = Acp.await_runs(thread(ctx), 1)
    assert Acp.assistant_text(thread(ctx)) == "model: opus at max"
    ctx
  end

  step "an ACP registry provider advertises different reasoning levels across its available models",
       context do
    advertised = fn levels ->
      %{
        "reasoningEfforts" => for(level <- levels, do: %{"value" => level, "label" => level}),
        "reasoningEffort" => hd(levels)
      }
    end

    meta =
      @efforts
      |> Map.new(fn {model, levels} -> {model, advertised.(levels)} end)
      |> Map.put("lite", %{"supportsReasoningEffort" => false})

    ctx = acme(context, Map.put(efforts_by_model(), "modelMeta", meta))
    assert Acp.check("acme")["status"] == "ready"
    ctx
  end

  step "the user switches between models in a draft or thread before running a turn on the newly selected model",
       context do
    levels = fn -> Map.new(~w(gpt-5.4 opus lite), &{&1, offered("acme", &1)}) end
    draft = levels.()
    ctx = launch(context, "hello", model: "gpt-5.4")
    assert [%{"status" => "completed"}] = Acp.await_runs(thread(ctx), 1)
    assert levels.() == draft

    # No session was ever on Opus or Lite.
    refute Enum.any?(Acp.requests(ctx, "acme", "session/set_config_option"), fn request ->
             request["params"]["value"] in ["opus", "lite"]
           end)

    Map.put(ctx, :offered, draft)
  end

  step "the reasoning effort control shows the reasoning levels advertised for the selected model",
       context do
    assert %{
             "gpt-5.4" => {["low", "medium"], "medium"},
             "opus" => {["high", "xhigh", "max"], "high"},
             "lite" => nil
           } = context.offered

    # A level so offered is the one the thread then runs on.
    say_on(context, "which model", "opus", %{"effort" => "max"})
    assert [_, %{"status" => "completed"}] = Acp.await_runs(thread(context), 2)
    assert Acp.assistant_text(thread(context)) =~ "model: opus at max"
    context
  end

  # --- Copilot's modes, model and tools ------------------------------------------------------

  step "Copilot CLI runs over ACP offering the modes {string} and {string} as its session modes",
       %{args: [agent, plan]} = context do
    copilot_with_modes(context, %{"legacyModes" => [agent, plan]})
  end

  step "Copilot CLI runs over ACP offering the modes {string} and {string} as its mode option",
       %{args: [agent, plan]} = context do
    copilot_with_modes(context, %{"modes" => [agent, plan]})
  end

  step "Copilot CLI runs over ACP offering the modes {string} and {string} as its collaboration mode option",
       %{args: [agent, plan]} = context do
    option = %{
      "id" => "collaboration",
      "name" => "Collaboration",
      "category" => "collaboration_mode",
      "type" => "select",
      "currentValue" => agent,
      "options" => for(mode <- [agent, plan], do: %{"value" => mode, "name" => mode})
    }

    copilot_with_modes(context, %{"sessionOptions" => [option]})
  end

  # The shared plan-mode steps send to the thread "Acme".
  defp copilot_with_modes(context, control) do
    ctx = context |> copilot(control) |> Map.put(:thread, "Acme") |> launch("hello")
    Acp.await_runs(thread(ctx), 1)
    ctx
  end

  # The modes the session was put in around its prompts.
  defp modes(ctx) do
    for told <- told(ctx, "hello"),
        do: if(is_tuple(told), do: elem(told, 1), else: told)
  end

  step "Copilot runs in {string}", %{args: [mode]} = context do
    assert modes(context) == [:prompt, mode, :prompt]
    Map.put(context, :plan_mode, mode)
  end

  step "Copilot runs in {string} again", %{args: [mode]} = context do
    assert modes(context) == [:prompt, context.plan_mode, :prompt, mode, :prompt]
    context
  end

  # Copilot opens on its stored model, and says it is on the one it is asked for before it
  # is told (github/copilot-cli#5363).
  step "Copilot CLI runs over ACP and its stored CLI default differs from the composer's shown model and effort",
       context do
    levels = %{"gpt-5.4" => ["high", "medium"], "opus" => ["high", "low"]}
    ctx = copilot(context, Map.put(efforts_by_model(levels), "claims", "opus"))
    assert Acp.check("copilot")["status"] == "ready"
    ctx = launch(ctx, "hello", model: "opus", options: picks(%{"effort" => "high"}))
    assert [%{"status" => "completed"}] = Acp.await_runs(thread(ctx), 1)
    assert offered("copilot", "opus") == {["high", "low"], "high"}
    ctx
  end

  step "the user starts a new Copilot thread and sends a message without re-picking the model or effort",
       context do
    ctx = launch(%{context | thread: "New"}, "which model", model: "opus")
    assert [%{"status" => "completed"}] = Acp.await_runs(thread(ctx), 1)
    ctx
  end

  step "the MC writes the composer's shown model and effort to the new Copilot session before the prompt runs",
       context do
    assert told(context, "which model") == [{"model", "opus"}, {"effort", "high"}, :prompt]
    context
  end

  step "the session runs with that model and effort rather than Copilot's stored default",
       context do
    assert Acp.assistant_text(thread(context)) == "model: opus at high"
    context
  end

  step "Copilot CLI runs over ACP and says it takes MCP servers over HTTP", context do
    Mc.ensure(HalC2.Mcp)
    :ok = HalC2.Shell.subscribe(self())
    copilot(context, %{"mcpHttp" => true})
  end

  step "a Copilot thread starts, resumes, forks or restarts its session", context do
    started = launch(context, "hello")
    Acp.await_runs(thread(started), 1)

    # Resumed: the thread's agent was gone.
    [{runtime, _}] = Registry.lookup(HalC2.Acp.Registry, thread(started))
    ref = Process.monitor(runtime)
    Process.exit(runtime, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}, 5_000
    say(started, "hello")
    Acp.await_runs(thread(started), 2)

    # Restarted: Copilot lost the session.
    lost = "session event delivery failed: session not found: s1"
    say(started, "refuse " <> JSON.encode!(%{"code" => -32603, "message" => lost}))
    Acp.await_runs(thread(started), 3)
    say(started, "hello")
    Acp.await_runs(thread(started), 4)

    fork = "thread-fork-#{System.unique_integer([:positive])}"
    :ok = HalC2.Streams.subscribe(fork, self(), nil)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.fork",
        "commandId" => "cmd-#{fork}",
        "sourceThreadId" => thread(started),
        "targetThreadId" => fork,
        "sourcePoint" => %{"type" => "latest_stable"},
        "createdBy" => "user",
        "creationSource" => "web"
      })

    ctx = put_in(started, [Access.key(:threads), "Fork"], fork)
    Acp.follow_up(ctx, "Fork", "hello from the fork")
    assert %{"status" => "completed"} = List.last(Acp.await_runs(fork, 5))
    ctx
  end

  # The sessions opened for threads, not those of a status check, which gets no tools.
  defp openings(ctx) do
    for %{
          "event" => "request",
          "method" => method,
          "params" => %{"mcpServers" => [_ | _] = servers}
        } <-
          Acp.log(ctx, ctx.provider),
        do: {method, servers}
  end

  defp call_tool(authorization, name, arguments) do
    params = %{"name" => name, "arguments" => arguments}
    request = %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/call", "params" => params}

    assert {200, %{"result" => %{"structuredContent" => result}}} =
             HalC2.Mcp.handle(authorization, JSON.encode!(request))

    result
  end

  step "Copilot is given HAL-C2's MCP server over HTTP with the session's credential", context do
    opened = openings(context)

    assert Enum.map(opened, &elem(&1, 0)) ==
             ~w(session/new session/resume session/resume session/new)

    credentials =
      for {_, servers} <- opened do
        assert [%{"type" => "http", "name" => "hal-c2", "url" => url, "headers" => headers}] =
                 servers

        assert url =~ ~r{^http://127\.0\.0\.1:\d+/mcp$}
        assert [%{"name" => "Authorization", "value" => credential}] = headers
        credential
      end

    # Each is the session's own: it answers for the thread the session is of.
    [threads, forks] = for title <- ["Copilot", "Fork"], do: context.threads[title]
    World.await_row(threads, & &1)
    World.await_row(forks, & &1)
    [_, _, last, fork] = credentials

    for {credential, thread} <- [{last, threads}, {fork, forks}] do
      assert %{"currentThreadId" => ^thread} = call_tool(credential, "hal_c2_thread_list", %{})
    end

    Map.put(context, :credential, last)
  end

  step "Copilot can call HAL-C2 tools such as delegating a task", context do
    # An agent calls a tool while its turn runs.
    say(context, "wait")

    Acp.await_log(context, "copilot", fn log -> Enum.any?(sent(log), &match?({_, "wait"}, &1)) end)

    task = %{"task" => "count the files", "target" => %{"providerInstanceId" => "copilot"}}
    assert %{"childThreadId" => child} = call_tool(context.credential, "delegate_task", task)

    # The child is a Copilot thread of its own, and was sent the task.
    {session, _} =
      Acp.await_log(context, "copilot", fn log ->
        Enum.find(sent(log), &(is_tuple(&1) and elem(&1, 1) =~ "count the files"))
      end)

    assert [%{"status" => "running", "providerInstanceId" => "copilot"}] = Acp.runs(child)
    refute session in for({session, "wait"} <- prompts(context), do: session)
    context
  end

  step "an agent that does not take MCP over HTTP is still given HAL-C2's tools the way it can use",
       context do
    ctx = context |> acme() |> launch("hello")
    Acp.await_runs(thread(ctx), 1)

    assert [{"session/new", [%{"name" => "hal-c2", "command" => command} = server]}] =
             openings(ctx)

    refute Map.has_key?(server, "url")
    assert is_binary(command)
    ctx
  end
end
