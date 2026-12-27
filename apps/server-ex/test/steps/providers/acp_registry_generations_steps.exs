defmodule HalC2.Steps.Providers.AcpRegistryGenerations do
  @moduledoc """
  Steps for `features/providers/acp-registry.feature`: the two generations of the Agent
  Client Protocol (`HalC2.Acp.Generation`). The agent is the fake "acme", of the second one
  with control's `"generation": 2`. What a user does (signing in and out, a turn, a thread
  whose agent stopped) goes through the MC; what HAL-C2's own screens never ask of an agent
  that has no method for it goes over a connection opened as the MC opens a registry
  agent's (`wire/1`).
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions

  alias HalC2.JsonRpc.Connection
  alias HalC2.StreamState
  alias HalC2.Test.AcpFixtures, as: Acp
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @thread "Acme"
  @browser %{"id" => "acme-login", "name" => "Log in with Acme"}

  # --- helpers -----------------------------------------------------------------------

  # Connected first: a client connecting reads every message the test process gets.
  defp ops(ctx) do
    if Map.has_key?(ctx.clients, "ops"),
      do: ctx,
      else: World.put_client(ctx, "ops", Mc.connect(ctx.mc))
  end

  defp acme(ctx, control) do
    ctx = ctx |> ops() |> Acp.publish() |> Acp.run_as("acme", "acme")
    Acp.control(ctx, "acme", control)
    Acp.add_registry_instance("acme", "acme")
    Map.merge(ctx, %{auth_instance: "acme", provider: "acme", thread: @thread})
  end

  defp thread(ctx), do: ctx.threads[@thread]

  defp run(ctx, text, opts \\ []), do: Acp.launch(ctx, @thread, "acme", text, opts)

  defp methods(ctx),
    do: for(%{"method" => method} when method != nil <- Acp.log(ctx, "acme"), do: method)

  # "acme" started and initialized as the MC does it for a registry agent.
  defp wire(ctx) do
    {:ok, conn} =
      Connection.start_link(
        cmd: Acp.agent_cmd(ctx, "acme"),
        handler: self(),
        dialect: :v2,
        program: "ACP",
        strict: true,
        generations: true
      )

    # The scenario ends without the failure an agent stopped by it would end it with.
    ExUnit.Callbacks.on_exit(fn -> Connection.stop(conn) end)
    {:ok, init} = Connection.call(conn, "initialize", HalC2.Acp.initialize_params("acme"))
    Map.merge(ctx, %{wire: conn, init: init})
  end

  defp ask(ctx, method, params) do
    ctx = wire(ctx)

    reply =
      with {:error, error} <- Connection.call(ctx.wire, method, params),
           do: {:error, error["message"], error}

    Map.merge(ctx, %{reply: reply, asked: method})
  end

  # Has "acme" send these session updates in the turn that waits.
  defp cue(ctx, updates) do
    write = ~S(printf '%s\n' "$2" > "$1")
    args = ["20", "sh", "-c", write, "sh", ctx.cues, JSON.encode!(updates)]
    {_, 0} = System.cmd("timeout", args)
    ctx
  end

  # "acme" again, with a pipe that directs its "wait" turns (`cue/2`).
  defp cued(ctx) do
    pipe = Path.join(Acp.dir(ctx), "acme.cues")
    {_, 0} = System.cmd("mkfifo", [pipe])
    Acp.control(ctx, "acme", %{"cues" => pipe})
    Map.put(ctx, :cues, pipe)
  end

  defp idle(fields \\ %{}),
    do: Map.merge(%{"sessionUpdate" => "state_update", "state" => "idle"}, fields)

  defp says(text, id) do
    %{
      "sessionUpdate" => "agent_message_chunk",
      "messageId" => id,
      "content" => %{"type" => "text", "text" => text}
    }
  end

  # The agent acknowledged the prompt before it said anything, so a thread that has started
  # its message has heard the acknowledgement too.
  defp await_saying(ctx) do
    Acp.await_stream(thread(ctx), fn state ->
      Enum.any?(StreamState.list(state, "turn-item"), &(&1["type"] == "assistant_message"))
    end)
  end

  # --- which generation an agent speaks ------------------------------------------------

  step "{string} states a protocol version that does not match the shape of its answers",
       %{args: ["acme"]} = context do
    # The second generation's answer stating 1, and in "other" the first's stating 2.
    ctx = acme(context, %{"generation" => 2, "protocolVersion" => 1})
    Acp.run_as(ctx, "other", "other")
    Acp.control(ctx, "other", %{"generation" => 1, "protocolVersion" => 2})
    Acp.add_registry_instance("other", "acme")
    ctx
  end

  step "the MC starts a session on {string}", %{args: ["acme"]} = context do
    ctx =
      context
      |> run("which model", model: "acme/smart")
      |> Acp.launch("Other", "other", "which model", model: "acme/smart")

    for title <- [@thread, "Other"] do
      assert [%{"status" => "completed"}] = Acp.await_runs(ctx.threads[title], 1)
      assert Acp.assistant_text(ctx.threads[title]) == "model: acme/smart"
    end

    ctx
  end

  step "the MC speaks the generation the agent's first answer is shaped as", context do
    # Only the second generation says what kind of value an option is set to.
    set = fn name ->
      for %{"params" => %{"configId" => "model"} = params} <-
            Acp.requests(context, name, "session/set_config_option"),
          uniq: true,
          do: Map.delete(params, "sessionId")
    end

    chosen = %{"configId" => "model", "value" => "acme/smart"}
    assert set.("acme") == [Map.put(chosen, "type", "id")]
    assert set.("other") == [chosen]
    context
  end

  step "the initialization offers protocol generation {int} and still carries the older generation's client capabilities",
       %{args: [generation]} = context do
    assert [_ | _] = asked = Acp.requests(context, "acme", "initialize")

    for %{"params" => params} <- asked do
      assert %{"protocolVersion" => ^generation, "info" => %{}, "capabilities" => %{}} = params

      assert %{"fs" => %{"readTextFile" => _}, "terminal" => _, "elicitation" => %{"url" => %{}}} =
               params["clientCapabilities"]
    end

    context
  end

  step "HAL-C2 names itself {string} when the instance gives no client name",
       %{args: [name]} = context do
    for %{"params" => params} <- Acp.requests(context, "acme", "initialize") do
      assert %{"info" => %{"name" => ^name}, "clientInfo" => %{"name" => ^name}} = params
    end

    context
  end

  # --- the methods of each -------------------------------------------------------------

  # The rows of the older generation's providers are of an agent that does not say it has
  # any; one that does is asked (`HalC2.Acp.Generation`).
  step "{string} answered the initialization as generation {int}",
       %{args: ["acme", generation]} = context do
    acme(context, %{
      "generation" => generation,
      "auth" => "file",
      "methods" => [@browser],
      "resume" => false,
      "providerConfig" => false
    })
    |> signed_in()
  end

  step ~r/^"acme" answered the initialization as generation (?<generation>1|2) and (?<says>it can delete sessions|nothing about deleting sessions|its session capabilities are empty)$/,
       %{args: [generation, says]} = context do
    acme(context, %{
      "generation" => String.to_integer(generation),
      "delete" => says == "it can delete sessions"
    })
  end

  defp auth_file(ctx), do: Path.join(Acp.dir(ctx), "acme.auth")

  defp signed_in(ctx) do
    File.write!(auth_file(ctx), "signed in")
    ctx
  end

  step "the MC signs in", context do
    File.rm!(auth_file(context))
    assert Acp.check("acme")["auth"]["status"] == "unauthenticated"
    {_, ctx} = Acp.watch_auth(context, "acme")
    start = %{"instanceId" => "acme", "methodId" => "acme-login"}
    {%{"flowId" => flow}, ctx} = World.call!(ctx, "provider.auth.start", start, "ops")
    of_flow = fn phase -> &(&1["flowId"] == flow and &1["phase"] == phase) end
    {waiting, ctx} = Acp.await_auth(ctx, "acme", of_flow.("waiting"))

    accept = %{
      "instanceId" => "acme",
      "flowId" => flow,
      "interactionId" => waiting["interaction"]["id"],
      "response" => %{"type" => "browser", "action" => "accept"}
    }

    {_, ctx} = World.call!(ctx, "provider.auth.respond", accept, "ops")
    {_, ctx} = Acp.await_auth(ctx, "acme", of_flow.("succeeded"))
    ctx
  end

  step "the MC signs out", context do
    asked = %{"instanceId" => "acme"}
    {reply, ctx} = World.call!(context, "server.logoutAcpRegistry", asked, "ops")
    assert reply == %{"loggedOut" => true}
    refute File.exists?(auth_file(ctx))
    ctx
  end

  step "the MC loads an older session", context do
    ctx = run(context, "hello")
    assert [%{"status" => "completed"}] = Acp.await_runs(thread(ctx), 1)
    :ok = HalC2.Orchestration.release_session(thread(ctx))
    Acp.follow_up(ctx, @thread, "hello again")
    assert [_, %{"status" => "completed"}] = Acp.await_runs(thread(ctx), 2)

    # The second turn is in the first one's session.
    prompts = Acp.requests(ctx, "acme", "session/prompt")
    assert [session] = prompts |> Enum.map(& &1["params"]["sessionId"]) |> Enum.uniq()
    Map.put(ctx, :older_session, session)
  end

  @names [~w(authenticate auth/login), ~w(logout auth/logout), ~w(session/load session/resume)]

  step "{string} receives {string}", %{args: ["acme", method]} = context do
    assert [_ | _] = asked = Acp.requests(context, "acme", method)

    if session = context[:older_session],
      do: assert(Enum.map(asked, & &1["params"]["sessionId"]) == [session])

    # And never the other generation's name for it.
    [other] = Enum.find(@names, &(method in &1)) -- [method]
    refute other in methods(context)
    context
  end

  step "the MC deletes one of its sessions", context do
    ask(context, "session/delete", %{"sessionId" => "s1"})
  end

  step "{string} is asked to delete the session", %{args: ["acme"]} = context do
    assert {:ok, _} = context.reply

    assert [%{"params" => %{"sessionId" => "s1"}}] =
             Acp.requests(context, "acme", "session/delete")

    context
  end

  step ~r/^the MC (?<does>lists model providers|sets a model provider|disables a model provider|sets the model the older way)$/,
       %{args: [does]} = context do
    {method, params} =
      case does do
        "lists model providers" ->
          {"providers/list", %{}}

        "sets a model provider" ->
          {"providers/set",
           %{"providerId" => "openai", "apiType" => "openai", "baseUrl" => "http://a"}}

        "disables a model provider" ->
          {"providers/disable", %{"providerId" => "openai"}}

        "sets the model the older way" ->
          {"session/set_model", %{"sessionId" => "s1", "modelId" => "acme/smart"}}
      end

    ask(context, method, params)
  end

  step "{string} is sent nothing", %{args: ["acme"]} = context do
    # Its answer to a call made since comes after anything it was sent before.
    assert {:ok, _} = Connection.call(context.wire, "session/list", %{})
    assert methods(context) == ["initialize", "session/list"]
    context
  end

  # --- a turn --------------------------------------------------------------------------

  step "{string} acknowledges a prompt and later reports the session idle",
       %{args: ["acme"]} = context do
    ctx = context |> cued() |> run("wait")
    Acp.await_request(ctx, "acme", "session/prompt")
    cue(ctx, [%{"sessionUpdate" => "state_update", "state" => "running"}])
    cue(ctx, [says("working on it", "m1")])
    await_saying(ctx)
    # Acknowledged, and still at it.
    assert [%{"status" => "running"}] = Acp.runs(thread(ctx))
    cue(ctx, [idle(%{"stopReason" => "max_tokens", "usage" => %{"inputTokens" => 7}})])
  end

  step "the turn ends at the idle report, with the stop reason and usage it carries",
       context do
    assert [%{"status" => "failed"}] = Acp.await_runs(thread(context), 1)

    # All the thread holds: nothing says that the agent was at work or idle.
    assert [
             %{"type" => "user_message"},
             %{"type" => "assistant_message", "text" => "working on it"},
             %{"type" => "error", "failure" => %{"code" => "max_tokens"}}
           ] = items(context)

    # A thread shows only Cursor's usage, so it is read as the prompt's own answer.
    usage = %{"inputTokens" => 7, "outputTokens" => 2}
    # The pipe stays the thread's agent's alone: a second reader would take its cues.
    Acp.control(context, "acme", %{"promptUsage" => usage, "cues" => nil})
    ctx = wire(context)
    Acp.control(context, "acme", %{"cues" => context.cues})

    assert {:ok, %{"stopReason" => "refusal", "usage" => ^usage}} =
             prompt(ctx, "stop because refusal")

    context
  end

  step "an idle report that gives no stop reason ends the turn as an ordinary end of turn",
       context do
    Acp.follow_up(context, @thread, "wait")
    Acp.await_log(context, "acme", fn log -> length(prompts(log)) == 3 end)
    cue(context, [says("done", "m2"), idle()])
    assert [_, %{"status" => "completed"}] = Acp.await_runs(thread(context), 2)

    assert [_, _, _, %{"type" => "user_message"}, %{"text" => "done"} = said] = items(context)
    assert said["type"] == "assistant_message"
    context
  end

  # What the thread holds, in its order, but for the checkpoint the MC adds at some time
  # after a turn's end.
  defp items(ctx),
    do:
      thread(ctx)
      |> Acp.stream()
      |> StreamState.list("turn-item")
      |> Enum.reject(&(&1["type"] == "checkpoint"))
      |> Enum.sort_by(& &1["ordinal"])

  # Two of the thread, and the one of the connection of its own.
  defp prompts(log), do: Enum.filter(log, &(&1["method"] == "session/prompt"))

  defp prompt(ctx, text) do
    Connection.call(ctx.wire, "session/prompt", %{
      "sessionId" => "s1",
      "prompt" => [%{"type" => "text", "text" => text}]
    })
  end

  # Long enough that each is due to be shown as it comes (`HalC2.Acp.Progress`).
  @pieces for name <- ~w(first second third), do: name <> String.duplicate(" part", 60)

  step "a tool of {string} sends its output in pieces and ends without repeating it",
       %{args: ["acme"]} = context do
    ctx = context |> cued() |> run("wait")
    Acp.await_request(ctx, "acme", "session/prompt")
    call = %{"sessionUpdate" => "tool_call", "toolCallId" => "build", "title" => "Build"}
    cue(ctx, [Map.merge(call, %{"kind" => "other", "status" => "in_progress"})])

    shown =
      for piece <- @pieces do
        cue(ctx, [
          %{
            "sessionUpdate" => "tool_call_content_chunk",
            "toolCallId" => "build",
            "content" => %{"type" => "content", "content" => %{"type" => "text", "text" => piece}}
          }
        ])

        await_tool(ctx, &(is_binary(&1["output"]) and &1["output"] =~ piece))
      end

    ended = %{"sessionUpdate" => "tool_call_update", "toolCallId" => "build"}
    cue(ctx, [Map.put(ended, "status", "completed"), idle()])
    Map.put(ctx, :shown, shown)
  end

  step "the pieces sent so far are shown while the tool runs", context do
    for {tool, sent} <- Enum.with_index(context.shown, 1) do
      assert tool["output"] == @pieces |> Enum.take(sent) |> Enum.join("\n")
      assert tool["status"] == "running"
    end

    context
  end

  step "the finished tool shows all of them", context do
    tool = await_tool(context, &(&1["status"] == "completed"))
    assert tool["output"] == Enum.join(@pieces, "\n")
    assert [%{"status" => "completed"}] = Acp.await_runs(thread(context), 1)
    assert ["user_message", "dynamic_tool"] = Enum.map(items(context), & &1["type"])
    context
  end

  defp await_tool(ctx, fun) do
    Acp.await_stream(thread(ctx), fn state ->
      Enum.find(StreamState.list(state, "turn-item"), &(&1["toolName"] == "Build" and fun.(&1)))
    end)
  end

  step "{string} reports the session idle with a failure {string}",
       %{args: ["acme", message]} = context do
    ctx = context |> cued() |> run("wait")
    Acp.await_request(ctx, "acme", "session/prompt")
    error = %{"code" => -32603, "message" => message}
    cue(ctx, [idle(%{"stopReason" => "error", "error" => error})])
  end

  step "a prompt is running on the session {string}", %{args: ["s1" = session]} = context do
    ctx = wire(context)
    asked = %{"sessionId" => session, "prompt" => [%{"type" => "text", "text" => "wait"}]}
    Connection.ask(ctx.wire, "session/prompt", asked, :first)
    Acp.await_request(ctx, "acme", "session/prompt")
    ctx
  end

  step "another prompt is sent to {string}", %{args: ["s1"]} = context do
    assert {:error, error} = prompt(context, "hello")
    assert [_] = Acp.requests(context, "acme", "session/prompt")

    # The first is not disturbed: it ends as its own.
    Connection.notify(context.wire, "session/cancel", %{"sessionId" => "s1"})

    assert_receive {:json_rpc, _, {:reply, :first, {:ok, %{"stopReason" => "cancelled"}}}},
                   HalC2.Test.Wait.ms()

    Map.put(context, :reply, {:error, error["message"], error})
  end
end
