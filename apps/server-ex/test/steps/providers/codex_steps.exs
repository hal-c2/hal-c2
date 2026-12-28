defmodule HalC2.Steps.Providers.Codex do
  @moduledoc """
  Steps for `features/providers/codex.feature`. Codex runs on `fake_codex.py` (see
  `HalC2.Test.Mc.World.fake_providers/2`), which plays scripted turns from trigger
  words in the message and logs every app-server message it reads.
  """
  use Cucumber.StepDefinition
  import HalC2.Test.Shell, only: [sh: 1]
  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @thread "Codex work"

  # --- install, models and updates ----------------------------------------------------

  step "the codex command is installed on the MC", context do
    context = World.fake_providers(context)
    assert System.find_executable(hd(Application.get_env(:hal_c2, :codex_command)))
    # The check an MC runs at boot, here against the fake the scenario installed.
    HalC2.Codex.Provider.load()
    context
  end

  step "the codex command is not installed on the MC", context do
    context = World.fake_providers(context)
    World.put_app_env(:codex_command, ["hal-c2-test-no-codex"])
    World.reset_provider_caches()
    context
  end

  step "Codex is listed as ready with its installed version", context do
    assert %{"status" => "ready", "installed" => true, "version" => "0.160.0"} =
             codex(context.providers)

    context
  end

  step "Codex reports the models {string} and {string}", %{args: [first, second]} = context do
    context = World.fake_providers(context)

    models =
      for {name, default} <- [{first, false}, {second, true}],
          do: %{"model" => slug(name), "displayName" => name, "isDefault" => default}

    System.put_env("FAKE_CODEX_MODELS", JSON.encode!(models))
    Map.put(context, :codex_models, [first, second])
  end

  step "the MC has read the Codex model list", context do
    :ok = HalC2.Codex.Provider.load()
    {providers, context} = World.provider_list(context)
    Map.put(context, :models, codex(providers)["models"])
  end

  step "both models are offered in the model picker with Codex's default marked", context do
    [first, second] = context.codex_models

    assert [
             %{"name" => ^first, "slug" => slug_first, "isDefault" => false},
             %{"name" => ^second, "isDefault" => true}
           ] = context.models

    assert slug_first == slug(first)
    context
  end

  step "the MC has just started and has not read the Codex model list yet", context do
    # A fresh MC has only started the background read; the fake has no list to give.
    World.fake_providers(context)
  end

  step "the user opens the model picker for Codex", context do
    {providers, context} = World.provider_list(context)
    Map.put(context, :models, codex(providers)["models"])
  end

  step "a single default Codex model is offered", context do
    assert [%{"slug" => "gpt-5.5", "isDefault" => true}] = context.models
    context
  end

  step "Codex was installed with npm and is outdated", context do
    context = World.fake_providers(context, codex_layout: :npm)

    HalC2.PersistentTerm.put(
      {HalC2.ProviderUpdates, "codex"},
      {"9.9.9", System.monotonic_time(:millisecond)}
    )

    context
  end

  step "Codex is updated through npm and the new version is shown", context do
    assert {:ok, %{"providers" => providers}} = context.reply

    assert %{"version" => "9.9.9", "versionAdvisory" => %{"status" => "current"}} =
             codex(providers)

    args = File.read!(Path.join(context.fakes.dir, "npm.args"))
    assert args =~ "install -g"
    assert args =~ "@openai/codex@latest"
    context
  end

  # `server.updateProvider` with a `targetVersion`; the reply is `context.reply`. A
  # client offers a chosen version only as the one Codex's compatibility policy
  # recommends, so unless the scenario set a policy this one recommends `version`.
  step "the user installs Codex {string}", %{args: [version]} = context do
    unless Application.get_env(:hal_c2, :provider_compatibility) do
      World.put_app_env(:provider_compatibility, [
        %{
          "driver" => "codex",
          "halC2Range" => ">=0",
          "recommendedVersion" => String.trim_leading(version, "v"),
          "ranges" => [%{"range" => ">=0", "status" => "supported"}]
        }
      ])
    end

    {reply, context} =
      World.call(context, "server.updateProvider", %{
        "provider" => "codex",
        "targetVersion" => version
      })

    Map.put(context, :reply, reply)
  end

  step "Codex is installed at {string} through npm", %{args: [version]} = context do
    assert {:ok, %{"providers" => providers}} = context.reply

    assert %{"version" => ^version, "updateState" => %{"status" => "succeeded"}} =
             codex(providers)

    assert File.read!(Path.join(context.fakes.dir, "npm.args")) =~ "@openai/codex@#{version}"
    context
  end

  # --- approvals and questions ---------------------------------------------------------

  step "the thread runs Codex with approval required", context do
    context |> World.fake_providers() |> Map.put(:runtime_mode, "approval-required")
  end

  step ~r/^Codex asks to (?<action>run a command|change a file|widen its sandbox permissions)$/,
       %{args: [action]} = context do
    {text, kind} =
      %{
        "run a command" => {"approve", "command"},
        "change a file" => {"approve file", "file-change"},
        "widen its sandbox permissions" => {"approve permissions", "permission"}
      }[action]

    context =
      World.launch_on(context, @thread, "codex", text, %{
        "runtimeMode" => context[:runtime_mode] || "approval-required"
      })

    Map.put(context, :expected_request_kind, kind)
  end

  step "the user's decision is sent back to Codex", context do
    assert context.request["kind"] == context.expected_request_kind
    respond(context, "accept")

    decision =
      World.await_provider_log(context, "codex", &(get_in(&1, ["in", "id"]) == "approval-1"))

    result = get_in(decision, ["in", "result"])
    World.await_runs(context, @thread, ["completed"])

    # Extra permissions are answered with the access itself, which the fake then says it has.
    if context.request["kind"] == "permission" do
      network = %{"network" => %{"enabled" => true}}
      assert result == %{"permissions" => network, "scope" => "turn"}
      await_item(context, &(&1["text"] == ~s(granted ["network"])))
    else
      assert result["decision"] == "accept"
    end

    context
  end

  step "the approval says it allows Codex to use the network until the turn ends", context do
    context = Map.put(context, :request, World.await_request(context, @thread))
    asked = await_item(context, &(&1["type"] == "approval_request"))
    assert asked["reason"] == "Approving allows this until the turn ends:\n- use the network"
    context
  end

  step "approving it lets Codex use the network in that turn and in no later one", context do
    {_, runtime} = World.codex_runtime(context, @thread)
    respond(context, "accept")
    World.await_runs(context, @thread, ["completed"])
    turn = %{"turnId" => runtime.turn.native_turn_id}

    assert {:ok, %{"turn" => ["network"], "session" => []}} =
             HalC2.JsonRpc.Connection.call(runtime.conn, "test/granted", turn, 10_000)

    context
  end

  step "Codex asked to run a command", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "codex", "approve", %{"runtimeMode" => "approval-required"})

    Map.put(context, :request, World.await_request(context, @thread))
  end

  step "Codex runs the command this time only", context do
    assert codex_decision(context) == "accept"
    World.await_runs(context, @thread, ["completed"])
    assert command_status(context) == "completed"
    context
  end

  step "Codex runs matching commands for the session", context do
    assert codex_decision(context) == "accept"
    World.await_runs(context, @thread, ["completed"])
    assert command_status(context) == "completed"

    # The next one is asked of HAL-C2, which answers without the user.
    context = World.post_message(context, @thread, "approve")
    World.await_runs(context, @thread, ["completed", "completed"])
    assert [_only_the_first] = World.entities(context, @thread, "runtime-request")

    assert [%{"result" => %{"decision" => "accept"}}, %{"result" => %{"decision" => "accept"}}] =
             for(
               %{"in" => %{"id" => "approval-1"} = reply} <- World.provider_log(context, "codex"),
               do: reply
             )

    context
  end

  step "Codex skips the command and continues", context do
    assert codex_decision(context) == "decline"
    World.await_runs(context, @thread, ["completed"])
    # A declined command is shown as cancelled; the turn still finishes.
    assert command_status(context) == "cancelled"
    context
  end

  step "Codex stops the turn", context do
    assert codex_decision(context) == "cancel"
    World.await_runs(context, @thread, ["interrupted"])
    context
  end

  step "Codex asks the user a question with choices", context do
    context = context |> World.fake_providers() |> World.launch_on(@thread, "codex", "ask me")
    Map.put(context, :request, World.await_request(context, @thread))
  end

  step "the user's answer is sent back to Codex", context do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "runtime-request.respond",
        "threadId" => World.thread_id(context, @thread),
        "requestId" => context.request["id"],
        "answers" => %{context.question["id"] => "Red"}
      })

    World.await_runs(context, @thread, ["completed"])
    assert ~s(answered {"color": {"answers": ["Red"]}}) in World.replies(context, @thread)
    context
  end

  # Upstream #35886: the id is Codex's, spaces and all; the user sees it trimmed.
  step "Codex asks a question with the identifier {string}", %{args: [id]} = context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "codex", "ask under the id #{JSON.encode!(id)}")

    request = World.await_request(context, @thread)

    # Shown trimmed, as every client's question id is (`TrimmedNonEmptyString`).
    assert [%{"id" => shown}] =
             StreamState.list(World.stream(context, @thread), "turn-item")
             |> Enum.find(&(&1["requestId"] == request["id"]))
             |> Map.fetch!("questions")

    assert shown == String.trim(id)
    Map.merge(context, %{request: request, question_id: shown})
  end

  step "the user submits an answer", context do
    shown = context.question_id

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "runtime-request.respond",
        "threadId" => World.thread_id(context, @thread),
        "requestId" => context.request["id"],
        "answers" => %{shown => "Red"}
      })

    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "Codex receives the answer under {string} including the spaces", %{args: [id]} = context do
    # What Codex read, byte for byte.
    reply =
      World.await_provider_log(context, "codex", &(get_in(&1, ["in", "id"]) == "input-1"))

    assert get_in(reply, ["in", "result", "answers"]) == %{id => %{"answers" => ["Red"]}}
    context
  end

  # --- hooks that stop a turn (upstream #27399, #35885) ---------------------------------

  step "a Codex hook with an unfamiliar event name stops a run", context do
    context
    |> World.fake_providers()
    |> World.launch_on(
      @thread,
      "codex",
      "hook futureCompactionGate stops: Save a checkpoint first"
    )
    |> tap(&World.await_runs(&1, @thread, ["interrupted"]))
  end

  step "the user sees the hook's stop reason", context do
    assert interrupt_message(context) ==
             "futureCompactionGate hook (project): Save a checkpoint first"

    context
  end

  step "a Codex hook stops the running turn with the reason {string}",
       %{args: [reason]} = context do
    context
    |> World.fake_providers()
    |> World.launch_on(@thread, "codex", "hook preCompact stops: #{reason}")
  end

  step "Codex ends the turn as interrupted", context do
    World.await_runs(context, @thread, ["interrupted"])
    context
  end

  step "the turn reads as stopped with {string}", %{args: [reason]} = context do
    assert interrupt_message(context) == "preCompact hook (project): #{reason}"
    context
  end

  # The hook's report reaches the runtime ahead of the user's stop, as it would from Codex.
  step "a Codex hook stopped the running turn with a reason", context do
    context = context |> World.fake_providers() |> World.launch_on(@thread, "codex", "wait")
    World.await_running(context, @thread)
    {_pid, runtime} = World.codex_runtime(context, @thread)

    World.codex_notify(context, @thread, "hook/completed", %{
      "threadId" => runtime.native_thread_id,
      "turnId" => runtime.turn.native_turn_id,
      "run" => %{
        "id" => "hook-1",
        "eventName" => "preCompact",
        "source" => "project",
        "status" => "stopped",
        "entries" => [%{"kind" => "stop", "text" => "Run /handoff before compacting"}]
      }
    })
  end

  step "the user stops the turn as well", context do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, @thread)
      })

    World.await_runs(context, @thread, ["interrupted"])
    context
  end

  step "the turn reads as stopped by the user", context do
    assert interrupt_message(context) == "Stopped by user"
    context
  end

  step "Codex asked the user a question", context do
    context = context |> World.fake_providers() |> World.launch_on(@thread, "codex", "ask me")
    Map.put(context, :request, World.await_request(context, @thread))
  end

  step "Codex is told the question was not answered", context do
    World.await_runs(context, @thread, ["completed"])
    assert ~s(answered {}) in World.replies(context, @thread)

    request =
      StreamState.get(World.stream(context, @thread), "runtime-request")[context.request["id"]]

    assert request["status"] == "cancelled"
    context
  end

  # --- turns ---------------------------------------------------------------------------

  step "a Codex turn is running", context do
    context =
      context |> World.fake_providers() |> World.launch_on(@thread, "codex", "wait for me")

    World.await_running(context, @thread)
    World.await_provider_log(context, "codex", &(get_in(&1, ["in", "method"]) == "turn/start"))
    context
  end

  # The app-server's own pid, from its connection (never found by name).
  step "the Codex app-server exits unexpectedly", context do
    {_, runtime} = World.codex_runtime(context, @thread)
    os_pid = HalC2.Subprocess.os_pid(:sys.get_state(runtime.conn).sub)
    {_, 0} = System.cmd("kill", ["-9", Integer.to_string(os_pid)])
    context
  end

  step "the turn fails saying Codex was terminated by SIGKILL", context do
    state = World.await_runs(context, @thread, ["failed"])

    assert Enum.any?(
             StreamState.list(state, "provider-session"),
             &(&1["lastError"] ==
                 "Codex was terminated by SIGKILL. Retry the turn; if it keeps failing, check the provider and server logs.")
           )

    context
  end

  step "Codex receives the message during the running turn", context do
    steer =
      World.await_provider_log(context, "codex", &(get_in(&1, ["in", "method"]) == "turn/steer"))

    assert [%{"text" => "one more thing"} | _] = get_in(steer, ["in", "params", "input"])
    World.await_runs(context, @thread, ["completed"])
    assert "steered: one more thing" in World.replies(context, @thread)
    context
  end

  # Codex accepts the steer and holds it for its turn's next step, which never comes
  # before the stop: the fake leaves steers pending while the gate file "queue-steer"
  # exists. The steer reaches the runtime before the dispatch returns.
  step "the user steers the Codex turn with {string} before Codex reads it",
       %{args: [text]} = context do
    gate = Path.join(context.mc.home, "gate")
    File.mkdir_p!(gate)
    File.touch!(Path.join(gate, "queue-steer"))

    World.post_message(context, @thread, text, %{
      "dispatchMode" => %{"type" => "start_immediately"}
    })

    steer =
      World.await_provider_log(context, "codex", &(get_in(&1, ["in", "method"]) == "turn/steer"))

    assert [%{"text" => ^text} | _] = get_in(steer, ["in", "params", "input"])
    context
  end

  step "the user stops the Codex turn", context do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, @thread)
      })

    World.await_runs(context, @thread, ["interrupted"])
    context
  end

  step "the Codex thread shows a notice quoting {string}", %{args: [text]} = context do
    notice =
      World.await_value(context, @thread, fn state ->
        Enum.find(
          StreamState.list(state, "turn-item"),
          &(&1["type"] == "system_notice" and &1["message"] =~ ~s("#{text}"))
        )
      end)

    assert notice["status"] == "completed"
    assert notice["title"] == "Codex never read your steer"
    Map.put(context, :notice, notice)
  end

  step "the Codex thread shows no notice of unread steers", context do
    notices =
      for %{"type" => "system_notice", "title" => "Codex never read" <> _} = item <-
            StreamState.list(World.state(context, @thread), "turn-item"),
          do: item

    assert notices == []
    context
  end

  # --- questions asked without waiting ---------------------------------------------------

  # Codex's async question: an agent message that carries questions and waits for no
  # reply, delivered as the app-server reports it.
  defp ask_async(context) do
    {_, runtime} = World.codex_runtime(context, @thread)

    context =
      World.codex_notify(context, @thread, "item/completed", %{
        "threadId" => runtime.native_thread_id,
        "turnId" => runtime.turn.native_turn_id,
        "item" => %{
          "type" => "agentMessage",
          "id" => "msg-async",
          "delivery" => "async",
          "text" => "",
          "questions" => [%{"title" => "Which color?", "options" => ["Red", "Blue"]}]
        }
      })

    request = World.await_request(context, @thread)
    assert request["responseCapability"] == %{"type" => "message"}
    Map.put(context, :request, request)
  end

  defp answer_async(context) do
    reply =
      HalC2.Orchestration.dispatch(%{
        "type" => "runtime-request.respond",
        "commandId" => "cmd-answer-#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, @thread),
        "requestId" => context.request["id"],
        "answers" => %{"0" => "Red"}
      })

    assert {:ok, _} = reply
    context
  end

  defp request_now(context),
    do: StreamState.get(World.stream(context, @thread), "runtime-request")[context.request["id"]]

  step "Codex asked a question and kept working", context do
    context =
      context |> World.fake_providers() |> World.launch_on(@thread, "codex", "wait for me")

    World.await_running(context, @thread)
    World.await_provider_log(context, "codex", &(get_in(&1, ["in", "method"]) == "turn/start"))
    context = ask_async(context)
    # The question does not hold the run: it is still running, not waiting.
    assert %{"status" => "running"} = World.latest_run(context, @thread)
    context
  end

  step "the answer reaches the running turn as a new message", context do
    steer =
      World.await_provider_log(context, "codex", &(get_in(&1, ["in", "method"]) == "turn/steer"))

    assert [%{"text" => "Which color?
Red"}] = get_in(steer, ["in", "params", "input"])
    assert %{"status" => "resolved"} = request_now(context)
    assert [_] = World.runs(context, @thread)
    context
  end

  step "Codex asked a question and then finished the turn", context do
    context =
      context |> World.fake_providers() |> World.launch_on(@thread, "codex", "wait for me")

    World.await_running(context, @thread)
    World.await_provider_log(context, "codex", &(get_in(&1, ["in", "method"]) == "turn/start"))
    context = ask_async(context)
    {_, runtime} = World.codex_runtime(context, @thread)

    World.codex_notify(context, @thread, "turn/completed", %{
      "turn" => %{"id" => runtime.turn.native_turn_id, "status" => "completed"}
    })

    World.await_runs(context, @thread, ["completed"])
    assert %{"status" => "pending"} = request_now(context)
    context
  end

  step "the answer starts a new turn", context do
    World.await_value(context, @thread, fn state ->
      runs = state |> StreamState.list("run") |> Enum.sort_by(& &1["ordinal"])

      with [%{"status" => "completed"}, %{"userMessageId" => message}] <- runs,
           %{"text" => "Which color?
Red"} <- StreamState.get(state, "message")[message],
           do: true,
           else: (_ -> nil)
    end)

    assert %{"status" => "resolved"} = request_now(context)
    # Sending the same answer again changes nothing.
    answer_async(context)
    assert length(World.runs(context, @thread)) == 2
    context
  end

  # An earlier install named a question's node and item after the provider's item, not
  # after the request as this MC does.
  step "a thread imported with a Codex question that is not answered yet", context do
    context =
      context |> World.fake_providers() |> World.launch_on(@thread, "codex", "wait for me")

    World.await_running(context, @thread)
    request_id = "runtime-request:provider:codex:native-request:async%3Acall_1"
    native = "provider:codex:native-item:call_1"

    request = %{
      "id" => request_id,
      "nodeId" => "node:" <> native,
      "kind" => "user_input",
      "status" => "pending",
      "responseCapability" => %{"type" => "message"},
      "resolvedAt" => nil
    }

    context
    |> World.put_entity(@thread, "turn-item", "turn-item:" <> native, %{
      "s" => %{
        "id" => "turn-item:" <> native,
        "type" => "user_input_request",
        "status" => "waiting",
        "requestId" => request_id,
        "questions" => []
      }
    })
    |> World.put_entity(@thread, "runtime-request", request_id, %{"s" => request})
    |> Map.put(:request, request)
  end

  step "the user dismisses it", context do
    assert {:ok, _} =
             HalC2.Orchestration.dispatch(%{
               "type" => "thread.user-input.dismiss",
               "threadId" => World.thread_id(context, @thread),
               "requestId" => context.request["id"]
             })

    context
  end

  step "the question is closed without an answer", context do
    assert %{"status" => "cancelled"} = request_now(context)

    assert [%{"status" => "cancelled"}] =
             World.stream(context, @thread)
             |> StreamState.list("turn-item")
             |> Enum.filter(&(&1["requestId"] == context.request["id"]))

    context
  end

  step "Codex asked a question that is not answered yet", context do
    context =
      context |> World.fake_providers() |> World.launch_on(@thread, "codex", "wait for me")

    World.await_running(context, @thread)
    World.await_provider_log(context, "codex", &(get_in(&1, ["in", "method"]) == "turn/start"))
    ask_async(context)
  end

  # The client's socket drops, and the provider behind the question goes with its run.
  step "the client reconnects to the MC", context do
    {_, runtime} = World.codex_runtime(context, @thread)
    os_pid = HalC2.Subprocess.os_pid(:sys.get_state(runtime.conn).sub)
    {_, 0} = System.cmd("kill", ["-9", Integer.to_string(os_pid)])
    World.await_runs(context, @thread, ["failed"])
    context |> World.disconnect() |> World.put_client(HalC2.Test.Mc.connect(context.mc))
  end

  step "the question is still waiting for an answer", context do
    thread_id = World.thread_id(context, @thread)
    id = System.unique_integer([:positive])

    client =
      HalC2.Test.Mc.sub(World.client(context), id, %{
        "type" => "stream",
        "mc" => Atom.to_string(node()),
        "stream" => thread_id
      })

    {frame, client} = HalC2.Test.Mc.await(client, &(&1["id"] == id), 5_000)
    context = World.put_client(context, client)
    request_id = context.request["id"]

    # The new socket's snapshot of the thread carries the open question.
    assert Enum.any?(
             frame["rows"],
             &match?(["runtime-request", ^request_id, %{"status" => "pending"}], &1)
           )

    assert %{"status" => "pending"} = request_now(context)

    assert [%{"status" => "waiting", "questions" => [%{"question" => "Which color?"}]}] =
             World.entities(context, @thread, "turn-item")
             |> Enum.filter(&(&1["type"] == "user_input_request"))

    # It can still be answered: the answer starts a turn.
    answer_async(context)
    assert %{"status" => "resolved"} = request_now(context)
    context
  end

  # --- access to another app -------------------------------------------------------------

  @elicitation "elicit-1"

  # A connector's request, as Codex's app-server forwards it while a turn runs.
  step "a Codex tool asks for access to {string}", %{args: [app]} = context do
    context =
      context |> World.fake_providers() |> World.launch_on(@thread, "codex", "wait for me")

    World.await_running(context, @thread)
    World.await_provider_log(context, "codex", &(get_in(&1, ["in", "method"]) == "turn/start"))
    {pid, runtime} = World.codex_runtime(context, @thread)

    params = %{
      "threadId" => runtime.native_thread_id,
      "turnId" => runtime.turn.native_turn_id,
      "serverName" => "codex_apps",
      "mode" => "form",
      "message" => "Allow ChatGPT to use #{app}?",
      "_meta" => %{"persist" => ["session", "always"]},
      "requestedSchema" => %{"type" => "object", "properties" => %{}}
    }

    send(
      pid,
      {:json_rpc, runtime.conn, {:request, @elicitation, "mcpServer/elicitation/request", params}}
    )

    request = World.await_request(context, @thread)
    assert request["kind"] == "mcp-elicitation"

    # The approval names the app and the scopes once the runtime has described it.
    %{"options" => options} =
      World.await_value(context, @thread, fn state ->
        Enum.find(
          StreamState.list(state, "turn-item"),
          &(&1["requestId"] == request["id"] and &1["appName"] == app)
        )
      end)

    assert Enum.map(options, & &1["decision"]) ==
             ~w(cancel decline acceptForSession acceptAlways accept)

    Map.put(context, :request, request)
  end

  defp decide(context, decision) do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "runtime-request.respond",
        "threadId" => World.thread_id(context, @thread),
        "requestId" => context.request["id"],
        "decision" => decision
      })

    context
  end

  # What the fake app-server got back for the tool's request.
  defp elicitation_answer(context) do
    World.await_provider_log(
      context,
      "codex",
      &(get_in(&1, ["in", "id"]) == @elicitation and get_in(&1, ["in", "method"]) == nil)
    )["in"]["result"]
  end

  @scopes %{
    "for this request" => {"accept", nil},
    "for this session" => {"acceptForSession", "session"},
    "permanently" => {"acceptAlways", "always"}
  }

  step ~r/^the user grants access (?<scope>for this request|for this session|permanently)$/,
       %{args: [scope]} = context do
    decide(context, elem(@scopes[scope], 0))
  end

  step ~r/^the tool gets access (?<scope>for this request|for this session|permanently)$/,
       %{args: [scope]} = context do
    {decision, persist} = @scopes[scope]
    answer = elicitation_answer(context)
    assert answer["action"] == "accept"
    assert get_in(answer, ["_meta", "persist"]) == persist
    assert %{"status" => "resolved", "decision" => ^decision} = request_now(context)
    context
  end

  step "the user declines", context do
    decide(context, "decline")
  end

  step "the tool is told access was declined", context do
    assert elicitation_answer(context) == %{"action" => "decline"}
    assert %{"status" => "resolved", "decision" => "decline"} = request_now(context)
    # The turn goes on without the app.
    assert %{"status" => "running"} = World.latest_run(context, @thread)
    context
  end

  # Codex closes its plan item (`item/completed`) when the plan is written: the step
  # is done, the plan itself still open to implement.
  step "Codex proposed a plan and marked it finished", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "codex", "make a plan", %{"interactionMode" => "plan"})

    state = World.await_runs(context, @thread, ["completed"])
    [plan] = for p <- StreamState.list(state, "plan"), p["kind"] == "proposed_plan", do: p

    assert [%{"status" => "completed", "streaming" => false}] =
             Enum.filter(StreamState.list(state, "turn-item"), &(&1["planId"] == plan["id"]))

    Map.put(context, :plan, plan)
  end

  step "the plan is offered for implementation", context do
    id = World.thread_id(context, @thread)

    assert StreamState.get(World.stream(context, @thread), "plan")[context.plan["id"]]["status"] ==
             "active"

    World.await_row(id, &(&1["hasActionableProposedPlan"] == true))
    context
  end

  # Implementing leaves plan mode, as the clients do, and names the plan.
  step "the user implements the plan", context do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.interaction-mode.set",
        "commandId" => "cmd-mode-#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, @thread),
        "interactionMode" => "default"
      })

    World.post_message(context, @thread, "Implement the plan.", %{
      "sourcePlanRef" => %{
        "threadId" => World.thread_id(context, @thread),
        "planId" => context.plan["id"]
      },
      "dispatchMode" => nil
    })
  end

  step "a new run starts from that plan", context do
    state = World.await_runs(context, @thread, ["completed", "completed"])
    assert StreamState.get(state, "plan")[context.plan["id"]]["status"] == "completed"
    [_, run] = state |> StreamState.list("run") |> Enum.sort_by(& &1["ordinal"])

    assert StreamState.get(state, "message")[run["userMessageId"]]["text"] ==
             "Implement the plan."

    World.await_row(
      World.thread_id(context, @thread),
      &(&1["hasActionableProposedPlan"] == false)
    )

    context
  end

  # --- accounts on one home --------------------------------------------------------------

  @second "codex-work"

  # The built-in Codex uses the shared home itself; the second instance is another
  # account on it, with a shadow home for its own login.
  step "a shared Codex home and a second Codex instance with its own shadow home", context do
    context = World.fake_providers(context)
    shared = HalC2.Test.Mc.tmp_dir(context.mc, "codex-home")
    shadow = Path.join(HalC2.Test.Mc.tmp_dir(context.mc, "codex-shadows"), "work")
    File.write!(Path.join(shared, "config.toml"), "model = \"gpt-6-luna\"\n")
    File.write!(Path.join(shared, "auth.json"), ~s({"account":"home"}))
    File.write!(Path.join(shared, "models_cache.json"), ~s({"models":["home"]}))
    World.put_os_env("FAKE_SESSIONS", "1")

    World.merge_settings(%{
      "providers" => %{"codex" => %{"homePath" => shared}},
      "providerInstances" => %{
        @second => %{
          "driver" => "codex",
          "enabled" => true,
          "config" => %{"homePath" => shared, "shadowHomePath" => shadow}
        }
      }
    })

    Map.merge(context, %{codex_shared: shared, codex_shadow: shadow})
  end

  # `codex login` in the instance's home: the shadow home, where the login stays.
  step "the user signs in to the second instance", context do
    assert {:ok, [{"CODEX_HOME", home}]} = HalC2.Codex.Home.env(@second)
    assert home == context.codex_shadow
    File.write!(Path.join(home, "auth.json"), ~s({"account":"work"}))
    File.write!(Path.join(home, "models_cache.json"), ~s({"models":["work"]}))
    context
  end

  step "both instances see the same Codex sessions and settings", context do
    context = World.launch_on(context, "Home", "codex", "hello from home")
    World.await_runs(context, "Home", ["completed"])
    context = World.launch_on(context, "Work", @second, "hello from work")
    World.await_runs(context, "Work", ["completed"])

    # Each ran in its own home.
    homes = for %{"argv" => _, "home" => home} <- World.provider_log(context, "codex"), do: home
    assert context.codex_shared in homes and context.codex_shadow in homes

    # Both conversations are in the shared home's sessions, which the shadow home links.
    rollouts = fn home ->
      Path.join(home, "sessions/*/*/*/rollout-*.jsonl")
      |> Path.wildcard()
      |> Enum.map(&Path.basename/1)
    end

    assert [_, _] = rollouts.(context.codex_shared)

    assert Enum.sort(rollouts.(context.codex_shadow)) ==
             Enum.sort(rollouts.(context.codex_shared))

    assert File.read_link!(Path.join(context.codex_shadow, "sessions")) ==
             Path.join(context.codex_shared, "sessions")

    # One settings file: a change made through either home is the other's too.
    File.write!(Path.join(context.codex_shadow, "config.toml"), "model = \"gpt-5.5\"\n")
    assert File.read!(Path.join(context.codex_shared, "config.toml")) == "model = \"gpt-5.5\"\n"
    context
  end

  step "each keeps its own login and model list", context do
    for {home, account} <- [{context.codex_shared, "home"}, {context.codex_shadow, "work"}] do
      assert %File.Stat{type: :regular} = File.lstat!(Path.join(home, "auth.json"))
      assert File.read!(Path.join(home, "auth.json")) == ~s({"account":"#{account}"})
      assert File.read!(Path.join(home, "models_cache.json")) == ~s({"models":["#{account}"]})
    end

    context
  end

  # Upstream #35912: the instance's `CODEX_HOME` names the home its shadow is made over.
  step "a Codex instance specifies CODEX_HOME and uses a shadow home", context do
    context = World.fake_providers(context)
    # `~/.codex`, where a shadow home over no home of the instance's own would go.
    HalC2.Test.Mc.Host.home(context)
    configured = HalC2.Test.Mc.tmp_dir(context.mc, "codex-configured")
    shadow = Path.join(HalC2.Test.Mc.tmp_dir(context.mc, "codex-shadows"), "work")
    World.put_os_env("FAKE_SESSIONS", "1")

    World.merge_settings(%{
      "providerInstances" => %{
        @second => %{
          "driver" => "codex",
          "enabled" => true,
          "config" => %{"shadowHomePath" => shadow},
          "environment" => [%{"name" => "CODEX_HOME", "value" => configured}]
        }
      }
    })

    Map.merge(context, %{codex_configured: configured, codex_shadow: shadow})
  end

  step "the user runs a turn and checks usage", context do
    context = World.launch_on(context, "Work", @second, "spend 444 tokens")
    World.await_runs(context, "Work", ["completed"])
    Mc.ensure(HalC2.Usage)
    today = Date.utc_today()

    {{:ok, usage}, context} =
      World.call(context, "server.getUsageSummary", %{
        "sinceDay" => Date.to_iso8601(Date.add(today, -6)),
        "untilDay" => Date.to_iso8601(today),
        "timeZone" => "UTC"
      })

    Map.put(context, :usage, usage)
  end

  step "the session and usage for that turn come from the configured CODEX_HOME", context do
    # Codex ran in the shadow home, whose sessions are the configured home's.
    assert [%{"home" => home} | _] = World.provider_log(context, "codex")
    assert home == context.codex_shadow
    sessions = Path.join(context.codex_configured, "sessions")
    assert File.read_link!(Path.join(context.codex_shadow, "sessions")) == sessions
    assert [_rollout] = Path.wildcard(Path.join(sessions, "*/*/*/rollout-*.jsonl"))

    {real, 0} = System.cmd("realpath", ["-m", sessions])
    real = String.trim(real)

    assert %{"status" => "ok", "scannedFiles" => 1} =
             Enum.find(
               context.usage["sources"],
               &(&1["fingerprint"]["provider"] == "codex" and
                   &1["fingerprint"]["resolvedHomePath"] == real)
             ) || flunk("no Codex usage source for #{real}: #{inspect(context.usage["sources"])}")

    assert [444] =
             for(
               %{"provider" => "codex"} = bucket <- context.usage["buckets"],
               do: bucket["totals"]["outputTokens"]
             )

    context
  end

  # --- one quota per account -----------------------------------------------------------

  step "both Codex instances' usage has been checked", context do
    Mc.ensure(HalC2.ProviderUsageLimits)
    :ok = HalC2.ProviderUsageLimits.refresh(["codex", @second])
    # The account arrives as a cast the probe sent; this call lands after it.
    :sys.get_state(HalC2.ProviderUsageLimits)
    {providers, context} = World.provider_list(context)
    Map.put(context, :providers, providers)
  end

  step "a turn on the second Codex instance reports its usage", context do
    context = World.launch_on(context, "Work", @second, "how close is the rate limit")
    World.await_runs(context, "Work", ["completed"])
    # The turn's update is a cast; this call lands after it.
    :sys.get_state(HalC2.ProviderUsageLimits)
    context
  end

  step "each Codex account keeps its own usage limits", context do
    codex = HalC2.ProviderUsageLimits.get("codex")
    work = HalC2.ProviderUsageLimits.get(@second)

    assert %{"usedPercent" => 42} = Enum.find(codex["windows"], &(&1["id"] == "primary"))
    assert %{"usedPercent" => 77} = Enum.find(work["windows"], &(&1["id"] == "primary"))
    context
  end

  # --- subagents -------------------------------------------------------------------------

  # The fake's spawnAgent tool call starts the thread native-child-1, which answers.
  step "Codex starts a subagent", context do
    context =
      context |> World.fake_providers() |> World.launch_on(@thread, "codex", "spawn a subagent")

    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "the subagent's work is shown as a child of the turn", context do
    state = World.stream(context, @thread)
    [run] = StreamState.list(state, "run")

    assert [
             %{
               "origin" => "provider_native",
               "status" => "completed",
               "prompt" => "List the modules in lib",
               "result" => "lib has three modules"
             } = subagent
           ] = StreamState.list(state, "subagent")

    assert subagent["runId"] == run["id"] and subagent["parentNodeId"] == run["rootNodeId"]

    assert [%{"status" => "completed", "runId" => run_id, "subagentId" => id}] =
             Enum.filter(StreamState.list(state, "turn-item"), &(&1["type"] == "subagent"))

    assert run_id == run["id"] and id == subagent["id"]

    # What the subagent said is its own thread's, not this turn's; the turn went on.
    replies = World.replies(context, @thread)
    refute "lib has three modules" in replies
    assert "The subagent found three modules." in replies
    Map.put(context, :subagent, subagent)
  end

  step "the user can open the subagent's own thread", context do
    thread_id = World.thread_id(context, @thread)
    child_id = context.subagent["childThreadId"]
    child = HalC2.Streams.Server.state(HalC2.Streams.ensure(child_id))

    assert %{"parentThreadId" => ^thread_id, "relationshipToParent" => "subagent"} =
             StreamState.get(child, "thread")[child_id]["lineage"]

    assert [{"user", "List the modules in lib"}, {"assistant", "lib has three modules"}] =
             child
             |> StreamState.list("message")
             |> Enum.sort_by(& &1["createdAt"])
             |> Enum.map(&{&1["role"], &1["text"]})

    context
  end

  step "the thread is in plan mode on Codex", context do
    World.fake_providers(context)
  end

  step "Codex updates its plan", context do
    context =
      World.launch_on(context, @thread, "codex", "wait for me", %{"interactionMode" => "plan"})

    World.await_running(context, @thread)
    {pid, runtime} = World.codex_runtime(context, @thread)
    turn = %{"threadId" => runtime.native_thread_id, "turnId" => runtime.turn.native_turn_id}
    plan = %{"type" => "plan", "id" => "plan-1", "text" => "# Plan\n- do it"}

    for {method, params} <- [
          {"turn/plan/updated",
           %{
             "explanation" => "Two steps",
             "plan" => [
               %{"step" => "Read the code", "status" => "completed"},
               %{"step" => "Write the plan", "status" => "inProgress"}
             ]
           }},
          {"item/started", %{"item" => %{plan | "text" => ""}}},
          {"item/completed", %{"item" => plan}}
        ],
        do: World.codex_notify(context, @thread, method, Map.merge(turn, params))

    :ok = GenServer.call(pid, :settle)
    context
  end

  # Read while the turn still runs: at its end no step stays marked as running.
  step "the task list shows each step and its status", context do
    [%{"status" => "running"}] = World.runs(context, @thread)

    [todo] =
      for p <- StreamState.list(World.stream(context, @thread), "plan"),
          p["kind"] == "todo_list",
          do: p

    assert [
             %{"text" => "Read the code", "status" => "completed"},
             %{"text" => "Write the plan", "status" => "running"}
           ] = todo["steps"]

    assert todo["explanation"] == "Two steps"
    context
  end

  step "the finished plan is shown as a proposed plan", context do
    World.complete_codex_turn(context, @thread)
    World.await_runs(context, @thread, ["completed"])

    assert [%{"markdown" => "# Plan\n- do it", "status" => "active"}] =
             for(
               p <- StreamState.list(World.stream(context, @thread), "plan"),
               p["kind"] == "proposed_plan",
               do: p
             )

    context
  end

  step "a Codex turn starts", context do
    context = context |> World.fake_providers() |> World.launch_on(@thread, "codex", "hello")
    World.await_runs(context, @thread, ["completed"])
    context
  end

  # Quoted as a user would type them: the quoted value is one argument.
  step "the Codex instance has launch arguments configured", context do
    context
    |> World.fake_providers()
    |> World.put_settings(%{
      "providers" => %{"codex" => %{"launchArgs" => ~s(--strict-config -c 'profile="acme corp"')}}
    })
    |> Map.put(:launch_args, ["--strict-config", "-c", ~s(profile="acme corp")])
  end

  step "the Codex instance has launch arguments with a quote that is never closed", context do
    context
    |> World.fake_providers()
    |> World.put_settings(%{"providers" => %{"codex" => %{"launchArgs" => ~s(-c 'profile=acme)}}})
  end

  step "the user sends a message to a Codex thread", context do
    World.launch_on(context, @thread, "codex", "hello")
  end

  step "the turn fails saying the launch arguments have a quote that is never closed", context do
    state = World.await_runs(context, @thread, ["failed"])

    assert [%{"lastError" => error}] = StreamState.list(state, "provider-session")

    assert error ==
             "Codex could not start: the launch arguments in settings have a quote that is never closed"

    context
  end

  # The scenario's own (`World.provider_homes/1`), never the machine's.
  defp codex_home do
    home = System.fetch_env!("CODEX_HOME")
    File.mkdir_p!(home)
    home
  end

  step "Codex has a profile {string} on the model provider {string}",
       %{args: [profile, provider]} = context do
    File.write!(
      Path.join(codex_home(), "#{profile}.config.toml"),
      ~s(model_provider = "#{provider}"\n)
    )

    context
  end

  step "Codex's own local provider is {string}", %{args: [provider]} = context do
    File.write!(
      Path.join(codex_home(), "config.toml"),
      ~s(oss_provider = "#{provider}"\n)
    )

    context
  end

  # The fake refuses the options of `codex exec` alone, as Codex's app-server does. Codex
  # goes by the last override of a key.
  step "the Codex thread runs on the model provider {string}",
       %{args: [provider]} = context do
    World.await_runs(context, @thread, ["completed"])
    argvs = for %{"argv" => argv} <- World.provider_log(context, "codex"), do: argv
    assert argvs != []

    for argv <- argvs do
      chosen =
        for [flag, "model_provider=" <> value] <- Enum.chunk_every(argv, 2, 1),
            flag in ~w(-c --config),
            do: String.trim(value, "\"")

      assert List.last(chosen) == provider
    end

    context
  end

  # --- MCP servers in the launch arguments (upstream #15839) ---------------------------------

  step "the Codex instance's launch arguments add the MCP server {string}",
       %{args: [name]} = context do
    context = World.fake_providers(context)
    # HAL-C2's own tools, which the fakes do without.
    Mc.ensure(HalC2.Mcp)

    World.put_settings(context, %{
      "providers" => %{
        "codex" => %{"launchArgs" => ~s(-c 'mcp_servers.#{name}={command="#{name}-mcp"}')}
      }
    })
  end

  # Resumed for the rollback, as its app-server ended with the MC.
  step "a Codex thread starts, resumes, forks or is rolled back", context do
    context = World.run_turns(context, @thread, "codex", ["hello", "hello again"])
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}
    context = World.rollback(context, @thread, 1, %{"restoreFiles" => false})
    assert {:ok, _} = context.reply
    context = World.fork(context, @thread, 1, "fork")
    assert {:ok, _} = context.reply
    context = World.post_message(context, "fork", "where are we")

    for method <- ~w(thread/revert thread/fork),
        do: World.await_provider_log(context, "codex", &(get_in(&1, ["in", "method"]) == method))

    context
  end

  # What the thread's own config makes of the launch arguments (`fake_codex_launch.py`).
  step "Codex has both {string} and HAL-C2's tools", %{args: [name]} = context do
    opened =
      for %{"in" => %{"method" => method}, "opened" => opened} <-
            World.provider_log(context, "codex"),
          do: {method, opened["mcp_servers"]}

    assert opened |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> Enum.sort() ==
             ~w(thread/fork thread/resume thread/start)

    for {method, servers} <- opened do
      assert get_in(servers, [name, "command"]) == name <> "-mcp",
             "#{method}: #{inspect(servers)}"

      assert get_in(servers, ["hal-c2", "url"]), "#{method}: #{inspect(servers)}"
    end

    context
  end

  step "the turn fails before Codex starts, naming {string} and {string}",
       %{args: [argument, remedy]} = context do
    state = World.await_runs(context, @thread, ["failed"])
    assert [%{"lastError" => error}] = StreamState.list(state, "provider-session")
    assert error =~ argument
    assert error =~ remedy
    assert World.provider_log(context, "codex") == []
    context
  end

  step "a Codex session starts", context do
    context = context |> World.fake_providers() |> World.launch_on(@thread, "codex", "hello")
    World.await_runs(context, @thread, ["completed"])
    context
  end

  # The fake logs the arguments of each process; the app-server (a session's, or the
  # one a status check reads) takes these alone, and `codex exec` right after `exec`.
  step "Codex is started with those arguments", context do
    case context[:launch_occasion] do
      :title ->
        assert [%{"argv" => ["exec" | argv]}] = World.text_calls(context)
        assert Enum.take(argv, length(context.launch_args)) == context.launch_args

      _ ->
        assert context.launch_args in for(
                 %{"argv" => argv} <- World.provider_log(context, "codex"),
                 do: argv
               )
    end

    context
  end

  # The status check reads Codex's version and, from its app-server, its models.
  step "the MC checks Codex's version", context do
    World.reset_provider_caches()
    assert World.provider_log(context, "codex") == []
    HalC2.Codex.Provider.load()
    assert %{"version" => "0.160.0", "models" => [_ | _]} = HalC2.Codex.Provider.entry()
    context
  end

  step "Codex writes a title for a new thread", context do
    context = World.text_writers(context, [:codex])

    World.merge_settings(%{
      "textGenerationModelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4-mini"}
    })

    assert {:ok, %{"title" => _}} =
             HalC2.TextGeneration.thread_title(World.project(context).root, "Fix the login bug")

    Map.put(context, :launch_occasion, :title)
  end

  step "Codex can call the HAL-C2 tools for this thread", context do
    start =
      World.await_provider_log(
        context,
        "codex",
        &(get_in(&1, ["in", "method"]) == "thread/start")
      )

    %{"url" => url, "http_headers" => headers} =
      get_in(start, ["in", "params", "config", "mcp_servers", "hal-c2"])

    assert url =~ ~r{^http://127\.0\.0\.1:\d+/mcp$}
    auth = headers["Authorization"]

    body =
      JSON.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{"name" => "hal_c2_thread_list", "arguments" => %{}}
      })

    # The tools find the calling thread through its sidebar row.
    :ok = HalC2.Shell.subscribe(self())
    World.await_row(World.thread_id(context, @thread), & &1)
    assert {200, %{"result" => %{"structuredContent" => listed}}} = HalC2.Mcp.handle(auth, body)
    assert listed["currentThreadId"] == World.thread_id(context, @thread)
    context
  end

  step "Codex is started with its subagent features left on", context do
    refute "multi_agent" in Map.keys(codex_thread_features(context))
    refute "multi_agent_v2" in Map.keys(codex_thread_features(context))
    context
  end

  step "Codex is started with its subagent features turned off", context do
    assert %{"multi_agent" => false, "multi_agent_v2" => false} = codex_thread_features(context)

    context
  end

  step "Codex is started with {string} on and its subagent features turned off",
       %{args: [feature]} = context do
    assert %{^feature => true, "multi_agent" => false, "multi_agent_v2" => false} =
             codex_thread_features(context)

    context
  end

  step "Codex is told to delegate with {string}", %{args: [tool]} = context do
    start =
      World.await_provider_log(context, "codex", &(get_in(&1, ["in", "method"]) == "turn/start"))

    assert instructions(start["in"]["params"]) =~ "Delegate child work with `#{tool}`"

    context
  end

  step "the user sends another message to the Codex thread", context do
    {{:ok, _}, context} = World.send_message(context, @thread, "again")
    World.await_runs(context, @thread, ["completed", "completed"])
    context
  end

  step "every Codex turn of the thread is told to delegate with {string}",
       %{args: [tool]} = context do
    starts =
      context
      |> World.provider_log("codex")
      |> Enum.filter(&(get_in(&1, ["in", "method"]) == "turn/start"))

    assert length(starts) == 2

    for start <- starts,
        do: assert(instructions(start["in"]["params"]) =~ "Delegate child work with `#{tool}`")

    context
  end

  # What HAL-C2 told Codex with a `turn/start`: its `additionalContext` entries in
  # the order Codex sends them, or nil for none.
  defp instructions(params) do
    case params["additionalContext"] do
      %{} = entries ->
        entries |> Enum.sort() |> Enum.map_join("\n\n", fn {_key, entry} -> entry["value"] end)

      nil ->
        nil
    end
  end

  # The features the thread ends up with, its launch arguments' included when it has any
  # (`fake_codex_launch.py`).
  defp codex_thread_features(context) do
    case codex_thread_start(context) do
      %{"opened" => %{"features" => features}} -> features
      %{"in" => %{"params" => params}} -> params["config"]["features"] || %{}
    end
  end

  defp codex_thread_start(context) do
    World.await_provider_log(
      context,
      "codex",
      &(get_in(&1, ["in", "method"]) == "thread/start")
    )
  end

  step "a Codex thread with three turns", context do
    context
    |> World.fake_providers()
    |> World.run_turns(@thread, "codex", ["hello", "hello again", "one more"])
  end

  # The app-server that ran the turns is gone; the next thing asked of Codex starts a
  # new one, which has not loaded the thread.
  step "Codex's app-server restarted after the first turn", context do
    {_, runtime} = World.codex_runtime(context, @thread)
    ref = Process.monitor(runtime.conn)
    os_pid = HalC2.Subprocess.os_pid(:sys.get_state(runtime.conn).sub)
    {_, 0} = System.cmd("kill", ["-9", Integer.to_string(os_pid)])
    assert_receive {:DOWN, ^ref, :process, _, _}, 5_000
    {_, runtime} = World.codex_runtime(context, @thread)
    assert runtime.conn == nil
    context
  end

  step "the revert is reported as complete", context do
    assert {:ok, _} = context.reply
    log = World.provider_log(context, "codex")
    # A second app-server ran it: it resumed the thread, then rewound it.
    assert [_, _ | _] = Enum.filter(log, &Map.has_key?(&1, "argv"))
    methods = for %{"in" => %{"method" => method}} <- log, do: method

    restarted =
      methods |> Enum.reverse() |> Enum.take_while(&(&1 != "initialize")) |> Enum.reverse()

    assert Enum.find_index(restarted, &(&1 == "thread/resume")) <
             Enum.find_index(restarted, &(&1 == "thread/revert"))

    assert [
             %{"status" => "completed"},
             %{"status" => "rolled_back"},
             %{"status" => "rolled_back"} | _
           ] =
             World.runs(context, @thread)

    context
  end

  step "Codex's own thread is rolled back to that point", context do
    assert {:ok, _} = context.reply
    # Current Codex rewinds its paginated history before the first dropped turn.
    revert =
      World.await_provider_log(
        context,
        "codex",
        &(get_in(&1, ["in", "method"]) == "thread/revert")
      )

    assert get_in(revert, ["in", "params", "beforeTurnId"]) == "native-turn-2"

    context = World.post_message(context, @thread, "where are we")
    World.await_runs(context, @thread, ["completed", "rolled_back", "rolled_back", "completed"])

    assert "on native-thread-1-before-native-turn-2 history False merged False" in World.replies(
             context,
             @thread
           )

    context
  end

  # Codex keeps its threads as rollouts in its home, so a thread it moved on from can be
  # resumed later (#3415). Its turn ids stay unique when its app-server starts again.
  step "a Codex thread with two turns kept in Codex's sessions", context do
    context = World.fake_providers(context)
    World.put_os_env("FAKE_SESSIONS", "1")
    World.put_os_env("FAKE_CODEX_PROCESS_TURN_IDS", "1")
    home = HalC2.Test.Mc.tmp_dir(context.mc, "codex-home")
    World.merge_settings(%{"providers" => %{"codex" => %{"homePath" => home}}})
    World.run_turns(context, @thread, "codex", ["hello", "hello again"])
  end

  step "a message to the thread started a fresh Codex session", context do
    context = World.post_message(context, @thread, "start over", %{"freshSession" => true})
    World.await_runs(context, @thread, ["completed", "completed", "completed"])

    [first, second, fresh] =
      context
      |> World.stream(@thread)
      |> StreamState.list("provider-turn")
      |> Enum.sort_by(& &1["ordinal"])

    thread = get_in(first, ["nativeThreadRef", "nativeId"])
    assert is_binary(thread) and get_in(second, ["nativeThreadRef", "nativeId"]) == thread
    assert get_in(fresh, ["nativeThreadRef", "nativeId"]) not in [nil, thread]

    Map.merge(context, %{
      codex_first_thread: thread,
      codex_second_turn: get_in(second, ["nativeTurnRef", "nativeId"])
    })
  end

  step "Codex resumes the thread the first turn ran in and rewinds it to that point", context do
    assert {:ok, _} = context.reply
    %{codex_first_thread: first, codex_second_turn: second} = context

    World.await_provider_log(
      context,
      "codex",
      &(get_in(&1, ["in", "method"]) == "thread/revert")
    )

    methods =
      for %{"in" => %{"method" => method} = msg} <- World.provider_log(context, "codex"),
          method in ["thread/start", "thread/resume", "thread/revert"],
          do: {method, msg["params"]}

    # After the fresh session's thread/start: the first thread, rewound before its second turn.
    assert [
             {"thread/resume", %{"threadId" => ^first}},
             {"thread/revert", %{"threadId" => ^first, "beforeTurnId" => ^second}}
           ] =
             methods
             |> Enum.reverse()
             |> Enum.take_while(&(elem(&1, 0) != "thread/start"))
             |> Enum.reverse()

    context
  end

  step "the next turn continues in it without being handed the conversation", context do
    context = World.post_message(context, @thread, "where are we")
    World.await_runs(context, @thread, ["completed", "rolled_back", "rolled_back", "completed"])

    assert Enum.any?(
             World.replies(context, @thread),
             &String.starts_with?(
               &1,
               "on native-thread-1-before-#{context.codex_second_turn} history False"
             )
           )

    context
  end

  step "a new thread continues from a fork of Codex's thread at the second turn", context do
    assert {:ok, _} = context.reply
    context = World.post_message(context, "fork", "where are we")

    World.await_value(context, "fork", fn state ->
      match?(
        [_, _, %{"status" => "completed"}],
        state |> StreamState.list("run") |> Enum.sort_by(& &1["ordinal"])
      )
    end)

    fork =
      World.await_provider_log(context, "codex", &(get_in(&1, ["in", "method"]) == "thread/fork"))

    assert get_in(fork, ["in", "params", "lastTurnId"]) == "native-turn-2"

    assert "on forked-native-thread-1-at-native-turn-2 history False merged False" in World.replies(
             context,
             "fork"
           )

    context
  end

  # --- feedback --------------------------------------------------------------------------

  step "a Codex thread has run at least one turn on this MC", context do
    context = context |> World.fake_providers() |> World.launch_on(@thread, "codex", "hello")
    World.await_runs(context, @thread, ["completed"])
    :ok = HalC2.Shell.subscribe(self())
    World.await_row(World.thread_id(context, @thread), &(&1["providerInstanceId"] == "codex"))
    context
  end

  step "the user sends feedback {string}", %{args: [reason]} = context do
    feedback(context, reason)
  end

  step "the conversation and Codex logs are uploaded to OpenAI", context do
    upload =
      World.await_provider_log(
        context,
        "codex",
        &(get_in(&1, ["in", "method"]) == "feedback/upload")
      )

    assert %{
             "classification" => "bug",
             "includeLogs" => true,
             "threadId" => "native-thread-1",
             "reason" => "The agent stopped early"
           } = get_in(upload, ["in", "params"])

    context
  end

  step "the user is given the feedback thread id", context do
    assert {:ok, %{"feedbackId" => "feedback-for-native-thread-1"}} = context.reply
    context
  end

  step "a Codex thread that has not run a turn yet", context do
    context
    |> World.fake_providers()
    |> World.create_thread(@thread)
    |> Map.put(:current_thread, @thread)
  end

  step "the user sends feedback", context do
    feedback(context, nil)
  end

  step "the user is told no Codex session has run yet", context do
    assert {:error, "ProviderUploadFeedbackError", %{"cause" => cause}} = context.reply
    assert cause == "No provider session has run in this thread yet."
    context
  end

  # --- text generation and account ---------------------------------------------------------

  step "Codex is picked for text generation", context do
    context = World.text_writers(context, [:codex])

    World.merge_settings(%{
      "textGenerationModelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4-mini"}
    })

    context
  end

  step "a commit needs a message", context do
    root = World.project(context).root

    Map.put(
      context,
      :commit_result,
      HalC2.TextGeneration.commit_message(root, "main", "M a.txt", "diff --git a/a.txt b/a.txt")
    )
  end

  step "Codex writes it in a read-only sandbox", context do
    assert {:ok, %{"subject" => subject}} = context.commit_result
    assert subject =~ "codex"
    assert [%{"argv" => ["exec" | _] = argv}] = World.text_calls(context)
    assert ["-s", "read-only"] in Enum.chunk_every(argv, 2, 1)
    context
  end

  step "Codex is signed in with a ChatGPT Pro subscription", context do
    # The fake reports me@example.com on ChatGPT Pro unless told otherwise.
    World.fake_providers(context)
  end

  step "Codex is signed in with an OpenAI API key", context do
    context = World.fake_providers(context)
    System.put_env("FAKE_CODEX_ACCOUNT", "apiKey")
    context
  end

  # --- model options ---------------------------------------------------------------------

  step ~r/^the user opens the options for a Codex model that supports (?<option>reasoning|service tier)$/,
       %{args: [option]} = context do
    model =
      case option do
        "reasoning" ->
          %{
            "defaultReasoningEffort" => "medium",
            "supportedReasoningEfforts" =>
              for(e <- ~w(none minimal low medium high xhigh max), do: %{"reasoningEffort" => e})
          }

        "service tier" ->
          %{"additionalSpeedTiers" => ["fast"]}
      end

    System.put_env(
      "FAKE_CODEX_MODELS",
      JSON.encode!([Map.merge(%{"model" => "gpt-6-luna", "displayName" => "GPT-6 Luna"}, model)])
    )

    context = World.fake_providers(context)
    HalC2.Codex.Provider.load()
    {providers, context} = World.provider_list(context)
    codex = Enum.find(providers, &(&1["instanceId"] == "codex"))

    [descriptor] =
      Enum.find(codex["models"], &(&1["slug"] == "gpt-6-luna"))["capabilities"][
        "optionDescriptors"
      ]

    Map.put(context, :option_descriptor, descriptor)
  end

  # The labels offered, in order ("a, b, c" or "a or b"), for the opened option.
  step ~r/^the user can choose (?!.* first$)(?<choices>(?:[\w ]+, )+[\w ]+|[\w ]+ or [\w ]+)$/,
       %{args: [choices]} = context do
    expected = choices |> String.downcase() |> String.split(~r/, | or /)

    offered =
      case context.option_descriptor do
        %{"type" => "boolean"} -> ["on", "off"]
        %{"options" => options} -> Enum.map(options, &String.downcase(&1["label"]))
      end

    assert offered == expected
    context
  end

  # --- usage-limit stops -----------------------------------------------------------------

  step "the Codex account is on a workspace plan with no credits left", context do
    System.put_env("FAKE_CODEX_REACHED", "workspace_member_credits_depleted")
    ExUnit.Callbacks.on_exit(fn -> System.delete_env("FAKE_CODEX_REACHED") end)
    context
  end

  step ~r/^Codex stops (?:because the weekly limit is used up|on a usage limit)$/, context do
    context =
      context |> World.fake_providers() |> World.launch_on(@thread, "codex", "usage limit")

    state = World.await_runs(context, @thread, ["failed"])
    [session] = StreamState.list(state, "provider-session")
    Map.put(context, :stop_message, session["lastError"])
  end

  step "the thread says the weekly limit is used up and when it resets", context do
    assert context.stop_message =~ "Codex usage limit reached. The weekly limit resets in 5d 5h."
    context
  end

  step "it says to send the message again after the reset", context do
    assert String.ends_with?(
             context.stop_message,
             "Send the message again once the limit resets."
           )

    context
  end

  step "the thread says the workspace owner needs to add credits", context do
    assert context.stop_message =~ "ask your workspace owner to add credits"
    context
  end

  step "the thread runs Codex in auto mode", context do
    context |> World.fake_providers() |> Map.put(:codex_mode, "auto")
  end

  step "Codex wants to run a command outside its sandbox", context do
    World.launch_on(context, @thread, "codex", "approve", %{
      "runtimeMode" => context.codex_mode
    })
  end

  step "Codex's automatic reviewer decides instead of asking the user", context do
    World.await_runs(context, @thread, ["completed"])
    assert command_status(context) == "completed"
    # The turn named Codex's reviewer, and the client was never asked.
    assert StreamState.list(World.stream(context, @thread), "runtime-request") == []
    log = World.provider_log(context, "codex")

    assert Enum.any?(
             log,
             &(get_in(&1, ["in", "method"]) == "turn/start" and
                 get_in(&1, ["in", "params", "approvalsReviewer"]) == "auto_review")
           )

    refute Enum.any?(log, &(get_in(&1, ["in", "id"]) == "approval-1"))
    context
  end

  step "the Codex CLI on the MC is not signed in", context do
    context = World.fake_providers(context)
    System.put_env("FAKE_CODEX_ACCOUNT", "none")
    # The MC reads the account when it checks the provider.
    Mc.ensure(HalC2.ProviderUsageLimits)
    :ok = HalC2.ProviderUsageLimits.refresh(["codex"])
    :sys.get_state(HalC2.ProviderUsageLimits)
    context
  end

  step "Codex is shown as not signed in with a hint to run the Codex login command", context do
    codex = Enum.find(context.providers, &(&1["instanceId"] == "codex"))
    assert %{"status" => "error", "auth" => %{"status" => "unauthenticated"}} = codex
    assert codex["message"] =~ "Run `codex login`"
    context
  end

  step "Codex's usage has been checked", context do
    Mc.ensure(HalC2.ProviderUsageLimits)
    :ok = HalC2.ProviderUsageLimits.refresh(["codex"])
    # The account arrives as a cast the probe sent; this call lands after it.
    :sys.get_state(HalC2.ProviderUsageLimits)
    {providers, context} = World.provider_list(context)
    Map.put(context, :providers, providers)
  end

  step "Codex shows the account's email and its ChatGPT Pro plan", context do
    assert %{"email" => "me@example.com", "type" => "chatgpt", "label" => label} =
             codex(context.providers)["auth"]

    assert label =~ "ChatGPT Pro"
    context
  end

  step "Codex shows that it uses an OpenAI API key", context do
    assert %{"type" => "apiKey", "label" => "OpenAI API Key"} = codex(context.providers)["auth"]
    refute Map.has_key?(codex(context.providers)["auth"], "email")
    context
  end

  # --- plan names ------------------------------------------------------------------------

  step "Codex is signed in with the ChatGPT plan Codex reports as {string}",
       %{args: [plan]} = context do
    context = World.fake_providers(context)
    World.put_env("FAKE_CODEX_PLAN", plan)
    context
  end

  step "Codex is signed in with a ChatGPT plan named by a newer Codex", context do
    context = World.fake_providers(context)
    World.put_env("FAKE_CODEX_PLAN", "proultra9000")
    Map.put(context, :reported_plan, "proultra9000")
  end

  step "Codex's account is read", context do
    Mc.ensure(HalC2.ProviderUsageLimits)
    :ok = HalC2.ProviderUsageLimits.refresh(["codex"])
    :sys.get_state(HalC2.ProviderUsageLimits)
    {providers, context} = World.provider_list(context)
    Map.put(context, :providers, providers)
  end

  step "Codex shows the account's email and its {string} plan", %{args: [plan]} = context do
    assert %{"email" => "me@example.com", "type" => "chatgpt", "label" => ^plan} =
             codex(context.providers)["auth"]

    context
  end

  step "Codex shows the plan as {string}", %{args: [plan]} = context do
    assert codex(context.providers)["auth"]["label"] == plan
    context
  end

  step "Codex shows as signed in and its plan is shown by the plan's own name", context do
    auth = codex(context.providers)["auth"]
    assert auth["type"] == "chatgpt"
    assert auth["email"] == "me@example.com"
    assert auth["label"] == context.reported_plan
    context
  end

  step "Codex's account says ChatGPT Pro from its cached login", context do
    context = World.fake_providers(context)
    World.put_env("FAKE_CODEX_PLAN", "pro")
    context
  end

  @usage_plans %{
    "ChatGPT Free" => "free",
    "no plan" => "none",
    "an unknown plan" => "plan-from-the-future"
  }

  step ~r/^Codex's usage read reports (?<plan>ChatGPT Free|no plan|an unknown plan)$/,
       %{args: [plan]} = context do
    World.put_env("FAKE_CODEX_USAGE_PLAN", Map.fetch!(@usage_plans, plan))
    context
  end

  step ~r/^Codex shows the (?<plan>ChatGPT Free|ChatGPT Pro) plan$/, %{args: [plan]} = context do
    assert codex(context.providers)["auth"]["label"] =~ plan
    context
  end

  # --- health states -----------------------------------------------------------------------

  step "the Codex binary path is the default", context do
    World.fake_providers(context)
  end

  step "the Codex binary path is {string}", %{args: [path]} = context do
    context = World.fake_providers(context)
    World.merge_settings(%{"providers" => %{"codex" => %{"binaryPath" => path}}})
    Map.put(context, :binary_path, path)
  end

  # An executable that is there but no program: starting it fails at once, as a
  # script whose interpreter is gone does. The MC's check records that.
  step "the Codex command cannot be started", context do
    unless context[:binary_path] do
      bad = Path.join(context.fakes.dir, "bad-codex")
      File.write!(bad, "#!/nonexistent/hal-c2-no-interpreter\n")
      File.chmod!(bad, 0o755)
      World.put_app_env(:codex_command, [bad])
    end

    HalC2.Codex.Provider.load()
    context
  end

  step "Codex is shown as unavailable with the message {string}",
       %{args: [message]} = context do
    entry = codex(context.providers)
    assert entry["status"] == "error"
    assert entry["availability"] == "unavailable"
    assert entry["message"] == message
    context
  end

  step "the Codex command starts but its status check fails with {string}",
       %{args: [message]} = context do
    context = World.fake_providers(context)
    World.put_os_env("FAKE_CODEX_PROBE_ERROR", message)
    HalC2.Codex.Provider.load()
    context
  end

  step "Codex is shown as installed but unavailable with the message {string}",
       %{args: [message]} = context do
    entry = codex(context.providers)
    assert entry["installed"] == true
    assert entry["status"] == "error"
    assert entry["message"] == message
    context
  end

  step "the Codex command starts but does not answer its status check", context do
    context = World.fake_providers(context)
    World.put_os_env("FAKE_CODEX_PROBE_HANG", "1")
    World.put_app_env(:codex_probe_timeout_ms, 300)
    HalC2.Codex.Provider.load()
    context
  end

  step "the MC has just started and has not checked Codex yet", context do
    context = World.fake_providers(context)
    World.reset_provider_caches()
    context
  end

  step "Codex is shown with a warning that its status has not been checked in this session yet",
       context do
    entry = codex(context.providers)
    assert entry["status"] == "warning"
    assert entry["message"] == "Codex provider status has not been checked in this session yet."
    context
  end

  step "a client is subscribed before Codex is checked", context do
    context = World.fake_providers(context)
    World.reset_provider_caches()
    # The subscription's first list is the unchecked one; it stays subscribed.
    {providers, context} = World.provider_list(context)
    assert codex(providers)["status"] == "warning"
    context
  end

  step "the MC's boot check of Codex runs", context do
    HalC2.Codex.Provider.boot()
    context
  end

  step "the client is told Codex's checked status without asking again", context do
    {frame, client} =
      Mc.await(World.client(context), &(&1["t"] == "config.providers"), 10_000)

    assert %{"models" => [_ | _]} = codex(frame["providers"])
    World.put_client(context, client)
  end

  step "Codex is turned off in the provider settings", context do
    context = World.fake_providers(context)
    World.merge_settings(%{"providers" => %{"codex" => %{"enabled" => false}}})
    context
  end

  step "Codex is shown with the message {string}", %{args: [message]} = context do
    entry = codex(context.providers)
    assert entry["enabled"] == false
    assert entry["message"] == message
    context
  end

  step "Codex version {string} is installed", %{args: [version]} = context do
    World.fake_providers(context, codex_version: version)
  end

  step "the MC checks Codex", context do
    HalC2.Codex.Provider.load()
    {providers, context} = World.provider_list(context)
    Map.put(context, :providers, providers)
  end

  step "Codex is reported as {string} for this HAL-C2 release",
       %{args: [status]} = context do
    assert codex(context.providers)["compatibilityAdvisory"]["status"] == status
    context
  end

  # --- launch arguments from the MC's environment ------------------------------------------

  step "the MC's environment sets HAL_C2_CODEX_LAUNCH_ARGS", context do
    World.put_os_env("HAL_C2_CODEX_LAUNCH_ARGS", ~s(--strict-config -c 'profile="env corp"'))
    Map.put(context, :env_launch_args, ["--strict-config", "-c", ~s(profile="env corp")])
  end

  step "the Codex instance has other launch arguments configured", context do
    context
    |> World.fake_providers()
    |> World.put_settings(%{
      "providers" => %{"codex" => %{"launchArgs" => "--config model_provider=instance"}}
    })
  end

  step "Codex is started with the variable's arguments only", context do
    argvs = for %{"argv" => argv} <- World.provider_log(context, "codex"), do: argv
    assert context.env_launch_args in argvs
    refute ["--config", "model_provider=instance"] in argvs
    context
  end

  step "the Codex instance has the launch arguments {string}",
       %{args: [args]} = context do
    context
    |> World.fake_providers()
    |> World.put_settings(%{"providers" => %{"codex" => %{"launchArgs" => args}}})
  end

  step "the title writer is started with {string} and {string}",
       %{args: [first, second]} = context do
    assert [%{"argv" => ["exec" | argv]}] = World.text_calls(context)
    expected = OptionParser.split(first) ++ OptionParser.split(second)
    assert Enum.take(argv, length(expected)) == expected
    Map.put(context, :title_argv, argv)
  end

  step "{string} is left out", %{args: [arg]} = context do
    refute arg in context.title_argv
    context
  end

  # --- resuming a conversation Codex no longer has -------------------------------------------

  # One turn in, the app-server is gone (its next start must resume), and Codex
  # answers that resume with `message`.
  defp resume_fails(context, message) do
    context = context |> World.fake_providers() |> World.launch_on(@thread, "codex", "hello")
    World.await_runs(context, @thread, ["completed"])
    {_, runtime} = World.codex_runtime(context, @thread)
    ref = Process.monitor(runtime.conn)
    os_pid = HalC2.Subprocess.os_pid(:sys.get_state(runtime.conn).sub)
    {_, 0} = System.cmd("kill", ["-9", Integer.to_string(os_pid)])
    assert_receive {:DOWN, ^ref, :process, _, _}, 5_000
    World.put_os_env("FAKE_CODEX_RESUME_ERROR", message)
    context
  end

  step "a Codex thread whose native conversation Codex has since forgotten", context do
    resume_fails(context, "no rollout found for thread id native-thread-1")
  end

  step "resuming the Codex thread fails with an error that is not about a missing conversation",
       context do
    resume_fails(context, "resume blew up")
  end

  step "the message runs in a new Codex conversation", context do
    World.await_runs(context, @thread, ["completed", "completed"])

    methods =
      for %{"in" => %{"method" => method}} <- World.provider_log(context, "codex"), do: method

    # The failed resume is followed by a fresh start in the same app-server.
    assert Enum.count(methods, &(&1 == "thread/resume")) == 1
    assert Enum.count(methods, &(&1 == "thread/start")) == 2
    context
  end

  step "the thread keeps its history in HAL-C2", context do
    # Both user messages and an answer to each are the thread's, whoever ran them.
    messages = StreamState.list(World.stream(context, @thread), "message")
    assert Enum.count(messages, &(&1["role"] == "user")) == 2
    assert "Hello from codex" in World.replies(context, @thread)
    context
  end

  step "the user sees that error", context do
    state = World.await_runs(context, @thread, ["completed", "failed"])
    assert [%{"lastError" => error}] = StreamState.list(state, "provider-session")
    assert error =~ "resume blew up"
    context
  end

  step "no new Codex conversation is started", context do
    methods =
      for %{"in" => %{"method" => method}} <- World.provider_log(context, "codex"), do: method

    assert Enum.count(methods, &(&1 == "thread/start")) == 1
    context
  end

  # --- mode and instructions -----------------------------------------------------------------

  step "a Codex thread that was in plan mode and is resumed in default mode", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "codex", "make a plan", %{"interactionMode" => "plan"})

    World.await_runs(context, @thread, ["completed"])

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.interaction-mode.set",
        "commandId" => "cmd-mode-#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, @thread),
        "interactionMode" => "default"
      })

    context
  end

  step "Codex is told it is in default mode and that plan mode no longer applies", context do
    modes =
      for %{"in" => %{"method" => "turn/start", "params" => params}} <-
            World.provider_log(context, "codex"),
          do: get_in(params, ["collaborationMode", "mode"])

    assert modes == ["plan", "default"]
    context
  end

  step "the {string} server is attached to a Codex thread", _args = context do
    context = World.fake_providers(context)
    Mc.ensure(HalC2.Mcp)
    context
  end

  step "the {string} server is attached to a Codex thread without browser or device tools",
       _args = context do
    context = World.fake_providers(context)
    Mc.ensure(HalC2.Mcp)
    id = World.project(context).id

    context =
      World.update_settings(context, %{
        "projectSettingsOverrides" => %{
          id => %{"enableAgentBrowserAccess" => false, "enableAgentDeviceAccess" => false}
        }
      })

    context = World.launch_on(context, "Work", "codex", "hello")
    World.await_runs(context, "Work", ["completed"])
    # The thread's row names its project now, which the next turn's tools read.
    World.await_row(World.thread_id(context, "Work"), & &1)
    context
  end

  step "the user sends a message in plan mode and then one in default mode", context do
    context =
      World.launch_on(context, @thread, "codex", "make a plan", %{"interactionMode" => "plan"})

    World.await_runs(context, @thread, ["completed"])

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.interaction-mode.set",
        "commandId" => "cmd-mode-#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, @thread),
        "interactionMode" => "default"
      })

    context = World.post_message(context, @thread, "hello")
    World.await_runs(context, @thread, ["completed", "completed"])
    context
  end

  defp turn_instructions(context) do
    for %{"in" => %{"method" => "turn/start", "params" => params}} <-
          World.provider_log(context, "codex"),
        do: instructions(params)
  end

  step "Codex receives HAL-C2's orchestration instructions with the second message only",
       context do
    assert [nil, instructions] = turn_instructions(context)
    assert instructions =~ "HAL-C2 orchestration"
    context
  end

  step "Codex's instructions do not describe browser or device tools", context do
    # No instructions at all also tells it nothing about them.
    instructions = List.last(turn_instructions(context)) || ""
    refute instructions =~ "preview_"
    refute instructions =~ "device_"
    refute instructions =~ "HAL-C2 devices"
    refute instructions =~ "collaborative browser"
    context
  end

  defp turn_starts(context) do
    for %{"in" => %{"method" => "turn/start", "params" => params}} <-
          World.provider_log(context, "codex"),
        do: params
  end

  step "the {string} server is attached to a Codex thread on a model whose catalog replaces default mode",
       _args = context do
    context = World.fake_providers(context)
    Mc.ensure(HalC2.Mcp)
    # The model list names the model; what Codex's catalog says for the mode is
    # Codex's own, and nothing HAL-C2 sends depends on it.
    HalC2.Codex.Provider.load()
    context = World.launch_on(context, "Work", "codex", "hello", %{"model" => "gpt-6-luna"})
    World.await_runs(context, "Work", ["completed"])
    World.await_row(World.thread_id(context, "Work"), & &1)
    context
  end

  step "Codex is told the runtime, the model's name and slug, and the PR linking rules",
       context do
    params = List.last(turn_starts(context))
    assert params["collaborationMode"]["mode"] == "default"
    # Nothing rides the collaboration mode, which a model's catalog overrides.
    assert params["collaborationMode"]["settings"] == %{"model" => "gpt-6-luna"}

    assert %{"kind" => "application", "value" => runtime} =
             params["additionalContext"]["hal_c2_runtime"]

    assert runtime =~ "through the Codex harness, as GPT-6 Luna (model slug: gpt-6-luna)"
    assert runtime =~ "link_pull_request"
    context
  end

  step "the user sends a message in plan mode on a Codex thread", context do
    context = World.fake_providers(context)
    Mc.ensure(HalC2.Mcp)

    context =
      World.launch_on(context, "Work", "codex", "make a plan", %{"interactionMode" => "plan"})

    World.await_runs(context, "Work", ["completed"])
    context
  end

  step "the turn names Codex's {word} collaboration mode", %{args: [mode]} = context do
    params = List.last(turn_starts(context))
    assert params["collaborationMode"]["mode"] == mode
    context
  end

  step "HAL-C2 sends no copy of Codex's mode instructions of its own", context do
    params = List.last(turn_starts(context))
    # Codex fills in its own text for the mode when the client sends none.
    assert params["collaborationMode"]["settings"] == %{"model" => params["model"]}
    refute instructions(params)
    context
  end

  step "a Codex thread without the {string} server whose last turn was in plan mode",
       _args = context do
    context = World.fake_providers(context)
    Mc.ensure(HalC2.Mcp)
    id = World.project(context).id

    context =
      World.update_settings(context, %{
        "projectSettingsOverrides" => %{id => %{"enableAgentBrowserAccess" => false}}
      })

    context =
      World.launch_on(context, "Work", "codex", "make a plan", %{"interactionMode" => "plan"})

    World.await_runs(context, "Work", ["completed"])
    World.await_row(World.thread_id(context, "Work"), & &1)
    context
  end

  step "Codex may edit files again", context do
    [plan, default] = turn_starts(context)
    # The same native thread, which would keep plan mode had the turn not named
    # default, and with nothing of HAL-C2's in place of Codex's own default text.
    assert plan["threadId"] == default["threadId"]
    assert default["collaborationMode"]["settings"] == %{"model" => default["model"]}
    refute instructions(default)
    assert default["sandboxPolicy"] == %{"type" => "dangerFullAccess"}
    context
  end

  step "Codex compacts the thread's context", context do
    context = World.launch_on(context, @thread, "codex", "hello")
    World.await_runs(context, @thread, ["completed"])
    context = World.post_message(context, @thread, "compact the context")
    World.await_runs(context, @thread, ["completed", "completed"])
    context
  end

  step "the next message carries HAL-C2's runtime and tool instructions again", context do
    context = World.post_message(context, @thread, "hello again")
    World.await_runs(context, @thread, ["completed", "completed", "completed"])
    log = Enum.map(World.provider_log(context, "codex"), &get_in(&1, ["in"]))
    sent = for %{"method" => "turn/start", "params" => params} <- log, do: params

    restored =
      Enum.find_index(log, &match?(%{"method" => "thread/inject_items"}, &1)) ||
        flunk("nothing was put back after the compaction")

    next =
      log
      |> Enum.with_index()
      |> Enum.filter(&match?({%{"method" => "turn/start"}, _}, &1))
      |> List.last()
      |> elem(1)

    # Back before the next message, as the developer messages Codex had.
    assert restored < next

    texts =
      for %{"content" => [%{"type" => "input_text", "text" => text}], "role" => "developer"} <-
            Enum.at(log, restored)["params"]["items"],
          do: text

    entries = sent |> Enum.at(1) |> Map.fetch!("additionalContext")

    assert texts ==
             for(
               {key, %{"value" => value}} <- Enum.sort(entries),
               do: "<#{key}>#{value}</#{key}>"
             )

    assert Enum.any?(texts, &String.starts_with?(&1, "<hal_c2_runtime>"))
    assert Enum.any?(texts, &String.starts_with?(&1, "<hal_c2_tools>"))
    context
  end

  step "a Codex thread in default mode", context do
    context = World.fake_providers(context)
    Mc.ensure(HalC2.Mcp)
    context
  end

  step "its first turn starts", context do
    context = World.launch_on(context, @thread, "codex", "hello")
    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "Codex is given every part of HAL-C2's orchestration instructions", context do
    entries = List.last(turn_starts(context))["additionalContext"]

    orchestration =
      for {"hal_c2_orchestration_" <> _, %{"value" => value}} <- Enum.sort(entries),
          do: value

    assert length(orchestration) > 1
    assert Enum.join(orchestration) == HalC2.Mcp.Instructions.orchestration()
    Map.put(context, :codex_context, entries)
  end

  step "none is cut away by Codex's limit on the length of one instruction", context do
    for {key, %{"value" => value}} <- context.codex_context do
      assert byte_size(value) <= HalC2.Mcp.Instructions.codex_entry_bytes(),
             "#{key} is #{byte_size(value)} bytes"
    end

    context
  end

  step "a Codex thread that has no {string} server attached", _args = context do
    context = World.fake_providers(context)
    Mc.ensure(HalC2.Mcp)
    id = World.project(context).id

    context =
      World.update_settings(context, %{
        "projectSettingsOverrides" => %{id => %{"enableAgentBrowserAccess" => false}}
      })

    context = World.launch_on(context, "Work", "codex", "hello")
    World.await_runs(context, "Work", ["completed"])
    # The thread's row names its project now, which the next turn's tools read.
    World.await_row(World.thread_id(context, "Work"), & &1)
    context
  end

  step "Codex receives no instructions from HAL-C2 beyond the message", context do
    instructions = turn_instructions(context)
    assert instructions != []
    assert List.last(instructions) == nil
    context
  end

  # --- account homes ---------------------------------------------------------------------------

  step "the second instance is prepared", context do
    # Entries only a shadow home keeps for itself, in the shared home first.
    for name <- ["log", "memories", "tmp"] do
      File.mkdir_p!(Path.join(context.codex_shared, name))
    end

    assert {:ok, [{"CODEX_HOME", home}]} = HalC2.Codex.Home.env(@second)
    assert home == context.codex_shadow
    context
  end

  step "its login and its model cache are its own files and are never linked to the shared home",
       context do
    for name <- ["auth.json", "models_cache.json"] do
      case File.lstat(Path.join(context.codex_shadow, name)) do
        {:ok, %File.Stat{type: type}} -> assert type == :regular
        {:error, :enoent} -> :ok
      end
    end

    context
  end

  step "its logs, memories and temporary files stay in its own home", context do
    for name <- ["log", "memories", "tmp"] do
      case File.lstat(Path.join(context.codex_shadow, name)) do
        {:ok, %File.Stat{type: type}} -> assert type != :symlink
        {:error, :enoent} -> :ok
      end
    end

    context
  end

  step "everything else in the shared home is reached through links", context do
    for name <- File.ls!(context.codex_shared),
        name not in ["auth.json", "models_cache.json", "log", "memories", "tmp"] do
      assert File.read_link!(Path.join(context.codex_shadow, name)) ==
               Path.join(context.codex_shared, name)
    end

    context
  end

  step "a Codex instance's shadow home has a link that no longer points into the shared home",
       context do
    context = shadow_setup(context)
    assert {:ok, _} = HalC2.Codex.Home.env(@second)
    link = Path.join(context.codex_shadow, "config.toml")
    File.rm!(link)
    File.ln_s!(Path.join(context.codex_shared, "auth.json"), link)
    # A folder the shared home is missing by the time it is prepared again.
    File.rm_rf!(Path.join(context.codex_shared, "sessions"))
    context
  end

  step "the instance is prepared", context do
    Map.put(context, :prepare_result, HalC2.Codex.Home.env(@second))
  end

  step "the link points into the shared home again", context do
    assert {:ok, _} = context.prepare_result

    assert File.read_link!(Path.join(context.codex_shadow, "config.toml")) ==
             Path.join(context.codex_shared, "config.toml")

    context
  end

  step "folders the shared home was missing are created", context do
    assert File.dir?(Path.join(context.codex_shared, "sessions"))
    context
  end

  # The shared/shadow setup of the accounts scenarios, by its Given step.
  defp shadow_setup(context) do
    context = World.fake_providers(context)
    shared = HalC2.Test.Mc.tmp_dir(context.mc, "codex-home")
    shadow = Path.join(HalC2.Test.Mc.tmp_dir(context.mc, "codex-shadows"), "work")
    File.write!(Path.join(shared, "config.toml"), "model = \"gpt-6-luna\"\n")
    File.write!(Path.join(shared, "auth.json"), ~s({"account":"home"}))

    World.merge_settings(%{
      "providers" => %{"codex" => %{"homePath" => shared}},
      "providerInstances" => %{
        @second => %{
          "driver" => "codex",
          "enabled" => true,
          "config" => %{"homePath" => shared, "shadowHomePath" => shadow}
        }
      }
    })

    Map.merge(context, %{codex_shared: shared, codex_shadow: shadow})
  end

  defp snapshot_files(context) do
    Map.put(
      context,
      :before_files,
      Map.new(["config.toml", "auth.json"], fn name ->
        {name,
         {File.read(Path.join(context.codex_shared, name)),
          File.read(Path.join(context.codex_shadow, name))}}
      end)
    )
  end

  step ~r/^a Codex instance with its own shadow home where (?<situation>the shadow home is the shared home itself|a real file sits where a link to the shared home belongs|the login file is a link)$/,
       %{args: [situation]} = context do
    context = shadow_setup(context)

    context =
      case situation do
        "the shadow home is the shared home itself" ->
          World.merge_settings(%{
            "providerInstances" => %{
              @second => %{
                "config" => %{
                  "homePath" => context.codex_shared,
                  "shadowHomePath" => context.codex_shared
                }
              }
            }
          })

          context

        "a real file sits where a link to the shared home belongs" ->
          File.mkdir_p!(context.codex_shadow)
          File.write!(Path.join(context.codex_shadow, "config.toml"), "mine\n")
          context

        "the login file is a link" ->
          File.mkdir_p!(context.codex_shadow)

          File.ln_s!(
            Path.join(context.codex_shared, "auth.json"),
            Path.join(context.codex_shadow, "auth.json")
          )

          context
      end

    snapshot_files(context)
  end

  @refusals %{
    "the shadow home must be different from the shared home" =>
      "must be different from the shared home path",
    "the entry already exists and is not a link" => "already exists and is not a symlink",
    "the login must be a real file, not a link" => "must be a real file, not a symlink"
  }

  step ~r/^preparing fails saying (?<reason>.+)$/, %{args: [reason]} = context do
    assert {:error, message} = context.prepare_result
    assert message =~ Map.fetch!(@refusals, reason)
    context
  end

  step "no file is overwritten", context do
    for {name, {shared, shadow}} <- context.before_files do
      assert File.read(Path.join(context.codex_shared, name)) == shared

      # The login link is the refusal itself; it stays a link, unread here.
      unless match?(
               {:ok, %File.Stat{type: :symlink}},
               File.lstat(Path.join(context.codex_shadow, name))
             ),
             do: assert(File.read(Path.join(context.codex_shadow, name)) == shadow)
    end

    context
  end

  # --- a shadow home's locks and stray files ------------------------------------------------

  step "its {string} folder is a link to the shared home's", %{args: [name]} = context do
    assert File.read_link!(Path.join(context.codex_shadow, name)) ==
             Path.join(context.codex_shared, name)

    context
  end

  step ~r/^a Codex instance's shadow home has its own "thread-writer-locks" folder holding (?<locks>no thread lock|a thread lock)$/,
       %{args: [locks]} = context do
    context = shadow_setup(context)
    folder = Path.join(context.codex_shadow, "thread-writer-locks")
    File.mkdir_p!(folder)
    if locks == "a thread lock", do: File.write!(Path.join(folder, "native-1.lock"), "")
    Map.put(context, :writer_locks, folder)
  end

  step "the folder is replaced by a link to the shared home's", context do
    assert File.read_link!(context.writer_locks) ==
             Path.join(context.codex_shared, "thread-writer-locks")

    context
  end

  step "the folder is kept with a warning, and replaced once its locks are gone", context do
    assert {:ok, %File.Stat{type: :directory}} = File.lstat(context.writer_locks)
    File.rm_rf!(Path.join(context.writer_locks, "native-1.lock"))
    assert {:ok, _} = HalC2.Codex.Home.env(@second)

    assert File.read_link!(context.writer_locks) ==
             Path.join(context.codex_shared, "thread-writer-locks")

    context
  end

  step "the instance is enabled", context do
    assert {:ok, [{"CODEX_HOME", _home}]} = context.prepare_result
    context
  end

  step ~S|a Codex instance's shadow home has "auth.lock" as a link to the shared home's|,
       context do
    context = shadow_setup(context)
    File.mkdir_p!(context.codex_shadow)
    File.write!(Path.join(context.codex_shared, "auth.lock"), "")

    File.ln_s!(
      Path.join(context.codex_shared, "auth.lock"),
      Path.join(context.codex_shadow, "auth.lock")
    )

    context
  end

  step ~S|the link is removed and the account keeps its own "auth.lock"|, context do
    assert {:ok, _} = context.prepare_result

    case File.lstat(Path.join(context.codex_shadow, "auth.lock")) do
      {:ok, %File.Stat{type: type}} -> assert type == :regular
      {:error, :enoent} -> :ok
    end

    context
  end

  step ~S|a Codex instance's shadow home holds its own ".sqlite-maintenance.lock" file|,
       context do
    context = shadow_setup(context)
    File.mkdir_p!(context.codex_shadow)
    File.write!(Path.join(context.codex_shared, ".sqlite-maintenance.lock"), "shared")
    File.write!(Path.join(context.codex_shadow, ".sqlite-maintenance.lock"), "mine")
    context
  end

  step "the lock is replaced by a link to the shared home's lock", context do
    assert File.read_link!(Path.join(context.codex_shadow, ".sqlite-maintenance.lock")) ==
             Path.join(context.codex_shared, ".sqlite-maintenance.lock")

    context
  end

  step ~S|a Codex account's home folder holds only a ".DS_Store" file left by Finder|,
       context do
    context = shadow_setup(context)
    File.mkdir_p!(context.codex_shadow)
    File.write!(Path.join(context.codex_shadow, ".DS_Store"), "finder")
    context
  end

  step "the account is set up", context do
    Map.put(context, :prepare_result, HalC2.Codex.Home.env(@second))
  end

  step "its home is set up as if the folder were empty", context do
    assert {:ok, [{"CODEX_HOME", home}]} = context.prepare_result
    assert home == context.codex_shadow

    assert File.read_link!(Path.join(context.codex_shadow, "config.toml")) ==
             Path.join(context.codex_shared, "config.toml")

    context
  end

  step "a Codex instance whose own home cannot be prepared from the shared one", context do
    context = shadow_setup(context)
    File.mkdir_p!(context.codex_shadow)
    File.write!(Path.join(context.codex_shadow, "config.toml"), "mine\n")
    Map.put(context, :pending_launch, %{instance: @second, fields: %{}})
  end

  step "the turn fails with {string}", %{args: [message]} = context do
    if context[:cursor_world] || context[:provider] == "acme" do
      # A thread of Cursor's or of "acme" on the AcpFixtures world: its failed run's own
      # reason, the session's last error and its error item saying the same.
      alias HalC2.Test.AcpFixtures, as: Acp
      assert [%{"status" => "failed"}] = Acp.await_runs(context.threads[context.thread], 1)
      state = Acp.stream(context.threads[context.thread])
      assert [%{"lastError" => ^message}] = StreamState.list(state, "provider-session")
      Map.put(context, :failure_message, message)
    else
      state = World.await_runs(context, "Work", ["failed"])
      assert [%{"lastError" => error}] = StreamState.list(state, "provider-session")
      assert error =~ message
      context
    end
  end

  step "Codex is not started against the shared home instead", context do
    homes = for %{"argv" => _, "home" => home} <- World.provider_log(context, "codex"), do: home
    refute context.codex_shared in homes
    context
  end

  # --- switching accounts ------------------------------------------------------------------------

  step "two Codex instances share a Codex home", context do
    context = World.fake_providers(context)

    # The accounts setup, through its own steps' arrangement.
    context =
      Map.merge(context, %{
        codex_shared: HalC2.Test.Mc.tmp_dir(context.mc, "codex-home"),
        codex_shadow: Path.join(HalC2.Test.Mc.tmp_dir(context.mc, "codex-shadows"), "work")
      })

    File.write!(Path.join(context.codex_shared, "config.toml"), "model = \"gpt-6-luna\"\n")
    File.write!(Path.join(context.codex_shared, "auth.json"), ~s({"account":"home"}))
    World.put_os_env("FAKE_SESSIONS", "1")

    World.merge_settings(%{
      "providers" => %{"codex" => %{"homePath" => context.codex_shared}},
      "providerInstances" => %{
        @second => %{
          "driver" => "codex",
          "enabled" => true,
          "config" => %{
            "homePath" => context.codex_shared,
            "shadowHomePath" => context.codex_shadow
          }
        }
      }
    })

    context = World.launch_on(context, @thread, "codex", "hello from home")
    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "the user picks the other account from the thread's model picker", context do
    # The picker offers it: both instances carry the shared home's group.
    {providers, context} = World.provider_list(context)
    groups = Map.new(providers, &{&1["instanceId"], get_in(&1, ["continuation", "groupKey"])})
    assert groups["codex"] != nil and groups["codex"] == groups[@second]

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.model-selection.set",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, @thread),
        "modelSelection" => %{"instanceId" => @second, "model" => "gpt-5.4"}
      })

    context = World.post_message(context, @thread, "hello from work")
    World.await_runs(context, @thread, ["completed", "completed"])
    context
  end

  step "the thread continues on that account without moving its history", context do
    messages = StreamState.list(World.stream(context, @thread), "message")
    user = for m <- messages, m["role"] == "user", do: m["text"]
    assert "hello from home" in user and "hello from work" in user
    assert World.replies(context, @thread) != []
    homes = for %{"argv" => _, "home" => home} <- World.provider_log(context, "codex"), do: home
    assert List.last(homes) == context.codex_shadow
    # Both turns' conversations live in the one shared home.
    rollouts = Path.wildcard(Path.join(context.codex_shared, "sessions/*/*/*/rollout-*.jsonl"))
    assert rollouts != []
    context
  end

  step "a Codex instance with a separate Codex home", context do
    context = World.fake_providers(context)
    other = HalC2.Test.Mc.tmp_dir(context.mc, "codex-elsewhere")

    World.merge_settings(%{
      "providerInstances" => %{
        "codex-else" => %{
          "driver" => "codex",
          "enabled" => true,
          "config" => %{"homePath" => other}
        }
      }
    })

    context = World.launch_on(context, @thread, "codex", "hello")
    World.await_runs(context, @thread, ["completed"])
    Map.put(context, :codex_other_home, other)
  end

  step "the user opens the model picker in an existing Codex thread", context do
    {providers, context} = World.provider_list(context)
    Map.put(context, :providers, providers)
  end

  step "that instance is not offered for the thread", context do
    groups =
      Map.new(context.providers, &{&1["instanceId"], get_in(&1, ["continuation", "groupKey"])})

    # The picker filters an existing thread's accounts by continuation group:
    # a home of its own is another group, so the instance is not among them.
    assert groups["codex-else"] != nil
    assert groups["codex-else"] != groups["codex"]
    context
  end

  # --- driving a running turn (shared by the backlog groups below) ------------------------------

  # A turn Codex holds open, into which the scenario delivers what Codex sends.
  defp start_waiting(context) do
    context =
      context |> World.fake_providers() |> World.launch_on(@thread, "codex", "wait for me")

    World.await_running(context, @thread)
    World.await_provider_log(context, "codex", &(get_in(&1, ["in", "method"]) == "turn/start"))
    context
  end

  defp ctx_params(context) do
    {_, runtime} = World.codex_runtime(context, @thread)
    %{"threadId" => runtime.native_thread_id, "turnId" => runtime.turn.native_turn_id}
  end

  # A request from Codex, delivered as the app-server would send it.
  defp codex_request(context, id, method, params) do
    # An older Codex names its conversation, and no turn.
    params =
      if params["conversationId"], do: params, else: Map.merge(ctx_params(context), params)

    {pid, runtime} = World.codex_runtime(context, @thread)
    send(pid, {:json_rpc, runtime.conn, {:request, id, method, params}})

    Map.put(context, :request, World.await_request(context, @thread))
  end

  defp notify_item(context, event, item) do
    World.codex_notify(
      context,
      @thread,
      "item/#{event}",
      Map.put(ctx_params(context), "item", item)
    )
  end

  defp await_item(context, fun) do
    World.await_value(context, @thread, fn state ->
      Enum.find(StreamState.list(state, "turn-item"), fun)
    end)
  end

  # What Codex was told back for the request a scenario delivered as `id`.
  defp codex_answer(context, id) do
    World.await_provider_log(
      context,
      "codex",
      &(get_in(&1, ["in", "id"]) == id and get_in(&1, ["in", "method"]) == nil)
    )["in"]
  end

  # --- what an approval says ---------------------------------------------------------------------

  step ~r/^Codex asks to (?<action>run a command|change files) and gives (?<given>a reason|no reason|no reason and a file to move|no reason and no files, a root)$/,
       %{args: [action, given]} = context do
    context = start_waiting(context)

    {method, params} =
      case {action, given} do
        {"run a command", "a reason"} ->
          {"item/commandExecution/requestApproval",
           %{"itemId" => "cmd-x", "command" => "touch x", "reason" => "needs it"}}

        {"run a command", "no reason"} ->
          {"item/commandExecution/requestApproval",
           %{"itemId" => "cmd-x", "command" => "touch x"}}

        {"change files", "a reason"} ->
          {"item/fileChange/requestApproval", %{"itemId" => "file-x", "reason" => "needs it"}}

        {"change files", "no reason"} ->
          {"item/fileChange/requestApproval",
           %{
             "itemId" => "file-x",
             "fileChanges" => %{"b.txt" => %{"type" => "add"}, "a.txt" => %{"type" => "update"}}
           }}

        {"change files", "no reason and a file to move"} ->
          {"item/fileChange/requestApproval",
           %{
             "itemId" => "file-x",
             "fileChanges" => %{"old.txt" => %{"type" => "update", "move_path" => "new.txt"}}
           }}

        {"change files", "no reason and no files, a root"} ->
          {"item/fileChange/requestApproval", %{"itemId" => "file-x", "grantRoot" => "/tmp/root"}}
      end

    codex_request(context, "approval-x", method, params)
  end

  defp approval_prompt(context) do
    await_item(context, &(&1["type"] == "approval_request" and &1["prompt"] != nil))["prompt"]
  end

  @approval_shown %{
    "Codex's reason" => "needs it",
    "the command" => "touch x",
    "each file with what would be done to it" => "update a.txt\nadd b.txt",
    "the file's old path and its new path" => "update old.txt -> new.txt",
    "the folder Codex wants to write under" => "/tmp/root"
  }

  step ~r/^the approval shows (?<shown>Codex's reason|the command|each file with what would be done to it|the file's old path and its new path|the folder Codex wants to write under)$/,
       %{args: [shown]} = context do
    assert approval_prompt(context) == Map.fetch!(@approval_shown, shown)
    context
  end

  step "Codex asks without a reason to change 23 files", context do
    context = start_waiting(context)

    changes =
      Map.new(1..23, fn i ->
        {"file-#{String.pad_leading(Integer.to_string(i), 2, "0")}.txt", %{"type" => "add"}}
      end)

    codex_request(context, "approval-x", "item/fileChange/requestApproval", %{
      "itemId" => "file-x",
      "fileChanges" => changes
    })
  end

  step "the approval lists the first 20 files in path order", context do
    prompt = approval_prompt(context)
    lines = String.split(prompt, "\n")

    expected =
      for i <- 1..20, do: "add file-#{String.pad_leading(Integer.to_string(i), 2, "0")}.txt"

    assert Enum.take(lines, 20) == expected
    Map.put(context, :approval_prompt, prompt)
  end

  step "it ends with {string}", %{args: [ending]} = context do
    assert String.ends_with?(context.approval_prompt, ending)
    context
  end

  # --- an older Codex's approvals ------------------------------------------------------------------

  step "a Codex that asks for approvals in its older form", context do
    start_waiting(context)
  end

  @legacy_decisions %{
    "allow once" => "accept",
    "allow for the session" => "acceptForSession",
    "decline" => "decline",
    "cancel" => "cancel"
  }

  step ~r/^Codex asks to (?<action>run a command|apply a patch) and the user answers (?<decision>allow once|allow for the session|decline|cancel)$/,
       %{args: [action, decision]} = context do
    {_, runtime} = World.codex_runtime(context, @thread)

    {method, params} =
      case action do
        "run a command" ->
          {"execCommandApproval",
           %{
             "conversationId" => runtime.native_thread_id,
             "callId" => "legacy-1",
             "command" => ["touch", "x"]
           }}

        "apply a patch" ->
          {"applyPatchApproval",
           %{
             "conversationId" => runtime.native_thread_id,
             "callId" => "legacy-1",
             "fileChanges" => %{"a.txt" => %{"type" => "add"}}
           }}
      end

    context = codex_request(context, "legacy-req", method, params)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "runtime-request.respond",
        "threadId" => World.thread_id(context, @thread),
        "requestId" => context.request["id"],
        "decision" => @legacy_decisions[decision]
      })

    context
  end

  step "Codex is told {string}", %{args: [answer]} = context do
    assert get_in(codex_answer(context, "legacy-req"), ["result", "decision"]) == answer
    context
  end

  # --- introducing HAL-C2, and the diff opt-out ------------------------------------------------------

  step "Codex is told the client is {string} titled {string}",
       %{args: [name, title]} = context do
    init =
      World.await_provider_log(context, "codex", &(get_in(&1, ["in", "method"]) == "initialize"))

    assert get_in(init, ["in", "params", "clientInfo"]) == %{
             "name" => name,
             "title" => title,
             "version" => "0.1.0"
           }

    context
  end

  step "HAL-C2 opts out of Codex's {string} notifications", %{args: [method]} = context do
    init =
      World.await_provider_log(context, "codex", &(get_in(&1, ["in", "method"]) == "initialize"))

    assert method in get_in(init, ["in", "params", "capabilities", "optOutNotificationMethods"])
    context
  end

  step "changed files are still shown from the file changes Codex reports", context do
    context = World.post_message(context, @thread, "edit changed.txt")
    World.await_runs(context, @thread, ["completed", "completed"])
    assert await_item(context, &(&1["type"] == "file_change"))
    context
  end

  # --- tool calls, web search, and how tools are shown ------------------------------------------------

  step "Codex calls the tool {string} on the MCP server {string}",
       %{args: [tool, server]} = context do
    context = start_waiting(context)

    item = %{
      "type" => "mcpToolCall",
      "id" => "mcp-1",
      "server" => server,
      "tool" => tool,
      "arguments" => %{"q" => "hal"},
      "status" => "completed",
      "result" => %{"structuredContent" => %{"hits" => 1}}
    }

    notify_item(context, "started", item)
    notify_item(context, "completed", item)
    context
  end

  step "the tool call is shown as {string} with its arguments", %{args: [name]} = context do
    item = await_item(context, &(&1["type"] == "dynamic_tool" and &1["status"] == "completed"))
    assert item["toolName"] == name
    assert item["input"] == %{"q" => "hal"}
    Map.put(context, :tool_item, item)
  end

  step "its result is shown when the call finishes", context do
    assert context.tool_item["output"] == %{"hits" => 1}
    context
  end

  step "a tool Codex called on an MCP server fails", context do
    context = start_waiting(context)

    item = %{
      "type" => "mcpToolCall",
      "id" => "mcp-1",
      "server" => "docs",
      "tool" => "search",
      "arguments" => %{},
      "status" => "failed",
      "error" => %{"message" => "the server said no"}
    }

    notify_item(context, "started", item)
    notify_item(context, "completed", item)
    context
  end

  step "the tool call is shown as failed with the error the server gave", context do
    item = await_item(context, &(&1["type"] == "dynamic_tool" and &1["status"] == "failed"))
    assert item["output"] == %{"error" => "the server said no"}
    context
  end

  step ~r/^Codex (?<action>searches the web|opens a page|looks for text in a page)$/,
       %{args: [action]} = context do
    context = start_waiting(context)

    web_action =
      case action do
        "searches the web" ->
          %{"type" => "search", "queries" => ["hal c2", "codex"]}

        "opens a page" ->
          %{"type" => "openPage", "url" => "https://example.com/docs"}

        "looks for text in a page" ->
          %{"type" => "findInPage", "pattern" => "install", "url" => "https://example.com/docs"}
      end

    notify_item(context, "completed", %{
      "type" => "webSearch",
      "id" => "web-1",
      "action" => web_action
    })

    context
  end

  @web_shown %{
    "the queries it searched for" => ["hal c2", "codex"],
    "the address of the page" => ["https://example.com/docs"],
    "the text and the page's address" => ["install", "https://example.com/docs"]
  }

  step ~r/^the web search entry shows (?<shown>.+)$/, %{args: [shown]} = context do
    item = await_item(context, &(&1["type"] == "web_search" and &1["status"] == "completed"))
    assert item["patterns"] == Map.fetch!(@web_shown, shown)
    context
  end

  # A browser or computer tool call, as Codex reports it in the result's surface.
  defp surface_call(context, id, surface) do
    context =
      if context[:waiting], do: context, else: start_waiting(Map.put(context, :waiting, true))

    item = %{
      "type" => "mcpToolCall",
      "id" => id,
      "server" => "codex",
      "tool" => "use",
      "arguments" => %{},
      "status" => "completed",
      "result" => %{"_meta" => %{"codex/toolSurface" => surface}}
    }

    notify_item(context, "started", item)
    notify_item(context, "completed", item)
    context
  end

  defp work_items(context) do
    World.await_value(context, @thread, fn state ->
      items =
        Enum.filter(
          StreamState.list(state, "turn-item"),
          &(&1["type"] == "dynamic_tool" and &1["status"] == "completed" and &1["toolSurface"])
        )

      if items == [], do: nil, else: items
    end)
  end

  step "Codex uses its browser tool on {string}", %{args: [url]} = context do
    surface_call(context, "browser-1", %{
      "kind" => "browserUse",
      "screenshot" => %{"pageUrl" => url, "faviconUrl" => "https://example.com/favicon.ico"}
    })
  end

  step "Codex uses its browser tool on a page whose address is {string}",
       %{args: [url]} = context do
    surface_call(context, "browser-1", %{
      "kind" => "browserUse",
      "screenshot" => %{"pageUrl" => url, "faviconUrl" => "https://example.com/favicon.ico"}
    })
  end

  step "the work log entry is marked as browser work", context do
    assert [%{"toolSurface" => "browser"} = item] = work_items(context)
    Map.put(context, :work_item, item)
  end

  step "it shows the page's address and favicon", context do
    assert %{
             "_tag" => "website",
             "pageUrl" => "https://example.com/docs",
             "faviconUrl" => favicon
           } =
             context.work_item["toolIcon"]

    assert favicon == "https://example.com/favicon.ico"
    context
  end

  step "the work log entry shows no page address or favicon", context do
    assert [item] = work_items(context)
    assert item["toolSurface"] == "browser"
    refute Map.has_key?(item, "toolIcon")
    context
  end

  step ~r/^Codex uses its browser tool through (?<reported>Google Chrome|Chromium|Microsoft Edge|Firefox Developer|Safari|the in-app browser|nothing)$/,
       %{args: [reported]} = context do
    surface =
      case reported do
        "the in-app browser" -> %{"kind" => "browserUse", "browserFamily" => "iab"}
        "nothing" -> %{"kind" => "browserUse"}
        family -> %{"kind" => "browserUse", "browserFamily" => family}
      end

    surface_call(context, "browser-1", surface)
  end

  step "the work log entry names the browser {string}", %{args: [name]} = context do
    assert [item] = work_items(context)
    assert item["toolSource"]["name"] == name
    context
  end

  step "Codex uses its computer tool on the application {string}",
       %{args: [app]} = context do
    surface_call(context, "computer-1", %{
      "kind" => "computerUse",
      "app" => %{"kind" => "displayName", "displayName" => app}
    })
  end

  step "the work log entry is marked as computer work", context do
    assert [%{"toolSurface" => "computer"} = item] = work_items(context)
    Map.put(context, :work_item, item)
  end

  step "it names {string} and shows its application icon", %{args: [app]} = context do
    assert context.work_item["toolSource"]["name"] == app

    assert context.work_item["toolIcon"] ==
             %{"_tag" => "native-app", "app" => %{"_tag" => "display-name", "displayName" => app}}

    context
  end

  step "Codex makes two computer tool calls on the same application", context do
    surface = %{
      "kind" => "computerUse",
      "app" => %{"kind" => "displayName", "displayName" => "Finder"}
    }

    context = surface_call(context, "computer-1", surface)

    item = %{
      "type" => "mcpToolCall",
      "id" => "computer-2",
      "server" => "codex",
      "tool" => "use",
      "arguments" => %{},
      "status" => "completed",
      "result" => %{"_meta" => %{"codex/toolSurface" => surface}}
    }

    notify_item(context, "started", item)
    notify_item(context, "completed", item)
    context
  end

  step "both work log entries are grouped under that application", context do
    items =
      World.await_value(context, @thread, fn state ->
        items =
          Enum.filter(
            StreamState.list(state, "turn-item"),
            &(&1["type"] == "dynamic_tool" and &1["status"] == "completed" and &1["toolSurface"])
          )

        if length(items) == 2, do: items
      end)

    assert [%{"toolSource" => %{"name" => "Finder"}} = first, second] = items
    assert first["toolSource"]["key"] == second["toolSource"]["key"]

    context
  end

  step "Codex uses its computer tool and reports no application", context do
    surface_call(context, "computer-1", %{"kind" => "computerUse"})
  end

  step "the work log entry names {string}", %{args: [name]} = context do
    assert [%{"toolSource" => %{"name" => ^name}} = item] = work_items(context)
    Map.put(context, :work_item, item)
  end

  step "shows no application icon", context do
    refute Map.has_key?(context.work_item, "toolIcon")
    context
  end

  # --- leaving auto, reasoning, service tier -----------------------------------------------------------

  step "a Codex thread that ran a turn in auto mode", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "codex", "approve", %{"runtimeMode" => "auto"})

    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "the user changes the thread to approval required and sends a message", context do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.runtime-mode.set",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, @thread),
        "runtimeMode" => "approval-required"
      })

    World.post_message(context, @thread, "approve")
  end

  step "Codex is told the user reviews approvals", context do
    turn =
      World.await_provider_log(context, "codex", fn entry ->
        get_in(entry, ["in", "method"]) == "turn/start" and
          get_in(entry, ["in", "params", "approvalsReviewer"]) == "user" and
          Enum.count(
            World.provider_log(context, "codex"),
            &(get_in(&1, ["in", "method"]) == "turn/start")
          ) > 1
      end)

    assert get_in(turn, ["in", "params", "approvalsReviewer"]) == "user"
    context
  end

  step "Codex asks the user instead of its automatic reviewer", context do
    assert World.await_request(context, @thread)["kind"] == "command"
    context
  end

  step "the summaries and any raw reasoning Codex sends are shown as the turn's thinking",
       context do
    context = start_waiting(context)
    params = Map.put(ctx_params(context), "itemId", "think-1")

    World.codex_notify(
      context,
      @thread,
      "item/reasoning/summaryTextDelta",
      Map.put(params, "delta", "In short. ")
    )

    World.codex_notify(
      context,
      @thread,
      "item/reasoning/textDelta",
      Map.put(params, "delta", "Raw detail.")
    )

    {_, runtime} = World.codex_runtime(context, @thread)

    World.codex_notify(context, @thread, "turn/completed", %{
      "turn" => %{"id" => runtime.turn.native_turn_id, "status" => "completed"}
    })

    item =
      await_item(context, &(&1["type"] == "reasoning" and &1["text"] == "In short. Raw detail."))

    assert item["text"] == "In short. Raw detail."
    context
  end

  step ~r/^a Codex thread whose model selection has (?<selection>.+)$/,
       %{args: [selection]} = context do
    options =
      case selection do
        ~s(the service tier "fast") -> [%{"id" => "serviceTier", "value" => "fast"}]
        "fast mode on and no service tier" -> [%{"id" => "fastMode", "value" => true}]
        "fast mode off and no service tier" -> [%{"id" => "fastMode", "value" => false}]
      end

    context = World.fake_providers(context)

    Map.put(context, :pending_launch, %{
      instance: "codex",
      fields: %{
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4", "options" => options}
      }
    })
  end

  step ~r/^the turn is sent to Codex (?<tier>.+)$/, %{args: [tier]} = context do
    turn =
      World.await_provider_log(context, "codex", &(get_in(&1, ["in", "method"]) == "turn/start"))

    params = get_in(turn, ["in", "params"])

    case tier do
      ~s(on the "fast" service tier) -> assert params["serviceTier"] == "fast"
      "without naming a service tier" -> refute Map.has_key?(params, "serviceTier")
    end

    context
  end

  # --- what the turn runs on ------------------------------------------------------------------------------

  step ~s(a Codex thread whose turn ran at reasoning "low" on the "fast" service tier), context do
    Map.put(context, :pending_launch, %{
      instance: "codex",
      fields: %{
        "modelSelection" => %{
          "instanceId" => "codex",
          "model" => "gpt-6-luna",
          "options" => [
            %{"id" => "reasoningEffort", "value" => "low"},
            %{"id" => "serviceTier", "value" => "fast"}
          ]
        }
      }
    })
  end

  step "the user takes the reasoning level and service tier off the thread and sends again",
       context do
    title = World.current_thread(context)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.model-selection.set",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, title),
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-6-luna"}
      })

    context = World.post_message(context, title, "again")
    World.await_idle(context, title)
    context
  end

  step "the next turn is sent to Codex at {string} with no service tier",
       %{args: [effort]} = context do
    [first, second] =
      context
      |> World.provider_log("codex")
      |> Enum.filter(&(get_in(&1, ["in", "method"]) == "turn/start"))
      |> Enum.map(&get_in(&1, ["in", "params"]))

    assert first["effort"] == "low" and first["serviceTier"] == "fast"
    assert second["effort"] == effort
    # Named as null: Codex would otherwise keep the tier the first turn set.
    assert Map.has_key?(second, "serviceTier") and second["serviceTier"] == nil
    context
  end

  step "Codex reroutes the turn to {string}", %{args: [model]} = context do
    {_, runtime} = World.codex_runtime(context, @thread)

    World.codex_notify(context, @thread, "model/rerouted", %{
      "threadId" => runtime.native_thread_id,
      "turnId" => runtime.turn.native_turn_id,
      "fromModel" => runtime.turn.model,
      "toModel" => model,
      "reason" => "highRiskCyberActivity"
    })
  end

  step "the run records {string} as the model it ran on", %{args: [model]} = context do
    World.await_run(context, @thread, &(&1["appliedModel"] == model))
    context
  end

  step "the thread shows the notice {string}", %{args: [text]} = context do
    item = await_item(context, &(&1["type"] == "system_notice" and &1["title"] == text))
    assert item["status"] == "completed"
    context
  end

  # --- retries and failures --------------------------------------------------------------------------------

  defp codex_error(context, error, will_retry) do
    World.codex_notify(
      context,
      @thread,
      "error",
      Map.merge(ctx_params(context), %{"willRetry" => will_retry, "error" => error})
    )
  end

  step "Codex reports {string} and says it will retry", %{args: [message]} = context do
    codex_error(context, %{"message" => message}, true)
    context
  end

  step "the turn shows a retry on attempt 2 of 5", context do
    item = await_item(context, &(&1["type"] == "error" and get_in(&1, ["retry", "attempt"]) == 2))
    assert item["retry"] == %{"attempt" => 2, "maxAttempts" => 5, "retryDelayMs" => nil}
    context
  end

  step "the turn keeps running", context do
    assert %{"status" => "running"} = World.latest_run(context, @thread)
    context
  end

  step "Codex reports twice that it will retry without saying which attempt it is on", context do
    codex_error(context, %{"message" => "Reconnecting..."}, true)
    await_item(context, &(&1["type"] == "error" and get_in(&1, ["retry", "attempt"]) == 1))
    codex_error(context, %{"message" => "Reconnecting..."}, true)
    context
  end

  step "Codex reported {string}", %{args: [message]} = context do
    context = start_waiting(context)
    codex_error(context, %{"message" => message}, true)
    await_item(context, &(&1["type"] == "error" and get_in(&1, ["retry", "attempt"]) == 5))
    context
  end

  # Twice, so the count is seen to climb past the earlier limit.
  step "Codex keeps reporting {string}", %{args: [message]} = context do
    codex_error(context, %{"message" => message}, true)
    await_item(context, &(&1["type"] == "error" and get_in(&1, ["retry", "attempt"]) == 6))
    codex_error(context, %{"message" => message}, true)
    context
  end

  step "the thread's retry count keeps climbing with no limit shown", context do
    item = await_item(context, &(&1["type"] == "error" and get_in(&1, ["retry", "attempt"]) == 7))
    assert item["retry"]["maxAttempts"] == nil
    context
  end

  step "the turn shows a retry on attempt 2 with no known maximum", context do
    item = await_item(context, &(&1["type"] == "error" and get_in(&1, ["retry", "attempt"]) == 2))
    assert item["retry"]["maxAttempts"] == nil
    context
  end

  step "a Codex turn fails with a short message and additional details", context do
    context = start_waiting(context)
    {_, runtime} = World.codex_runtime(context, @thread)

    codex_error(
      context,
      %{"message" => "short", "additionalDetails" => "the fuller explanation"},
      false
    )

    World.codex_notify(context, @thread, "turn/completed", %{
      "turn" => %{"id" => runtime.turn.native_turn_id, "status" => "failed"}
    })

    context
  end

  step "the turn's failure shows the additional details", context do
    state = World.await_runs(context, @thread, ["failed"])

    assert [%{"lastError" => "the fuller explanation"}] =
             StreamState.list(state, "provider-session")

    context
  end

  # --- question blanks, elicitation declines, resume shape --------------------------------------------------

  step "Codex asks a question with no heading, no text and unlabelled choices", context do
    context = start_waiting(context)

    codex_request(context, "input-x", "item/tool/requestUserInput", %{
      "itemId" => "ask-x",
      "questions" => [
        %{
          "id" => "q1",
          "header" => "",
          "question" => "",
          "options" => [%{"label" => ""}, %{"label" => ""}]
        }
      ]
    })
  end

  step "the question is shown under {string} asking {string}",
       %{args: [header, question]} = context do
    item = await_item(context, &(&1["type"] == "user_input_request" and &1["questions"]))
    assert [%{"header" => ^header, "question" => ^question} = shown] = item["questions"]
    Map.put(context, :shown_question, shown)
  end

  step "its choices are labelled {string}, {string} and so on",
       %{args: [first, second]} = context do
    assert Enum.map(context.shown_question["options"], & &1["label"]) == [first, second]
    context
  end

  step "a tool's server asks the user for something HAL-C2 has no way to present", context do
    context = start_waiting(context)
    {pid, runtime} = World.codex_runtime(context, @thread)

    params = %{
      "mode" => "url",
      "serverName" => "codex_apps",
      "message" => "Connect the app",
      "url" => "https://example.com/connect"
    }

    send(
      pid,
      {:json_rpc, runtime.conn,
       {:request, "elicit-x", "mcpServer/elicitation/request",
        Map.merge(ctx_params(context), params)}}
    )

    Map.put(context, :elicitation_id, "elicit-x")
  end

  step "the request is declined without asking the user", context do
    assert get_in(codex_answer(context, context.elicitation_id), ["result", "action"]) ==
             "decline"

    assert StreamState.list(World.stream(context, @thread), "runtime-request") == []
    context
  end

  step "no Codex turn is running in the thread", context do
    context = context |> World.fake_providers() |> World.launch_on(@thread, "codex", "hello")
    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "a tool's server asks the user for access", context do
    {pid, runtime} = World.codex_runtime(context, @thread)

    params = %{
      "threadId" => runtime.native_thread_id,
      "serverName" => "codex_apps",
      "mode" => "form",
      "message" => "Allow ChatGPT to use Linear?",
      "_meta" => %{"persist" => ["session", "always"]},
      "requestedSchema" => %{"type" => "object", "properties" => %{}}
    }

    send(
      pid,
      {:json_rpc, runtime.conn, {:request, "elicit-y", "mcpServer/elicitation/request", params}}
    )

    Map.put(context, :elicitation_id, "elicit-y")
  end

  step "a Codex thread with a long conversation", context do
    context
    |> World.fake_providers()
    |> World.run_turns(@thread, "codex", ["hello", "hello again", "one more"])
  end

  step "the MC resumes it to run a new message", context do
    {_, runtime} = World.codex_runtime(context, @thread)
    os_pid = HalC2.Subprocess.os_pid(:sys.get_state(runtime.conn).sub)
    {_, 0} = System.cmd("kill", ["-9", Integer.to_string(os_pid)])
    context = World.post_message(context, @thread, "where are we")
    World.await_runs(context, @thread, ["completed", "completed", "completed", "completed"])
    context
  end

  step "Codex is asked to resume without sending back its earlier turns", context do
    resume =
      World.await_provider_log(
        context,
        "codex",
        &(get_in(&1, ["in", "method"]) == "thread/resume")
      )

    assert get_in(resume, ["in", "params", "excludeTurns"]) == true
    context
  end

  # --- subagents -------------------------------------------------------------------------------------

  # `delegate_task` with the metadata Codex 0.180 puts in a call: `thread` is the calling
  # thread and `parent` the one that spawned it, which only a subagent's call names.
  defp codex_delegates(context, thread, parent) do
    metadata =
      if parent,
        do: %{
          "parent_thread_id" => parent,
          "subagent_kind" => "thread_spawn",
          "thread_source" => "subagent"
        },
        else: %{"thread_source" => "user"}

    params = %{
      "name" => "delegate_task",
      "arguments" => %{"task" => "wait for it"},
      "_meta" => %{
        "threadId" => thread,
        "sessionId" => parent || thread,
        "x-codex-turn-metadata" => Map.put(metadata, "thread_id", thread)
      }
    }

    case World.mcp(context, @thread, "tools/call", params) do
      {200, %{"result" => %{"isError" => true, "structuredContent" => failure}}} ->
        {:error, failure["code"], failure["message"]}

      {200, %{"result" => %{"structuredContent" => result}}} ->
        {:ok, result}
    end
  end

  defp workers(context) do
    for task <- StreamState.list(World.stream(context, @thread), "subagent"),
        task["origin"] != "provider_native",
        do: task
  end

  defp spawn_subagent(context, call_id, child, states) do
    notify_item(context, "started", %{
      "type" => "collabAgentToolCall",
      "id" => call_id,
      "tool" => "spawnAgent",
      "prompt" => "List the modules in lib",
      "senderThreadId" => ctx_params(context)["threadId"],
      "receiverThreadIds" => [child],
      "status" => "inProgress",
      "agentsStates" => states
    })

    context
  end

  defp subagent_entity(context) do
    World.await_value(context, @thread, fn state ->
      case StreamState.list(state, "subagent") do
        [subagent] -> subagent
        _ -> nil
      end
    end)
  end

  defp await_subagent_status(context, status, title \\ @thread) do
    World.await_value(context, title, fn state ->
      Enum.find(StreamState.list(state, "subagent"), &(&1["status"] == status))
    end)
  end

  @reported %{
    "waiting to start" => "pendingInit",
    "running" => "running",
    "interrupted" => "interrupted",
    "completed" => "completed",
    "errored" => "errored",
    "shut down" => "shutdown",
    "not found" => "notFound"
  }

  step ~r/^Codex reports a subagent as (?<reported>waiting to start|running|interrupted|completed|errored|shut down|not found)$/,
       %{args: [reported]} = context do
    context = start_waiting(context)

    spawn_subagent(context, "collab-1", "native-child-1", %{
      "native-child-1" => %{"status" => @reported[reported]}
    })
  end

  step ~r/^the subagent is shown as (?<shown>pending|running|interrupted|completed|failed|cancelled)$/,
       %{args: [shown]} = context do
    # The same words on a FakeAcp thread of another provider (Grok) name
    # that thread, not Codex's.
    title =
      if Map.has_key?(context, :fakes),
        do: context[:current_thread] || context[:thread],
        else: @thread

    assert await_subagent_status(context, shown, title)
    context
  end

  step "Codex starts a subagent with a task", context do
    context = start_waiting(context)
    context = spawn_subagent(context, "collab-1", "native-child-1", %{})

    World.codex_notify(context, @thread, "item/completed", %{
      "threadId" => "native-child-1",
      "turnId" => "native-child-turn-1",
      "item" => %{
        "type" => "agentMessage",
        "id" => "child-msg",
        "text" => "lib has three modules"
      }
    })

    notify_item(context, "completed", %{
      "type" => "collabAgentToolCall",
      "id" => "collab-1",
      "tool" => "spawnAgent",
      "prompt" => "List the modules in lib",
      "receiverThreadIds" => ["native-child-1"],
      "status" => "completed",
      "agentsStates" => %{"native-child-1" => %{"status" => "completed"}}
    })

    context
  end

  step "the subagent's thread starts with that task as its first message", context do
    subagent = await_subagent_status(context, "completed")
    child = HalC2.Streams.Server.state(HalC2.Streams.ensure(subagent["childThreadId"]))

    assert [{"user", "List the modules in lib"} | _] =
             child
             |> StreamState.list("message")
             |> Enum.sort_by(& &1["createdAt"])
             |> Enum.map(&{&1["role"], &1["text"]})

    Map.put(context, :subagent, subagent)
  end

  step "the subagent's final answer is shown as its result on the parent's turn", context do
    assert context.subagent["result"] == "lib has three modules"
    context
  end

  step "a Codex subagent sends commentary and then a final answer", context do
    context = start_waiting(context)
    context = spawn_subagent(context, "collab-1", "native-child-1", %{})

    for {id, phase, text} <- [
          {"child-note", "commentary", "working on it"},
          {"child-final", "final_answer", "done: three modules"}
        ] do
      World.codex_notify(context, @thread, "item/completed", %{
        "threadId" => "native-child-1",
        "turnId" => "native-child-turn-1",
        "item" => %{"type" => "agentMessage", "id" => id, "phase" => phase, "text" => text}
      })
    end

    notify_item(context, "completed", %{
      "type" => "collabAgentToolCall",
      "id" => "collab-1",
      "tool" => "spawnAgent",
      "receiverThreadIds" => ["native-child-1"],
      "status" => "completed",
      "agentsStates" => %{"native-child-1" => %{"status" => "completed"}}
    })

    context
  end

  step "the subagent's result is the final answer", context do
    assert await_subagent_status(context, "completed")["result"] == "done: three modules"
    context
  end

  # A subagent that ran its task to the end, on a turn still running.
  defp finished_subagent(context) do
    context = start_waiting(context)
    context = spawn_subagent(context, "collab-1", "native-child-1", %{})

    World.codex_notify(context, @thread, "item/completed", %{
      "threadId" => "native-child-1",
      "turnId" => "native-child-turn-1",
      "item" => %{"type" => "agentMessage", "id" => "child-msg", "text" => "first answer"}
    })

    notify_item(context, "completed", %{
      "type" => "collabAgentToolCall",
      "id" => "collab-1",
      "tool" => "spawnAgent",
      "receiverThreadIds" => ["native-child-1"],
      "status" => "completed",
      "agentsStates" => %{"native-child-1" => %{"status" => "completed"}}
    })

    await_subagent_status(context, "completed")
    context
  end

  step "a Codex subagent that finished its first task", context do
    finished_subagent(context)
  end

  step "Codex sends the subagent another message", context do
    World.codex_notify(context, @thread, "item/completed", %{
      "threadId" => "native-child-1",
      "turnId" => "native-child-turn-2",
      "item" => %{
        "type" => "userMessage",
        "id" => "child-user-2",
        "content" => [%{"type" => "text", "text" => "also check the tests"}]
      }
    })

    context
  end

  step "the message appears in the subagent's thread as coming from the parent", context do
    subagent = subagent_entity(context)
    child_id = subagent["childThreadId"]

    World.await_stream(child_id, fn child ->
      Enum.find(
        StreamState.list(child, "message"),
        &(&1["role"] == "user" and &1["text"] == "also check the tests")
      )
    end)

    context
  end

  step "the subagent is shown as running again", context do
    assert await_subagent_status(context, "running")
    context
  end

  step "a Codex subagent that completed", context do
    finished_subagent(context)
  end

  step "Codex reports an older state for that subagent", context do
    notify_item(context, "started", %{
      "type" => "collabAgentToolCall",
      "id" => "collab-2",
      "tool" => "waitAgent",
      "receiverThreadIds" => ["native-child-1"],
      "status" => "inProgress",
      "agentsStates" => %{"native-child-1" => %{"status" => "running"}}
    })

    context
  end

  step "the subagent stays completed", context do
    # The runtime has taken the report (its next message is in), and the settled
    # subagent did not reopen.
    {pid, _} = World.codex_runtime(context, @thread)
    :sys.get_state(pid)
    assert subagent_entity(context)["status"] == "completed"
    context
  end

  step "a Codex turn with two subagents at work", context do
    context = start_waiting(context) |> Map.put(:thread, @thread)

    for {call, child} <- [{"collab-1", "native-child-1"}, {"collab-2", "native-child-2"}] do
      spawn_subagent(context, call, child, %{})

      World.codex_notify(context, @thread, "item/agentMessage/delta", %{
        "threadId" => child,
        "turnId" => "#{child}-turn-1",
        "itemId" => "#{child}-msg",
        "delta" => "working"
      })
    end

    {pid, _} = World.codex_runtime(context, @thread)
    :sys.get_state(pid)
    context
  end

  step "both subagents' turns are stopped", context do
    for child <- ["native-child-1", "native-child-2"] do
      World.await_provider_log(context, "codex", fn entry ->
        get_in(entry, ["in", "method"]) == "turn/interrupt" and
          get_in(entry, ["in", "params", "threadId"]) == child
      end)
    end

    context
  end

  step "both subagents are shown as interrupted", context do
    World.await_value(context, @thread, fn state ->
      subagents = StreamState.list(state, "subagent")
      length(subagents) == 2 and Enum.all?(subagents, &(&1["status"] == "interrupted"))
    end)

    context
  end

  step "one of the subagents calls delegate_task", context do
    root = ctx_params(context)["threadId"]
    Map.put(context, :delegated, codex_delegates(context, "native-child-1", root))
  end

  step "Codex calls delegate_task itself", context do
    root = ctx_params(context)["threadId"]
    Map.put(context, :delegated, codex_delegates(context, root, nil))
  end

  step "the call is refused because a native subagent can't own HAL-C2 workers", context do
    assert {:error, "capability_denied", message} = context.delegated
    assert message =~ "A native subagent can't own HAL-C2 workers"
    context
  end

  step "no worker was started for the thread", context do
    assert workers(context) == []
    context
  end

  step "a worker was started for the thread", context do
    assert {:ok, %{"taskId" => task}} = context.delegated
    assert [%{"id" => ^task}] = workers(context)
    context
  end

  step "a Codex turn that was stopped", context do
    context = start_waiting(context) |> Map.put(:thread, @thread)
    context = spawn_subagent(context, "collab-1", "native-child-1", %{})

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, @thread),
        "runId" => World.latest_run(context, @thread)["id"]
      })

    World.await_runs(context, @thread, ["interrupted"])
    context
  end

  step "one of its subagents starts another turn", context do
    World.codex_notify(context, @thread, "turn/started", %{
      "threadId" => "native-child-1",
      "turn" => %{"id" => "native-child-turn-9", "status" => "inProgress"}
    })

    context
  end

  step "that subagent's turn is interrupted at once", context do
    World.await_provider_log(context, "codex", fn entry ->
      get_in(entry, ["in", "method"]) == "turn/interrupt" and
        get_in(entry, ["in", "params", "turnId"]) == "native-child-turn-9"
    end)

    assert await_subagent_status(context, "interrupted")
    context
  end

  step "Codex announces a thread with the source {string}", %{args: [source]} = context do
    context = start_waiting(context)

    World.codex_notify(context, @thread, "thread/started", %{
      "thread" => %{"id" => "ordinary", "source" => source}
    })

    context
  end

  step "the active turn continues without a runtime failure", context do
    {pid, _} = World.codex_runtime(context, @thread)
    assert :sys.get_state(pid).turn != nil
    context
  end

  step "Codex consolidates its memories in the background during a turn", context do
    context = start_waiting(context)

    World.codex_notify(context, @thread, "thread/started", %{
      "thread" => %{"id" => "memory-1", "threadSource" => "memory_consolidation"}
    })

    World.codex_notify(context, @thread, "item/started", %{
      "threadId" => "memory-1",
      "turnId" => "memory-turn-1",
      "item" => %{"type" => "agentMessage", "id" => "memory-msg", "text" => ""}
    })

    World.codex_notify(context, @thread, "item/completed", %{
      "threadId" => "memory-1",
      "turnId" => "memory-turn-1",
      "item" => %{"type" => "agentMessage", "id" => "memory-msg", "text" => "consolidated"}
    })

    {pid, _} = World.codex_runtime(context, @thread)
    :sys.get_state(pid)
    context
  end

  step "the thread shows no subagent for it", context do
    assert StreamState.list(World.stream(context, @thread), "subagent") == []
    context
  end

  step "its activity does not appear in the thread's work log", context do
    refute "consolidated" in World.replies(context, @thread)

    refute Enum.any?(
             StreamState.list(World.stream(context, @thread), "turn-item"),
             &(&1["text"] == "consolidated")
           )

    context
  end

  # --- stopping turns -----------------------------------------------------------------------------------

  step "the user stopped a running Codex turn", context do
    context = World.fake_providers(context)
    World.put_os_env("FAKE_CODEX_IGNORE_INTERRUPT", "1")
    context = start_waiting(context) |> Map.put(:thread, @thread)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, @thread),
        "runId" => World.latest_run(context, @thread)["id"]
      })

    World.await_provider_log(
      context,
      "codex",
      &(get_in(&1, ["in", "method"]) == "turn/interrupt")
    )

    context
  end

  step "Codex reports the turn completed before it acknowledges the stop", context do
    {_, runtime} = World.codex_runtime(context, @thread)

    World.codex_notify(context, @thread, "turn/completed", %{
      "turn" => %{"id" => runtime.turn.native_turn_id, "status" => "completed"}
    })

    context
  end

  step "the turn ends as interrupted", context do
    World.await_runs(context, @thread, ["interrupted"])
    context
  end

  # A turn Codex holds before starting: the fake waits for the gate file. The
  # sending dispatch blocks until Codex starts the turn, so it runs in a task,
  # as a second client would; the stop comes from this one meanwhile.
  defp queued_turn(context) do
    context = World.fake_providers(context)
    gate_dir = HalC2.Test.Mc.tmp_dir(context.mc, "gate")
    World.put_os_env("FAKE_CODEX_GATE", gate_dir)
    World.put_os_env("FAKE_CODEX_HOLD_TURN_START", "1")
    id = "th-queued-#{System.unique_integer([:positive])}"

    context =
      context
      |> put_in([:threads, @thread], id)
      |> Map.merge(%{gate_dir: gate_dir, thread: @thread, current_thread: @thread})

    task =
      Task.async(fn ->
        World.launch_on(context, @thread, "codex", "wait for me", %{"threadId" => id})
      end)

    # The turn was sent: Codex has it and has not started it.

    World.await_provider_log(
      context,
      "codex",
      &(get_in(&1, ["in", "method"]) == "turn/start")
    )

    Map.put(context, :send_task, task)
  end

  step "a Codex turn was sent and Codex has not started it yet", context do
    context = queued_turn(context)
    thread_id = World.thread_id(context, @thread)
    gate = Path.join(context.gate_dir, "turn-start")

    # Codex starting the turn, as soon as the stop is queued behind its start.
    Task.start(fn ->
      thread_id |> wait_runtime() |> wait_queued()
      File.write!(gate, "")
    end)

    context
  end

  defp wait_runtime(thread_id) do
    case Registry.lookup(HalC2.Codex.Registry, thread_id) do
      [{pid, _}] ->
        pid

      [] ->
        Process.sleep(10)
        wait_runtime(thread_id)
    end
  end

  defp wait_queued(pid) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, 0} ->
        Process.sleep(10)
        wait_queued(pid)

      _ ->
        :ok
    end
  end

  step "the stop is delivered as soon as Codex starts the turn", context do
    World.await_provider_log(
      context,
      "codex",
      &(get_in(&1, ["in", "method"]) == "turn/interrupt")
    )

    World.await_runs(context, @thread, ["interrupted"])
    context
  end

  step "a Codex turn was sent and Codex does not start it", context do
    context = queued_turn(context)
    World.put_app_env(:codex_interrupt_timeout_ms, 300)
    context
  end

  step "the user stops the turn and 10 seconds pass", context do
    reply =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, @thread),
        "runId" => World.latest_run(context, @thread)["id"]
      })

    # Let the turn start at last, so the scenario leaves nothing wedged behind it.
    File.write!(Path.join(context.gate_dir, "turn-start"), "")
    Map.put(context, :reply, reply)
  end

  step "the stop fails with {string}", %{args: [message]} = context do
    assert {:error, ^message} = context.reply
    context
  end

  # Upstream #36331. The stop's own deadline in the runtime is over before the MC's for an
  # unanswered stop, as by default (10 s and 15 s).
  step "Codex acknowledges Stop but never reports that the turn ended", context do
    context = World.fake_providers(context)
    World.put_os_env("FAKE_CODEX_IGNORE_INTERRUPT", "1")
    World.put_app_env(:codex_interrupt_deadline_ms, 100)
    World.put_app_env(:stop_unanswered_ms, 1_000)
    Mc.ensure(HalC2.Orchestration.TurnWatch)
    context = start_waiting(context)
    run = World.latest_run(context, @thread)["id"]

    context =
      World.command(context, %{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, @thread),
        "runId" => run
      })

    assert {:ok, _} = context.reply
    Map.put(context, :stopped, run)
  end

  step "the stop deadline expires", context do
    World.await_state(context, @thread, &stop_item(&1, context.stopped)["unresponsiveAt"])

    World.await_provider_log(
      context,
      "codex",
      &(get_in(&1, ["in", "method"]) == "turn/interrupt")
    )

    context
  end

  # The clients offer Force stop for a stop marked unanswered; it ends the turn.
  step "the thread offers Force stop without reporting the turn as stopped", context do
    state = World.state(context, @thread)
    assert %{"status" => "running", "completedAt" => nil} = state.entities["run"][context.stopped]
    assert stop_item(state, context.stopped)["unresponsiveAt"]
    assert stop_item(state, context.stopped, "interrupt-result") == nil

    context =
      World.command(context, %{
        "type" => "run.force-stop",
        "threadId" => World.thread_id(context, @thread),
        "runId" => context.stopped
      })

    assert {:ok, _} = context.reply
    World.await_runs(context, @thread, ["interrupted"])
    context
  end

  defp stop_item(state, run, signal \\ "interrupt-request"),
    do: StreamState.get(state, "turn-item")["turn-item:run:#{run}:signal:#{signal}"]

  # --- persistent tools, repeated answers -----------------------------------------------------------------

  step "Codex started a tool call marked persistent and another that is not", context do
    context = start_waiting(context)

    for {id, persistent} <- [{"tool-stays", true}, {"tool-goes", false}] do
      notify_item(context, "started", %{
        "type" => "dynamicToolCall",
        "id" => id,
        "tool" => "watch",
        "arguments" => %{"persistent" => persistent},
        "status" => "inProgress"
      })
    end

    await_item(context, &(&1["type"] == "dynamic_tool"))
    context
  end

  step "the turn completes with both still open", context do
    {_, runtime} = World.codex_runtime(context, @thread)

    World.codex_notify(context, @thread, "turn/completed", %{
      "turn" => %{"id" => runtime.turn.native_turn_id, "status" => "completed"}
    })

    World.await_runs(context, @thread, ["completed"])
    context
  end

  defp tool_status(context, native) do
    item =
      Enum.find(
        StreamState.list(World.stream(context, @thread), "turn-item"),
        &(&1["nativeItemRef"]["nativeId"] == native)
      )

    item && item["status"]
  end

  step "the other tool call is closed with the turn", context do
    assert tool_status(context, "tool-goes") == "completed"
    context
  end

  step "the persistent tool call stays running", context do
    assert tool_status(context, "tool-stays") == "running"
    context
  end

  defp final_answers(context, texts, phase \\ "final_answer") do
    context = start_waiting(context)

    for {text, i} <- Enum.with_index(texts, 1) do
      item = %{"type" => "agentMessage", "id" => "final-#{i}", "text" => ""}
      item = if phase, do: Map.put(item, "phase", phase), else: item

      notify_item(context, "started", item)
      notify_item(context, "completed", %{item | "text" => text})
    end

    {_, runtime} = World.codex_runtime(context, @thread)

    World.codex_notify(context, @thread, "turn/completed", %{
      "turn" => %{"id" => runtime.turn.native_turn_id, "status" => "completed"}
    })

    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "Codex sends the same final answer twice in one turn", context do
    final_answers(context, ["All done.", "All done."])
  end

  step "the thread shows that answer once", context do
    assert World.replies(context, @thread) == ["All done."]
    context
  end

  step "Codex sends a final answer and then an empty one in the same turn", context do
    final_answers(context, ["All done.", ""])
  end

  step "the thread shows the first answer only", context do
    assert World.replies(context, @thread) == ["All done."]
    context
  end

  step "Codex sends two messages without a phase with the same text in one turn", context do
    final_answers(context, ["All done.", "All done."], nil)
  end

  step "the thread shows both messages", context do
    assert World.replies(context, @thread) == ["All done.", "All done."]
    context
  end

  # --- usage-limit resets learned late ----------------------------------------------------------------------

  # A turn that stops on the weekly limit, with the snapshot the scenario gives it and
  # Codex's own words about it.
  defp usage_stop(context, snapshot, message \\ "You've hit your usage limit.") do
    context = start_waiting(context)
    {_, runtime} = World.codex_runtime(context, @thread)

    World.codex_notify(context, @thread, "account/rateLimits/updated", %{"rateLimits" => snapshot})

    codex_error(
      context,
      %{"message" => message, "codexErrorInfo" => "usageLimitExceeded"},
      false
    )

    World.codex_notify(context, @thread, "turn/completed", %{
      "turn" => %{
        "id" => runtime.turn.native_turn_id,
        "status" => "failed",
        "error" => %{"message" => message}
      }
    })

    World.await_runs(context, @thread, ["failed"])
    context
  end

  defp weekly_snapshot(resets_at) do
    primary = %{"usedPercent" => 40, "windowDurationMins" => 300}
    secondary = %{"usedPercent" => 100, "windowDurationMins" => 10_080}
    secondary = if resets_at, do: Map.put(secondary, "resetsAt", resets_at), else: secondary
    %{"limitId" => "codex", "primary" => primary, "secondary" => secondary}
  end

  defp failure_of(context) do
    World.await_value(context, @thread, fn state ->
      Enum.find(StreamState.list(state, "turn-item"), &(&1["type"] == "error" and &1["failure"]))
    end)["failure"]
  end

  # --- a proxied limit's reset in Codex's words -------------------------------------------------

  # CLIProxyAPI strips the snapshot's resets; Codex still writes the proxy's reset into its
  # failure, in its own local time. Codex runs in Dhaka (UTC+6, no daylight saving), so
  # its 3:37 PM is 09:37 UTC, whatever the MC's own zone.
  step "the proxy omits the reset from its limits but Codex reports a local retry time",
       context do
    context = World.fake_providers(context)

    World.merge_settings(%{
      "providerInstances" => %{
        "codex" => %{
          "driver" => "codex",
          "enabled" => true,
          "environment" => [%{"name" => "TZ", "value" => ":Asia/Dhaka"}]
        }
      }
    })

    Map.put(
      context,
      :codex_limit_text,
      "You’ve hit your usage limit. Visit https://chatgpt.com/codex/settings/usage to " <>
        "purchase more credits or try again at Nov 11th, 2033 3:37 PM."
    )
  end

  step "the thread reaches that limit", context do
    usage_stop(context, weekly_snapshot(nil), context.codex_limit_text)
  end

  # Codex prints no seconds, so the first minute past its time.
  step "the user can resume at the reported time interpreted in Codex's time zone", context do
    shell =
      World.await_value(context, @thread, fn state ->
        shell = HalC2.Projection.Shell.thread_shell(state)
        if shell["usageLimitResetAt"] != nil, do: shell
      end)

    assert shell["usageLimitResetAt"] == "2033-11-11T09:38:00.000Z"
    assert shell["lastErrorClass"] == "usage_limit"

    assert %{"limitRecovery" => %{"resetAt" => "2033-11-11T09:38:00.000Z"}} =
             HalC2.Orchestration.LimitRecovery.command(
               shell,
               true,
               System.system_time(:millisecond)
             )

    context
  end

  step "a Codex turn stopped on a usage limit before Codex said when the limit resets", context do
    context = usage_stop(context, weekly_snapshot(nil))
    assert failure_of(context)["resetAt"] == nil
    context
  end

  step "Codex then reports its usage windows", context do
    reset = DateTime.utc_now() |> DateTime.add(2 * 3600, :second) |> DateTime.to_unix()

    World.codex_notify(context, @thread, "account/rateLimits/updated", %{
      "rateLimits" => weekly_snapshot(reset)
    })

    Map.put(context, :reset_unix, reset)
  end

  step "the stopped turn shows the reset time from those windows", context do
    failure =
      World.await_value(context, @thread, fn state ->
        Enum.find(
          StreamState.list(state, "turn-item"),
          &(&1["type"] == "error" and get_in(&1, ["failure", "resetAt"]) != nil)
        )
      end)["failure"]

    {:ok, reset, _} = DateTime.from_iso8601(failure["resetAt"])
    assert DateTime.to_unix(reset) == context.reset_unix
    assert failure["message"] =~ "weekly limit resets in"
    context
  end

  # The thread's row, not only the turn (hal-c2#2964): its reset, and the limit
  # recovery that arms for it.
  step "the thread says when the limit resets and can resume on its own then", context do
    shell =
      World.await_value(context, @thread, fn state ->
        shell = HalC2.Projection.Shell.thread_shell(state)
        if shell["usageLimitResetAt"] != nil, do: shell
      end)

    {:ok, reset, _} = DateTime.from_iso8601(shell["usageLimitResetAt"])
    assert DateTime.to_unix(reset) == context.reset_unix
    assert shell["lastErrorClass"] == "usage_limit"

    assert %{"limitRecovery" => %{"resetAt" => at}} =
             HalC2.Orchestration.LimitRecovery.command(
               shell,
               true,
               System.system_time(:millisecond)
             )

    assert at == shell["usageLimitResetAt"]
    context
  end

  step "a Codex turn stopped on a usage limit that resets at 14:00", context do
    reset =
      DateTime.utc_now()
      |> Map.merge(%{hour: 14, minute: 0, second: 0, microsecond: {0, 0}})
      |> then(fn at ->
        if DateTime.compare(at, DateTime.utc_now()) == :lt,
          do: DateTime.add(at, 1, :day),
          else: at
      end)

    context = usage_stop(context, weekly_snapshot(DateTime.to_unix(reset)))
    Map.put(context, :reset_iso, DateTime.to_iso8601(reset))
  end

  step "Codex later reports usage windows with another reset time", context do
    later = DateTime.utc_now() |> DateTime.add(9 * 3600, :second) |> DateTime.to_unix()

    World.codex_notify(context, @thread, "account/rateLimits/updated", %{
      "rateLimits" => weekly_snapshot(later)
    })

    {pid, _} = World.codex_runtime(context, @thread)
    :sys.get_state(pid)
    context
  end

  step "the stopped turn still says it resets at 14:00", context do
    {:ok, reset, _} = DateTime.from_iso8601(failure_of(context)["resetAt"])
    {:ok, expected, _} = DateTime.from_iso8601(context.reset_iso)
    assert DateTime.to_unix(reset) == DateTime.to_unix(expected)
    context
  end

  # --- the wire ------------------------------------------------------------------------------------------------

  step "Codex sends a request with a method HAL-C2 does not handle", context do
    context = start_waiting(context)
    {pid, runtime} = World.codex_runtime(context, @thread)

    send(
      pid,
      {:json_rpc, runtime.conn, {:request, "mystery-1", "mystery/method", ctx_params(context)}}
    )

    Map.put(context, :elicitation_id, "mystery-1")
  end

  step "Codex receives error -32601 {string} followed by the method",
       %{args: [prefix]} = context do
    answer = codex_answer(context, "mystery-1")
    assert get_in(answer, ["error", "code"]) == -32601
    assert get_in(answer, ["error", "message"]) == "#{prefix} mystery/method"
    context
  end

  step "32 requests from Codex are waiting on the user", context do
    context = start_waiting(context)
    {pid, runtime} = World.codex_runtime(context, @thread)

    for i <- 1..32 do
      send(
        pid,
        {:json_rpc, runtime.conn,
         {:request, "approval-#{i}", "item/commandExecution/requestApproval",
          Map.merge(ctx_params(context), %{"itemId" => "cmd-#{i}", "command" => "touch #{i}"})}}
      )
    end

    World.await_value(context, @thread, fn state ->
      if length(StreamState.list(state, "runtime-request")) == 32, do: true
    end)

    context
  end

  step "Codex sends another request", context do
    {pid, runtime} = World.codex_runtime(context, @thread)

    send(
      pid,
      {:json_rpc, runtime.conn,
       {:request, "approval-33", "item/commandExecution/requestApproval",
        Map.merge(ctx_params(context), %{"itemId" => "cmd-33", "command" => "touch 33"})}}
    )

    context
  end

  step "Codex receives error -32001 {string}", %{args: [message]} = context do
    answer = codex_answer(context, "approval-33")
    assert get_in(answer, ["error", "code"]) == -32001
    assert get_in(answer, ["error", "message"]) == message
    context
  end

  step "the 32 waiting requests are unaffected", context do
    requests = StreamState.list(World.stream(context, @thread), "runtime-request")
    assert length(requests) == 32
    assert Enum.all?(requests, &(&1["status"] == "pending"))
    context
  end

  step "Codex sends a notification in a shape HAL-C2 does not know", context do
    World.codex_notify(context, @thread, "item/completed", %{"unexpected" => true})
    World.codex_notify(context, @thread, "some/newNotification", %{"what" => "ever"})
    context
  end

  step "the notification is skipped", context do
    {pid, _} = World.codex_runtime(context, @thread)
    :sys.get_state(pid)
    assert Process.alive?(pid)
    context
  end

  step "the turn goes on with the messages that follow", context do
    notify_item(context, "started", %{"type" => "agentMessage", "id" => "after-1", "text" => ""})

    notify_item(context, "completed", %{
      "type" => "agentMessage",
      "id" => "after-1",
      "text" => "still here"
    })

    {_, runtime} = World.codex_runtime(context, @thread)

    World.codex_notify(context, @thread, "turn/completed", %{
      "turn" => %{"id" => runtime.turn.native_turn_id, "status" => "completed"}
    })

    World.await_runs(context, @thread, ["completed"])
    assert "still here" in World.replies(context, @thread)
    context
  end

  @framings %{
    "with one message split across two reads" => "split",
    "with several messages in one read" => "batch",
    "with Windows line endings" => "crlf",
    "with blank lines between messages" => "blank"
  }

  step ~r/^Codex's output arrives (?<how>with one message split across two reads|with several messages in one read|with Windows line endings|with blank lines between messages)$/,
       %{args: [how]} = context do
    context = World.fake_providers(context)
    World.put_os_env("FAKE_CODEX_FRAMING", @framings[how])
    context = World.launch_on(context, @thread, "codex", "hello")
    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "each message is read once and complete", context do
    assert World.replies(context, @thread) == ["Hello from codex"]

    outputs =
      for item <- StreamState.list(World.stream(context, @thread), "turn-item"),
          item["type"] == "command_execution",
          do: item["output"]

    assert outputs == ["a.txt\n"]
    context
  end

  step "Codex writes more to its error output than the system buffers", context do
    {_, runtime} = World.codex_runtime(context, @thread)
    HalC2.JsonRpc.Connection.notify(runtime.conn, "test/flood", nil)
    context
  end

  step "Codex keeps running and the turn goes on", context do
    context =
      World.post_message(context, @thread, "one more thing", %{
        "dispatchMode" => %{"type" => "steer_active"}
      })

    World.await_runs(context, @thread, ["completed"])
    assert "steered: one more thing" in World.replies(context, @thread)
    context
  end

  step "the MC is waiting on Codex for an answer", context do
    context = start_waiting(context)
    {_, runtime} = World.codex_runtime(context, @thread)

    task =
      Task.async(fn -> HalC2.JsonRpc.Connection.call(runtime.conn, "test/hang", %{}, 30_000) end)

    Map.put(context, :pending_call, task)
  end

  step "Codex exits with code 1", context do
    {_, runtime} = World.codex_runtime(context, @thread)
    HalC2.JsonRpc.Connection.notify(runtime.conn, "test/exit", nil)
    assert {:error, %{"message" => message}} = Task.await(context.pending_call, 10_000)
    Map.put(context, :error_frame, %{"t" => "error", "reason" => message})
  end

  step "Codex writes a line to its output that is not a protocol message", context do
    {_, runtime} = World.codex_runtime(context, @thread)
    HalC2.JsonRpc.Connection.notify(runtime.conn, "test/garbage", nil)
    context
  end

  step "the connection to Codex is closed", context do
    World.await_runtime(
      context,
      @thread,
      fn -> World.codex_runtime_pid(context, @thread) end,
      fn _state ->
        {_pid, runtime} = World.codex_runtime(context, @thread)
        runtime.conn == nil
      end
    )

    context
  end

  step "the turn fails instead of waiting on Codex", context do
    World.await_runs(context, @thread, ["failed"])
    context
  end

  # --- skills, manifest, Windows --------------------------------------------------------------------------------------

  step "Codex does not answer when asked for the project's skills", context do
    context = World.fake_providers(context)
    HalC2.Codex.Provider.load()
    World.put_os_env("FAKE_CODEX_SKILLS_HANG", "1")
    # The read's 20-second bound, shortened; "{int} seconds pass" runs the read.
    World.put_app_env(:codex_skills_timeout_ms, 300)
    Map.put(context, :skills_read_on, {"codex", World.project(context).root})
  end

  step "reading the skills fails naming the project folder", context do
    assert {:error, %{"message" => message}} = context.reply
    assert message == "Failed to probe Codex skills for '#{context.skills_cwd}'"
    context
  end

  step "the provider's status is not held up by it", context do
    {providers, context} = World.provider_list(context)
    assert codex(providers)["status"] == "ready"
    context
  end

  step "the model manifest cannot be fetched", context do
    context = World.fake_providers(context)
    World.put_app_env(:model_manifest_url, Path.join(context.mc.home, "no-manifest.json"))
    HalC2.ModelManifest.refresh()
    context
  end

  step "Codex's status is reported from the manifest the MC already has", context do
    entry = codex(context.providers)
    assert entry["status"] == "ready"
    # The bundled policy's verdict on the fake's version.
    assert entry["compatibilityAdvisory"]["status"] == "supported"
    context
  end

  step "the codex command is a command script rather than a program", context do
    context = World.fake_providers(context)
    # A `cmd.exe` the wrapped command can run through on this machine.
    shim = Path.join(context.fakes.bin, "cmd.exe")
    File.write!(shim, "#!/bin/sh\nshift\nexec \"$@\"\n")
    File.chmod!(shim, 0o755)
    World.put_os_env("PATH", "#{context.fakes.bin}:#{System.get_env("PATH")}")
    fake = Path.join(File.cwd!(), "test/support/fake_codex.py")
    cmd = Path.join(context.fakes.bin, "codex.cmd")

    File.write!(
      cmd,
      "#!/bin/sh\nif [ \"$1\" = \"--version\" ]; then echo \"codex-cli 0.160.0\"; exit 0; fi\nexec python3 -u #{sh(fake)} \"$@\"\n"
    )

    File.chmod!(cmd, 0o755)
    World.put_app_env(:codex_command, [cmd])
    World.reset_provider_caches()
    context
  end

  step "Codex starts and answers as it does from a program", context do
    World.await_runs(context, @thread, ["completed"])
    assert "Hello from codex" in World.replies(context, @thread)
    context
  end

  # --- a killed app-server, a closed thread ------------------------------------------------

  step "the Codex app-server is killed by a signal", context do
    {_, runtime} = World.codex_runtime(context, @thread)
    os_pid = HalC2.Subprocess.os_pid(:sys.get_state(runtime.conn).sub)
    {_, 0} = System.cmd("kill", ["-9", Integer.to_string(os_pid)])
    Map.put(context, :killed_conn, runtime.conn)
  end

  step "the turn fails within seconds", context do
    World.await_runs(context, @thread, ["failed"])
    context
  end

  step "the next Codex turn starts a new app-server", context do
    context = World.post_message(context, @thread, "hello")
    World.await_runs(context, @thread, ["failed", "completed"])
    {_, runtime} = World.codex_runtime(context, @thread)
    assert runtime.conn != nil and runtime.conn != context.killed_conn
    context
  end

  step "Codex left a command running in a finished turn", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "codex", "run the dev server in the background")

    World.await_runs(context, @thread, ["completed"])
    assert tool_status(context, "cmd-bg") == "running"
    context
  end

  step "Codex closes its native thread", context do
    {_, runtime} = World.codex_runtime(context, @thread)

    World.codex_notify(context, @thread, "thread/closed", %{
      "threadId" => runtime.native_thread_id
    })

    context
  end

  step "the turn stays completed", context do
    assert %{"status" => "completed"} = World.latest_run(context, @thread)
    context
  end

  step "a late completion for that command does not bring it back", context do
    {_, runtime} = World.codex_runtime(context, @thread)

    World.codex_notify(context, @thread, "item/completed", %{
      "threadId" => runtime.native_thread_id,
      "item" => %{
        "type" => "commandExecution",
        "id" => "cmd-bg",
        "command" => "npm run dev",
        "status" => "completed",
        "aggregatedOutput" => "done\n",
        "exitCode" => 0
      }
    })

    {pid, _} = World.codex_runtime(context, @thread)
    :sys.get_state(pid)
    assert tool_status(context, "cmd-bg") == "interrupted"
    context
  end

  # --- an error code HAL-C2 does not know ----------------------------------------------------

  step "a ChatGPT-account Codex rejects the thread's model with the code {string}",
       %{args: [code]} = context do
    context = World.fake_providers(context)
    Map.merge(context, %{error_code: code, error_message: "The model is not available."})
  end

  step "the user sends a turn", context do
    if context[:archived_thread] do
      World.post_message(context, @thread, "hello again")
    else
      send_failing_turn(context)
    end
  end

  defp send_failing_turn(context) do
    context = start_waiting(context)
    {_, runtime} = World.codex_runtime(context, @thread)

    codex_error(
      context,
      %{"message" => context.error_message, "codexErrorInfo" => context.error_code},
      false
    )

    World.codex_notify(context, @thread, "turn/completed", %{
      "turn" => %{
        "id" => runtime.turn.native_turn_id,
        "status" => "failed",
        "error" => %{"message" => context.error_message, "codexErrorInfo" => context.error_code}
      }
    })

    context
  end

  step "the turn fails with Codex's message", context do
    state = World.await_runs(context, @thread, ["failed"])

    assert [%{"lastError" => error}] = StreamState.list(state, "provider-session")
    assert error =~ context.error_message
    context
  end

  step "the thread does not stay working", context do
    refute Enum.any?(
             World.runs(context, @thread),
             &(&1["status"] in ["preparing", "starting", "running", "waiting"])
           )

    World.await_row(World.thread_id(context, @thread), &(&1["activeRunId"] == nil))
    context
  end

  # --- a turn start answered with an earlier run's turn ---------------------------------------

  step "a Codex thread whose earlier run had a turn", context do
    World.put_env("FAKE_CODEX_REPEAT_TURN_ID", "1")
    context = context |> World.fake_providers() |> World.launch_on(@thread, "codex", "say one")
    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "a new run starts a turn and Codex answers with the earlier run's turn", context do
    World.post_message(context, @thread, "say two")
  end

  step "the new run does not take that turn as its own", context do
    state = World.await_runs(context, @thread, ["completed", "failed"])
    assert World.replies(context, @thread) == ["one"]

    # Only the first run has a provider turn: the repeated one was never adopted.
    assert length(StreamState.list(state, "provider-turn")) == 1
    context
  end

  step "the new run is not left running", context do
    assert %{"status" => "failed"} = World.latest_run(context, @thread)
    World.await_row(World.thread_id(context, @thread), &(&1["activeRunId"] == nil))
    context
  end

  # --- compaction that never finishes -----------------------------------------------------------

  # The turn's endings are the existing global steps ("the turn is stopped by
  # the user", "the turn fails"); `:codex_held` tells them this turn is
  # Codex's, on this thread.
  step "Codex started compacting the thread and never reported the compaction finished",
       context do
    context = start_waiting(context)
    notify_item(context, "started", %{"type" => "contextCompaction", "id" => "compaction-1"})
    await_item(context, &(&1["type"] == "compaction" and &1["status"] == "running"))
    Map.put(context, :codex_held, @thread)
  end

  step "the compaction no longer reads as running", context do
    item = await_item(context, &(&1["type"] == "compaction" and &1["status"] != "running"))
    Map.put(context, :compaction_status, item["status"])
  end

  # --- a turn that compacts itself (upstream #25911) -------------------------------------------

  # Codex compacts inside a turn it holds open, as it does on reaching the context
  # limit, in a thread whose turns carry HAL-C2's context.
  step "a Codex turn reaches its context limit and Codex compacts the conversation", context do
    context = World.fake_providers(context)
    Mc.ensure(HalC2.Mcp)
    context = start_waiting(context)
    {_, runtime} = World.codex_runtime(context, @thread)
    assert is_map(runtime.context), "the turn carried no HAL-C2 context to restore"

    item = %{"type" => "contextCompaction", "id" => "compaction-self"}
    notify_item(context, "started", item)
    notify_item(context, "completed", item)
    # Handled whole, a restore it awaited included, once the item reads completed.
    await_item(context, &(&1["type"] == "compaction" and &1["status"] == "completed"))
    context
  end

  step "the turn carries on after compacting", context do
    # What reached Codex while the turn ran.
    context = Map.put(context, :inside_turn, injected(context))

    message = %{"type" => "agentMessage", "id" => "msg-after-compaction"}
    notify_item(context, "started", Map.put(message, "text", ""))
    notify_item(context, "completed", Map.put(message, "text", "Done after compacting"))

    World.complete_codex_turn(context, @thread)
    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "the turn finishes once", context do
    World.await_runs(context, @thread, ["completed"])
    items = StreamState.list(World.stream(context, @thread), "turn-item")
    assert [%{"status" => "completed"}] = Enum.filter(items, &(&1["type"] == "compaction"))
    context
  end

  step "the thread's context is restored after the turn ends, not inside it", context do
    assert context.inside_turn == [], "the context went into the running turn"

    restored =
      World.await_provider_log(
        context,
        "codex",
        &(get_in(&1, ["in", "method"]) == "thread/inject_items")
      )["in"]["params"]

    assert [_] = injected(context)
    {_, runtime} = World.codex_runtime(context, @thread)

    texts =
      for %{"content" => [%{"type" => "input_text", "text" => text}], "role" => "developer"} <-
            restored["items"],
          do: text

    expected =
      for {key, %{"kind" => kind, "value" => value}} <- Enum.sort(runtime.context),
          kind != "untrusted",
          do: "<#{key}>#{value}</#{key}>"

    assert texts == expected

    assert texts != []
    context
  end

  defp injected(context) do
    for %{"in" => %{"method" => "thread/inject_items"} = sent} <-
          World.provider_log(context, "codex"),
        do: sent
  end

  # --- a turn a managed policy refuses (upstream #34871) -----------------------------------------

  step "a managed Codex policy forbids the thread's approval policy or sandbox mode", context do
    World.fake_providers(context)
  end

  # Codex checks the policy where the thread's settings reach it: opening the thread's
  # session (`thread/start`), or starting its turn (`turn/start`).
  step ~r/^Codex refuses to (?<where>start a turn|open the session) with a constraint error for that setting$/,
       %{args: [where]} = context do
    variable =
      %{
        "start a turn" => "FAKE_CODEX_REFUSE_START",
        "open the session" => "FAKE_CODEX_REFUSE_OPEN"
      }[
        where
      ]

    refusal = Path.join(context.mc.home, "codex-refuse")
    World.put_env(variable, refusal)

    File.write!(
      refusal,
      "invalid thread settings override: invalid value for `sandbox_mode`: `DangerFullAccess` " <>
        "is not in the allowed set [ReadOnly, WorkspaceWrite] (set by /etc/codex/requirements.toml)"
    )

    context = World.launch_on(context, @thread, "codex", "hello")
    World.await_runs(context, @thread, ["failed"])
    context
  end

  step "the turn fails naming the managed policy, the rejected setting and value, and advising another access mode",
       context do
    error = World.latest_run(context, @thread)["failure"]
    assert error =~ "managed requirements policy"
    assert error =~ "`sandbox_mode` `DangerFullAccess`"
    assert error =~ "Switch the thread to an access mode the policy allows."
    refute error =~ ~r/retry/i
    Map.put(context, :refusal, error)
  end

  step "the error hides the requirement file path and the allowed-values list", context do
    for error <- [context.refusal, start_refusal(context)] do
      refute error =~ "requirements.toml"
      refute error =~ "ReadOnly"
      refute error =~ "allowed set"
    end

    context
  end

  # The provider session's own copy of the failure, which outlives the run.
  defp start_refusal(context) do
    state = World.stream(context, @thread)
    assert [%{"lastError" => error}] = StreamState.list(state, "provider-session")
    error
  end

  # Narrowed to this outline's labels: other providers have their own
  # "it reads ..." steps (OpenCode's to-do numbering).
  step ~r/^it reads "(?<label>Stopped|Failed)"$/, %{args: [label]} = context do
    assert context.compaction_status == %{"Stopped" => "interrupted", "Failed" => "failed"}[label]
    context
  end

  # --- one patch, several files -------------------------------------------------------------------

  # Codex sends an update's diff as bare hunks and an add's or delete's as the
  # file's content; neither carries file headers.
  step "Codex applies one patch that edits {string}, adds {string}, deletes {string} and renames {string} to {string}",
       %{args: [edited, added, deleted, from, to]} = context do
    context = start_waiting(context)

    notify_item(context, "completed", %{
      "type" => "fileChange",
      "id" => "patch-1",
      "status" => "completed",
      "changes" => [
        %{"path" => edited, "kind" => %{"type" => "update"}, "diff" => "@@ -1 +1 @@\n-a\n+b\n"},
        %{"path" => added, "kind" => %{"type" => "add"}, "diff" => "first\nsecond\n"},
        %{"path" => deleted, "kind" => %{"type" => "delete"}, "diff" => "gone\n"},
        %{
          "path" => from,
          "kind" => %{"type" => "update", "move_path" => to},
          "diff" => "@@ -1 +1 @@\n-c\n+d\n"
        }
      ]
    })

    item = await_item(context, &(&1["type"] == "file_change"))
    Map.put(context, :file_change, item)
  end

  step "the change in the timeline lists {string}, {string}, {string} and {string}",
       %{args: [first, second, third, fourth]} = context do
    paths = Enum.map(context.file_change["changes"], & &1["path"])
    assert paths == [first, second, third, fourth]
    context
  end

  step "the rename shows it came from {string}", %{args: [from]} = context do
    rename = Enum.find(context.file_change["changes"], &(&1["oldPath"] != nil))
    assert rename["oldPath"] == from
    context
  end

  step "the change shows every file's diff", context do
    [edited, added, deleted, renamed] = context.file_change["changes"]
    diff = context.file_change["diffStr"]
    assert %{"additions" => 4, "deletions" => 3} = context.file_change

    assert diff =~
             "diff --git a/#{edited["path"]} b/#{edited["path"]}\n" <>
               "--- a/#{edited["path"]}\n+++ b/#{edited["path"]}\n@@ -1 +1 @@\n-a\n+b"

    assert diff =~
             "diff --git a/#{added["path"]} b/#{added["path"]}\n" <>
               "--- /dev/null\n+++ b/#{added["path"]}\n@@ -0,0 +1,2 @@\n+first\n+second"

    assert diff =~
             "diff --git a/#{deleted["path"]} b/#{deleted["path"]}\n" <>
               "--- a/#{deleted["path"]}\n+++ /dev/null\n@@ -1,1 +0,0 @@\n-gone"

    assert diff =~
             "diff --git a/#{renamed["oldPath"]} b/#{renamed["path"]}\n" <>
               "--- a/#{renamed["oldPath"]}\n+++ b/#{renamed["path"]}\n@@ -1 +1 @@\n-c\n+d"

    context
  end

  # --- approvals: files from the started change, file access by pattern ---------------------------

  step "Codex started a change to edit {string} and delete {string}",
       %{args: [edited, deleted]} = context do
    context = start_waiting(context)

    notify_item(context, "started", %{
      "type" => "fileChange",
      "id" => "file-x",
      "status" => "inProgress",
      "changes" => [
        %{"path" => edited, "kind" => %{"type" => "update"}, "diff" => ""},
        %{"path" => deleted, "kind" => %{"type" => "delete"}, "diff" => ""}
      ]
    })

    Map.merge(context, %{change_edit: edited, change_delete: deleted})
  end

  step "Codex asks without a reason to approve that change, naming no files", context do
    codex_request(context, "approval-x", "item/fileChange/requestApproval", %{
      "itemId" => "file-x"
    })
  end

  step "the approval lists {string} to edit and {string} to delete",
       %{args: [edited, deleted]} = context do
    prompt = approval_prompt(context)
    lines = String.split(prompt, "\n")
    assert Enum.any?(lines, &(&1 =~ edited and &1 =~ "update"))
    assert Enum.any?(lines, &(&1 =~ deleted and &1 =~ "delete"))
    context
  end

  step ~r/^Codex asks for extra access to (?<access>write files|read files) naming only "(?<path>[^"]+)"$/,
       %{args: [access, path]} = context do
    context = start_waiting(context)
    kind = if access == "write files", do: "write", else: "read"
    pattern = %{"type" => "glob_pattern", "pattern" => path}
    asked = %{"fileSystem" => %{"entries" => [%{"access" => kind, "path" => pattern}]}}

    context
    |> Map.put(:access_asked, asked)
    |> codex_request("approval-perm", "item/permissions/requestApproval", %{
      "itemId" => "perm-1",
      "permissions" => asked
    })
  end

  step ~r/^the approval shows as (?<kind>a file change approval|a file read approval)$/,
       %{args: [kind]} = context do
    expected = %{"a file change approval" => "file-change", "a file read approval" => "file-read"}
    assert context.request["kind"] == Map.fetch!(expected, kind)
    context
  end

  step "Codex is answered as before", context do
    respond(context, "accept")
    answer = codex_answer(context, "approval-perm")
    assert answer["result"] == %{"permissions" => context.access_asked, "scope" => "turn"}
    context
  end

  # --- a request Codex settles itself -----------------------------------------------------------------

  step "the MC is waiting on the user for a Codex approval", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "codex", "approve", %{"runtimeMode" => "approval-required"})

    Map.put(context, :request, World.await_request(context, @thread))
  end

  step "Codex reports that the request is resolved", context do
    {_, runtime} = World.codex_runtime(context, @thread)

    World.codex_notify(context, @thread, "serverRequest/resolved", %{
      "threadId" => runtime.native_thread_id,
      "requestId" => "approval-1"
    })

    context
  end

  step "the MC stops waiting on it without answering Codex", context do
    World.await_runtime(
      context,
      @thread,
      fn -> World.codex_runtime_pid(context, @thread) end,
      fn _state ->
        {_pid, runtime} = World.codex_runtime(context, @thread)
        runtime.requests == %{}
      end
    )

    request =
      StreamState.get(World.stream(context, @thread), "runtime-request")[context.request["id"]]

    assert request["status"] != "pending"

    # Nothing was sent back for the request Codex settled.
    refute Enum.any?(
             World.provider_log(context, "codex"),
             &(get_in(&1, ["in", "id"]) == "approval-1" and get_in(&1, ["in", "method"]) == nil)
           )

    context
  end

  step "answering that approval afterwards fails as no longer pending", context do
    reply =
      HalC2.Orchestration.dispatch(%{
        "type" => "runtime-request.respond",
        "threadId" => World.thread_id(context, @thread),
        "requestId" => context.request["id"],
        "decision" => "accept"
      })

    assert {:error, message} = reply
    assert message =~ "pending"
    context
  end

  # --- reasoning defaults --------------------------------------------------------------------------------

  step "a Codex model whose default reasoning is {string}", %{args: [effort]} = context do
    models = [
      %{
        "model" => "gpt-6-luna",
        "displayName" => "GPT-6 Luna",
        "isDefault" => true,
        "defaultReasoningEffort" => effort,
        "supportedReasoningEfforts" =>
          for(e <- ~w(low medium high), do: %{"reasoningEffort" => e})
      }
    ]

    World.put_env("FAKE_CODEX_MODELS", JSON.encode!(models))
    context = World.fake_providers(context)
    HalC2.Codex.Provider.load()
    Map.put(context, :default_effort, effort)
  end

  step "the thread has no reasoning level chosen", context do
    Map.put(context, :pending_launch, %{
      instance: "codex",
      fields: %{"modelSelection" => %{"instanceId" => "codex", "model" => "gpt-6-luna"}}
    })
  end

  step "the turn runs at {string}", %{args: [effort]} = context do
    turn =
      World.await_provider_log(context, "codex", &(get_in(&1, ["in", "method"]) == "turn/start"))

    params = turn["in"]["params"]
    assert params["model"] == "gpt-6-luna"
    # No effort is forced: Codex runs the turn at the model's own default.
    refute Map.has_key?(params, "effort")

    descriptor = reasoning_descriptor(context)
    assert descriptor["currentValue"] == effort
    context
  end

  step "a reasoning level the user picks is used instead, in plan mode too", context do
    title = World.current_thread(context)
    thread_id = World.thread_id(context, title)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.model-selection.set",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => thread_id,
        "modelSelection" => %{
          "instanceId" => "codex",
          "model" => "gpt-6-luna",
          "options" => [%{"id" => "reasoningEffort", "value" => "low"}]
        }
      })

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.interaction-mode.set",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => thread_id,
        "interactionMode" => "plan"
      })

    starts_before =
      Enum.count(
        World.provider_log(context, "codex"),
        &(get_in(&1, ["in", "method"]) == "turn/start")
      )

    context = World.post_message(context, title, "make a plan")

    turn =
      World.await_provider_log(context, "codex", fn entry ->
        get_in(entry, ["in", "method"]) == "turn/start" and
          get_in(entry, ["in", "params", "effort"]) == "low" and
          Enum.count(
            World.provider_log(context, "codex"),
            &(get_in(&1, ["in", "method"]) == "turn/start")
          ) > starts_before
      end)

    assert get_in(turn, ["in", "params", "collaborationMode", "mode"]) == "plan"
    context
  end

  # --- versions: too old to start, broken, slow to list models --------------------------------

  # A wrapper Codex whose `--version` behaves as the scenario says and whose
  # app-server exits at once, as a Codex too old for it does.
  defp dying_codex(context, version_line) do
    context = World.fake_providers(context)
    wrapper = Path.join(context.fakes.dir, "dying-codex")

    File.write!(
      wrapper,
      "#!/bin/sh\nif [ \"$1\" = \"--version\" ]; then #{version_line}; fi\nexit 1\n"
    )

    File.chmod!(wrapper, 0o755)
    World.put_app_env(:codex_command, [wrapper])
    World.reset_provider_caches()
    context
  end

  step "the installed Codex prints version {string}", %{args: [version]} = context do
    Map.put(context, :printed_version, version)
  end

  step "Codex exits with code 1 when its app-server starts", context do
    if context[:printed_version] do
      dying_codex(context, "echo #{sh("codex-cli " <> context.printed_version)}; exit 0")
    else
      context
    end
  end

  step ~r/^its version command (?<answer>prints ".+"|exits with code 1|does not answer within 4 seconds)$/,
       %{args: [answer]} = context do
    case answer do
      "prints \"" <> rest ->
        dying_codex(context, "echo #{sh(String.trim_trailing(rest, "\""))}; exit 0")

      "exits with code 1" ->
        dying_codex(context, "exit 1")

      "does not answer within 4 seconds" ->
        # The version read's bound, shortened for the scenario.
        World.put_app_env(:codex_version_timeout_ms, 300)
        dying_codex(context, "exec sleep 30")
    end
  end

  step "Codex is reported as {string} for this HAL-C2 release with version {string}",
       %{args: [status, version]} = context do
    entry = codex(context.providers)
    assert entry["compatibilityAdvisory"]["status"] == status
    assert entry["version"] == version
    context
  end

  step ~r{^Codex is reported as "(?<status>[^"]+)" with (?<version>version "[^"]+"|no version)$},
       %{args: [status, version]} = context do
    entry = codex(context.providers)
    assert entry["compatibilityAdvisory"]["status"] == status

    case version do
      "no version" -> assert entry["version"] in [nil, "unknown"]
      "version \"" <> rest -> assert entry["version"] == String.trim_trailing(rest, "\"")
    end

    context
  end

  step "the user is offered the update before the probe's failure message", context do
    entry = codex(context.providers)
    # The entry carries the update the advisory recommends alongside the
    # probe's own failure, which is what clients show first.
    assert entry["compatibilityAdvisory"]["message"] =~ "Use >="
    assert entry["message"] =~ "Could not start Codex CLI"
    context
  end

  step "the installed Codex is version {string}, which this HAL-C2 release marks broken",
       %{args: [version]} = context do
    World.fake_providers(context, codex_version: version)
  end

  step "the user sends a turn to Codex", context do
    World.launch_on(context, "Work", "codex", "hello")
  end

  step "a turn failed because the installed Codex version is broken", context do
    context = World.fake_providers(context, codex_version: "0.144.3")
    context = World.launch_on(context, "Work", "codex", "hello")
    World.await_runs(context, "Work", ["failed"])
    context
  end

  step "the user updated Codex to a supported version", context do
    # The fake reads its version from this file, as an updated install would.
    File.write!(Path.join(context.fakes.dir, "codex.version"), "0.160.0")
    context
  end

  step "the user sends another message in the same thread", context do
    World.post_message(context, "Work", "hello again")
  end

  step "the turn runs on the updated Codex", context do
    World.await_runs(context, "Work", ["failed", "completed"])
    assert "Hello from codex" in World.replies(context, "Work")
    assert HalC2.Codex.Provider.entry()["version"] == "0.160.0"
    context
  end

  step "Codex's account check succeeds", context do
    context = World.fake_providers(context)

    models = [%{"model" => "gpt-6-luna", "displayName" => "GPT-6 Luna", "isDefault" => true}]
    World.put_env("FAKE_CODEX_MODELS", JSON.encode!(models))
    HalC2.Codex.Provider.load()
    Mc.ensure(HalC2.ProviderUsageLimits)
    :ok = HalC2.ProviderUsageLimits.refresh(["codex"])
    :sys.get_state(HalC2.ProviderUsageLimits)
    context
  end

  step "Codex's model list does not arrive before the check's deadline", context do
    World.put_os_env("FAKE_CODEX_MODELS_HANG", "1")
    World.put_app_env(:codex_probe_timeout_ms, 300)
    HalC2.Codex.Provider.load()
    context
  end

  step "Codex is shown as signed in with a warning", context do
    entry = codex(context.providers)
    assert entry["status"] == "warning"
    assert entry["auth"]["email"] == "me@example.com"
    context
  end

  step "the last model list Codex gave is still offered", context do
    assert [%{"slug" => "gpt-6-luna"}] = codex(context.providers)["models"]
    context
  end

  # --- a session Codex archived itself ---------------------------------------------------------

  # Kills the thread's app-server and waits until its runtime has let go of it:
  # the next thing asked of Codex starts a new one, which has nothing loaded.
  defp kill_app_server(context, title \\ @thread) do
    {_, runtime} = World.codex_runtime(context, title)
    ref = Process.monitor(runtime.conn)
    os_pid = HalC2.Subprocess.os_pid(:sys.get_state(runtime.conn).sub)
    {_, 0} = System.cmd("kill", ["-9", Integer.to_string(os_pid)])
    assert_receive {:DOWN, ^ref, :process, _, _}, 5_000
    {_, runtime} = World.codex_runtime(context, title)
    assert runtime.conn == nil
    context
  end

  defp unarchives(context) do
    for entry <- World.provider_log(context, "codex"),
        (get_in(entry, ["in", "method"]) || entry["method"]) == "thread/unarchive" do
      get_in(entry, ["in", "params", "threadId"]) || entry["params"]["threadId"]
    end
  end

  step "the native Codex session of a thread was archived by Codex itself", context do
    context = World.fake_providers(context)
    flag = Path.join(context.fakes.dir, "archived")
    World.put_env("FAKE_CODEX_ARCHIVED_FILE", flag)

    context =
      World.run_turns(context, @thread, "codex", ["write first.txt", "write second.txt"])

    # Codex archives the session outside HAL-C2, and its app-server goes away.
    File.write!(flag, "")
    context = kill_app_server(context)
    Map.merge(context, %{archived_thread: true, archived_flag: flag})
  end

  step "Codex no longer has the thread loaded", context do
    {_, runtime} = World.codex_runtime(context, @thread)
    assert runtime.conn == nil
    assert runtime.native_thread_id == nil
    context
  end

  step "the MC unarchives that same session and resumes it once", context do
    World.await_runs(context, @thread, ["completed", "completed", "completed"])
    assert unarchives(context) == ["native-thread-1"]

    resumes =
      Enum.count(
        World.provider_log(context, "codex"),
        &(get_in(&1, ["in", "method"]) == "thread/resume")
      )

    # The refused resume, then the one after unarchiving: the session resumed once.
    assert resumes == 2
    context
  end

  step "an unrelated resume error is shown as it is", context do
    World.put_os_env("FAKE_CODEX_RESUME_ERROR", "resume blew up")
    context = kill_app_server(context)
    context = World.post_message(context, @thread, "once more")
    state = World.await_runs(context, @thread, ["completed", "completed", "completed", "failed"])

    assert [%{"lastError" => error} | _] = StreamState.list(state, "provider-session")
    assert error =~ "resume blew up"
    # No second unarchive was tried for an error that is not about archiving.
    assert length(unarchives(context)) == 1
    context
  end

  step "the user restores the thread to an earlier checkpoint", context do
    World.rollback(context, @thread, 1, %{"restoreFiles" => false})
  end

  step "the MC unarchives that same session, and the conversation and files are restored",
       context do
    assert {:ok, _} = context.reply
    assert unarchives(context) == ["native-thread-1"]

    assert [%{"status" => "completed"}, %{"status" => "rolled_back"}] =
             World.runs(context, @thread)

    # Codex rewound its own thread after the unarchive (the restore this step's
    # thread offers rewinds the conversation; file reset is a worktree thread's).
    methods =
      for entry <- World.provider_log(context, "codex"),
          method = get_in(entry, ["in", "method"]) || entry["method"],
          method,
          do: method

    assert Enum.find_index(methods, &(&1 == "thread/unarchive")) <
             Enum.find_index(methods, &(&1 == "thread/revert"))

    context
  end

  # forks-and-merge-back.feature forks its own "t1" (`ForksAndMergeBack.fork_the_thread/1`).
  step "the user forks the thread", context do
    if String.ends_with?(context.feature_file, "/forks-and-merge-back.feature"),
      do: HalC2.Steps.Orchestration.ForksAndMergeBack.fork_the_thread(context),
      else: World.fork(context, @thread, 2, "fork")
  end

  step "the MC unarchives that session and the fork starts with the thread's conversation",
       context do
    assert {:ok, _} = context.reply
    context = World.post_message(context, "fork", "where are we")

    World.await_value(context, "fork", fn state ->
      match?(
        [_, _, %{"status" => "completed"}],
        state |> StreamState.list("run") |> Enum.sort_by(& &1["ordinal"])
      )
    end)

    assert unarchives(context) == ["native-thread-1"]

    assert "on forked-native-thread-1-at-native-turn-2 history False merged False" in World.replies(
             context,
             "fork"
           )

    context
  end

  # --- usage limits Codex reports in other shapes ------------------------------------------------

  step "Codex ends a turn after too many failed attempts that each answered 429", context do
    context = start_waiting(context)
    {_, runtime} = World.codex_runtime(context, @thread)

    error = %{
      "message" => "exceeded retry limit, last status: 429 Too Many Requests",
      "codexErrorInfo" => %{"httpConnectionFailed" => %{"httpStatusCode" => 429}}
    }

    codex_error(context, error, false)

    World.codex_notify(context, @thread, "turn/completed", %{
      "turn" => %{"id" => runtime.turn.native_turn_id, "status" => "failed", "error" => error}
    })

    context
  end

  step "Codex ends a turn with an error whose message mentions 14290 tokens", context do
    context = start_waiting(context)
    {_, runtime} = World.codex_runtime(context, @thread)

    error = %{
      "message" => "context exceeds 14290 tokens",
      "codexErrorInfo" => "responseStreamDisconnected"
    }

    codex_error(context, error, false)

    World.codex_notify(context, @thread, "turn/completed", %{
      "turn" => %{"id" => runtime.turn.native_turn_id, "status" => "failed", "error" => error}
    })

    context
  end

  step "the turn fails as an ordinary error, not a usage limit", context do
    state = World.await_runs(context, @thread, ["failed"])

    assert [%{"lastError" => "context exceeds 14290 tokens"}] =
             StreamState.list(state, "provider-session")

    refute Enum.any?(
             StreamState.list(state, "turn-item"),
             &(get_in(&1, ["failure", "class"]) == "usage_limit")
           )

    context
  end

  step "the thread is marked as limited", context do
    World.await_runs(context, @thread, ["failed"])
    assert failure_of(context)["class"] == "usage_limit"
    context
  end

  step "the run does not fail as a provider error", context do
    state = World.stream(context, @thread)
    assert [%{"lastError" => error}] = StreamState.list(state, "provider-session")
    assert error =~ "usage limit"
    refute failure_of(context)["class"] == "provider_error"
    context
  end

  step "Codex is signed in with a personal ChatGPT plan", context do
    World.fake_providers(context)
  end

  step "a turn stops with {string}", %{args: [message]} = context do
    context = start_waiting(context)
    {_, runtime} = World.codex_runtime(context, @thread)
    error = %{"message" => message, "codexErrorInfo" => "responseStreamDisconnected"}
    codex_error(context, error, false)

    World.codex_notify(context, @thread, "turn/completed", %{
      "turn" => %{"id" => runtime.turn.native_turn_id, "status" => "failed", "error" => error}
    })

    World.await_runs(context, @thread, ["failed"])
    context
  end

  step "the thread is marked limited, not failed", context do
    assert failure_of(context)["class"] == "usage_limit"
    context
  end

  step "without a reset time from the sharing limit, the user is offered a manual retry",
       context do
    # No reset to wait for is what leaves the retry to the user.
    assert failure_of(context)["resetAt"] == nil
    context
  end

  step "an ordinary Codex usage reset is not taken as the sharing limit's reset", context do
    reset = DateTime.utc_now() |> DateTime.add(2 * 3600, :second) |> DateTime.to_unix()

    World.codex_notify(context, @thread, "account/rateLimits/updated", %{
      "rateLimits" => weekly_snapshot(reset)
    })

    {pid, _} = World.codex_runtime(context, @thread)
    :sys.get_state(pid)
    assert failure_of(context)["resetAt"] == nil
    context
  end

  # --- subagents after their parent's turn -----------------------------------------------------------

  # Finishes the subagent `child` (spawned as `collab-1`) with `result`, as
  # Codex reports it: its own final answer, then the tool call completing.
  defp finish_subagent(context, result \\ "lib has three modules") do
    child = "native-child-1"

    World.codex_notify(context, @thread, "item/completed", %{
      "threadId" => child,
      "turnId" => "#{child}-turn-1",
      "item" => %{"type" => "agentMessage", "id" => "#{child}-msg", "text" => result}
    })

    World.codex_notify(context, @thread, "item/completed", %{
      "threadId" => context.native_thread,
      "turnId" => context.native_turn,
      "item" => %{
        "type" => "collabAgentToolCall",
        "id" => "collab-1",
        "tool" => "spawnAgent",
        "prompt" => "List the modules in lib",
        "senderThreadId" => context.native_thread,
        "receiverThreadIds" => [child],
        "status" => "completed",
        "agentsStates" => %{child => %{"status" => "completed", "message" => result}}
      }
    })

    context
  end

  defp with_native_ids(context) do
    {_, runtime} = World.codex_runtime(context, @thread)

    Map.merge(context, %{
      native_thread: runtime.native_thread_id,
      native_turn: runtime.turn && runtime.turn.native_turn_id
    })
  end

  step "the turn fails while the subagents keep working", context do
    context = with_native_ids(context)
    {_, runtime} = World.codex_runtime(context, @thread)

    World.codex_notify(context, @thread, "turn/completed", %{
      "turn" => %{
        "id" => runtime.turn.native_turn_id,
        "status" => "failed",
        "error" => %{"message" => "the turn failed"}
      }
    })

    World.await_runs(context, @thread, ["failed"])
    context
  end

  step "the run ends as failed and the subagents carry on", context do
    World.await_value(context, @thread, fn state ->
      subagents = StreamState.list(state, "subagent")
      length(subagents) == 2 and Enum.all?(subagents, &(&1["status"] == "running"))
    end)

    # Their work still lands after the parent failed.
    context = finish_subagent(context)

    World.await_value(context, @thread, fn state ->
      Enum.any?(StreamState.list(state, "subagent"), &(&1["status"] == "completed"))
    end)

    context
  end

  step "the thread no longer shows the agent thinking", context do
    World.await_row(World.thread_id(context, @thread), &(&1["activeRunId"] == nil))
    context
  end

  step "the next message the user sends starts a new turn instead of waiting in the queue",
       context do
    context = World.post_message(context, @thread, "hello")
    World.await_runs(context, @thread, ["failed", "completed"])
    context
  end

  step "a Codex turn started a subagent and then finished", context do
    context = start_waiting(context) |> with_native_ids()
    spawn_subagent(context, "collab-1", "native-child-1", %{})
    subagent_entity(context)
    {_, runtime} = World.codex_runtime(context, @thread)

    World.codex_notify(context, @thread, "turn/completed", %{
      "turn" => %{"id" => runtime.turn.native_turn_id, "status" => "completed"}
    })

    World.await_runs(context, @thread, ["completed"])
    context
  end

  # One a scenario only recorded (`threads/settle.feature`), or the fake Codex's own.
  step "the subagent finishes", context do
    if context[:recorded_subagent],
      do: HalC2.Steps.Threads.finish_recorded_subagent(context),
      else: finish_subagent(context)
  end

  step "the parent thread starts a turn with the subagent's result", context do
    World.await_runs(context, @thread, ["completed", "completed"])

    state = World.stream(context, @thread)
    [_, wake_run] = state |> StreamState.list("run") |> Enum.sort_by(& &1["ordinal"])
    message = StreamState.get(state, "message")[wake_run["userMessageId"]]
    assert message["text"] =~ "lib has three modules"
    context
  end

  step "the result is kept in the parent's history", context do
    assert subagent_entity(context)["result"] =~ "lib has three modules"
    context
  end

  step ~r/^a Codex subagent whose parent (?<case>was interrupted by the user|is still running a turn|is itself a Codex subagent)$/,
       %{args: [parent_case]} = context do
    context = start_waiting(context) |> with_native_ids() |> Map.put(:thread, @thread)
    spawn_subagent(context, "collab-1", "native-child-1", %{})
    subagent_entity(context)

    case parent_case do
      "was interrupted by the user" ->
        {:ok, _} =
          HalC2.Orchestration.dispatch(%{
            "type" => "run.interrupt",
            "commandId" => "cmd-#{System.unique_integer([:positive])}",
            "threadId" => World.thread_id(context, @thread),
            "runId" => World.latest_run(context, @thread)["id"]
          })

        World.await_runs(context, @thread, ["interrupted"])
        context

      "is still running a turn" ->
        context

      "is itself a Codex subagent" ->
        # The lineage shape `NativeSubagent.start/3` writes for a real child.
        context =
          World.patch_thread(context, @thread, %{
            "lineage" => %{
              "parentThreadId" => "th-parent",
              "relationshipToParent" => "subagent",
              "rootThreadId" => "th-parent"
            }
          })

        {_, runtime} = World.codex_runtime(context, @thread)

        World.codex_notify(context, @thread, "turn/completed", %{
          "turn" => %{"id" => runtime.turn.native_turn_id, "status" => "completed"}
        })

        World.await_runs(context, @thread, ["completed"])
        context
    end
  end

  step "the parent does not start another turn for it", context do
    :ok = HalC2.Orchestration.Wake.drain()
    {pid, _} = World.codex_runtime(context, @thread)
    :sys.get_state(pid)
    assert length(World.runs(context, @thread)) == 1
    context
  end

  # --- instances whose homes are only in their environment ---------------------------------------------

  step "the Codex instances {string} and {string} leave their home blank",
       %{args: [first, second]} = context do
    context = World.fake_providers(context)
    World.put_os_env("FAKE_SESSIONS", "1")

    World.merge_settings(%{
      "providerInstances" =>
        Map.new([first, second], &{&1, %{"driver" => "codex", "enabled" => true}})
    })

    Map.merge(context, %{home_instances: [first, second]})
  end

  step "their environment variables set CODEX_HOME to {string} and {string}",
       %{args: [first_home, second_home]} = context do
    [first, second] = context.home_instances

    variables = fn instance, home ->
      [
        %{"name" => "CODEX_HOME", "value" => home},
        %{"name" => "FAKE_CODEX_INSTANCE", "value" => instance}
      ]
    end

    World.merge_settings(%{
      "providerInstances" => %{
        first => %{"environment" => variables.(first, first_home)},
        second => %{"environment" => variables.(second, second_home)}
      }
    })

    context
  end

  step "the user switches a {string} thread to {string}", %{args: [from, to]} = context do
    context = World.launch_on(context, @thread, from, "hello from work")
    World.await_runs(context, @thread, ["completed"])
    {_, runtime} = World.codex_runtime(context, @thread)
    context = Map.put(context, :work_native, runtime.native_thread_id)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.model-selection.set",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, @thread),
        "modelSelection" => %{"instanceId" => to, "model" => "gpt-5.4"}
      })

    context = World.post_message(context, @thread, "where are we")
    World.await_runs(context, @thread, ["completed", "completed"])
    Map.merge(context, %{switched_from: from, switched_to: to})
  end

  step "the conversation is handed over to {string}", %{args: [instance]} = context do
    # The two instances are different homes, so the picker does not present
    # this as continuing on the same Codex home.
    {providers, context} = World.provider_list(context)
    groups = Map.new(providers, &{&1["instanceId"], get_in(&1, ["continuation", "groupKey"])})
    assert groups[context.switched_from] != nil
    assert groups[instance] != groups[context.switched_from]

    assert Enum.any?(World.replies(context, @thread), &(&1 =~ "history True"))

    context
  end

  step "{string} does not try to resume the {string} session",
       %{args: [_to, _from]} = context do
    refute Enum.any?(
             World.provider_log(context, "codex"),
             &(get_in(&1, ["in", "method"]) == "thread/resume" and
                 get_in(&1, ["in", "params", "threadId"]) == context.work_native)
           )

    context
  end

  # --- a background command cut through an emoji ----------------------------------------------------------

  step "a Codex agent started a background command that finishes after the turn settled",
       context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "codex", "run the dev server in the background")

    World.await_runs(context, @thread, ["completed"])
    assert tool_status(context, "cmd-bg") == "running"
    with_native_ids(context)
  end

  step "its command or the start of its output's last 1,000 characters falls inside an emoji",
       context do
    # At 200 UTF-16 units the command's cut lands inside the rocket, and the
    # last 1,000 units of the output begin inside it too.
    Map.merge(context, %{
      bg_command: String.duplicate("a", 199) <> "🚀 launch it",
      bg_output: "a🚀" <> String.duplicate("y", 999)
    })
  end

  # host-integration.feature says this too, of a command the MC runs for a client, which
  # its Given step has already run to its end: only an agent's background command
  # (`bg_command`) is still pending here. Pi's feature says it of a command its fake runs.
  step "the command finishes", context do
    if Path.basename(context[:feature_file] || "") == "pi.feature",
      do: HalC2.Steps.Providers.PiRest.finish_command(context)

    if context[:bg_command] do
      World.codex_notify(context, @thread, "item/completed", %{
        "threadId" => context.native_thread,
        "item" => %{
          "type" => "commandExecution",
          "id" => "cmd-bg",
          "command" => context.bg_command,
          "status" => "completed",
          "aggregatedOutput" => context.bg_output,
          "exitCode" => 0
        }
      })
    end

    context
  end

  step "the agent is woken with the command and its output tail, cut before or after the emoji, not through it",
       context do
    turn =
      World.await_provider_log(context, "codex", fn entry ->
        get_in(entry, ["in", "method"]) == "turn/start" and
          entry
          |> get_in(["in", "params", "input"])
          |> List.first(%{})
          |> Map.get("text", "")
          |> String.contains?(String.duplicate("y", 100))
      end)

    [%{"text" => text} | _] = get_in(turn, ["in", "params", "input"])
    assert String.valid?(text)
    assert text =~ "🚀"
    refute text =~ "�"
    assert text =~ String.duplicate("y", 999)
    Map.put(context, :wake_text, text)
  end

  step "the wake turn starts and finishes", context do
    World.await_runs(context, @thread, ["completed", "completed"])
    context
  end

  defp reasoning_descriptor(context) do
    {providers, _context} = World.provider_list(context)
    model = Enum.find(codex(providers)["models"], &(&1["slug"] == "gpt-6-luna"))
    Enum.find(model["capabilities"]["optionDescriptors"], &(&1["id"] == "reasoningEffort"))
  end

  # --- helpers ---------------------------------------------------------------------------

  defp codex(providers), do: Enum.find(providers, &(&1["instanceId"] == "codex"))

  defp slug(name), do: name |> String.downcase() |> String.replace(" ", "-")

  defp respond(context, decision) do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "runtime-request.respond",
        "threadId" => World.thread_id(context, World.current_thread(context)),
        "requestId" => context.request["id"],
        "decision" => decision
      })
  end

  # What the fake was told for its approval request.
  defp codex_decision(context) do
    reply =
      World.await_provider_log(context, "codex", &(get_in(&1, ["in", "id"]) == "approval-1"))

    get_in(reply, ["in", "result", "decision"])
  end

  # What the run's "Interrupted" row says stopped it.
  defp interrupt_message(context) do
    [run | _] = World.runs(context, @thread) |> Enum.reverse()

    StreamState.get(World.stream(context, @thread), "turn-item")[
      "turn-item:run:#{run["id"]}:signal:interrupt-result"
    ]["message"]
  end

  defp command_status(context) do
    items = StreamState.list(World.stream(context, @thread), "turn-item")
    Enum.find_value(items, &(&1["type"] == "command_execution" && &1["status"]))
  end

  defp feedback(context, reason) do
    {reply, context} =
      World.call(context, "provider.uploadFeedback", %{
        "threadId" => World.thread_id(context, World.current_thread(context)),
        "reason" => reason
      })

    Map.put(context, :reply, reply)
  end
end
