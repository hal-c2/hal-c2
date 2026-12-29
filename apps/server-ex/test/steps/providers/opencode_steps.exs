defmodule HalC2.Steps.Providers.Opencode do
  import HalC2.Test.Shell, only: [sh: 1]

  @moduledoc """
  Steps for `features/providers/opencode.feature`: OpenCode's ACP mode (`opencode acp`),
  played by the scripted fake (`HalC2.Test.FakeAcp`) behind the instance's binary path.
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.{FakeAcp, Mc, OpencodeBackground, OpencodeDatabase}
  alias HalC2.Test.Mc.World

  # A supported OpenCode (1.14.19 is the oldest HAL-C2 runs) connected to `models`.
  defp models(models),
    do: %{
      "version" => "1.14.19",
      "configOptions" => [
        %{
          "id" => "model",
          "name" => "Model",
          "type" => "select",
          "currentValue" => elem(hd(models), 0),
          "options" => for({value, name} <- models, do: %{"value" => value, "name" => name})
        }
      ]
    }

  @thread "Work"

  @connected [
    {"openai/gpt-5", "OpenAI/GPT-5"},
    {"anthropic/claude-sonnet-4", "Anthropic/Claude Sonnet 4"}
  ]

  step "OpenCode is installed but not enabled", context do
    FakeAcp.install(context, "opencode", models(@connected))
  end

  step "OpenCode is installed and enabled", context do
    FakeAcp.install(context, "opencode", %{}, enabled: true)
  end

  step "the user sends a message to OpenCode", context do
    context = context |> FakeAcp.thread() |> FakeAcp.send_message("hello OpenCode")
    FakeAcp.await_run(context, "completed")
    context
  end

  step "no OpenCode process is started", context do
    HalC2.Acp.load()
    assert %{"enabled" => false} = FakeAcp.entry("opencode")
    assert FakeAcp.starts(context, "opencode") == []
    context
  end

  step "OpenCode is connected to OpenAI and Anthropic", context do
    FakeAcp.install(context, "opencode", models(@connected))
  end

  step "the user enables OpenCode", context do
    {_, context} = FakeAcp.open_config(context)
    FakeAcp.enable(context, "opencode")
  end

  step "the model picker offers the OpenAI and Anthropic models through OpenCode", context do
    {providers, context} =
      FakeAcp.await_providers(context, fn providers ->
        match?(%{"models" => [_ | _]}, FakeAcp.find(providers, "opencode"))
      end)

    opencode = FakeAcp.find(providers, "opencode")
    assert opencode["enabled"]

    assert Enum.map(opencode["models"], & &1["slug"]) == [
             "openai/gpt-5",
             "anthropic/claude-sonnet-4"
           ]

    # The command line is OpenCode's ACP mode, whether or not its version was asked first.
    assert [_ | _] =
             sessions =
             Enum.reject(FakeAcp.starts(context), &match?([_, "--version"], &1["argv"]))

    assert Enum.all?(sessions, &match?([_, "acp"], &1["argv"]))
    context
  end

  step "each model is grouped under its upstream provider", context do
    models = FakeAcp.find(context.providers, "opencode")["models"]

    assert Enum.map(models, &{&1["subProvider"], &1["name"]}) == [
             {"OpenAI", "GPT-5"},
             {"Anthropic", "Claude Sonnet 4"}
           ]

    context
  end

  step "the opencode command is not installed on the MC", context do
    FakeAcp.services()
    HalC2.Acp.forget("opencode")
    missing = Path.join(HalC2.Test.Mc.tmp_dir(context.mc, "no-opencode"), "opencode")
    FakeAcp.settings(&put_in(&1, ["providers"], %{"opencode" => %{"binaryPath" => missing}}))
    Map.put(context, :provider, "opencode")
  end

  step "OpenCode is not offered", context do
    assert context.providers != nil
    assert FakeAcp.find(context.providers, "opencode") == nil
    context
  end

  step "the thread runs OpenCode with approval required", context do
    context
    |> FakeAcp.install("opencode", %{}, enabled: true)
    |> FakeAcp.thread("Work", "approval-required")
  end

  step "the thread runs OpenCode with full access", context do
    context
    |> FakeAcp.install("opencode", %{}, enabled: true)
    |> FakeAcp.thread("Work", "full-access")
  end

  step "OpenCode asks to edit a file", context do
    context
    |> FakeAcp.send_message("please edit a file")
    |> Map.put(:expected_request, %{"kind" => "file-change"})
  end

  step "the request is granted without asking the user", context do
    state = FakeAcp.await_run(context, "completed")
    assert HalC2.StreamState.list(state, "runtime-request") == []

    assert [%{"result" => %{"outcome" => %{"outcome" => "selected", "optionId" => "once"}}}] =
             FakeAcp.answers(context)

    context
  end

  step "OpenCode is picked for text generation", context do
    context = FakeAcp.install(context, "opencode", %{}, enabled: true)

    FakeAcp.settings(
      &Map.put(&1, "textGenerationModelSelection", %{
        "instanceId" => "opencode",
        "model" => "fake/one"
      })
    )

    context
  end

  step "the user connected a new upstream provider in OpenCode", context do
    context = FakeAcp.install(context, "opencode", models(@connected), enabled: true)
    assert [_, _] = FakeAcp.probe("opencode")["models"]
    {_, context} = FakeAcp.open_config(context)

    FakeAcp.configure(context, fn config ->
      Map.merge(
        config,
        models(@connected ++ [{"google/gemini-2.5-pro", "Google/Gemini 2.5 Pro"}])
      )
    end)
  end

  step "the new provider's models are offered", context do
    {providers, context} =
      FakeAcp.await_providers(context, fn providers ->
        match?(%{"models" => [_, _, _]}, FakeAcp.find(providers, "opencode"))
      end)

    models = FakeAcp.find(providers, "opencode")["models"]

    assert %{"name" => "Gemini 2.5 Pro", "subProvider" => "Google"} =
             Enum.find(models, &(&1["slug"] == "google/gemini-2.5-pro"))

    context
  end

  # --- version gate and compatibility ---

  step "the installed OpenCode is older than 1.14.19", context do
    FakeAcp.install(context, "opencode", Map.put(models(@connected), "version", "1.14.10"))
  end

  step "OpenCode is shown as too old with the version to upgrade to", context do
    {providers, context} =
      FakeAcp.await_providers(
        context,
        &match?(%{"status" => "error"}, FakeAcp.find(&1, "opencode"))
      )

    opencode = FakeAcp.find(providers, "opencode")
    assert opencode["message"] == "OpenCode v1.14.10 is too old. Upgrade to v1.14.19 or newer."
    assert opencode["models"] == []
    context
  end

  step ~r/^OpenCode (?<version>1\.14\.\d+) is installed$/, %{args: [version]} = context do
    FakeAcp.install(context, "opencode", Map.put(models(@connected), "version", version),
      enabled: true
    )
  end

  step "the MC checks its providers", context do
    Map.put(context, :entry, FakeAcp.probe(context.provider))
  end

  step "OpenCode is reported as a known broken version for this HAL-C2 release", context do
    assert %{"status" => "broken", "message" => message} = context.entry["compatibilityAdvisory"]
    assert message =~ "known to be incompatible with this HAL-C2 release"
    context
  end

  step "the user is told to use OpenCode 1.14.19 or newer", context do
    advisory = context.entry["compatibilityAdvisory"]
    assert advisory["recommendedRange"] == ">=1.14.19"
    assert advisory["message"] =~ "Use >=1.14.19."
    context
  end

  step "OpenCode carries no compatibility warning", context do
    assert %{"status" => "unknown", "message" => nil} = context.entry["compatibilityAdvisory"]
    assert context.entry["status"] == "ready"
    context
  end

  # --- version ---

  # OpenCode's `initialize` names no agentInfo version.
  step "the opencode command prints no version", context do
    FakeAcp.install(context, "opencode", Map.put(models(@connected), "version", nil),
      enabled: true
    )
  end

  step "OpenCode says it could not determine the version and that 1.14.19 or newer is required",
       context do
    opencode = FakeAcp.find(context.providers, "opencode")
    assert opencode["status"] == "error"
    assert opencode["models"] == []

    assert opencode["message"] ==
             "HAL-C2 could not determine the OpenCode version. OpenCode v1.14.19 or newer is required."

    context
  end

  # --- no upstream providers ---

  step "OpenCode has no upstream providers connected", context do
    FakeAcp.install(context, "opencode", %{"configOptions" => []}, enabled: true)
  end

  step "OpenCode is shown with a warning that no providers are connected", context do
    opencode = FakeAcp.find(context.providers, "opencode")
    assert opencode["status"] == "warning"
    assert opencode["message"] =~ "did not report any connected upstream providers"
    context
  end

  # --- cached models through an empty startup probe ---------------------------------

  step "the MC restarts with a saved list of OpenCode models", context do
    context = FakeAcp.install(context, "opencode", models(@connected), enabled: true)
    assert FakeAcp.probe("opencode")["status"] == "ready"

    # What the MC knew of OpenCode in memory goes with it, as a real restart's does.
    mc = HalC2.Test.Mc.restart(context.mc, fn -> HalC2.Acp.forget("opencode") end)
    %{context | mc: mc, clients: %{}}
  end

  step "OpenCode is running but reports no models yet", context do
    # A cold OpenCode: its model option lists nothing until its providers load.
    FakeAcp.configure(context, fn config ->
      update_in(config, ["configOptions"], fn [model] -> [%{model | "options" => []}] end)
    end)

    Map.put(context, :entry, FakeAcp.probe("opencode"))
  end

  step "the user can still choose the saved models", context do
    saved = Enum.map(@connected, &elem(&1, 0))
    assert Enum.map(context.entry["models"], & &1["slug"]) == saved
    assert context.entry["status"] == "warning"
    assert context.entry["message"] =~ "has not listed its models yet"

    {_, context} =
      FakeAcp.await_providers(context, fn providers ->
        Enum.map(FakeAcp.find(providers, "opencode")["models"], & &1["slug"]) == saved
      end)

    # A thread on one of them runs it.
    context =
      context
      |> FakeAcp.thread(@thread, "full-access", %{
        "modelSelection" => %{"instanceId" => "opencode", "model" => "anthropic/claude-sonnet-4"}
      })
      |> FakeAcp.send_message("hello OpenCode")

    FakeAcp.await_run(context, "completed")

    assert Enum.any?(
             FakeAcp.received(context, "session/set_config_option"),
             &(&1["params"]["configId"] == "model" and
                 &1["params"]["value"] == "anthropic/claude-sonnet-4")
           )

    # The session's empty list did not take them away.
    assert Enum.map(FakeAcp.entry("opencode")["models"], & &1["slug"]) == saved
    context
  end

  step "an OpenCode 2 instance previously loaded a model catalog", context do
    context =
      FakeAcp.install(context, "opencode", Map.put(models(@connected), "version", "2.6.7"),
        enabled: true
      )

    loaded = FakeAcp.probe("opencode")
    assert loaded["status"] == "ready"
    assert Enum.map(loaded["models"], & &1["slug"]) == Enum.map(@connected, &elem(&1, 0))
    Map.put(context, :loaded, loaded["models"])
  end

  # OpenCode 2 gives its model list five seconds inside `session/new`, then answers with
  # none.
  step "its server starts slowly and listing models takes longer than 5 seconds", context do
    FakeAcp.configure(context, fn config ->
      config
      |> update_in(["configOptions"], fn [model] -> [%{model | "options" => []}] end)
      |> Map.put("delaysMs", %{"session/new" => 5_100})
    end)

    Map.put(context, :entry, FakeAcp.probe("opencode"))
  end

  step "the status check falls back to the previously loaded model catalog instead of failing with an empty list",
       context do
    # The check did ask OpenCode again, on sessions that answered late with none.
    assert length(FakeAcp.received(context, "session/new")) >= 2
    assert context.entry["models"] == context.loaded
    assert context.entry["status"] == "warning"
    assert context.entry["message"] =~ "has not listed its models yet"
    context
  end

  # --- models that come with OpenCode 2's plugins ---

  # What OpenCode 2 answers `session/new` with until its plugins brought their models:
  # an empty list, or since 2.4 an error.
  @catalog_not_ready %{
    "code" => -32_603,
    "message" => "No models are available",
    "data" => %{"errorName" => "CatalogNotReady"}
  }

  step "OpenCode 2 starts and initially returns no models while plugins are activating",
       context do
    %{"configOptions" => [model]} = config = models(@connected)

    FakeAcp.install(
      context,
      "opencode",
      Map.merge(config, %{
        "version" => "2.4.5",
        "sessionNewFirst" => [
          %{"error" => @catalog_not_ready},
          %{"configOptions" => [%{model | "options" => []}]}
        ]
      }),
      enabled: true
    )
  end

  step "the MC loads models for OpenCode", context do
    Map.put(context, :entry, FakeAcp.probe("opencode"))
  end

  step "the MC retries briefly until plugin activation finishes and populates the available models",
       context do
    listed = Enum.map(@connected, &elem(&1, 0))
    assert context.entry["status"] == "ready"
    assert Enum.map(context.entry["models"], & &1["slug"]) == listed
    # The one agent it started was asked until it listed them, and not again.
    asked = length(FakeAcp.received(context, "session/new"))
    assert asked == 3

    {_, context} =
      FakeAcp.await_providers(context, fn providers ->
        Enum.map(FakeAcp.find(providers, "opencode")["models"], & &1["slug"]) == listed
      end)

    # Plugins that never bring any: the asking ends, and the list says it is empty.
    HalC2.Acp.forget("opencode")
    HalC2.Acp.SavedModels.delete("opencode")

    FakeAcp.configure(
      context,
      &Map.put(&1, "sessionNewFirst", List.duplicate(%{"error" => @catalog_not_ready}, 20))
    )

    empty = FakeAcp.probe("opencode")
    assert empty["status"] == "warning"
    assert empty["models"] == []
    assert empty["message"] =~ "did not report any connected upstream providers"
    assert length(FakeAcp.received(context, "session/new")) == asked + 4
    context
  end

  # --- approvals ---

  step ~r/^the thread runs OpenCode in (?<mode>approval required|auto-accept edits|full access)$/,
       %{args: [mode]} = context do
    context
    |> FakeAcp.install("opencode", %{}, enabled: true)
    |> FakeAcp.thread("Work", String.replace(mode, " ", "-"))
  end

  # The tools OpenCode asks about that never wait on an approval, as its ACP
  # mode asks for them (by tool name).
  @free_tools %{
    "ask the user a question" => %{"name" => "question", "title" => "question", "kind" => "other"},
    "search file names" => %{
      "name" => "glob",
      "title" => "glob",
      "kind" => "search",
      "rawInput" => %{"pattern" => "*.ex"}
    },
    "search file contents" => %{
      "name" => "grep",
      "title" => "grep",
      "kind" => "search",
      "rawInput" => %{"pattern" => "TODO"}
    },
    "use the language server" => %{
      "name" => "lsp",
      "title" => "lsp",
      "kind" => "other",
      "rawInput" => %{"operation" => "hover"}
    },
    "update its to-do list" => %{"name" => "todowrite", "title" => "todowrite", "kind" => "other"},
    "start a subagent" => %{
      "name" => "task",
      "title" => "task",
      "kind" => "other",
      "rawInput" => %{"description" => "Look around", "prompt" => "find the bug"}
    },
    "load a skill" => %{
      "name" => "skill",
      "title" => "skill",
      "kind" => "other",
      "rawInput" => %{"name" => "greet"}
    }
  }

  step ~r/^OpenCode wants to (?<action>.+)$/, %{args: [action]} = context do
    action = String.trim(action)

    context =
      case @free_tools[action] do
        nil ->
          context

        call ->
          FakeAcp.configure(context, fn config ->
            Map.update(
              config,
              "turns",
              [],
              &[
                %{
                  "match" => "please #{action}",
                  "steps" => [
                    %{"permission" => Map.put(call, "toolCallId", "free-1")},
                    %{"text" => "Done."}
                  ]
                }
                | &1
              ]
            )
          end)
      end

    FakeAcp.send_message(context, "please #{action}")
  end

  step "OpenCode asked to run a command", context do
    context =
      context
      |> FakeAcp.install("opencode", %{}, enabled: true)
      |> FakeAcp.thread("Work", "approval-required")
      |> FakeAcp.send_message("please run a command")

    Map.put(context, :request, FakeAcp.await_request(context))
  end

  step "OpenCode runs it this time only", context do
    FakeAcp.await_run(context, "completed")
    assert [%{"result" => %{"outcome" => %{"optionId" => "once"}}}] = FakeAcp.answers(context)

    # The next time it asks again.
    context = FakeAcp.send_message(context, "please run a command")
    request = FakeAcp.await_request(context)
    refute request["id"] == context.request["id"]
    assert request["kind"] == "command"
    context
  end

  step "OpenCode runs matching commands without asking again", context do
    FakeAcp.await_run(context, "completed")
    assert [%{"result" => %{"outcome" => %{"optionId" => "always"}}}] = FakeAcp.answers(context)

    context = FakeAcp.send_message(context, "please run a command")
    state = FakeAcp.await_runs(context, 2)
    assert Enum.all?(HalC2.StreamState.list(state, "run"), &(&1["status"] == "completed"))

    refute Enum.any?(
             HalC2.StreamState.list(state, "runtime-request"),
             &(&1["status"] == "pending")
           )

    assert [_, %{"result" => %{"outcome" => %{"outcome" => "selected"}}}] =
             FakeAcp.answers(context)

    context
  end

  step "OpenCode does not run it", context do
    FakeAcp.await_run(context, "completed")
    assert [%{"result" => %{"outcome" => %{"optionId" => "reject"}}}] = FakeAcp.answers(context)
    context
  end

  # --- models: variants and agents ---------------------------------------------------

  # `opencode acp`'s session options: the current model's reasoning variants
  # (`effort`, with "default" for none) and the primary agents (`mode`).
  defp with_options(config) do
    Map.update!(config, "configOptions", fn options ->
      options ++
        [
          %{
            "id" => "effort",
            "name" => "Effort",
            "category" => "thought_level",
            "type" => "select",
            "currentValue" => "default",
            "options" => for(v <- ~w(default low medium high), do: %{"value" => v, "name" => v})
          },
          %{
            "id" => "mode",
            "name" => "Mode",
            "category" => "mode",
            "type" => "select",
            "currentValue" => "build",
            "options" => for(v <- ~w(build plan), do: %{"value" => v, "name" => v})
          }
        ]
    end)
  end

  step "the user opens the options for an OpenCode model", context do
    context =
      FakeAcp.install(context, "opencode", with_options(models(@connected)), enabled: true)

    {providers, context} =
      FakeAcp.await_providers(context, fn providers ->
        match?(%{"models" => [_ | _]}, FakeAcp.find(providers, "opencode"))
      end)

    model =
      Enum.find(FakeAcp.find(providers, "opencode")["models"], &(&1["slug"] == "openai/gpt-5"))

    Map.put(
      context,
      :options,
      Map.new(model["capabilities"]["optionDescriptors"], &{&1["id"], &1})
    )
  end

  step "the model's reasoning variants are offered", context do
    assert %{
             "label" => "Reasoning",
             "type" => "select",
             "currentValue" => "medium",
             "options" => options
           } =
             context.options["variant"]

    assert options == [
             %{"id" => "low", "label" => "Low"},
             %{"id" => "medium", "label" => "Medium", "isDefault" => true},
             %{"id" => "high", "label" => "High"}
           ]

    context
  end

  step "OpenCode's primary agents are offered with {string} as the default",
       %{args: [default]} = context do
    assert %{"label" => "Agent", "currentValue" => ^default, "options" => options} =
             context.options["agent"]

    assert Enum.map(options, & &1["id"]) == ["build", "plan"]
    assert [%{"id" => ^default, "label" => "Build"}] = Enum.filter(options, & &1["isDefault"])
    context
  end

  # --- plan mode --------------------------------------------------------------------

  step "the user switches an OpenCode thread to plan mode", context do
    context =
      context
      |> FakeAcp.install("opencode", with_options(models(@connected)), enabled: true)
      |> FakeAcp.thread()

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.interaction-mode.set",
        "commandId" => "cmd-plan-#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, context.thread),
        "interactionMode" => "plan"
      })

    context = FakeAcp.send_message(context, "plan the checkout")
    FakeAcp.await_run(context, "completed")
    context
  end

  step "the turn runs with OpenCode's plan agent", context do
    # The plan agent is chosen on the session before the prompt goes out.
    methods =
      for %{"recv" => %{"method" => method} = msg} <- FakeAcp.log(context),
          method in ["session/set_config_option", "session/prompt"],
          do: {method, msg["params"]["configId"], msg["params"]["value"]}

    assert {_, [{"session/prompt", _, _} | _]} =
             Enum.split_while(methods, &(&1 != {"session/set_config_option", "mode", "plan"}))
             |> then(fn {before, [_ | rest]} -> {before, rest} end)

    refute Enum.any?(methods, &match?({"session/set_config_option", "mode", "build"}, &1))
    context
  end

  # --- external server --------------------------------------------------------------

  # A server elsewhere, played by a small HTTP fake of OpenCode's `/provider` route,
  # set on the instance with its password.
  defp external(context, password, respond) do
    {url, log} =
      HalC2.Test.FakeHttp.start(%{
        "/provider" => fn conn ->
          expected = "Basic " <> Base.encode64("opencode:secret")

          if Plug.Conn.get_req_header(conn, "authorization") == [expected],
            do: respond.(conn),
            else: {401, %{"error" => "unauthorized"}}
        end
      })

    server(context, url, password) |> Map.put(:server_log, log)
  end

  defp server(context, url, password) do
    context = FakeAcp.install(context, "opencode", models(@connected), enabled: true)

    FakeAcp.settings(fn settings ->
      update_in(
        settings,
        ["providers", "opencode"],
        &Map.merge(&1, %{"serverUrl" => url, "serverPassword" => password})
      )
    end)

    Map.put(context, :server_url, url)
  end

  defp inventory(_conn),
    do:
      {200,
       %{
         "all" => [
           %{
             "id" => "anthropic",
             "name" => "Anthropic",
             "models" => %{
               "claude-sonnet-4" => %{"id" => "claude-sonnet-4", "name" => "Claude Sonnet 4"}
             }
           }
         ],
         "connected" => ["anthropic"],
         "default" => %{}
       }}

  step "the OpenCode instance points at a server with the wrong password", context do
    external(context, "wrong", &inventory/1)
  end

  step "the OpenCode instance points at a server that is not running", context do
    # A port nothing listens on.
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)
    server(context, "http://127.0.0.1:#{port}", nil)
  end

  step "the OpenCode instance uses an external server", context do
    external(context, "secret", &inventory/1)
  end

  step "the user clears the server URL", context do
    {%{"settings" => settings, "version" => version}, context} =
      World.call!(context, "hal-c2.readSettings")

    settings =
      update_in(
        settings,
        ["providers", "opencode"],
        &Map.drop(&1, ["serverUrl", "serverPassword"])
      )

    {_, context} =
      World.call!(context, "hal-c2.writeSettings", %{"settings" => settings, "version" => version})

    context
  end

  step "OpenCode threads run on a local OpenCode again", context do
    # The inventory comes from the local `opencode acp` again, not the server's.
    {_, context} =
      FakeAcp.await_providers(context, fn providers ->
        slugs =
          for model <- FakeAcp.find(providers, "opencode")["models"] || [], do: model["slug"]

        Enum.sort(slugs) == ["anthropic/claude-sonnet-4", "openai/gpt-5"]
      end)

    served = length(HalC2.Test.FakeHttp.requests(context.server_log))

    context =
      context
      |> Map.put(:provider, "opencode")
      |> FakeAcp.thread("Work", "full-access", %{
        "modelSelection" => %{"instanceId" => "opencode", "model" => "openai/gpt-5"}
      })
      |> FakeAcp.send_message("fix the bug")

    FakeAcp.await_run(context, "completed")
    assert [_ | _] = FakeAcp.received(context, "session/prompt", "opencode")
    assert length(HalC2.Test.FakeHttp.requests(context.server_log)) == served
    context
  end

  step "OpenCode says the server rejected authentication and to check the URL and password",
       context do
    opencode = FakeAcp.find(context.providers, "opencode")
    assert opencode["status"] == "error"
    assert opencode["installed"] == true

    assert opencode["message"] ==
             "OpenCode server rejected authentication. Check the server URL and password."

    # It asked the server, as the `opencode` user with the configured password.
    assert [%{"authorization" => auth} | _] = HalC2.Test.FakeHttp.requests(context.server_log)
    assert auth == "Basic " <> Base.encode64("opencode:wrong")
    context
  end

  step "OpenCode says it could not reach the server at that URL", context do
    opencode = FakeAcp.find(context.providers, "opencode")
    assert opencode["status"] == "error"

    assert opencode["message"] ==
             "Couldn't reach the configured OpenCode server at #{context.server_url}. Check that the server is running and the URL is correct."

    context
  end

  # --- the server password as a secret ------------------------------------------------

  @marker "••••••"

  defp settings_file, do: Path.join(HalC2.Paths.config_dir(), "settings.json")

  defp password_file,
    do:
      Path.join([
        HalC2.Paths.data_dir(),
        "secrets",
        "server-password-#{Base.url_encode64("provider-opencode", padding: false)}.bin"
      ])

  # The settings watchers were last told, once they say what `done?` waits for.
  defp told_settings(done?) do
    receive do
      {:hal_c2_settings, _, settings} ->
        if done?.(settings), do: settings, else: told_settings(done?)
    after
      5_000 -> flunk("the settings watchers were not told")
    end
  end

  step "the user saved a password for the external OpenCode server", context do
    context = external(context, "secret", &inventory/1)
    :ok = HalC2.Settings.watch(self())
    context
  end

  step "a client reads the settings or is told they changed", context do
    {%{"settings" => settings, "version" => version}, context} =
      World.call!(context, "hal-c2.readSettings")

    # Another setting saved as a client saves: the document it read, sent back.
    {_, context} =
      World.call!(context, "hal-c2.writeSettings", %{
        "settings" => Map.put(settings, "confirmThreadDelete", false),
        "version" => version
      })

    told = told_settings(&(&1["confirmThreadDelete"] == false))
    Map.merge(context, %{read_settings: settings, told_settings: told})
  end

  step "the password is not in what it receives, only that one is stored", context do
    for settings <- [context.read_settings, context.told_settings] do
      assert get_in(settings, ["providers", "opencode", "serverPassword"]) == @marker
      refute JSON.encode!(settings) =~ "secret"
    end

    context
  end

  step "the password is not written to the settings file", context do
    refute File.read!(settings_file()) =~ "secret"
    assert File.read!(password_file()) == "secret"
    context
  end

  step "saving other settings keeps the stored password", context do
    assert context.told_settings["confirmThreadDelete"] == false
    assert File.read!(password_file()) == "secret"
    # The server is still asked with it.
    requests = length(HalC2.Test.FakeHttp.requests(context.server_log))

    {{:ok, %{"providers" => providers}}, context} =
      World.call_keeping(context, "server.refreshProviders", %{
        "instanceId" => "opencode",
        "refreshModels" => true
      })

    assert FakeAcp.find(providers, "opencode")["status"] != "error"

    assert [%{"authorization" => auth} | _] =
             HalC2.Test.FakeHttp.requests(context.server_log) |> Enum.drop(requests)

    assert auth == "Basic " <> Base.encode64("opencode:secret")
    context
  end

  step "the settings file holds the OpenCode server password in plain text", context do
    context = external(context, "secret", &inventory/1)
    path = settings_file()

    # As an older MC wrote it, while this one is stopped ("the MC reads the settings").
    Map.put(context, :while_stopped, fn ->
      File.rm(password_file())
      settings = JSON.decode!(File.read!(path))

      File.write!(
        path,
        JSON.encode!(put_in(settings, ["providers", "opencode", "serverPassword"], "secret"))
      )
    end)
  end

  step "the password is kept in the secret store and removed from the settings file", context do
    assert get_in(HalC2.Settings.settings(), ["providers", "opencode", "serverPassword"]) ==
             @marker

    assert File.read!(password_file()) == "secret"
    refute File.read!(settings_file()) =~ "secret"
    context
  end

  step "OpenCode still reaches the external server with it", context do
    requests = length(HalC2.Test.FakeHttp.requests(context.server_log))

    {reply, context} =
      World.call_keeping(context, "server.refreshProviders", %{
        "instanceId" => "opencode",
        "refreshModels" => true
      })

    assert {:ok, %{"providers" => providers}} = reply
    opencode = FakeAcp.find(providers, "opencode")
    refute opencode["status"] == "error", inspect(opencode)

    assert [%{"authorization" => auth} | _] =
             HalC2.Test.FakeHttp.requests(context.server_log) |> Enum.drop(requests)

    assert auth == "Basic " <> Base.encode64("opencode:secret")
    context
  end

  # --- OpenCode Go limits -------------------------------------------------------------

  step "OpenCode is signed in to OpenCode Go and runs locally", context do
    {url, log} =
      HalC2.Test.FakeHttp.start(%{
        "/zen/go/v1/usage" =>
          {200,
           %{
             "usage" => %{
               "rolling" => %{"percent" => 12.5, "resetsAt" => "2026-09-26T15:00:00Z"},
               "weekly" => %{"percent" => 40, "resetsAt" => "2026-09-30T00:00:00Z"},
               "monthly" => %{"percent" => 75, "resetsAt" => "2026-10-01T00:00:00Z"}
             }
           }}
      })

    Application.put_env(:hal_c2, :opencode_go_usage_url, url <> "/zen/go/v1/usage")
    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:hal_c2, :opencode_go_usage_url) end)
    auth = JSON.encode!(%{"opencode-go" => %{"type" => "api", "key" => "go-key"}})

    context
    |> FakeAcp.install("opencode", models(@connected), enabled: true)
    |> tap(fn _ ->
      FakeAcp.settings(
        &Map.put(&1, "providerInstances", %{
          "opencode" => %{
            "driver" => "opencode",
            "environment" => [%{"name" => "OPENCODE_AUTH_CONTENT", "value" => auth}]
          }
        })
      )
    end)
    |> Map.put(:usage_log, log)
  end

  step "OpenCode Go shows its session, weekly and monthly windows", context do
    assert %{"windows" => windows} = FakeAcp.find(context.providers, "opencode")["usageLimits"]

    assert windows == [
             %{
               "id" => "go_rolling",
               "kind" => "session",
               "label" => "Go · Session",
               "usedPercent" => 12.5,
               "resetsAt" => "2026-09-26T15:00:00.000Z",
               "windowDurationMins" => 300
             },
             %{
               "id" => "go_weekly",
               "kind" => "weekly",
               "label" => "Go · Weekly",
               "usedPercent" => 40,
               "resetsAt" => "2026-09-30T00:00:00.000Z",
               "windowDurationMins" => 10_080
             },
             %{
               "id" => "go_monthly",
               "kind" => "monthly",
               "label" => "Go · Monthly",
               "usedPercent" => 75,
               "resetsAt" => "2026-10-01T00:00:00.000Z"
             }
           ]

    # Read with OpenCode's own Go key.
    # A Given may have asked before it.
    requests =
      context.usage_log |> HalC2.Test.FakeHttp.requests() |> Enum.drop(context[:asked] || 0)

    assert requests != []
    assert Enum.all?(requests, &(&1["authorization"] == "Bearer go-key"))
    context
  end

  step "OpenCode's limits are shown as unsupported", context do
    assert %{"windows" => [], "unavailable" => %{"reason" => "unsupported"}} =
             FakeAcp.find(context.providers, "opencode")["usageLimits"]

    context
  end

  # --- a model leaving the catalog --------------------------------------------------

  @gone "openai/gpt-4o"

  step "an OpenCode thread uses a model that OpenCode no longer lists", context do
    context
    |> FakeAcp.install("opencode", Map.put(models(@connected), "rejectUnknownModels", true),
      enabled: true
    )
    |> FakeAcp.thread("Work", "full-access", %{
      "modelSelection" => %{"instanceId" => "opencode", "model" => @gone}
    })
  end

  step "the thread still shows its model", context do
    {providers, context} =
      FakeAcp.await_providers(context, fn providers ->
        match?(%{"models" => [_ | _]}, FakeAcp.find(providers, "opencode"))
      end)

    opencode = FakeAcp.find(providers, "opencode")
    refute Enum.any?(opencode["models"], &(&1["slug"] == @gone))

    thread_id = World.thread_id(context, context.thread)
    row = World.await_row(thread_id, & &1)
    assert %{"instanceId" => "opencode", "model" => @gone} = row["modelSelection"]
    context
  end

  step "if OpenCode rejects the model the user can pick another and retry", context do
    thread_id = World.thread_id(context, context.thread)
    context = FakeAcp.send_message(context, "fix the bug")
    state = FakeAcp.await_run(context, "failed")

    assert [%{"lastError" => error}] = HalC2.StreamState.list(state, "provider-session")
    assert error =~ "the model #{@gone} is no longer offered"
    assert error =~ "Pick another model"

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.model-selection.set",
        "commandId" => "cmd-model-#{System.unique_integer([:positive])}",
        "threadId" => thread_id,
        "modelSelection" => %{"instanceId" => "opencode", "model" => "anthropic/claude-sonnet-4"}
      })

    context = FakeAcp.send_message(context, "fix the bug")
    state = FakeAcp.await_runs(context, 2)

    assert ["failed", "completed"] =
             state
             |> HalC2.StreamState.list("run")
             |> Enum.sort_by(& &1["ordinal"])
             |> Enum.map(& &1["status"])

    assert Enum.any?(
             FakeAcp.received(context, "session/set_config_option"),
             &(&1["params"]["configId"] == "model" and
                 &1["params"]["value"] == "anthropic/claude-sonnet-4")
           )

    context
  end

  # OpenCode has no background tasks: what its turn left running ends with it.
  step "OpenCode ends a turn with a command still running", context do
    turn = %{
      "match" => "leave a command running",
      "steps" => [
        %{
          "update" => %{
            "sessionUpdate" => "tool_call",
            "toolCallId" => "cmd-bg",
            "title" => "npm run dev",
            "kind" => "execute",
            "status" => "in_progress",
            "rawInput" => %{"command" => "npm run dev"}
          }
        },
        %{"text" => "Started it."}
      ]
    }

    context =
      context
      |> FakeAcp.install("opencode", %{"turns" => [turn | FakeAcp.turns()]}, enabled: true)
      |> FakeAcp.thread(@thread)
      |> FakeAcp.send_message("leave a command running")

    FakeAcp.await_run(context, "completed")
    context
  end

  step "an OpenCode turn is running", context do
    running(context)
  end

  defp running(context) do
    context =
      context |> World.fake_providers() |> World.launch_on(@thread, "opencode", "wait for me")

    World.await_running(context, @thread)
    # The shared follow-up step sends to `running.thread` outside the provider features.
    Map.put(context, :running, %{thread: World.thread_id(context, @thread)})
  end

  # OpenCode on its Claude provider: the turn runs as any other, on an Anthropic model.
  step "an OpenCode turn is running on OpenCode's Claude provider", context do
    running(context)
  end

  # OpenCode 2 fails the prompt with the step's error, naming its kind in `data.errorName`.
  step ~r/^OpenCode stops it for (?<reason>an exhausted quota|a rate limit)$/,
       %{args: [reason]} = context do
    {name, message} =
      case reason do
        "an exhausted quota" -> {"provider.quota", "Quota exceeded for this model."}
        "a rate limit" -> {"provider.rate-limit", "Rate limit exceeded. Try again shortly."}
      end

    fail_waiting(context, %{
      "code" => -32603,
      "message" => message,
      "data" => %{"service" => "session", "errorName" => name}
    })
  end

  # A Claude plan limit reaches OpenCode as a provider error with Claude's own message.
  step ~r/^OpenCode fails it with "(?<message>[^"]+)"$/, %{args: [message]} = context do
    fail_waiting(context, %{
      "code" => -32603,
      "message" => message,
      "data" => %{"service" => "session", "errorName" => "provider.unknown"}
    })
  end

  step "the turn shows it hit a usage limit, not a provider error", context do
    row = limited(context)
    assert row["lastError"] =~ "exceeded"
    Map.put(context, :limited, row)
  end

  step "no reset time is given", context do
    assert context.limited["usageLimitResetAt"] == nil
    context
  end

  step "the turn shows it hit a usage limit that resets at {word}", %{args: [at]} = context do
    {:ok, reset, _} = DateTime.from_iso8601(at)
    {:ok, shown, _} = DateTime.from_iso8601(limited(context)["usageLimitResetAt"])
    assert DateTime.compare(shown, reset) == :eq
    context
  end

  step "the turn shows it hit a usage limit with no reset time given", context do
    assert limited(context)["usageLimitResetAt"] == nil
    context
  end

  # Fails the running fake's waiting prompt with `error` (see fake_acp.py).
  # The signal needs the fake's pid, which it notes in `.waiting` before
  # sending the running command's update: that update on the thread's stream
  # is the receipt that the pid is there (the run can read running sooner).
  defp fail_waiting(context, error) do
    await_waiting(context)
    trace = context.fakes.logs["acp"]
    File.write!(trace <> ".stop", JSON.encode!(error))
    {_, 0} = System.cmd("kill", ["-USR1", File.read!(trace <> ".waiting")])
    context
  end

  defp await_waiting(context) do
    World.await_stream(context.running.thread, fn state ->
      Enum.any?(
        StreamState.list(state, "turn-item"),
        &(match?(%{"type" => "command_execution", "status" => "running"}, &1) and
            String.trim(&1["output"] || "") == "a.txt")
      )
    end)

    context
  end

  defp limited(context) do
    World.await_row(context.running.thread, &(&1["lastErrorClass"] == "usage_limit"))
  end

  # OpenCode ends (or fails) the turn's loop as the steer lands, and answers it in a
  # loop of its own.
  step ~r/^an OpenCode turn is running that (?<how>ends|fails) as it is steered$/,
       %{args: [how]} = context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "opencode", "wait, it #{how} as steered")

    World.await_running(context, @thread)

    context
    |> Map.put(:running, %{thread: World.thread_id(context, @thread)})
    |> Map.put(:thread, @thread)
  end

  # A steer, as the composer sends one into the running turn. Its text says how the
  # fake answers it: "never answered", "keeps working" (a loop that runs until the
  # turn is stopped or steered again), "its loop fails".
  step "the user steers the OpenCode turn with {string}", %{args: [text]} = context do
    {{:ok, _}, context} =
      World.dispatch(context, %{
        "type" => "message.dispatch",
        "threadId" => context.running.thread,
        "messageId" => "steer-#{System.unique_integer([:positive])}",
        "text" => text,
        "attachments" => [],
        "dispatchMode" => %{"type" => "start_immediately"},
        "deliveryIntent" => "steer"
      })

    context
  end

  # The steer's own loop started, after the turn's prompt answered: its message is
  # there and the turn still runs.
  step "OpenCode answers the turn's prompt and the message in a loop of its own", context do
    World.await_value(context, @thread, fn state ->
      Enum.any?(StreamState.list(state, "message"), &String.contains?(&1["id"], ":msg-steer"))
    end)

    World.await_runs(context, @thread, ["running"])
    context
  end

  step "the OpenCode turn is interrupted", context do
    World.await_runs(context, @thread, ["interrupted"])
    context
  end

  # The steer's loop ran last, so its failure is the turn's.
  step "the OpenCode turn fails with {string}", %{args: [error]} = context do
    World.await_runs(context, @thread, ["failed"])

    assert Enum.any?(
             StreamState.list(World.stream(context, @thread), "provider-session"),
             &(&1["lastError"] == error)
           )

    context
  end

  # A steer is a second `session/prompt` beside the turn's own. OpenCode fails this one and
  # works on, which is all an ACP agent says of a prompt it did not take.
  step "an OpenCode 1.x thread is actively running a turn", context do
    context =
      context |> World.fake_providers() |> World.launch_on(@thread, "opencode", "wait for me")

    World.await_running(context, @thread)
    Map.put(context, :running, %{thread: World.thread_id(context, @thread)})
  end

  step "a steer prompt fails to dispatch to the session", context do
    {{:ok, _}, context} =
      World.dispatch(context, %{
        "type" => "message.dispatch",
        "threadId" => context.running.thread,
        "messageId" => "steer-refused",
        "text" => "this one is refused",
        "attachments" => [],
        "dispatchMode" => %{"type" => "start_immediately"},
        "deliveryIntent" => "steer"
      })

    # What OpenCode wrote after it refused the steer.
    World.await_stream(context.running.thread, fn state ->
      Enum.any?(StreamState.list(state, "message"), &String.contains?(&1["text"], "working on"))
    end)

    World.await_runs(context, @thread, ["running"])
    context
  end

  step "the idle hold is released and the turn finishes normally instead of staying stuck Working",
       context do
    trace = context.fakes.logs["acp"]
    File.write!(trace <> ".finish", "")
    {_, 0} = System.cmd("kill", ["-USR1", File.read!(trace <> ".waiting")])

    state = World.await_runs(context, @thread, ["completed"])

    assert Enum.any?(StreamState.list(state, "message"), &(&1["text"] =~ "late: done"))

    refute Enum.any?(StreamState.list(state, "provider-session"), & &1["lastError"])

    assert %{"status" => "completed", "ordinal" => 2} =
             World.finish_turn(context, @thread, "Carry on")

    context
  end

  # The MC talks to OpenCode over ACP, so its event stream is the agent's connection.
  step "an OpenCode turn is streaming", context do
    context =
      context |> World.fake_providers() |> World.launch_on(@thread, "opencode", "wait for me")

    World.await_running(context, @thread)
    World.await_provider_log(context, "acp", &(get_in(&1, ["in", "method"]) == "session/prompt"))
    context
  end

  # OpenCode's own pid, from its connection (never found by name).
  step "the event stream ends unexpectedly", context do
    [{runtime, _}] = Registry.lookup(HalC2.Acp.Registry, World.thread_id(context, @thread))
    os_pid = HalC2.Subprocess.os_pid(:sys.get_state(:sys.get_state(runtime).conn).sub)
    {_, 0} = System.cmd("kill", ["-9", Integer.to_string(os_pid)])
    context
  end

  step "the turn fails saying OpenCode was terminated by SIGKILL", context do
    state = World.await_runs(context, @thread, ["failed"])

    assert Enum.any?(
             StreamState.list(state, "provider-session"),
             &(&1["lastError"] ==
                 "OpenCode was terminated by SIGKILL. Retry the turn; if it keeps failing, check the provider and server logs.")
           )

    context
  end

  # The thread a provider feature's scenario started (`World.launch_on/5`).
  step "the thread takes the next message", context do
    assert %{"status" => "completed", "ordinal" => 2} =
             World.finish_turn(context, World.current_thread(context), "Carry on")

    context
  end

  # OpenCode's running loop takes a second `session/prompt` into the turn.
  step "OpenCode receives the message during the running turn", context do
    World.await_provider_log(
      context,
      "acp",
      &(get_in(&1, ["in", "method"]) == "session/prompt" and
          get_in(&1, ["in", "params", "prompt"]) == [
            %{"type" => "text", "text" => "look here instead"}
          ])
    )

    World.await_runs(context, @thread, ["completed"])
    assert "steered: look here instead" in World.replies(context, @thread)
    context
  end

  # The turn waits for the steer's own loop, so its answer is recorded in the turn.
  step "OpenCode's answer to the message is the turn's", context do
    World.await_runs(context, @thread, ["completed"])
    assert "steered: look here instead" in World.replies(context, @thread)
    context
  end

  # OpenCode names the command, and sends its output, only in in-progress updates.
  step "the running command reads {string} with the output {string}",
       %{args: [input, output]} = context do
    World.await_stream(World.thread_id(context, @thread), fn state ->
      Enum.any?(
        StreamState.list(state, "turn-item"),
        &(match?(%{"type" => "command_execution", "status" => "running", "input" => ^input}, &1) and
            String.trim(&1["output"]) == output)
      )
    end)

    context
  end

  # --- tool calls ------------------------------------------------------------------------

  # A tool as OpenCode's ACP mode reports it: announced by name with no input, then
  # running with its input, then done with `done`'s fields.
  defp opencode_tool(id, kind, name, input, done, locations \\ []) do
    [
      %{
        "sessionUpdate" => "tool_call",
        "toolCallId" => id,
        "title" => name,
        "kind" => kind,
        "status" => "pending",
        "rawInput" => %{},
        "locations" => locations
      },
      %{
        "sessionUpdate" => "tool_call_update",
        "toolCallId" => id,
        "status" => "in_progress",
        "rawInput" => input
      },
      Map.merge(%{"sessionUpdate" => "tool_call_update", "toolCallId" => id}, done)
    ]
  end

  defp completed(output, metadata \\ %{}),
    do: %{
      "status" => "completed",
      "content" => [%{"type" => "content", "content" => %{"type" => "text", "text" => output}}],
      "rawOutput" => %{"output" => output, "metadata" => metadata}
    }

  # `later`: scripted turns of their own for messages sent afterwards, `%{match => updates}`.
  defp run_tools(context, updates, later \\ %{}) do
    turns =
      for {match, updates} <- Map.put(later, "use the tools", updates),
          do: %{
            "match" => match,
            "steps" => Enum.map(updates, &%{"update" => &1}) ++ [%{"text" => "Done."}]
          }

    context =
      context
      |> FakeAcp.install("opencode", %{"turns" => turns ++ FakeAcp.turns()}, enabled: true)
      |> FakeAcp.thread(@thread)
      |> FakeAcp.send_message("use the tools")

    FakeAcp.await_run(context, "completed")
    context
  end

  defp tool_items(context, type) do
    World.thread_id(context, @thread)
    |> HalC2.Streams.state()
    |> StreamState.list("turn-item")
    |> Enum.filter(&(&1["type"] == type))
  end

  # --- approval kinds ---

  # What OpenCode asks before each kind of work: OpenCode 1 names the permission in
  # the title, OpenCode 2 names the tool doing it and the paths it reaches.
  @asks %{
    "edit, write or patch a file" => [
      %{"title" => "edit", "kind" => "edit", "locations" => [%{"path" => "src/app.ts"}]},
      %{
        "name" => "apply_patch",
        "title" => "src/app.ts",
        "kind" => "edit",
        "locations" => [%{"path" => "src/app.ts"}]
      }
    ],
    "read or search files" => [
      %{
        "name" => "read",
        "title" => ".env",
        "kind" => "read",
        "rawInput" => %{"filePath" => ".env"},
        "locations" => [%{"path" => ".env"}]
      },
      %{
        "name" => "grep",
        "title" => "TODO",
        "kind" => "search",
        "rawInput" => %{"pattern" => "TODO", "path" => "/srv/shared"},
        "locations" => [%{"path" => "/srv/shared"}]
      }
    ],
    "work outside the project folder" => [
      %{
        "title" => "external_directory",
        "kind" => "other",
        "rawInput" => %{"filepath" => "/srv/shared/notes.md", "parentDir" => "/srv/shared"}
      },
      %{
        "name" => "read",
        "title" => "/srv/shared/notes.md",
        "kind" => "read",
        "locations" => [%{"path" => "/srv/shared/notes.md"}]
      }
    ],
    "do anything else" => [
      %{"title" => "webfetch", "kind" => "other", "rawInput" => %{"url" => "https://x.dev"}},
      %{"name" => "webfetch", "title" => "https://x.dev", "kind" => "fetch"},
      %{"name" => "websearch", "title" => "opencode acp", "kind" => "other"}
    ],
    ~s(the "bash" permission without saying what for) => [
      %{"name" => "bash", "title" => "bash", "kind" => "execute"}
    ]
  }

  @kinds %{
    "a file change" => "file-change",
    "a file read" => "file-read",
    "a command" => "command"
  }

  step ~r/^OpenCode asks for (?:permission to (?<action>.+)|(?<permission>the "bash" permission without saying what for))$/,
       %{args: args} = context do
    what = Enum.find(args, &(&1 not in [nil, ""]))
    asks = Map.fetch!(@asks, what)

    steps =
      for {call, n} <- Enum.with_index(asks, 1),
          do: %{"permission" => Map.put(call, "toolCallId", "ask-#{n}")}

    context =
      FakeAcp.configure(context, fn config ->
        Map.update(
          config,
          "turns",
          [],
          &[%{"match" => "ask first", "steps" => steps ++ [%{"text" => "Done."}]} | &1]
        )
      end)

    context
    |> FakeAcp.send_message("ask first")
    |> Map.put(:asks, length(asks))
  end

  # Each ask is answered in turn; the next comes once the last was.
  defp approvals(context) do
    approvals =
      for _ <- 1..context.asks do
        request = FakeAcp.await_request(context)
        FakeAcp.respond(context, request["id"], %{"decision" => "accept"})

        World.await_stream(World.thread_id(context, @thread), fn state ->
          StreamState.get(state, "runtime-request")[request["id"]]["status"] != "pending"
        end)

        request
      end

    FakeAcp.await_run(context, "completed")
    approvals
  end

  step ~r/^the user is asked to approve (?<kind>a file change|a file read|a command)$/,
       %{args: [kind]} = context do
    cond do
      # Another agent's step says how its approvals are read.
      check = context[:approved_kind] ->
        check.(Map.fetch!(@kinds, kind))

      context[:provider] == "pi" ->
        request = FakeAcp.await_request(context)
        assert request["kind"] == if(kind == "a file change", do: "file-change", else: "command")

      true ->
        expected = Map.fetch!(@kinds, kind)

        assert Enum.map(approvals(context), & &1["kind"]) ==
                 List.duplicate(expected, context.asks)
    end

    context
  end

  step "the approval's text is {string}", %{args: [text]} = context do
    approvals(context)

    assert [%{"prompt" => ^text, "requestKind" => "command"}] =
             tool_items(context, "approval_request")

    context
  end

  # --- compaction ---

  # OpenCode 2 reports a compaction in the session's info (`opencode/compaction`).
  defp compaction(status, extra \\ %{}),
    do: %{
      "update" => %{
        "sessionUpdate" => "session_info_update",
        "_meta" => %{
          "opencode/compaction" => Map.merge(%{"status" => status, "messageId" => "msg_c"}, extra)
        }
      }
    }

  defp compacting(context, match, steps) do
    turns = [
      %{"match" => "hello", "steps" => [%{"text" => "Hi."}]},
      %{"match" => match, "steps" => steps}
    ]

    context
    |> FakeAcp.install("opencode", %{"turns" => turns}, enabled: true)
    |> FakeAcp.thread(@thread)
  end

  # A bare /compact on a thread with no conversation never reaches the provider
  # (mc/orchestration/runs.feature), so the thread gets one turn behind it first.
  defp with_a_turn_behind(context) do
    context
    |> FakeAcp.send_message("hello")
    |> tap(&FakeAcp.await_run(&1, "completed"))
  end

  step ~r{^the user sends "/compact" by itself to an OpenCode thread$}, context do
    context
    |> compacting("/compact", [compaction("started"), compaction("completed")])
    |> with_a_turn_behind()
    |> FakeAcp.send_message("/compact")
  end

  step "OpenCode summarizes its session", context do
    FakeAcp.await_run(context, "completed")
    # OpenCode runs a prompt of "/compact" alone as a compaction of the session.
    assert [_hello, %{"params" => %{"prompt" => [%{"type" => "text", "text" => "/compact"}]}}] =
             FakeAcp.received(context, "session/prompt")

    context
  end

  @summary_failure "The model could not summarize the conversation"

  step ~r{^the user sends "/compact" by itself and OpenCode cannot summarize the session$},
       context do
    context
    |> compacting("/compact", [
      compaction("started"),
      compaction("failed", %{"error" => @summary_failure}),
      %{"error" => %{"code" => -32603, "message" => @summary_failure}}
    ])
    |> with_a_turn_behind()
    |> FakeAcp.send_message("/compact")
  end

  step "the turn fails with OpenCode's reason", context do
    state = FakeAcp.await_run(context, "failed")

    assert Enum.any?(
             StreamState.list(state, "provider-session"),
             &(&1["lastError"] == @summary_failure)
           )

    refute Enum.any?(tool_items(context, "compaction"))
    context
  end

  step "OpenCode compacts its session by itself during a turn", context do
    twice = [compaction("started"), compaction("completed")]

    context
    |> compacting(
      "long work",
      [%{"text" => "Working."}] ++ twice ++ twice ++ [%{"text" => "Done."}]
    )
    |> FakeAcp.send_message("long work")
  end

  step "the work log shows \"Context compacted\" once for that turn", context do
    FakeAcp.await_run(context, "completed")

    assert [%{"title" => "Context compacted", "status" => "completed"}] =
             tool_items(context, "compaction")

    context
  end

  # --- a context overflow OpenCode compacts ---

  # OpenCode keeps the prompt open across the overflow: over ACP it is the compaction, with
  # its reason, and the answer comes only once the session is idle.
  step "an OpenCode turn's request runs past the model's context window", context do
    overflow = %{"reason" => "overflow"}

    context
    |> compacting("a huge log", [
      %{"text" => "Reading. "},
      compaction("started", overflow),
      compaction("completed", overflow),
      # A finished paragraph, so it shows while the turn runs.
      %{"text" => "Kept working.\n\n"},
      %{"waitFile" => "idle"},
      %{"text" => "Finished."}
    ])
    |> FakeAcp.send_message("a huge log")
  end

  step "OpenCode compacts the session and keeps working", context do
    World.await_value(context, @thread, fn state ->
      Enum.any?(StreamState.list(state, "turn-item"), &(&1["type"] == "compaction")) and
        reply(state) =~ "Kept working."
    end)

    context
  end

  step "it ends when OpenCode goes idle", context do
    refute reply(HalC2.Streams.state(World.thread_id(context, @thread))) =~ "Finished."
    File.write!(Path.join(FakeAcp.fake(context).dir, "idle"), "")
    state = FakeAcp.await_run(context, "completed")
    assert reply(state) =~ "Finished."
    assert [%{"lastError" => nil}] = StreamState.list(state, "provider-session")
    context
  end

  defp reply(state) do
    for(%{"role" => "assistant", "text" => text} <- StreamState.list(state, "message"), do: text)
    |> Enum.join()
  end

  # --- binary path ---

  # The scenario's `$HOME` is a folder with a space in its name, and the setting keeps the
  # `~` the user typed.
  step ~r/^OpenCode's binary path is set to "(?<path>~[^"]*)", a wrapper in a home folder with spaces in its name$/,
       %{args: [path]} = context do
    home = HalC2.Test.Mc.Host.home(context, "/home/sam smith")
    "~" <> rest = path

    context =
      FakeAcp.install(context, "opencode", models(@connected),
        enabled: true,
        path: home <> rest
      )

    FakeAcp.settings(&put_in(&1, ["providers", "opencode", "binaryPath"], path))
    context
  end

  step "the MC checks OpenCode", context do
    Map.put(context, :entry, FakeAcp.probe("opencode"))
  end

  step "OpenCode is ready, with its version and models", context do
    assert %{"status" => "ready", "version" => "1.14.19", "models" => models} = context.entry
    assert Enum.map(models, & &1["slug"]) == Enum.map(@connected, &elem(&1, 0))
    context
  end

  step "its turns run that wrapper", context do
    context = context |> FakeAcp.thread(@thread) |> FakeAcp.send_message("hello")
    FakeAcp.await_run(context, "completed")
    bin = FakeAcp.fake(context).bin

    assert [_ | _] = starts = for(s <- FakeAcp.starts(context), "acp" in s["argv"], do: s)
    assert Enum.all?(starts, &(&1["env"]["FAKE_BIN"] == bin))
    context
  end

  # --- updates ---

  # The latest OpenCode release, as if already read from the registry.
  @latest "1.15.0"

  defp latest(context) do
    HalC2.PersistentTerm.put(
      {HalC2.ProviderUpdates, "opencode"},
      {@latest, System.monotonic_time(:millisecond)}
    )

    ExUnit.Callbacks.on_exit(fn ->
      for key <- [
            {HalC2.ProviderUpdates, "opencode"},
            {HalC2.ProviderUpdates, "opencode", :state},
            {HalC2.ProviderUpdates, "opencode", :offered}
          ],
          do: :persistent_term.erase(key)
    end)

    context
  end

  # A shell line that makes the fake report the latest version from now on.
  defp upgrades(dir),
    do:
      ~s|python3 -c 'import json,os,sys; p=sys.argv[1]; c=json.load(open(p)); c["version"]="#{@latest}"; f=open(p+".new","w"); json.dump(c,f); f.close(); os.replace(p+".new",p)' #{sh(Path.join(dir, "config.json"))}|

  # OpenCode's own installer keeps it in `~/.opencode/bin`, and `opencode upgrade`
  # updates it in place.
  step "the opencode command on the MC is OpenCode's own install under the user's home",
       context do
    bin = Path.join(HalC2.Test.Mc.Host.home(context), ".opencode/bin/opencode")

    context =
      context
      |> latest()
      |> FakeAcp.install("opencode", models(@connected), enabled: true, path: bin)

    %{dir: dir, script: script} = FakeAcp.fake(context)

    # What the installer leaves is a program, so this one does not say it is a script.
    File.write!(bin, """
    export FAKE_DIR=#{sh(dir)} FAKE_BIN="$0"
    if [ "$1" = upgrade ]; then
      echo "$@" >> #{sh(Path.join(dir, "updates.log"))}
      #{upgrades(dir)}
      exit 0
    fi
    exec python3 -u #{sh(script)} "$@"
    """)

    context
  end

  # A global npm prefix: `bin/opencode` links into `lib/node_modules/opencode-ai`, and
  # its npm logs what it was asked and installs the latest.
  step("the opencode command on the MC was installed with npm", context, do: npm_install(context))

  defp npm_install(context) do
    prefix = HalC2.Test.Mc.Host.path(context, "/usr/local")
    real = Path.join(prefix, "lib/node_modules/opencode-ai/bin/opencode")
    link = Path.join(prefix, "bin/opencode")

    context =
      context
      |> latest()
      |> FakeAcp.install("opencode", models(@connected), enabled: true, path: real)

    %{dir: dir} = FakeAcp.fake(context)
    File.mkdir_p!(Path.dirname(link))
    File.ln_s!(real, link)
    FakeAcp.settings(&put_in(&1, ["providers", "opencode", "binaryPath"], link))
    npm = Path.join(prefix, "bin/npm")

    File.write!(npm, """
    #!/bin/sh
    echo "$@" >> #{sh(Path.join(prefix, "npm.log"))}
    #{upgrades(dir)}
    """)

    File.chmod!(npm, 0o755)
    Map.put(context, :npm_prefix, prefix)
  end

  # The card the user updates from shows this install, not one found on the machine's
  # PATH before the scenario installed it.
  step("the user updates OpenCode from HAL-C2", context, do: update_opencode(context))

  defp update_opencode(context) do
    {_, context} =
      World.call!(context, "server.refreshProviders", %{"instanceId" => "opencode"})

    {reply, context} =
      World.call_keeping(context, "server.updateProvider", %{"provider" => "opencode"})

    Map.put(context, :reply, reply)
  end

  step "OpenCode's own upgrade command is run", context do
    assert ["upgrade" | _] = upgrade_command(context)
    updated(context)
  end

  step "OpenCode's upgrade is run saying it was installed by its curl installer", context do
    assert upgrade_command(context) == ["upgrade", "--method", "curl"]
    updated(context)
  end

  # What OpenCode's own upgrade was run with; it ran once.
  defp upgrade_command(context) do
    log = File.read!(Path.join(FakeAcp.fake(context).dir, "updates.log"))
    assert [command] = String.split(log, "\n", trim: true)
    String.split(command)
  end

  step "the opencode-ai package is updated by npm", context do
    prefix = context.npm_prefix

    assert File.read!(Path.join(prefix, "npm.log")) ==
             "install -g --prefix #{prefix} opencode-ai@latest\n"

    updated(context)
  end

  # --- a server of the user's own on this machine, through an update ---

  # An OpenCode 1 server, which says its version at `/global/health`: the one it was
  # started with, whatever the CLI is updated to.
  step "the OpenCode instance uses a server on this machine started with the old CLI",
       context do
    context = npm_install(context)

    with_password = fn reply ->
      fn conn ->
        if Plug.Conn.get_req_header(conn, "authorization") ==
             ["Basic " <> Base.encode64("opencode:secret")],
           do: reply,
           else: {401, %{"error" => "unauthorized"}}
      end
    end

    {url, log} =
      HalC2.Test.FakeHttp.start(%{
        "/provider" => with_password.(inventory(nil)),
        "/global/health" => with_password.({200, %{"healthy" => true, "version" => "1.14.19"}})
      })

    FakeAcp.settings(fn settings ->
      update_in(
        settings,
        ["providers", "opencode"],
        &Map.merge(&1, %{"serverUrl" => url, "serverPassword" => "secret"})
      )
    end)

    Map.merge(context, %{server_url: url, server_log: log})
  end

  step "the user updates OpenCode and the new CLI is installed", context do
    context = update_opencode(context)
    assert File.read!(Path.join(context.npm_prefix, "npm.log")) =~ "opencode-ai@latest"
    context
  end

  step "the update is reported as done", context do
    updated(context)
  end

  step "the user is told the server keeps the old version until it restarts", context do
    {:ok, %{"providers" => providers}} = context.reply

    assert FakeAcp.find(providers, "opencode")["updateState"]["message"] ==
             "OpenCode CLI updated. Restart the configured local OpenCode server to use the new version."

    # The server is the user's: it was only ever read, and still runs.
    asked = HalC2.Test.FakeHttp.requests(context.server_log)
    assert Enum.any?(asked, &(&1["path"] == "/global/health"))
    assert Enum.all?(asked, &(&1["method"] == "GET"))
    assert HalC2.Acp.OpenCode.Server.version(context.server_url, "secret") == "1.14.19"
    context
  end

  # The update succeeded and OpenCode now reports the latest version.
  defp updated(context) do
    assert {:ok, %{"providers" => providers}} = context.reply
    opencode = FakeAcp.find(providers, "opencode")
    assert %{"version" => @latest, "updateState" => %{"status" => "succeeded"}} = opencode
    assert opencode["versionAdvisory"]["status"] == "current"
    context
  end

  # A thread's OpenCode is running, started at 1.14.19, when the CLI on disk is upgraded.
  step "OpenCode was upgraded on disk to 1.15.0 while its running server still reports 1.14.19",
       context do
    context =
      context
      |> latest()
      |> FakeAcp.install("opencode", models(@connected), enabled: true)
      |> FakeAcp.thread(@thread)
      |> FakeAcp.send_message("hello")

    FakeAcp.await_run(context, "completed")
    assert FakeAcp.probe("opencode")["version"] == "1.14.19"
    assert [_] = serving(context)
    FakeAcp.configure(context, &Map.put(&1, "version", @latest))
  end

  step "the user checks for provider updates", context do
    {reply, context} =
      World.call_keeping(context, "server.refreshProviders", %{
        "instanceId" => "opencode",
        "refreshModels" => true
      })

    assert {:ok, %{"providers" => providers}} = reply
    Map.put(context, :providers, providers)
  end

  step "OpenCode is shown as 1.15.0 and up to date", context do
    opencode = FakeAcp.find(context.providers, "opencode")
    assert opencode["version"] == @latest
    assert opencode["versionAdvisory"]["status"] == "current"
    context
  end

  step "the running server is not restarted to find out", context do
    context = FakeAcp.send_message(context, "again")
    FakeAcp.await_runs(context, 2)
    assert [_] = serving(context)
    context
  end

  # The OpenCode processes that served the thread: those in the project, not the
  # throwaway ones that read its version and models.
  defp serving(context) do
    root = World.project(context).root
    for(start <- FakeAcp.starts(context), start["cwd"] == root, "acp" in start["argv"], do: start)
  end

  # --- subagents ---

  step "an OpenCode session is started", context do
    context =
      context
      |> FakeAcp.install("opencode", %{}, enabled: true)
      # Approval required: Full access adds a rule of its own to the config.
      |> FakeAcp.thread(@thread, "approval-required")
      |> FakeAcp.send_message("hello")

    FakeAcp.await_run(context, "completed")
    context
  end

  step "its task permission is denied, through the config OpenCode is started with", context do
    assert [%{"permission" => %{"task" => "deny"}}] = started_configs(context)
    context
  end

  step "OpenCode is started with its own config", context do
    assert started_configs(context) == [nil]
    context
  end

  # The `OPENCODE_CONFIG_CONTENT` each OpenCode ACP process was started with.
  defp started_configs(context) do
    for(
      %{"start" => %{"env" => env, "argv" => argv}} <- FakeAcp.log(context),
      "acp" in argv,
      do: env["OPENCODE_CONFIG_CONTENT"] && JSON.decode!(env["OPENCODE_CONFIG_CONTENT"])
    )
    |> Enum.uniq()
  end

  # --- to-do list ---

  defp todos(entries) do
    %{
      "sessionUpdate" => "plan",
      "entries" =>
        for(
          {text, status} <- entries,
          do: %{"content" => text, "status" => status, "priority" => "medium"}
        )
    }
  end

  defp todo_lists(context) do
    World.thread_id(context, @thread)
    |> HalC2.Streams.state()
    |> StreamState.list("plan")
    |> Enum.filter(&(&1["kind"] == "todo_list"))
  end

  step "OpenCode updates its to-do list with one item in progress and one done", context do
    done = [{"Write the test", "completed"}, {"Read the code", "completed"}]

    run_tools(
      context,
      [todos([{"Write the test", "in_progress"}, {"Read the code", "completed"}])],
      %{"finish the list" => [todos([{"Write the test", "pending"} | tl(done)]), todos(done)]}
    )
  end

  # The thread's list, as clients title a `todo_list` item.
  step "the thread shows a \"Todo list\" with one step running and one done", context do
    assert [%{"steps" => steps}] = tool_items(context, "todo_list")

    assert Enum.map(steps, &{&1["text"], &1["status"]}) ==
             [{"Write the test", "running"}, {"Read the code", "completed"}]

    assert [%{"status" => "active"}] = todo_lists(context)
    context
  end

  step "the list is finished only once every item is done", context do
    context = FakeAcp.send_message(context, "finish the list")
    FakeAcp.await_runs(context, 2)
    assert [first, second] = Enum.sort_by(todo_lists(context), & &1["createdAt"])
    # The next turn's list replaces the unfinished one, and finishes once all is done.
    assert first["status"] == "superseded" and second["status"] == "completed"
    context
  end

  step "OpenCode runs a shell command", context do
    run_tools(
      context,
      opencode_tool("bash-1", "execute", "bash", %{"command" => "ls src"}, %{
        "title" => "List the sources",
        "status" => "completed",
        "content" => [
          %{"type" => "content", "content" => %{"type" => "text", "text" => "app.ts\n"}}
        ],
        "rawOutput" => %{
          "output" => "app.ts\n",
          "metadata" => %{"exit" => 0, "output" => "app.ts\n", "description" => "List"}
        }
      })
    )
  end

  step "OpenCode edits, writes or patches a file", context do
    diff = %{"type" => "diff", "path" => "src/app.ts", "oldText" => "a", "newText" => "b"}

    run_tools(
      context,
      opencode_tool(
        "edit-1",
        "edit",
        "edit",
        %{"filePath" => "src/app.ts", "oldString" => "a", "newString" => "b"},
        %{"status" => "completed", "content" => [diff]},
        [%{"path" => "src/app.ts"}]
      )
    )
  end

  step "OpenCode fetches a web page or searches the web", context do
    run_tools(
      context,
      opencode_tool(
        "fetch-1",
        "fetch",
        "webfetch",
        %{"url" => "https://example.com/docs"},
        completed("the docs")
      ) ++
        opencode_tool(
          "web-1",
          "other",
          "websearch",
          %{"query" => "opencode acp"},
          completed("results")
        )
    )
  end

  step "OpenCode reads a file, searches files or asks the language server", context do
    run_tools(
      context,
      opencode_tool(
        "read-1",
        "read",
        "read",
        %{"filePath" => "src/app.ts"},
        completed("1: a"),
        [%{"path" => "src/app.ts"}]
      ) ++
        opencode_tool("grep-1", "search", "grep", %{"pattern" => "TODO"}, completed("none")) ++
        opencode_tool(
          "lsp-1",
          "other",
          "lsp",
          %{"operation" => "hover", "filePath" => "src/app.ts"},
          completed("a: string"),
          [%{"path" => "src/app.ts"}]
        )
    )
  end

  step "OpenCode uses any other tool", context do
    run_tools(
      context,
      opencode_tool("skill-1", "other", "skill", %{"name" => "greet"}, completed("loaded"))
    )
  end

  step "the thread shows a command with its output and exit code", context do
    if context[:cursor_world] do
      # A Cursor thread on the AcpFixtures world shows its command the same way.
      found =
        context.threads[context.thread]
        |> HalC2.Test.AcpFixtures.stream()
        |> HalC2.StreamState.list("turn-item")

      assert Enum.any?(
               found,
               &(&1["type"] == "command_execution" and &1["input"] == "npm test" and
                   &1["output"] =~ "4 passing" and &1["exitCode"] == 0 and
                   &1["status"] == "completed")
             )

      context
    else
      assert [command] = tool_items(context, "command_execution")

      assert %{"input" => "ls src", "status" => "completed", "exitCode" => 0} = command
      assert command["output"] =~ "app.ts"
      context
    end
  end

  step "the thread shows a file change with the file and its diff", context do
    assert [%{"fileName" => "src/app.ts", "diffStr" => diff, "status" => "completed"}] =
             tool_items(context, "file_change")

    assert diff =~
             ~r/\Adiff --git a\/src\/app.ts b\/src\/app.ts\n--- a\/src\/app.ts\n\+\+\+ b\/src\/app.ts\n@@ /

    assert diff =~ "\n-a\n+b\n"
    context
  end

  step "the thread shows a web search with what it looked for", context do
    patterns = for item <- tool_items(context, "web_search"), do: item["patterns"]
    assert patterns == [["https://example.com/docs"], ["opencode acp"]]
    context
  end

  step "the thread shows a file search with what it looked for", context do
    if context[:cursor_world] do
      # A Cursor thread on the AcpFixtures world names what each search sought.
      patterns =
        context.threads[context.thread]
        |> HalC2.Test.AcpFixtures.stream()
        |> HalC2.StreamState.list("turn-item")
        |> Enum.filter(&(&1["type"] == "file_search"))
        |> Enum.map(& &1["pattern"])

      assert "**/*.ex" in patterns
      assert "needle" in patterns
      assert "how auth works" in patterns
      context
    else
      assert [read, grep, lsp] = tool_items(context, "file_search")
      assert %{"pattern" => "src/app.ts", "results" => [%{"fileName" => "src/app.ts"}]} = read
      assert grep["pattern"] == "TODO"
      assert %{"results" => [%{"fileName" => "src/app.ts"}]} = lsp
      assert tool_items(context, "dynamic_tool") == []
      context
    end
  end

  step "the thread shows a tool call with its input and output", context do
    assert [%{"toolName" => "skill", "input" => %{"name" => "greet"}, "output" => "loaded"}] =
             tool_items(context, "dynamic_tool")

    context
  end

  step "OpenCode runs {string} and it exits with code {int}",
       %{args: [command, code]} = context do
    run_tools(
      context,
      opencode_tool("bash-1", "execute", "bash", %{"command" => command}, %{
        "status" => "completed",
        "content" => [
          %{"type" => "content", "content" => %{"type" => "text", "text" => "1 test failed\n"}}
        ],
        "rawOutput" => %{
          "output" => "1 test failed\n",
          "metadata" => %{"exit" => code, "output" => "1 test failed\n"}
        }
      })
    )
    |> Map.put(:command, command)
  end

  step "the thread shows the command as failed with exit code {int}",
       %{args: [code]} = context do
    input = context.command

    assert [%{"input" => ^input, "status" => "failed", "exitCode" => ^code}] =
             tool_items(context, "command_execution")

    context
  end

  step "an agent reading the thread is told the command failed", context do
    {:ok, %{"items" => items}} =
      World.mcp_tool(
        context,
        @thread,
        "hal_c2_thread_read",
        %{"threadId" => World.thread_id(context, @thread), "view" => "activity"},
        "opencode"
      )

    assert [%{"status" => "failed"}] = Enum.filter(items, &(&1["type"] == "command_execution"))
    context
  end

  # A tool of each kind as OpenCode 1 runs it, and the item type the thread shows it as.
  @stopped_tools %{
    "a command" =>
      {"command_execution",
       %{
         "toolCallId" => "stop-1",
         "title" => "bash",
         "kind" => "execute",
         "rawInput" => %{"command" => "npm test"},
         "content" => [
           %{"type" => "content", "content" => %{"type" => "text", "text" => "running 3 tests"}}
         ]
       }},
    "a file edit" =>
      {"file_change",
       %{
         "toolCallId" => "stop-1",
         "title" => "edit",
         "kind" => "edit",
         "rawInput" => %{"filePath" => "src/app.ts"},
         "locations" => [%{"path" => "src/app.ts"}]
       }},
    "a subagent task" =>
      {"subagent",
       %{
         "toolCallId" => "stop-1",
         "title" => "task",
         "kind" => "other",
         "rawInput" => %{
           "description" => "Look around",
           "prompt" => "find the bug",
           "subagent_type" => "general"
         }
       }}
  }

  step ~r/^an OpenCode 1 turn is running (?<tool>a command|a file edit|a subagent task)$/,
       %{args: [tool]} = context do
    {type, call} = @stopped_tools[tool]
    aborted = "Tool execution aborted"

    turn = %{
      "match" => "run the tool",
      "steps" => [
        %{
          "update" =>
            call
            |> Map.delete("content")
            |> Map.merge(%{"sessionUpdate" => "tool_call", "status" => "in_progress"})
        },
        %{
          "update" =>
            Map.merge(call, %{"sessionUpdate" => "tool_call_update", "status" => "in_progress"})
        },
        %{
          "waitCancel" => true,
          # OpenCode 1 rewrites the tool it stopped as an error.
          "after" => [
            %{
              "sessionUpdate" => "tool_call_update",
              "toolCallId" => call["toolCallId"],
              "status" => "failed",
              "content" => [
                %{"type" => "content", "content" => %{"type" => "text", "text" => aborted}}
              ],
              "rawOutput" => %{"error" => aborted}
            }
          ]
        }
      ]
    }

    context =
      context
      |> FakeAcp.install("opencode", %{"turns" => [turn | FakeAcp.turns()]}, enabled: true)
      |> FakeAcp.thread(@thread)
      |> FakeAcp.send_message("run the tool")

    # Running, with its output so far.
    World.await_stream(World.thread_id(context, @thread), fn state ->
      Enum.any?(
        StreamState.list(state, "turn-item"),
        &(&1["type"] == type and (type != "command_execution" or &1["output"] != ""))
      )
    end)

    Map.put(context, :stopped_tool, type)
  end

  step ~r/^(?:a command|a file edit|a subagent task) shows as interrupted, not failed$/,
       context do
    FakeAcp.await_run(context, "interrupted")
    assert [%{"status" => "interrupted"}] = tool_items(context, context.stopped_tool)

    for subagent <- subagents(context),
        do: assert(subagent["status"] == "interrupted")

    context
  end

  step "no error text is shown as its output or diff", context do
    [item] = tool_items(context, context.stopped_tool)
    shown = Enum.map(subagents(context), &JSON.encode!/1)
    refute JSON.encode!([item | shown]) =~ "aborted"

    if context.stopped_tool == "command_execution",
      do: assert(item["output"] =~ "running 3 tests")

    context
  end

  defp subagents(context, title \\ @thread) do
    World.thread_id(context, title)
    |> HalC2.Streams.state()
    |> StreamState.list("subagent")
  end

  # OpenCode's ACP mode reports the abort as the prompt's `cancelled` end.
  step "the user stops the turn and OpenCode reports it aborted", context do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, @thread)
      })

    context
  end

  step "the turn is shown as interrupted", context do
    title = if context[:provider] == "acme", do: context.thread, else: @thread
    World.await_runs(context, title, ["interrupted"])

    refute Enum.any?(
             StreamState.list(
               HalC2.Streams.state(World.thread_id(context, title)),
               "turn-item"
             ),
             &(&1["type"] == "error")
           )

    context
  end

  # --- the server's owner ---------------------------------------------------------------

  # The thread's `opencode acp --port` process serves its HTTP API; the thread's runtime
  # owns it through its connection.
  step "an OpenCode server was started for a thread", context do
    context = context |> World.fake_providers() |> World.launch_on(@thread, "opencode", "hello")
    World.await_idle(context, @thread)
    [{runtime, _}] = Registry.lookup(HalC2.Acp.Registry, World.thread_id(context, @thread))
    %{conn: conn, server: %{url: url}} = :sys.get_state(runtime)
    os_pid = HalC2.Subprocess.os_pid(:sys.get_state(conn).sub)
    assert alive?(os_pid)
    assert {:ok, socket} = connect(url)
    :gen_tcp.close(socket)

    Map.put(context, :opencode_server, %{runtime: runtime, conn: conn, os_pid: os_pid, url: url})
  end

  step "the provider process that owned it crashes", context do
    %{runtime: runtime, conn: conn} = context.opencode_server
    refs = Enum.map([runtime, conn], &Process.monitor/1)
    Process.exit(runtime, :kill)
    for ref <- refs, do: assert_receive({:DOWN, ^ref, :process, _, _}, 5_000)
    context
  end

  step "the OpenCode server is stopped", context do
    %{os_pid: os_pid, url: url} = context.opencode_server
    refute alive?(os_pid)
    assert {:error, :econnrefused} = connect(url)
    context
  end

  step "no OpenCode process stays owned by the thread", context do
    HalC2.Test.Mc.settle_registry(HalC2.Acp.Registry)
    assert Registry.lookup(HalC2.Acp.Registry, World.thread_id(context, @thread)) == []
    refute Process.alive?(context.opencode_server.conn)
    context
  end

  defp alive?(os_pid),
    do: match?({_, 0}, System.cmd("kill", ["-0", "#{os_pid}"], stderr_to_stdout: true))

  defp connect(url) do
    %URI{host: host, port: port} = URI.parse(url)
    :gen_tcp.connect(to_charlist(host), port, [], 1_000)
  end

  # --- rewind and fork over OpenCode's server -------------------------------------------

  # A turn sent to the thread `title` and finished.
  defp send_turn(context, title, text) do
    count = length(World.runs(context, title))
    context = World.post_message(context, title, text)
    World.await_value(context, title, &(length(StreamState.list(&1, "run")) > count))
    World.await_idle(context, title)
    context
  end

  # The forks OpenCode's server was asked for, as the fake traced them: `%{"path", "body"}`.
  defp forks(context) do
    for %{"http" => %{"method" => "POST", "path" => path} = request} <-
          World.provider_log(context, "acp"),
        String.ends_with?(path, "/fork"),
        do: request
  end

  # The thread's OpenCode session, and each of its turns' OpenCode message by ordinal.
  defp native(context, title) do
    state = World.stream(context, title)
    thread = StreamState.get(state, "thread")[World.thread_id(context, title)]
    provider_thread = StreamState.get(state, "provider-thread")[thread["activeProviderThreadId"]]

    turns =
      for turn <- StreamState.list(state, "provider-turn"),
          turn["providerThreadId"] == provider_thread["id"],
          into: %{},
          do: {turn["ordinal"], get_in(turn, ["nativeTurnRef", "nativeId"])}

    {get_in(provider_thread, ["nativeThreadRef", "nativeId"]), turns}
  end

  # An OpenCode session as the fake keeps it: its messages' ids, and its users' texts.
  defp session(context, id) do
    messages =
      Path.join([context.fakes.dir, "opencode-sessions", "#{id}.json"])
      |> File.read!()
      |> JSON.decode!()

    {Enum.map(messages, & &1["info"]["id"]),
     for(%{"info" => %{"role" => "user"}, "parts" => [%{"text" => text}]} <- messages, do: text)}
  end

  defp last_prompt(context) do
    context
    |> World.provider_log("acp")
    |> Enum.filter(&(get_in(&1, ["in", "method"]) == "session/prompt"))
    |> List.last()
    |> get_in(["in", "params"])
  end

  step "an OpenCode thread with three turns", context do
    three_turns(context)
  end

  # OpenCode compacted the session between the second turn and the third: a user
  # message whose only part is the compaction, and the summary it answered with. Each
  # version's compaction lacks fields a newer client requires (2.1 the part's `auto`,
  # 2.2 its `overflow`), so the MC must read them as they come.
  step ~r/^an OpenCode (?<version>2\.[12]) thread with three turns whose session OpenCode compacted$/,
       %{args: [version]} = context do
    context = three_turns(context)
    {source, turns} = context.opencode

    part =
      if version == "2.1",
        do: %{"type" => "compaction"},
        else: %{"type" => "compaction", "auto" => true}

    file = Path.join([context.fakes.dir, "opencode-sessions", "#{source}.json"])
    messages = file |> File.read!() |> JSON.decode!()
    {before, rest} = Enum.split_while(messages, &(&1["info"]["id"] != turns[3]))

    compaction = [
      %{
        "info" => %{"id" => "msg_compaction", "role" => "user", "sessionID" => source},
        "parts" => [part]
      },
      %{
        "info" => %{
          "id" => "msg_summary",
          "role" => "assistant",
          "sessionID" => source,
          "summary" => true
        },
        "parts" => [%{"type" => "text", "text" => "The story so far."}]
      }
    ]

    File.write!(file, JSON.encode!(before ++ compaction ++ rest))
    context
  end

  # The session file of the thread's OpenCode session, rewritten by `fun`.
  defp edit_session(context, fun) do
    {source, turns} = context.opencode
    file = Path.join([context.fakes.dir, "opencode-sessions", "#{source}.json"])

    file
    |> File.read!()
    |> JSON.decode!()
    |> fun.(turns)
    |> JSON.encode!()
    |> then(&File.write!(file, &1))

    context
  end

  step "OpenCode no longer has the message to return to", context do
    context
    |> three_turns()
    |> edit_session(fn messages, turns ->
      Enum.reject(messages, &(&1["info"]["id"] == turns[2]))
    end)
  end

  step "OpenCode's rewound session kept the wrong turns", context do
    context
    |> three_turns()
    |> edit_session(fn [first | rest], _turns ->
      [put_in(first, ["info", "lostOnFork"], true) | rest]
    end)
  end

  step ~r/^the user reverts (?:an earlier turn|to that turn)$/, context do
    World.rollback(context, @thread, 1, %{"restoreFiles" => false})
  end

  @refusals %{
    "the thread cannot be rolled back while a turn is active" =>
      "Interrupt the current turn before rewinding.",
    "the OpenCode rewind boundary is no longer available" =>
      "The OpenCode rewind boundary is no longer available.",
    "OpenCode did not preserve the requested rewind boundary" =>
      "OpenCode did not preserve the requested rewind boundary."
  }

  step ~r/^it is refused with a message that (?<says>.+)$/, %{args: [says]} = context do
    # The MC names the provider thread it could not roll back ahead of OpenCode's reason.
    assert {:error, message} = context.reply
    assert String.ends_with?(message, Map.fetch!(@refusals, says))
    context
  end

  step "an OpenCode thread that was reverted to its first turn", context do
    context = context |> three_turns() |> World.rollback(@thread, 1, %{"restoreFiles" => false})
    assert {:ok, _} = context.reply
    context
  end

  # The MC keeps the thread's history itself; OpenCode's session is read again when the
  # thread's next turn opens it.
  step "the MC restarts and reads the thread back from OpenCode", context do
    context = %{context | mc: HalC2.Test.Mc.restart(context.mc), clients: %{}}
    send_turn(context, @thread, "where are we")
  end

  step "the turns after the first are not shown again", context do
    {source, turns} = context.opencode
    shown = for run <- World.runs(context, @thread), run["status"] != "rolled_back", do: run

    assert length(shown) == 2
    {fork, kept} = native(context, @thread)
    assert fork != source and kept[1] != turns[1]
    assert %{"sessionId" => ^fork} = last_prompt(context)
    assert {_, ["first", "where are we"]} = session(context, fork)
    context
  end

  # --- OpenCode 2, which has no server ---

  step "a thread on OpenCode 2 with three turns", context do
    opencode_version("2.4.5")

    context =
      context
      |> World.fake_providers()
      |> World.run_turns(@thread, "opencode", ~w(first second third))

    assert Enum.map(World.runs(context, @thread), & &1["status"]) ==
             ~w(completed completed completed)

    {source, turns} = native(context, @thread)
    assert {_, ~w(first second third)} = session(context, source)
    Map.put(context, :opencode, {source, turns})
  end

  step "OpenCode is updated to version 2", context do
    opencode_version("2.4.5")
    context
  end

  # What the installed OpenCode (`fake_acp.py`) says it is, from its next start on.
  defp opencode_version(version) do
    System.put_env("FAKE_ACP_VERSION", version)
    ExUnit.Callbacks.on_exit(fn -> System.delete_env("FAKE_ACP_VERSION") end)
  end

  step "the thread's next message goes on in the same OpenCode session", context do
    {source, _} = context.opencode
    context = send_turn(context, @thread, "where are we")

    assert %{"status" => "completed"} = List.last(World.runs(context, @thread))
    assert {^source, _} = native(context, @thread)

    assert %{"sessionId" => ^source, "prompt" => [%{"text" => "where are we"}]} =
             last_prompt(context)

    assert {_, ["first", "second", "third", "where are we"]} = session(context, source)
    context
  end

  step "the thread's next message starts a new OpenCode session that is told only the first turn",
       context do
    assert {:ok, _} = context.reply
    context = send_turn(context, @thread, "where are we")
    told_in_new_session(context, @thread, ~w(first))
  end

  step "the user forks from the latest turn", context do
    World.fork(context, @thread, 3, "fork")
  end

  step "the new thread continues in a copy of the whole OpenCode session", context do
    assert {:ok, _} = context.reply
    {source, _} = context.opencode
    context = send_turn(context, "fork", "where are we")

    {fork, _} = native(context, "fork")
    assert fork != source

    assert %{"sessionId" => ^fork, "prompt" => [%{"text" => "where are we"}]} =
             last_prompt(context)

    assert {_, ["first", "second", "third", "where are we"]} = session(context, fork)
    assert {_, ~w(first second third)} = session(context, source)
    context
  end

  step "the new thread starts a new OpenCode session that is told only the first two turns",
       context do
    assert {:ok, _} = context.reply
    context = send_turn(context, "fork", "where are we")
    told_in_new_session(context, "fork", ~w(first second))
  end

  # The history's card in the timeline is the handoff the fork settled as.
  step "the new thread's timeline shows that it was handed the history", context do
    state = World.stream(context, "fork")

    assert [%{"status" => "consumed", "resolution" => %{"contextHandoffId" => id}}] =
             for(t <- StreamState.list(state, "context-transfer"), t["type"] == "fork", do: t)

    assert %{"strategy" => "full_thread_summary", "summaryText" => text} =
             StreamState.get(state, "context-handoff")[id]

    assert text =~ "second" and not (text =~ "third")
    context
  end

  # The thread's last turn ran in an OpenCode session of its own, whose first prompt is
  # the history with the turns `kept` and no other.
  defp told_in_new_session(context, title, kept) do
    {source, _} = context.opencode
    assert %{"status" => "completed"} = List.last(World.runs(context, title))

    {new, _} = native(context, title)
    assert new != source
    assert %{"sessionId" => ^new, "prompt" => [%{"text" => prompt}]} = last_prompt(context)

    assert [_, history, said] =
             Regex.run(~r|<conversation_history>(.*)</conversation_history>(.*)|s, prompt)

    assert said =~ "where are we"
    assert Enum.filter(~w(first second third), &(history =~ "User: #{&1}")) == kept
    assert {_, ~w(first second third)} = session(context, source)
    context
  end

  # --- session titles ---

  step ~r/^the thread "(?<title>[^"]+)" (?:starts|runs) on OpenCode$/,
       %{args: [title]} = context do
    context
    |> World.fake_providers()
    |> World.run_turns(title, "opencode", ["hello"])
    |> Map.put(:thread, title)
  end

  step "the thread is renamed {string} and the user sends a message",
       %{args: [title]} = context do
    context |> rename(%{"title" => title}) |> send_turn(context.thread, "and now")
  end

  defp rename(context, %{"title" => title}) do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.metadata.update",
        "commandId" => "cmd-rename-#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, context.thread),
        "title" => title
      })

    context
  end

  defp session_title(context) do
    {session, _} = native(context, context.thread)
    File.read!(Path.join([context.fakes.dir, "opencode-sessions", "#{session}.title"]))
  end

  # The trace, in order: each title OpenCode's server was given and each prompt sent.
  defp titles_and_prompts(context) do
    for entry <- World.provider_log(context, "acp"),
        item = title_or_prompt(entry),
        do: item
  end

  defp title_or_prompt(%{"http" => %{"method" => "PATCH", "body" => %{"title" => title}}}),
    do: {:title, title}

  defp title_or_prompt(%{"in" => %{"method" => "session/prompt"}}), do: :prompt
  defp title_or_prompt(_entry), do: nil

  step ~r/^its OpenCode session is titled "(?<title>[^"]+)"$/, %{args: [title]} = context do
    assert session_title(context) == title
    context
  end

  # The fake writes a title of its own at a prompt to a session still untitled.
  step "OpenCode does not write a title of its own", context do
    assert [{:title, title}, :prompt] = titles_and_prompts(context)
    assert session_title(context) == title
    context
  end

  step ~r/^its OpenCode session is titled "(?<title>[^"]+)" before the message reaches OpenCode$/,
       %{args: [title]} = context do
    assert session_title(context) == title
    assert [{:title, _first}, :prompt, {:title, ^title}, :prompt] = titles_and_prompts(context)
    context
  end

  step "a turn under an unchanged name does not retitle the session", context do
    before = titles_and_prompts(context)
    context = send_turn(context, context.thread, "still here")
    assert titles_and_prompts(context) == before ++ [:prompt]
    context
  end

  step "a title that cannot be written does not fail the turn", context do
    kept = session_title(context)

    context =
      context
      |> rename(%{"title" => "an unwritable name"})
      |> send_turn(context.thread, "go on")

    assert List.last(World.runs(context, context.thread))["status"] == "completed"
    assert session_title(context) == kept
    context
  end

  step "the user forks from the second turn and sends a message", context do
    # The fork's first message is what opens OpenCode's fork; the outcome sends it.
    World.fork(context, World.current_thread(context), 2, "fork")
  end

  defp three_turns(context) do
    context =
      context
      |> World.fake_providers()
      |> World.run_turns(@thread, "opencode", ~w(first second third))

    {source, turns} = native(context, @thread)
    {ids, texts} = session(context, source)
    assert texts == ~w(first second third)
    # Each turn is named by its own OpenCode message.
    assert Enum.all?(1..3, &(turns[&1] in ids))
    Map.put(context, :opencode, {source, turns})
  end

  # OpenCode forked the session before the second turn's message; the thread goes on
  # in the fork, whose copy of the first turn now names it.
  step "OpenCode's session is rewound to that point", context do
    assert {:ok, _} = context.reply
    {source, turns} = context.opencode
    assert [%{"path" => path, "body" => %{"messageID" => before}}] = forks(context)
    assert path == "/session/#{source}/fork" and before == turns[2]

    {fork, kept} = native(context, @thread)
    assert fork != source
    assert {[first | _], ["first"]} = session(context, fork)
    assert kept[1] == first

    context = send_turn(context, @thread, "where are we")

    assert %{"sessionId" => ^fork, "prompt" => [%{"text" => "where are we"}]} =
             last_prompt(context)

    assert {_, ["first", "where are we"]} = session(context, fork)
    assert {_, ~w(first second third)} = session(context, source)
    context
  end

  # The fork's first turn opened a fork of the source's session, cut before the third
  # turn's message, with no transcript in its prompt.
  step "the new thread continues from a fork of OpenCode's session", context do
    assert {:ok, _} = context.reply
    {source, turns} = context.opencode
    context = send_turn(context, "fork", "where are we")

    assert [%{"path" => path, "body" => %{"messageID" => before}}] = forks(context)
    assert path == "/session/#{source}/fork" and before == turns[3]

    {fork, _} = native(context, "fork")
    assert fork != source

    assert %{"sessionId" => ^fork, "prompt" => [%{"text" => "where are we"}]} =
             last_prompt(context)

    assert {_, ["first", "second", "where are we"]} = session(context, fork)
    assert {_, ~w(first second third)} = session(context, source)
    context
  end

  # OpenCode never answers the stopped turn's prompt, so the turn's end is lost and the
  # user has to force stop it. The MC's stop deadlines are scaled in their order.
  step "the user stopped an OpenCode turn whose completion event was lost", context do
    World.put_app_env(:acp_cancel_timeout_ms, 100)
    World.put_app_env(:stop_unanswered_ms, 300)
    Mc.ensure(HalC2.Orchestration.TurnWatch)

    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "opencode", "first")

    World.await_idle(context, @thread)
    stopped = "wait for me, it ignores the stop"
    context = World.post_message(context, @thread, stopped)
    %{"id" => run} = World.await_running(context, @thread)

    # The turn is under way: it runs a command.
    World.await_state(context, @thread, fn state ->
      Enum.any?(
        StreamState.list(state, "turn-item"),
        &(&1["runId"] == run and &1["type"] == "command_execution")
      )
    end)

    ids = %{"threadId" => World.thread_id(context, @thread), "runId" => run}
    {:ok, _} = HalC2.Orchestration.dispatch(Map.put(ids, "type", "run.interrupt"))

    World.await_state(
      context,
      @thread,
      &StreamState.get(&1, "turn-item")["turn-item:run:#{run}:signal:interrupt-request"][
        "unresponsiveAt"
      ]
    )

    {:ok, _} = HalC2.Orchestration.dispatch(Map.put(ids, "type", "run.force-stop"))
    World.await_runs(context, @thread, ["completed", "interrupted"])

    {source, _} = native(context, @thread)
    assert {[_, _, message | _], ["first", ^stopped]} = session(context, source)
    Map.put(context, :lost, %{session: source, message: message, text: stopped})
  end

  step "the user forks from an earlier assistant response and sends a message", context do
    context = World.fork(context, @thread, 1, "fork")
    assert {:ok, _} = context.reply
    send_turn(context, "fork", "where are we")
  end

  # The fork's session is a copy of the source's up to the stopped turn, which the source
  # keeps, and the message goes to it as the user wrote it.
  step "the fork starts cleanly and sends the message", context do
    %{session: source, message: stopped, text: text} = context.lost
    assert [%{"path" => path, "body" => %{"messageID" => ^stopped}}] = forks(context)
    assert path == "/session/#{source}/fork"

    {fork, _} = native(context, "fork")
    assert fork != source

    assert %{"sessionId" => ^fork, "prompt" => [%{"text" => "where are we"}]} =
             last_prompt(context)

    assert {_, ["first", "where are we"]} = session(context, fork)
    assert {_, ["first", ^text]} = session(context, source)
    assert %{"status" => "completed"} = World.latest_run(context, "fork")
    context
  end

  # --- shared helpers for the backlog sections below --------------------------------

  # Waits until the scripted fake's log satisfies `fun` (a receipt in its log).
  defp await_fake(context, fun, left \\ 500) do
    cond do
      fun.(FakeAcp.log(context)) ->
        :ok

      left <= 0 ->
        flunk("the fake agent never logged what the step waits for")

      true ->
        Process.sleep(10)
        await_fake(context, fun, left - 1)
    end
  end

  # The session/prompt params the fake received, in order.
  defp prompts(context),
    do: for(%{"params" => params} <- FakeAcp.received(context, "session/prompt"), do: params)

  # The text blocks of a prompt, joined.
  defp prompt_text(%{"prompt" => blocks}),
    do: Enum.map_join(blocks, "\n", &(&1["text"] || ""))

  # The last error the thread's provider session recorded, once the turn is over.
  defp last_error(state) do
    state
    |> StreamState.list("provider-session")
    |> Enum.find_value(& &1["lastError"])
  end

  # The thread's stream once its last run failed (either fake's threads).
  defp await_failed(context) do
    if match?(%{logs: _}, context[:fakes]) do
      World.await_runs(context, @thread, ["failed"])
      World.stream(context, @thread)
    else
      FakeAcp.await_run(context, "failed")
    end
  end

  step "the turn fails saying {string}", %{args: [message]} = context do
    assert last_error(await_failed(context)) == message
    context
  end

  # An external server (as `external/3`) whose inventory is `providers`, a list of
  # `%{"id", "name"?, "models"}` as OpenCode's `/provider` route serves them.
  defp external_with(context, providers) do
    inventory = fn _conn ->
      {200,
       %{
         "all" => providers,
         "connected" => Enum.map(providers, & &1["id"]),
         "default" => %{}
       }}
    end

    external(context, "secret", inventory)
  end

  # --- the model list as a server starts --------------------------------------------

  step "a newly started OpenCode server first reports only some of its models", context do
    partial = models([hd(@connected)])
    settled = models(@connected)["configOptions"]

    FakeAcp.install(
      context,
      "opencode",
      Map.put(partial, "settleOptions", settled),
      enabled: true
    )
  end

  step "the MC lists OpenCode's models", context do
    Map.put(context, :entry, FakeAcp.probe("opencode"))
  end

  step "every model OpenCode lists once it settles is offered without a refresh", context do
    assert Enum.map(context.entry["models"], & &1["slug"]) ==
             Enum.map(@connected, &elem(&1, 0))

    context
  end

  # --- a model two providers offer ---------------------------------------------------

  @provider_ids %{
    "OpenCode Zen" => "opencode-zen",
    "OpenRouter" => "openrouter",
    "OpenCode itself" => "opencode",
    "OpenCode Go" => "opencode-go"
  }

  step ~r/^OpenCode 2 is connected to (?<provider>.+), which names itself "(?<name>[^"]*)" and lists "Step 5 Preview Free"$/,
       %{args: [provider, name]} = context do
    entry = %{
      "id" => @provider_ids[provider],
      "models" => %{
        "step-5-preview" => %{"id" => "step-5-preview", "name" => "Step 5 Preview Free"}
      }
    }

    entry = if name == "(blank)", do: entry, else: Map.put(entry, "name", name)
    external_with(context, [entry])
  end

  # Another provider's Given names its instance in `context.picker_instance`. One about the
  # model manifest published it where the MC looks, which an opened picker has it do.
  step "the user opens the model picker", context do
    if context[:manifest_file],
      do: HalC2.Steps.Providers.ModelsManifest.open_picker(context),
      else: await_picker_models(context)
  end

  defp await_picker_models(context) do
    instance = context[:picker_instance] || "opencode"

    {providers, context} =
      FakeAcp.await_providers(context, fn providers ->
        match?(%{"models" => [_ | _]}, FakeAcp.find(providers, instance))
      end)

    Map.put(context, :providers, providers)
  end

  # The label clients compose for a model: OpenCode's name, with the upstream
  # provider it bills unless that name already says OpenCode.
  defp picker_label(model) do
    sub = model["subProvider"]

    cond do
      sub in [nil, ""] -> "OpenCode"
      String.starts_with?(sub, "OpenCode") -> sub
      true -> "OpenCode · #{sub}"
    end
  end

  defp step_model(context) do
    FakeAcp.find(context.providers, "opencode")["models"]
    |> Enum.find(&(&1["name"] == "Step 5 Preview Free"))
  end

  step "{string} from it reads {string}", %{args: [_name, label]} = context do
    assert picker_label(step_model(context)) == label
    context
  end

  step "searching the picker for {string} finds it", %{args: [search]} = context do
    model = step_model(context)
    haystack = "#{model["name"]} #{model["subProvider"]} #{picker_label(model)}"
    assert haystack =~ search
    context
  end

  step "OpenCode 2 lists its models but its list of providers cannot be read", context do
    external_with(context, [
      %{
        "id" => "openrouter",
        "models" => %{"fast-one" => %{"id" => "fast-one", "name" => "Fast One"}}
      },
      %{
        "id" => "opencode-go",
        "models" => %{"step-5-preview" => %{"id" => "step-5-preview", "name" => "Step 5"}}
      }
    ])
  end

  step "the MC checks OpenCode's status", context do
    {providers, context} =
      FakeAcp.await_providers(context, fn providers ->
        match?(%{"models" => [_ | _]}, FakeAcp.find(providers, "opencode"))
      end)

    Map.put(context, :providers, providers)
  end

  step "its models are offered, each with its provider's id", context do
    models = FakeAcp.find(context.providers, "opencode")["models"]

    assert Enum.map(models, &{&1["slug"], &1["subProvider"]}) == [
             {"openrouter/fast-one", "openrouter"},
             {"opencode-go/step-5-preview", "opencode-go"}
           ]

    context
  end

  # --- a model list that could not be read is read again -----------------------------

  step "an installed and enabled OpenCode whose model list could not be read", context do
    HalC2.Test.LogTap.attach()

    context =
      FakeAcp.install(
        context,
        "opencode",
        Map.put(models(@connected), "sessionErrorOnce", %{
          "code" => -32603,
          "message" => "the model catalog exploded"
        }),
        enabled: true
      )

    entry = FakeAcp.probe("opencode")
    assert entry["status"] == "error"
    Map.put(context, :starts_before, length(FakeAcp.starts(context)))
  end

  step "the provider health check interval passes", context do
    # A client's periodic health check: the targeted provider refresh.
    {reply, context} =
      World.call_keeping(context, "server.refreshProviders", %{
        "instanceId" => "opencode",
        "refreshModels" => true
      })

    assert {:ok, %{"providers" => providers}} = reply
    Map.put(context, :providers, providers)
  end

  step "the MC reads OpenCode's models again, each interval, until they are listed",
       context do
    assert length(FakeAcp.starts(context)) > context.starts_before
    models = FakeAcp.find(context.providers, "opencode")["models"]
    assert Enum.map(models, & &1["slug"]) == Enum.map(@connected, &elem(&1, 0))
    context
  end

  step "the reason each read failed is in the MC's log", context do
    assert_receive {:logged, :warning, text}, 5_000
    assert text =~ "the model catalog exploded"
    context
  end

  # --- a server that rejects the password --------------------------------------------

  step "an OpenCode server refuses the MC's password", context do
    context = external(context, "wrong", &inventory/1)
    entry = FakeAcp.probe("opencode")
    assert entry["status"] == "error"
    Map.put(context, :entry, entry)
  end

  step "OpenCode is shown as signed out", context do
    assert get_in(context.entry, ["auth", "status"]) == "unauthenticated"
    context
  end

  step "the MC does not keep retrying it in the background", context do
    served = length(HalC2.Test.FakeHttp.requests(context.server_log))
    assert FakeAcp.entry("opencode")["status"] == "error"
    assert HalC2.Environment.providers() != []
    assert length(HalC2.Test.FakeHttp.requests(context.server_log)) == served
    context
  end

  # --- a local OpenCode that cannot run ----------------------------------------------

  # A binary macOS refuses: every run prints why and dies.
  defp refused_binary(context, words) do
    context = FakeAcp.install(context, "opencode", models(@connected), enabled: true)
    bin = FakeAcp.fake(context).bin

    File.write!(bin, """
    #!/bin/sh
    echo #{sh(words)} >&2
    exit 137
    """)

    File.chmod!(bin, 0o755)
    context
  end

  step "the opencode command fails with an invalid code signature", context do
    refused_binary(context, "dyld: code signature in <opencode> not valid for use in process")
  end

  step "the opencode command fails with a macOS quarantine block", context do
    refused_binary(context, "killed: quarantine attribute present")
  end

  step "the opencode command fails with the command not being found", context do
    context = FakeAcp.install(context, "opencode", models(@connected), enabled: true)
    missing = Path.join(HalC2.Test.Mc.tmp_dir(context.mc, "no-opencode-2"), "opencode")
    FakeAcp.settings(&put_in(&1, ["providers", "opencode", "binaryPath"], missing))
    HalC2.Acp.forget("opencode")
    context
  end

  step "OpenCode is shown with the message {string}", %{args: [message]} = context do
    opencode = FakeAcp.find(context.providers, "opencode")
    assert opencode != nil, "OpenCode is not in the provider list"
    assert opencode["message"] == message
    context
  end

  # --- version probe timing -----------------------------------------------------------

  step "the opencode version check does not finish in time", context do
    World.put_app_env(:acp_initialize_timeout, 300)

    FakeAcp.install(
      context,
      "opencode",
      Map.put(models(@connected), "hangMethods", ["initialize"]),
      enabled: true
    )
  end

  step "OpenCode says its CLI version probe timed out", context do
    opencode = FakeAcp.find(context.providers, "opencode")
    assert opencode["status"] == "error"
    assert opencode["message"] == "OpenCode CLI version probe timed out."
    context
  end

  step "OpenCode runs through a wrapper that takes six seconds to report its version",
       context do
    context = FakeAcp.install(context, "opencode", models(@connected), enabled: true)
    %{dir: dir, bin: bin, script: script} = FakeAcp.fake(context)

    File.write!(bin, """
    #!/bin/sh
    export FAKE_DIR=#{sh(dir)} FAKE_BIN="$0"
    sleep 6
    exec python3 -u #{sh(script)} "$@"
    """)

    File.chmod!(bin, 0o755)
    context
  end

  step "OpenCode is shown as available", context do
    assert %{"status" => "ready", "models" => [_ | _]} = FakeAcp.probe("opencode")
    context
  end

  # --- disabled and unchecked listings ------------------------------------------------

  step "OpenCode is turned off and its instance has a server URL", context do
    context = FakeAcp.install(context, "opencode", models(@connected), enabled: false)

    FakeAcp.settings(fn settings ->
      update_in(
        settings,
        ["providers", "opencode"],
        &Map.put(&1, "serverUrl", "http://127.0.0.1:4096")
      )
    end)

    context
  end

  step "the MC has just started and has not checked OpenCode yet", context do
    FakeAcp.install(
      context,
      "opencode",
      Map.put(models(@connected), "waitForFileOn", %{"initialize" => "release-init"}),
      enabled: true
    )
  end

  step "OpenCode is shown with a warning that its status has not been checked in this session yet",
       context do
    opencode = FakeAcp.find(context.providers, "opencode")
    assert opencode["status"] == "warning"

    assert opencode["message"] ==
             "OpenCode provider status has not been checked in this session yet."

    # Let the held read finish, so nothing of it outlives the scenario.
    File.write!(Path.join(FakeAcp.fake(context).dir, "release-init"), "")
    context
  end

  # --- to-do lists ---------------------------------------------------------------------

  step "OpenCode updates its to-do list with two items done and one cancelled", context do
    cancelled = [{"Write the test", "completed"}, {"Ship it", "cancelled"}]

    run_tools(
      context,
      [todos([{"Write the test", "completed"}, {"Read the code", "completed"} | tl(cancelled)])],
      %{"cancel the rest" => [todos([{"Write the test", "cancelled"}, {"Ship it", "cancelled"}])]}
    )
  end

  step "the thread's \"Todo list\" shows the two done steps", context do
    assert [%{"steps" => steps}] = tool_items(context, "todo_list")

    assert Enum.map(steps, &{&1["text"], &1["status"]}) ==
             [{"Write the test", "completed"}, {"Read the code", "completed"}]

    context
  end

  step "the list is finished", context do
    assert [%{"status" => "completed"}] = todo_lists(context)
    context
  end

  step "a list whose every item was cancelled is finished too", context do
    context = FakeAcp.send_message(context, "cancel the rest")
    FakeAcp.await_runs(context, 2)
    lists = Enum.sort_by(todo_lists(context), & &1["createdAt"])
    assert List.last(lists)["status"] == "completed"
    assert List.last(tool_items(context, "todo_list"))["steps"] == []
    context
  end

  step "OpenCode's second to-do has no text", context do
    run_tools(context, [todos([{"Write the test", "completed"}, {"", "pending"}])])
  end

  step "it reads \"Todo 2\"", context do
    assert [%{"steps" => [%{"text" => "Write the test"}, %{"text" => "Todo 2"}]}] =
             tool_items(context, "todo_list")

    context
  end

  # --- edits that remove text -----------------------------------------------------------

  defp edit_turn(context, diff, before, after_text) do
    context =
      run_tools(
        context,
        opencode_tool(
          "edit-1",
          "edit",
          "edit",
          %{"filePath" => "src/app.ts"},
          %{"status" => "completed", "content" => [diff]},
          [%{"path" => "src/app.ts"}]
        )
      )

    Map.put(context, :edit_texts, {before, after_text})
  end

  step "an OpenCode turn made an edit that deletes text", context do
    edit_turn(
      context,
      %{"type" => "diff", "path" => "src/app.ts", "oldText" => "keep\ngone", "newText" => ""},
      "keep\ngone",
      ""
    )
  end

  step "an OpenCode turn made an edit that replaces text with only spaces", context do
    edit_turn(
      context,
      %{"type" => "diff", "path" => "src/app.ts", "oldText" => "keep", "newText" => "   "},
      "keep",
      "   "
    )
  end

  step "an OpenCode turn made an edit that writes an empty file", context do
    edit_turn(
      context,
      %{"type" => "diff", "path" => "src/app.ts", "oldText" => "old body", "newText" => ""},
      "old body",
      ""
    )
  end

  step "the user opens the edit's diff", context do
    context
  end

  step "the diff shows the text before and the text after, empty or blank as it is", context do
    {before, after_text} = context.edit_texts
    assert [%{"diffStr" => diff}] = tool_items(context, "file_change")
    assert "diff --git " <> _ = diff
    signed = &for line <- String.split(&1, "\n"), line != "", do: &2 <> line
    [_hunk | lines] = diff |> String.split("\n", trim: true) |> Enum.drop(3)

    assert Enum.reject(lines, &String.starts_with?(&1, "\\")) ==
             signed.(before, "-") ++ signed.(after_text, "+")

    context
  end

  # --- quota stops -----------------------------------------------------------------------

  step ~r/^OpenCode stops it for its quota with status (?<status>\d+) and the message "(?<message>[^"]+)"$/,
       %{args: [status, message]} = context do
    fail_waiting(context, %{
      "code" => -32603,
      "message" => message,
      "data" => %{
        "service" => "session",
        "errorName" => "provider.quota",
        "statusCode" => String.to_integer(status)
      }
    })
  end

  step "the turn shows it hit a usage limit", context do
    limited(context)
    context
  end

  step "the turn shows a provider error saying {string}", %{args: [message]} = context do
    row = World.await_row(context.running.thread, &(&1["lastError"] == message))
    assert row["lastErrorClass"] != "usage_limit"
    context
  end

  # --- failures with nothing to say --------------------------------------------------------

  step "OpenCode reports that a session failed without saying why", context do
    context |> running() |> fail_waiting(%{"code" => -32603})
  end

  step "OpenCode reports a provider error with no message, status 502 and an HTML page titled \"Bad gateway\"",
       context do
    fail_waiting(context, %{
      "code" => -32603,
      "message" => "<none>",
      "data" => %{
        "statusCode" => 502,
        "responseBody" => "<html><head><title>Bad gateway</title></head><body>proxy</body></html>"
      }
    })
  end

  step "the turn fails naming {string} and status {int}",
       %{args: [title, status]} = context do
    error = last_error(await_failed(context))
    assert error =~ title
    assert error =~ "#{status}"
    Map.put(context, :failure_text, error)
  end

  step "the failure is not shown as \"<none>\"", context do
    refute context.failure_text =~ "<none>"
    context
  end

  step "a provider error with a message still shows that message", context do
    context = World.post_message(context, @thread, "wait once more")
    World.await_running(context, @thread)
    fail_waiting(context, %{"code" => -32603, "message" => "The model exploded"})
    World.await_runs(context, @thread, ["failed", "failed"])
    assert last_error(World.stream(context, @thread)) == "The model exploded"
    context
  end

  step "the request to OpenCode times out with an error that carries no message", context do
    fail_waiting(context, %{
      "code" => -32603,
      "data" => %{"service" => "session", "errorName" => "provider.timeout"}
    })
  end

  step "the turn fails with a readable error instead of the MC failing to describe it",
       context do
    error = last_error(await_failed(context))
    assert is_binary(error) and error != ""
    refute error =~ "%{"
    context
  end

  # --- a server that exits ------------------------------------------------------------------

  step "an OpenCode turn is running on a local server", context do
    turn = %{
      "match" => "run then exit",
      "steps" => [%{"waitFile" => "exit-now"}, %{"exit" => 1}]
    }

    context
    |> FakeAcp.install("opencode", %{"turns" => [turn | FakeAcp.turns()]}, enabled: true)
    |> FakeAcp.thread(@thread)
    |> FakeAcp.send_message("run then exit")
  end

  step "the OpenCode server exits with code 1", context do
    File.write!(Path.join(FakeAcp.fake(context).dir, "exit-now"), "")
    context
  end

  # --- slash commands --------------------------------------------------------------------

  defp command_thread(context, commands) do
    context
    |> FakeAcp.install("opencode", %{"availableCommands" => commands}, enabled: true)
    |> FakeAcp.thread(@thread)
  end

  step ~r|^OpenCode offers the command "/review"$|, context do
    command_thread(context, [%{"name" => "review", "description" => "Review code"}])
  end

  step ~r|^OpenCode offers the command "/git/commit" from ".opencode/command/git/commit.md"$|,
       context do
    file = Path.join(World.project(context).root, ".opencode/command/git/commit.md")
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, "Commit the staged changes.\n")
    command_thread(context, [%{"name" => "git/commit", "description" => "Commit"}])
  end

  step ~r|^OpenCode offers no command named "/review"$|, context do
    command_thread(context, [])
  end

  step "OpenCode does not list its commands within 10 seconds", context do
    command_thread(context, [])
  end

  step "listing OpenCode's commands fails", context do
    command_thread(context, [])
  end

  step "the user sends {string} to an OpenCode thread", %{args: [text]} = context do
    context = FakeAcp.send_message(context, text)
    FakeAcp.await_run(context, "completed")
    context
  end

  step "OpenCode runs its {string} command with {string}",
       %{args: [command, args]} = context do
    assert Enum.any?(prompts(context), &(prompt_text(&1) == "/#{command} #{args}"))
    context
  end

  step "a message starting with a file path such as {string} is still sent as a message",
       %{args: [text]} = context do
    context = FakeAcp.send_message(context, text)
    FakeAcp.await_runs(context, 2)
    assert prompt_text(List.last(prompts(context))) == text
    context
  end

  step "OpenCode receives it as an ordinary message", context do
    assert Enum.any?(prompts(context), &(prompt_text(&1) == "/review the last change"))
    context
  end

  # --- skills and commands for the project --------------------------------------------------

  step ~r|^the project has the OpenCode skill "deploy" and the command "/review"$|, context do
    root = World.project(context).root
    File.mkdir_p!(Path.join(root, ".opencode/command"))
    File.mkdir_p!(Path.join(root, ".opencode/skill/deploy"))
    File.write!(Path.join(root, ".opencode/command/review.md"), "Review the change.\n")
    File.write!(Path.join(root, ".opencode/skill/deploy/SKILL.md"), "# Deploy\n")

    context
    |> FakeAcp.install(
      "opencode",
      %{
        "availableCommands" => [
          %{"name" => "review", "description" => "Review the change"},
          %{"name" => "$deploy", "description" => "Deploy the project"}
        ]
      },
      enabled: true
    )
    |> FakeAcp.thread(@thread)
    |> FakeAcp.send_message("hello")
    |> tap(&FakeAcp.await_run(&1, "completed"))
  end

  step "the user opens the skill and command lists in an OpenCode thread", context do
    {providers, context} =
      FakeAcp.await_providers(context, fn providers ->
        entry = FakeAcp.find(providers, "opencode")
        entry && entry["slashCommands"] not in [nil, []]
      end)

    entry = FakeAcp.find(providers, "opencode")
    assert Enum.map(entry["slashCommands"], & &1["name"]) == ["review"]
    assert Enum.map(entry["skills"], & &1["name"]) == ["deploy"]

    # The shared "... are offered" step reads `context.slash_commands`.
    context
    |> Map.put(:providers, providers)
    |> Map.put(:slash_commands, entry["slashCommands"] ++ entry["skills"])
  end

  step "the project has the OpenCode skill \"greet\"", context do
    skill = Path.join(World.project(context).root, ".opencode/skill/greet/SKILL.md")
    File.mkdir_p!(Path.dirname(skill))
    File.write!(skill, "# Greet\n")

    context
    |> FakeAcp.install("opencode", %{}, enabled: true)
    |> FakeAcp.thread(@thread)
  end

  step "OpenCode 2 was restarted and has not finished scanning the project folder", context do
    # No session has advertised the project's commands yet, so the MC does
    # not know the skill: the message must still go through whole.
    assert FakeAcp.find(FakeAcp.entry("opencode") |> List.wrap(), "opencode") != nil
    context
  end

  step "the user sends \"$greet again please\" in an OpenCode thread", context do
    context = FakeAcp.send_message(context, "$greet again please")
    FakeAcp.await_run(context, "completed")
    context
  end

  step "OpenCode receives the message with the skill \"greet\" attached", context do
    assert Enum.any?(prompts(context), &(prompt_text(&1) =~ "$greet again please"))
    context
  end

  # OpenCode, already probed, with `config` from then on for the next session it opens.
  defp probed(context, config) do
    context = FakeAcp.install(context, "opencode", %{}, enabled: true)
    assert %{"models" => [_ | _]} = FakeAcp.probe("opencode")
    FakeAcp.configure(context, &Map.merge(&1, config))
  end

  defp snapshots(providers), do: FakeAcp.find(providers, "opencode")["workspaceSnapshots"]

  # OpenCode answers `session/new` once it has scanned the folder, then lists what it found.
  step "a project contains project-local skills and OpenCode is still finishing its initial scan for that location",
       context do
    skill = Path.join(World.project(context).root, ".opencode/skill/deploy/SKILL.md")
    File.mkdir_p!(Path.dirname(skill))
    File.write!(skill, "---\nname: deploy\ndescription: Deploy the project\n---\n")

    probed(context, %{
      "waitForFileOn" => %{"session/new" => "scanned"},
      "availableCommands" => [
        %{"name" => "customize-opencode", "description" => "Built into OpenCode"},
        %{"name" => "deploy", "description" => "Deploy the project"}
      ]
    })
  end

  step "the user opens a draft thread on OpenCode and lists slash skills", context do
    {_, context} = FakeAcp.open_config(context)
    root = World.project(context).root
    id = System.unique_integer([:positive])

    client =
      World.client(context)
      |> Mc.rpc(context.mc.environment, id, "server.refreshProviders", %{
        "instanceId" => "opencode",
        "cwd" => root
      })

    context |> World.put_client(client) |> Map.merge(%{skills_read: id, skills_cwd: root})
  end

  step "the MC waits for OpenCode's location scan to settle before caching the skills",
       context do
    asked = &(&1["recv"]["method"] == "session/new" and &1["recv"]["params"]["cwd"] == &2)
    await_fake(context, fn log -> Enum.any?(log, &asked.(&1, context.skills_cwd)) end)

    # Mid-scan the picker's request is still out, and the folder has no list yet.
    client = Mc.refute_frame(World.client(context), Mc.reply?(context.skills_read))
    assert FakeAcp.entry("opencode")["workspaceSnapshots"] == []

    File.write!(Path.join(FakeAcp.fake(context).dir, "scanned"), "")
    {reply, client} = Mc.await(client, Mc.reply?(context.skills_read))
    assert reply["t"] == "rpc.result"
    World.put_client(context, client)
  end

  step "the project's skills are listed and remain available after reload", context do
    cwd = context.skills_cwd

    listed = fn providers ->
      with [%{"cwd" => ^cwd, "slashCommands" => commands}] <- snapshots(providers),
           do: Enum.map(commands, & &1["name"])
    end

    all = ["customize-opencode", "deploy"]
    assert listed.(HalC2.Environment.providers()) == all
    # A client that reloads reads the MC's config afresh, and an agent probed again keeps
    # the folder's list.
    FakeAcp.probe("opencode")
    {providers, context} = context |> World.disconnect() |> FakeAcp.open_config()
    assert listed.(providers) == all
    context
  end

  step "the OpenCode server for the project does not answer", context do
    context = probed(context, %{"hangMethods" => ["session/new"]})
    # The read's 20-second bound, shortened; "{int} seconds pass" runs the read.
    World.put_app_env(:opencode_workspace_timeout_ms, 300)
    Map.put(context, :skills_read_on, {"opencode", World.project(context).root})
  end

  step "reading fails naming the project folder", context do
    assert {:error, %{"message" => message}} = context.reply
    assert message == "Failed to read OpenCode's skills and commands for '#{context.skills_cwd}'"
    context
  end

  # No list, not an empty one: the picker asks again, and gets what OpenCode has by then.
  step "the failure is not remembered as an empty list", context do
    assert FakeAcp.entry("opencode")["workspaceSnapshots"] == []

    context =
      FakeAcp.configure(context, fn config ->
        Map.merge(config, %{
          "hangMethods" => [],
          "availableCommands" => [%{"name" => "deploy", "description" => "Deploy"}]
        })
      end)

    Application.delete_env(:hal_c2, :opencode_workspace_timeout_ms)

    {_, context} =
      World.call!(context, "server.refreshProviders", %{
        "instanceId" => "opencode",
        "cwd" => context.skills_cwd
      })

    assert [%{"slashCommands" => [%{"name" => "deploy"}]}] =
             FakeAcp.entry("opencode")["workspaceSnapshots"]

    context
  end

  # OpenCode loads a folder when a session is opened there, its scan for skills included.
  step ~r|^the OpenCode server has not yet served project "(?<name>[^"]+)"$|,
       %{args: [name]} = context do
    context =
      context |> cold(%{"waitForFileOn" => %{"session/new" => "scanned"}}) |> skills_of(name)

    assert asked_for_commands(context) == 0
    context
  end

  step ~r|^the user opens the "\$" skill picker in "(?<name>[^"]+)"$|,
       %{args: [name]} = context do
    {_, context} = context |> skills_of(name) |> FakeAcp.open_config()
    id = System.unique_integer([:positive])
    params = %{"instanceId" => "opencode", "cwd" => context.skills_cwd}

    client =
      Mc.rpc(World.client(context), context.mc.environment, id, "server.refreshProviders", params)

    context |> World.put_client(client) |> Map.put(:skills_read, id)
  end

  step "HAL-C2 waits for OpenCode's directory scan to finish instead of caching an empty skill list",
       context do
    await_fake(context, fn _log -> asked_for_commands(context) == 1 end)
    client = Mc.refute_frame(World.client(context), Mc.reply?(context.skills_read))
    assert FakeAcp.entry("opencode")["workspaceSnapshots"] == []

    File.write!(Path.join(FakeAcp.fake(context).dir, "scanned"), "")
    {reply, client} = Mc.await(client, Mc.reply?(context.skills_read))
    assert reply["t"] == "rpc.result"
    assert offered(context) == ["deploy"]
    World.put_client(context, client)
  end

  step "OpenCode's workspace command list did not arrive within ten seconds", context do
    context = context |> cold(%{}) |> skills_of("shop")
    {{:ok, _}, context} = read_commands(context)
    assert offered(context) == ["deploy"]

    # The read's bound, shortened, and an OpenCode that never sends its list.
    World.put_app_env(:opencode_workspace_timeout_ms, 300)
    FakeAcp.configure(context, &Map.put(&1, "hangMethods", ["session/new"]))
    {{:error, _, _}, context} = read_commands(context)
    Application.delete_env(:hal_c2, :opencode_workspace_timeout_ms)
    FakeAcp.configure(context, &Map.put(&1, "hangMethods", []))
    Map.put(context, :asked_before, asked_for_commands(context))
  end

  step "the MC checks OpenCode again", context do
    assert %{"models" => [_ | _]} = FakeAcp.probe("opencode")
    context
  end

  step "the commands it read before are still offered", context do
    assert offered(context) == ["deploy"]
    context
  end

  step "the command list is asked for again", context do
    FakeAcp.configure(context, &Map.put(&1, "availableCommands", [%{"name" => "ship"}]))
    {{:ok, _}, context} = read_commands(context)
    assert asked_for_commands(context) == context.asked_before + 1
    assert offered(context) == ["ship"]
    context
  end

  defp cold(context, config) do
    deploy = %{"name" => "deploy", "description" => "Deploy the project"}
    probed(context, Map.put(config, "availableCommands", [deploy]))
  end

  defp skills_of(context, project),
    do: Map.put(context, :skills_cwd, World.project(context, project).root)

  defp read_commands(context) do
    params = %{"instanceId" => "opencode", "cwd" => context.skills_cwd}
    World.call(context, "server.refreshProviders", params)
  end

  # How often a session was opened in the project's folder, which is how it is read.
  defp asked_for_commands(%{skills_cwd: cwd} = context) do
    Enum.count(FakeAcp.log(context), fn line ->
      match?(%{"recv" => %{"method" => "session/new", "params" => %{"cwd" => ^cwd}}}, line)
    end)
  end

  # What the folder's lists hold.
  defp offered(%{skills_cwd: cwd}) do
    [%{"cwd" => ^cwd} = lists] = FakeAcp.entry("opencode")["workspaceSnapshots"]
    Enum.map(lists["slashCommands"] ++ lists["skills"], & &1["name"])
  end

  # --- attachments -----------------------------------------------------------------------------

  @png "PNGDATA-not-a-real-png"

  defp image_capable(context, extra \\ %{}) do
    config =
      Map.merge(
        %{
          "capabilities" => %{
            "promptCapabilities" => %{"image" => true, "embeddedContext" => true}
          }
        },
        extra
      )

    context
    |> FakeAcp.install("opencode", config, enabled: true)
    |> FakeAcp.thread(@thread)
  end

  # One attachment as a client sends it: its upload in the attachments dir.
  defp attach(_context, name, mime, bytes) do
    id = "pending-#{HalC2.Environment.uuid4()}"
    File.mkdir_p!(HalC2.Attachments.dir())
    File.write!(Path.join(HalC2.Attachments.dir(), id <> Path.extname(name)), bytes)

    {%{
       "type" => if(String.starts_with?(mime, "image/"), do: "image", else: "file"),
       "id" => id,
       "name" => name,
       "mimeType" => mime,
       "sizeBytes" => byte_size(bytes)
     }, id}
  end

  defp send_attached(context, text, attachment) do
    FakeAcp.send_message(context, text, nil, %{"attachments" => [attachment]})
  end

  # The saved path the thread's message claims for the upload `id`.
  defp claimed_path(context, _id) do
    World.thread_id(context, @thread)
    |> HalC2.Streams.state()
    |> StreamState.list("message")
    |> Enum.filter(&(&1["attachments"] not in [nil, []]))
    |> List.last()
    |> then(&hd(&1["attachments"]))
    |> HalC2.Attachments.path()
  end

  @mimes %{
    ".html" => "text/html",
    ".md" => "text/markdown",
    ".csv" => "text/csv",
    ".css" => "text/css",
    ".txt" => "text/plain",
    ".png" => "image/png"
  }

  step "the user sends an OpenCode turn with the attachment {string}",
       %{args: [file]} = context do
    context = if context[:fakes], do: context, else: image_capable(context)
    {attachment, id} = attach(context, file, @mimes[Path.extname(file)], "file body\n")
    context = send_attached(context, "look at this", attachment)
    FakeAcp.await_run(context, "completed")
    Map.put(context, :attachment_id, id)
  end

  step "the turn runs and the prompt names the file's path instead of attaching it", context do
    prompt = List.last(prompts(context))
    assert prompt_text(prompt) =~ claimed_path(context, context.attachment_id)
    assert Enum.all?(prompt["prompt"], &(&1["type"] == "text"))
    context
  end

  step "a plain text file is still attached as a file", context do
    {attachment, _id} = attach(context, "notes.txt", "text/plain", "plain notes\n")
    context = send_attached(context, "and this", attachment)
    FakeAcp.await_runs(context, 2)
    prompt = List.last(prompts(context))

    assert [%{"resource" => %{"mimeType" => "text/plain", "text" => "plain notes\n"}}] =
             Enum.filter(prompt["prompt"], &(&1["type"] == "resource"))

    context
  end

  step "the user sends an OpenCode turn with an attached image", context do
    context = if context[:fakes], do: context, else: image_capable(context)
    {attachment, id} = attach(context, "pic.png", "image/png", @png)
    context = send_attached(context, "what is this", attachment)
    FakeAcp.await_run(context, "completed")
    Map.put(context, :attachment_id, id)
  end

  step "the user steers a running OpenCode turn with an attached image", context do
    turn = %{
      "match" => "a long look",
      "steps" => [%{"waitFile" => "steer-done"}, %{"text" => "Seen."}]
    }

    context = image_capable(context, %{"turns" => [turn | FakeAcp.turns()]})
    context = FakeAcp.send_message(context, "a long look")

    await_fake(context, fn log ->
      Enum.any?(log, &match?(%{"recv" => %{"method" => "session/prompt"}}, &1))
    end)

    {attachment, id} = attach(context, "pic.png", "image/png", @png)
    thread_id = World.thread_id(context, @thread)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => thread_id,
        "messageId" => "msg-#{System.unique_integer([:positive])}",
        "text" => "and this image",
        "attachments" => [attachment],
        "dispatchMode" => %{"type" => "start_immediately"},
        "deliveryIntent" => "steer"
      })

    # The fake polls for the file without reading its input, so the steer's
    # prompt is only logged once the held turn is released.
    File.write!(Path.join(FakeAcp.fake(context).dir, "steer-done"), "")
    await_fake(context, fn _log -> length(prompts(context)) >= 2 end)
    FakeAcp.await_run(context, "completed")
    Map.put(context, :attachment_id, id)
  end

  step "OpenCode receives the image as a file", context do
    prompt = List.last(prompts(context))

    assert [%{"type" => "image", "mimeType" => "image/png", "data" => data}] =
             Enum.filter(prompt["prompt"], &(&1["type"] == "image"))

    assert Base.decode64!(data) == @png
    context
  end

  step "the prompt still names the image's path", context do
    assert prompt_text(List.last(prompts(context))) =~
             claimed_path(context, context.attachment_id)

    context
  end

  # --- the protocol log ----------------------------------------------------------------

  # What an OpenCode turn says, reads and writes, none of which the log may hold.
  @said ["the reply says plum", "a private thought", "cat /etc/quince", "the file held mango"]

  step "OpenCode streams text, tool input and tool output", context do
    [reply, thought, input, output] = @said

    context =
      opencode_2(context, [
        %{
          "match" => "asked about medlar",
          "steps" => [
            %{"thought" => thought},
            %{
              "update" => %{
                "sessionUpdate" => "tool_call",
                "toolCallId" => "call-1",
                "title" => input,
                "kind" => "execute",
                "status" => "in_progress",
                "rawInput" => %{"command" => input}
              }
            },
            %{
              "update" => %{
                "sessionUpdate" => "tool_call_update",
                "toolCallId" => "call-1",
                "status" => "completed",
                "content" => [
                  %{"type" => "content", "content" => %{"type" => "text", "text" => output}}
                ],
                "rawOutput" => %{"output" => output}
              }
            },
            %{"text" => reply}
          ]
        }
      ])
      |> FakeAcp.thread(@thread)
      |> FakeAcp.send_message("asked about medlar")

    FakeAcp.await_run(context, "completed")
    context
  end

  defp protocol_log(context),
    do: context |> World.thread_id(@thread) |> HalC2.ProviderLog.path() |> File.read!()

  # OpenCode 2 over ACP. Its text arrives a few characters at a time, and those pieces are
  # left out of every provider's log; the prompt's own reply says the turn ended.
  step "the protocol log records each event's direction, kind and structure", context do
    records =
      for [_, json] <- Regex.scan(~r/^\[[^\]]+\] NTIVE: (.*)$/m, protocol_log(context)),
          record = JSON.decode!(json),
          record["kind"] != "session-options",
          do: record

    assert records != []

    for record <- records do
      assert record["direction"] == "incoming"
      assert record["messageKind"] in ~w(request response notification error)
      assert %{"valueType" => _} = record["payload"]
    end

    assert [
             %{"update" => "tool_call", "status" => "in_progress", "payload" => call},
             %{"update" => "tool_call_update", "status" => "completed", "payload" => result}
           ] = Enum.filter(records, &(&1["update"] in ["tool_call", "tool_call_update"]))

    assert call == %{"valueType" => "object", "fieldCount" => 6}
    assert result == %{"valueType" => "object", "fieldCount" => 5}
    assert %{"messageKind" => "response"} = List.last(records)
    context
  end

  # In the whole file, HAL-C2's own records of the thread beside OpenCode's included.
  step "it holds none of the text, input or output", context do
    log = protocol_log(context)
    assert log =~ "CANON: "
    for text <- ["asked about medlar" | @said], do: refute(log =~ text, text)
    for word <- ~w(plum quince mango medlar), do: refute(log =~ word, word)

    # The thread itself has them.
    state = World.await_stream(World.thread_id(context, @thread), & &1)
    shown = inspect(StreamState.list(state, "turn-item"), limit: :infinity)
    for word <- ~w(plum quince mango), do: assert(shown =~ word, word)
    context
  end

  step "protocol logging is on and the log cannot be written", context do
    World.put_app_env(:provider_event_log, true)
    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:hal_c2, :provider_log_failing) end)

    context =
      context
      |> FakeAcp.install("opencode", models(@connected), enabled: true)
      |> FakeAcp.thread(@thread)

    # A folder where the log goes fails every write, as a full disk would.
    path = context |> World.thread_id(@thread) |> HalC2.ProviderLog.path()
    File.rm_rf!(path)
    File.mkdir_p!(path)
    Application.delete_env(:hal_c2, :provider_log_failing)
    Map.put(context, :unwritable_log, path)
  end

  step "an OpenCode turn runs", context do
    {context, log} =
      ExUnit.CaptureLog.with_log(fn ->
        context = FakeAcp.send_message(context, "hello")
        FakeAcp.await_run(context, "completed")
        context
      end)

    Map.put(context, :mc_log, log)
  end

  # OpenCode 1.14.19 here; the log is the same code for OpenCode 2.
  step "the turn runs normally", context do
    state = World.await_stream(World.thread_id(context, @thread), & &1)

    assert [%{"text" => "Hello from the fake agent"}] =
             for(
               item <- StreamState.list(state, "turn-item"),
               item["type"] == "assistant_message",
               do: item
             )

    assert File.ls!(context.unwritable_log) == []
    context
  end

  step "the MC logs the warning {string}", %{args: [warning]} = context do
    # Once for the streak of failures, not for each event.
    assert length(String.split(context.mc_log, warning)) == 2
    refute context.mc_log =~ "Failed to log a"
    context
  end

  # --- Go usage read again, and through a Console key -----------------------------------

  defp go_windows,
    do: %{
      "usage" => %{
        "rolling" => %{"percent" => 12.5, "resetsAt" => "2026-09-26T15:00:00Z"},
        "weekly" => %{"percent" => 40, "resetsAt" => "2026-09-30T00:00:00Z"},
        "monthly" => %{"percent" => 75, "resetsAt" => "2026-10-01T00:00:00Z"}
      }
    }

  defp go_install(context, %{} = auth, respond),
    do: go_install(context, [{"OPENCODE_AUTH_CONTENT", JSON.encode!(auth)}], respond)

  defp go_install(context, environment, respond) do
    {url, log} = HalC2.Test.FakeHttp.start(%{"/zen/go/v1/usage" => respond})
    Application.put_env(:hal_c2, :opencode_go_usage_url, url <> "/zen/go/v1/usage")
    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:hal_c2, :opencode_go_usage_url) end)

    context
    |> FakeAcp.install("opencode", models(@connected), enabled: true)
    |> tap(fn _ ->
      FakeAcp.settings(
        &Map.put(&1, "providerInstances", %{
          "opencode" => %{
            "driver" => "opencode",
            "environment" =>
              for({name, value} <- environment, do: %{"name" => name, "value" => value})
          }
        })
      )
    end)
    |> Map.put(:usage_log, log)
  end

  # A limits refresh that probes no real CLI but OpenCode's service.
  defp refresh_limits do
    FakeAcp.services()

    for key <- [:codex_command, :claude_command],
        Application.get_env(:hal_c2, key) == nil,
        do: World.put_app_env(key, ["hal-c2-test-no-#{key}"])

    HalC2.Test.Mc.ensure(HalC2.ProviderUsageLimits)
    :ok = HalC2.ProviderUsageLimits.refresh()
    :sys.get_state(HalC2.ProviderUsageLimits)
    :ok
  end

  step "reading its Go usage timed out when OpenCode started", context do
    # The startup read, against a service that fails its first read; from
    # here the same service answers.
    context = go_timeout_once(context)
    refresh_limits()

    assert %{"unavailable" => %{"reason" => "probeFailed"}} =
             HalC2.ProviderUsageLimits.get("opencode")

    context
  end

  # The usage service fails while it is down (the timed-out startup read) and
  # answers once the scenario brings it back, at the next health check.
  defp go_timeout_once(context) do
    {:ok, down} = Agent.start_link(fn -> true end)

    context =
      go_install(
        context,
        %{"opencode-go" => %{"type" => "api", "key" => "go-key"}},
        fn _conn ->
          if Agent.get(down, & &1),
            do: {503, %{"error" => "timed out"}},
            else: {200, go_windows()}
        end
      )

    Map.put(context, :go_down, down)
  end

  step "the next health check comes round", context do
    Agent.update(context.go_down, fn _ -> false end)
    before = length(HalC2.Test.FakeHttp.requests(context.usage_log))
    refresh_limits()
    {providers, context} = FakeAcp.open_config(context)

    context
    |> Map.put(:usage_before, before)
    |> Map.put(:providers, providers)
  end

  step "the Go usage is read again without restarting OpenCode", context do
    assert length(HalC2.Test.FakeHttp.requests(context.usage_log)) > context.usage_before

    assert %{"windows" => [_ | _]} = HalC2.ProviderUsageLimits.get("opencode")
    context
  end

  # OpenCode 2 imports `auth.json` into its own database once, and keeps a key replaced
  # since there alone.
  step "a local OpenCode 2 whose Go key was replaced after it imported \"auth.json\"",
       context do
    data = Path.join(HalC2.Test.Mc.Host.home(context), ".local/share")

    OpencodeDatabase.write(data, [
      {"opencode-go", OpencodeDatabase.key("expired-go-key"), 0},
      {"opencode-go", OpencodeDatabase.key("go-key"), 1}
    ])

    File.write!(
      Path.join(data, "opencode/auth.json"),
      JSON.encode!(%{"opencode-go" => %{"type" => "api", "key" => "expired-go-key"}})
    )

    context =
      go_install(context, [{"XDG_DATA_HOME", data}], fn conn ->
        if Plug.Conn.get_req_header(conn, "authorization") == ["Bearer go-key"],
          do: {200, go_windows()},
          else: {401, %{"error" => "expired"}}
      end)

    FakeAcp.configure(context, &Map.put(&1, "version", "2.2.0"))
  end

  # The service refuses it: only "go-key" is answered above.
  step "the key left in \"auth.json\" has expired", context do
    url = Application.fetch_env!(:hal_c2, :opencode_go_usage_url)
    headers = [{~c"authorization", ~c"Bearer expired-go-key"}]
    {:ok, {{_, status, _}, _, _}} = :httpc.request(:get, {to_charlist(url), headers}, [], [])
    assert status == 401
    Map.put(context, :asked, length(HalC2.Test.FakeHttp.requests(context.usage_log)))
  end

  step "the user is not told {string}", %{args: [text]} = context do
    refute JSON.encode!(context.providers) =~ text
    context
  end

  step "a local OpenCode runs Go through a connected Console API key", context do
    go_install(
      context,
      %{
        "opencode-go" => %{"type" => "api", "key" => "expired-go-key"},
        "opencode" => %{"type" => "api", "key" => "console-key"}
      },
      fn conn ->
        if Plug.Conn.get_req_header(conn, "authorization") == ["Bearer console-key"],
          do: {200, go_windows()},
          else: {401, %{"error" => "expired"}}
      end
    )
  end

  step "its separate OpenCode Go key has expired", context do
    context
  end

  step "OpenCode Go shows its windows read through the Console API key", context do
    # `context.providers` was read by "the user opens the limits view".
    assert %{"windows" => windows} = FakeAcp.find(context.providers, "opencode")["usageLimits"]
    assert length(windows) == 3

    auths =
      Enum.map(HalC2.Test.FakeHttp.requests(context.usage_log), & &1["authorization"])

    assert "Bearer console-key" in auths
    assert List.last(auths) == "Bearer console-key"
    context
  end

  # --- an approval that names its permission and patterns --------------------------------

  step "OpenCode asks for the \"bash\" permission for {string} and {string}",
       %{args: [one, two]} = context do
    context =
      FakeAcp.configure(context, fn config ->
        Map.update(
          config,
          "turns",
          [],
          &[
            %{
              "match" => "ask with patterns",
              "steps" => [
                %{
                  "permission" => %{
                    "toolCallId" => "bash-1",
                    "name" => "bash",
                    "title" => "bash",
                    "kind" => "execute",
                    "rawInput" => %{"patterns" => [one, two]}
                  }
                },
                %{"text" => "Done."}
              ]
            }
            | &1
          ]
        )
      end)

    context
    |> FakeAcp.send_message("ask with patterns")
    |> Map.put(:patterns, [one, two])
  end

  defp approval_prompt(context) do
    request = FakeAcp.await_request(context)

    World.await_stream(World.thread_id(context, @thread), fn state ->
      Enum.find(
        StreamState.list(state, "turn-item"),
        &(&1["type"] == "approval_request")
      )
    end)
    |> Map.put_new(:_request, request)
  end

  step "the approval is titled {string}", %{args: [title]} = context do
    item = approval_prompt(context)
    assert hd(String.split(item["prompt"], "\n")) == title
    Map.put(context, :approval_prompt, item["prompt"])
  end

  step "it lists {string} and {string} on separate lines",
       %{args: [one, two]} = context do
    assert String.split(context.approval_prompt, "\n") == ["bash", one, two]
    context
  end

  # --- a tool killed for memory -------------------------------------------------------------

  step "two threads run on the same local OpenCode server", context do
    heavy = %{
      "match" => "heavy work",
      "steps" =>
        Enum.map(
          [
            %{
              "sessionUpdate" => "tool_call",
              "toolCallId" => "oom-1",
              "title" => "bash",
              "kind" => "execute",
              "status" => "in_progress",
              "rawInput" => %{"command" => "make all"}
            },
            %{
              "sessionUpdate" => "tool_call_update",
              "toolCallId" => "oom-1",
              "status" => "failed",
              "content" => [
                %{
                  "type" => "content",
                  "content" => %{"type" => "text", "text" => "bash: line 1: 4242 Killed\n"}
                }
              ],
              "rawOutput" => %{"error" => "Process killed: out of memory"}
            }
          ],
          &%{"update" => &1}
        ) ++ [%{"text" => "The build tool was killed."}]
    }

    context
    |> FakeAcp.install("opencode", %{"turns" => [heavy | FakeAcp.turns()]}, enabled: true)
    |> FakeAcp.thread("first")
    |> FakeAcp.thread("second")
  end

  step "a tool in the first thread is killed for using too much memory", context do
    context =
      context
      |> Map.put(:thread, "first")
      |> FakeAcp.send_message("heavy work")

    FakeAcp.await_run(context, "completed", "first")

    context
    |> Map.put(:thread, "second")
    |> FakeAcp.send_message("light work")
  end

  step "the first thread's turn says the tool was killed", context do
    state = HalC2.Streams.state(World.thread_id(context, "first"))

    assert [%{"type" => "command_execution", "status" => "failed", "output" => output}] =
             Enum.filter(
               StreamState.list(state, "turn-item"),
               &(&1["type"] == "command_execution")
             )

    assert output =~ "Killed"
    context
  end

  step "the second thread keeps working", context do
    FakeAcp.await_run(context, "completed", "second")
    context
  end

  # --- a current server is ready ----------------------------------------------------------------

  step "the MC starts an OpenCode server of the supported version", context do
    context = context |> World.fake_providers() |> World.launch_on(@thread, "opencode", "hello")
    World.await_idle(context, @thread)
    [{runtime, _}] = Registry.lookup(HalC2.Acp.Registry, World.thread_id(context, @thread))
    %{server: %{url: url}} = :sys.get_state(runtime)
    Map.put(context, :ready_server, url)
  end

  step "OpenCode reports that the server is ready", context do
    assert {:ok, socket} = connect(context.ready_server)
    :gen_tcp.close(socket)
    context
  end

  step "the first prompt is sent to it", context do
    World.await_provider_log(context, "acp", &(get_in(&1, ["in", "method"]) == "session/prompt"))
    World.await_runs(context, @thread, ["completed"])
    context
  end

  # --- an idle report for an earlier prompt ---------------------------------------------------------

  step "two OpenCode prompts were sent close together", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "opencode", "wait, it ends as steered")

    World.await_running(context, @thread)

    context
    |> Map.put(:running, %{thread: World.thread_id(context, @thread)})
    |> Map.put(:thread, @thread)
  end

  step "OpenCode reports the first prompt idle", context do
    # The steer lands as the first prompt's loop ends (its idle report).
    context = Map.put(context, :steered, true)

    {{:ok, _}, context} =
      World.dispatch(context, %{
        "type" => "message.dispatch",
        "threadId" => context.running.thread,
        "messageId" => "steer-#{System.unique_integer([:positive])}",
        "text" => "this keeps working",
        "attachments" => [],
        "dispatchMode" => %{"type" => "start_immediately"},
        "deliveryIntent" => "steer"
      })

    World.await_value(context, @thread, fn state ->
      Enum.any?(StreamState.list(state, "message"), &String.contains?(&1["id"], ":msg-steer"))
    end)

    context
  end

  step "the second run is still working", context do
    assert World.runs(context, @thread) |> Enum.map(& &1["status"]) == ["running"]
    context
  end

  # --- upgraded in place --------------------------------------------------------------------------------

  step "the MC started with OpenCode 1.18 installed", context do
    context =
      FakeAcp.install(
        context,
        "opencode",
        Map.put(models(@connected), "version", "1.18.0"),
        enabled: true
      )

    assert FakeAcp.probe("opencode")["version"] == "1.18.0"
    context
  end

  step "OpenCode is upgraded in place to 2.2", context do
    context = FakeAcp.configure(context, &Map.put(&1, "version", "2.2.0"))
    Map.put(context, :probe_starts, probe_starts(context))
  end

  # Probe processes run in a scratch folder; a thread's own run in the project.
  defp probe_starts(context) do
    root = World.project(context).root
    Enum.count(FakeAcp.starts(context), &(&1["cwd"] != root))
  end

  step "the user sends a message in a new OpenCode thread", context do
    context =
      context
      |> FakeAcp.thread(@thread)
      |> FakeAcp.send_message("hello after the upgrade")

    FakeAcp.await_run(context, "completed")
    context
  end

  step "the session opens through OpenCode 2", context do
    assert [_ | _] = FakeAcp.received(context, "session/new")
    assert [_ | _] = FakeAcp.received(context, "session/prompt")
    context
  end

  step "an OpenCode already seen as 2 is not checked again", context do
    context = FakeAcp.send_message(context, "and again")
    FakeAcp.await_runs(context, 2)
    assert probe_starts(context) == context.probe_starts
    context
  end

  # --- deleting a thread interrupted before its message was sent ------------------------------------------

  step "the user sent a message to an OpenCode thread", context do
    context =
      context
      |> FakeAcp.install(
        "opencode",
        %{"waitForFileOn" => %{"session/new" => "open-session"}},
        enabled: true
      )
      |> FakeAcp.thread(@thread)
      |> Map.put(:thread, @thread)

    # Starting the turn blocks in opening the session (which the fake holds),
    # so it happens in its own task while the test goes on.
    task = Task.async(fn -> FakeAcp.send_message(context, "never sent") end)
    await_fake(context, fn _log -> FakeAcp.received(context, "session/new") != [] end)
    Map.put(context, :send_task, task)
  end

  step "the turn was interrupted before OpenCode received the message", context do
    # The stop is written while the session is still opening; answering the
    # runtime's side of it has to wait for the opening, so it runs aside too.
    stop =
      Task.async(fn ->
        HalC2.Orchestration.dispatch(%{
          "type" => "run.interrupt",
          "commandId" => "cmd-#{System.unique_integer([:positive])}",
          "threadId" => World.thread_id(context, @thread)
        })
      end)

    # Only once the stop is recorded may the session finish opening.
    World.await_stream(World.thread_id(context, @thread), fn state ->
      state
      |> StreamState.list("turn-item")
      |> Enum.find(&(&1["type"] == "run_interrupt_request"))
    end)

    File.write!(Path.join(FakeAcp.fake(context).dir, "open-session"), "")
    Task.await(context.send_task, 10_000)
    Task.await(stop, 10_000)
    FakeAcp.await_run(context, "interrupted")
    assert FakeAcp.received(context, "session/prompt") == []
    context
  end

  step "the user deletes the thread", context do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.delete",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, @thread)
      })

    context
  end

  step "the thread is deleted", context do
    assert World.thread(context, @thread)["deletedAt"]
    context
  end

  step "the user can start a new thread straight away", context do
    context =
      context
      |> FakeAcp.thread("fresh")
      |> FakeAcp.send_message("hello again")

    FakeAcp.await_run(context, "completed", "fresh")
    context
  end

  # --- access mode, subagents and their limits -------------------------------------------------

  # OpenCode 2's session ids: the thread's own, and its subagent's.
  @root "ses_2b1a0f9e8d7c6b5a4f3e2d1c0b"
  @session "ses_3c1e2b345a67b89c0d1e2f3a4b"

  # The subagent tool's answer to a background start.
  @in_background "The subagent is working in the background (sessionID: #{@session}). " <>
                   "You will be notified automatically when it finishes."

  # An OpenCode 2 whose sessions the steps can name: a new session is `@root`.
  defp opencode_2(context, turns),
    do:
      FakeAcp.install(
        context,
        "opencode",
        %{"version" => "2.2.0", "sessionId" => @root, "turns" => turns ++ FakeAcp.turns()},
        enabled: true
      )

  # OpenCode 1's `task` call, as far as its start and end.
  defp task_call(id, output, status \\ "completed") do
    [
      %{
        "update" => %{
          "sessionUpdate" => "tool_call",
          "toolCallId" => id,
          "title" => "task",
          "kind" => "other",
          "status" => "in_progress",
          "rawInput" => %{"description" => "Explore", "prompt" => "Explore the codebase"}
        }
      },
      %{
        "update" => %{
          "sessionUpdate" => "tool_call_update",
          "toolCallId" => id,
          "status" => status,
          "content" => [
            %{"type" => "content", "content" => %{"type" => "text", "text" => output}}
          ]
        }
      }
    ]
  end

  # OpenCode 2 asks for its subagent's permissions on the thread's own session, naming the
  # child in `_meta` and its title (packages/cli/src/acp: permission.ts).
  defp child_permission(call) do
    child = %{"id" => @session, "parentID" => @root, "depth" => 1, "title" => "Explore"}

    call
    |> Map.update!("title", &"Explore: #{&1}")
    |> Map.put("_meta", %{"opencode/child-session" => child})
  end

  defp command_permission(id, child?) do
    call = %{
      "toolCallId" => id,
      "name" => "bash",
      "title" => "ls",
      "kind" => "execute",
      "rawInput" => %{"command" => "ls"}
    }

    %{"permission" => if(child?, do: child_permission(call), else: call)}
  end

  # The subagent's own `subagent` call: OpenCode 2 fails it past its depth limit (1 unless
  # `experimental.subagent_depth` raises it) before asking anything.
  defp nested_permission(id) do
    %{
      "permission" =>
        child_permission(%{
          "toolCallId" => id,
          "name" => "subagent",
          "title" => "subagent",
          "kind" => "think",
          "rawInput" => %{
            "agent" => "general",
            "description" => "Deeper",
            "prompt" => "go deeper"
          }
        })
    }
  end

  defp edit_permission do
    %{
      "permission" =>
        child_permission(%{
          "toolCallId" => "edit-1",
          "name" => "edit",
          "title" => "edit src/app.ts",
          "kind" => "edit",
          "rawInput" => %{"filePath" => "src/app.ts", "oldString" => "a", "newString" => "b"}
        })
    }
  end

  # The `subagent` call of a subagent that ran in the foreground and answered.
  defp finished_subagent(id, answer \\ "Explored.") do
    input = %{
      "agent" => "general",
      "description" => "Explore",
      "prompt" => "Explore the codebase"
    }

    text = ~s(<subagent sessionID="#{@session}" state="completed">\n#{answer}\n</subagent>)
    subagent_tool(id, input, "completed", text)
  end

  defp full_access_thread(context, extra_turns) do
    two = %{
      "match" => "approve",
      "steps" => [
        command_permission("cmd-2", true),
        nested_permission("nested-2"),
        %{"text" => "Done."}
      ]
    }

    context
    |> opencode_2(extra_turns ++ [two])
    |> FakeAcp.thread(@thread, "full-access")
    |> Map.put(:thread, @thread)
    |> Map.put(:runs_total, 2)
    # The shared "changes the thread to approval required" step addresses
    # its thread as "Codex work".
    |> Map.update!(:threads, &Map.put(&1, "Codex work", &1[@thread]))
  end

  step "the thread started OpenCode in full access and the thread's own session exists",
       context do
    two = %{
      "match" => "approve",
      "steps" =>
        [command_permission("cmd-1", false)] ++
          start_in_background("task-1") ++ [nested_permission("nested-1"), %{"text" => "Done."}]
    }

    context = full_access_thread(context, [two])
    context = FakeAcp.send_message(context, "wake up")
    FakeAcp.await_run(context, "completed")
    context
  end

  step "the thread started OpenCode in full access and a subagent session the thread started exists",
       context do
    one = %{
      "match" => "start the subagent",
      "steps" => finished_subagent("task-1") ++ [%{"text" => "Done."}]
    }

    context = full_access_thread(context, [one])
    context = FakeAcp.send_message(context, "start the subagent")
    FakeAcp.await_run(context, "completed")
    context
  end

  step "the thread started OpenCode in full access and a subagent session the thread later resumes exists",
       context do
    one = %{
      "match" => "start the subagent",
      "steps" => start_in_background("task-1") ++ [%{"text" => "Started."}]
    }

    context = full_access_thread(context, [one])
    context = FakeAcp.send_message(context, "start the subagent")
    FakeAcp.await_run(context, "completed")
    context
  end

  step ~r/^OpenCode is asked for approval before .+ runs a command$/, context do
    Map.put(context, :asked, FakeAcp.await_request(context))
  end

  # Answers the one approval and checks the subagent's own ask to delegate was
  # refused without ever reaching the user.
  defp assert_no_nesting(context) do
    FakeAcp.respond(context, context.asked["id"], %{"decision" => "accept"})
    FakeAcp.await_runs(context, context.runs_total)

    assert length(runtime_requests(context)) == 1

    answers =
      for %{"result" => %{"outcome" => %{"optionId" => option}}} <- FakeAcp.answers(context),
          do: option

    assert ["once", "reject"] = answers
    context
  end

  defp runtime_requests(context) do
    World.thread_id(context, @thread)
    |> HalC2.Streams.state()
    |> StreamState.list("runtime-request")
  end

  step "a subagent session still cannot start subagents of its own", context do
    assert_no_nesting(context)
  end

  step "the subagent keeps the limits its own agent adds", context do
    assert_no_nesting(context)
  end

  # --- a subagent under the thread's access mode -------------------------------------------------

  step "an OpenCode subagent wants to edit a file", context do
    turn = %{
      "match" => "let the subagent edit",
      "steps" =>
        start_in_background("task-1") ++
          [edit_permission(), nested_permission("nested-1"), %{"text" => "Done."}]
    }

    context =
      context
      |> FakeAcp.configure(&Map.update(&1, "turns", [], fn turns -> [turn | turns] end))
      |> FakeAcp.send_message("let the subagent edit")
      |> Map.put(:thread, @thread)
      |> Map.put(:runs_total, 1)

    Map.put(context, :asked, FakeAcp.await_request(context))
  end

  step "the user is asked for approval in the parent thread", context do
    assert context.asked["status"] == "pending"
    context
  end

  # --- a request from a subagent not yet announced ---------------------------------------------------

  step "an OpenCode subagent asks for approval before OpenCode says which run it belongs to",
       context do
    turn = %{
      "match" => "let the subagent edit",
      "steps" => [edit_permission() | finished_subagent("task-1")] ++ [%{"text" => "Done."}]
    }

    context
    |> opencode_2([turn])
    |> FakeAcp.thread(@thread, "approval-required")
    |> FakeAcp.send_message("let the subagent edit")
    |> Map.put(:thread, @thread)
  end

  step "OpenCode names the subagent's parent shortly after", context do
    Map.put(context, :asked, FakeAcp.await_request(context))
  end

  step "the approval reaches the thread that started the subagent", context do
    assert context.asked["kind"] == "file-change"
    FakeAcp.respond(context, context.asked["id"], %{"decision" => "accept"})
    FakeAcp.await_runs(context, 1)
    context
  end

  # --- a subagent outside the project (upstream #35401) ------------------------------------------------

  # Where the subagent reads: a folder outside the project.
  @outside "/srv/outside/notes.txt"

  step "the user started OpenCode with Full access", context do
    context
    |> FakeAcp.install("opencode", %{}, enabled: true)
    |> FakeAcp.thread(@thread, "full-access")
    |> Map.put(:opencode, 1)
  end

  step "the user started OpenCode 1 with approval required", context do
    context
    |> FakeAcp.install("opencode", %{"version" => "1.19.0"}, enabled: true)
    |> FakeAcp.thread(@thread, "approval-required")
    |> Map.put(:opencode, 1)
  end

  step "the user started OpenCode 2 with approval required", context do
    context
    |> opencode_2([])
    |> FakeAcp.thread(@thread, "approval-required")
    |> Map.put(:opencode, 2)
  end

  step "a new subagent reads a folder outside the project", context do
    child_read(context, @outside, "external_directory", Path.dirname(@outside) <> "/*")
  end

  # The rule of the user's own OpenCode for it is OpenCode's default, ask.
  step "a new subagent reads the project's .env file", context do
    child_read(context, ".env", "read", ".env")
  end

  # A new subagent's read of `path`, inside the call that starts it. OpenCode asks about it,
  # and about `pattern`, only when its own `rule` says ask: OpenCode 1 on the subagent's
  # session, which its ACP never forwards, OpenCode 2 on the thread's own session.
  defp child_read(context, path, rule, pattern) do
    ask = %{
      "permission" => read_call(path),
      "rule" => rule,
      "patterns" => [pattern],
      "child" => true
    }

    {opened, ended} =
      case context.opencode do
        1 -> Enum.split(task_call("task-1", "Read it."), 1)
        2 -> Enum.split(finished_subagent("task-1", "Read it."), 2)
      end

    turn = %{
      "match" => "read it",
      "steps" => opened ++ [ask | ended] ++ [%{"text" => "Done."}]
    }

    context
    |> FakeAcp.configure(&Map.update(&1, "turns", [turn], fn turns -> [turn | turns] end))
    |> FakeAcp.send_message("read it")
  end

  defp read_call(path) do
    child_permission(%{
      "toolCallId" => "child-read",
      "name" => "read",
      "title" => "read #{path}",
      "kind" => "read",
      "locations" => [%{"path" => path}],
      "rawInput" => %{"filePath" => path}
    })
  end

  step "the read proceeds without a permission prompt", context do
    state = FakeAcp.await_run(context, "completed")
    assert StreamState.list(state, "runtime-request") == []

    assert [%{"external_directory" => "allow"}] =
             for(%{"ruled" => r} <- FakeAcp.log(context), do: r)

    context
  end

  step "the subagent is told that the read was refused", context do
    FakeAcp.await_run(context, "completed")

    assert [%{"session" => "ses_child", "permission" => "external_directory"} = reply] =
             for(%{"reply" => r} <- FakeAcp.log(context), do: r)

    # With a message OpenCode lets the subagent go on, and without one it stops it.
    assert %{"reply" => "reject", "message" => "HAL-C2 refused this" <> _} = reply
    context
  end

  # Once: OpenCode keeps no rule of it, and asks again the next time.
  step "the read is granted that one time", context do
    FakeAcp.await_run(context, "completed")

    assert [%{"session" => "ses_child", "permission" => "read", "reply" => "once"}] =
             for(%{"reply" => r} <- FakeAcp.log(context), do: r)

    context
  end

  step "the parent thread shows no refusal", context do
    state = FakeAcp.await_run(context, "completed")
    refute Enum.any?(StreamState.list(state, "turn-item"), &(&1["type"] == "system_notice"))
    context
  end

  step "the turn completes without a permission prompt", context do
    state = FakeAcp.await_run(context, "completed")
    assert StreamState.list(state, "runtime-request") == []

    assert Enum.any?(
             StreamState.list(state, "message"),
             &(&1["role"] == "assistant" and &1["text"] =~ "Done.")
           )

    context
  end

  step "the parent thread shows which permission was refused and how to allow it", context do
    notice =
      World.await_stream(World.thread_id(context, @thread), fn state ->
        Enum.find(StreamState.list(state, "turn-item"), &(&1["type"] == "system_notice"))
      end)

    assert notice["message"] =~ ~s["external_directory" (#{Path.dirname(@outside)}/*)]
    assert notice["message"] =~ ~s(allow "external_directory" in the permissions)
    context
  end

  step "the user is asked to approve the subagent's read in the parent thread", context do
    asked = FakeAcp.await_request(context)
    assert asked["kind"] == "file-read"
    FakeAcp.respond(context, asked["id"], %{"decision" => "accept"})
    FakeAcp.await_run(context, "completed")
    assert [%{"result" => %{"outcome" => %{"optionId" => "once"}}}] = FakeAcp.answers(context)
    context
  end

  # --- a subagent's own thread -------------------------------------------------------------------------

  # The child streams while its call runs, before the call's end names its session.
  step "OpenCode starts a subagent with a task", context do
    said = %{
      "send" => %{
        "method" => "opencode/session/child_update",
        "params" =>
          child_update(@session, %{
            "sessionUpdate" => "agent_message_chunk",
            "messageId" => "child-1",
            "content" => %{"type" => "text", "text" => "Found it."}
          })
      }
    }

    {opened, [ended]} = Enum.split(finished_subagent("task-1", "Found it."), 2)
    turn = %{"match" => "explore it", "steps" => opened ++ [said, ended, %{"text" => "Done."}]}

    context
    |> opencode_2([turn])
    |> FakeAcp.thread(@thread, "full-access")
    |> FakeAcp.send_message("explore it")
    |> Map.put(:thread, @thread)
  end

  step "a child thread opens once OpenCode names the subagent's session", context do
    FakeAcp.await_run(context, "completed")
    assert [%{"childThreadId" => child}] = subagents(context)
    assert is_binary(child)
    context
  end

  step "its first message is the task the subagent was given", context do
    assert [subagent] = subagents(context)
    child = HalC2.Streams.state(subagent["childThreadId"])

    assert [first | _] = StreamState.list(child, "message")
    assert first["text"] == "Explore the codebase"
    context
  end

  step "it shows the model the subagent ran with, or the parent's when OpenCode names none",
       context do
    assert [%{"model" => "fake/one"}] = subagents(context)
    context
  end

  step "an OpenCode run with a subagent at work", context do
    failed = %{
      "update" => %{
        "sessionUpdate" => "tool_call_update",
        "toolCallId" => "task-1",
        "status" => "failed",
        "content" => [
          %{
            "type" => "content",
            "content" => %{"type" => "text", "text" => "the subagent exploded"}
          }
        ]
      }
    }

    turn = %{
      "match" => "explore it",
      "steps" =>
        Enum.take(task_call("task-1", "ignored"), 1) ++
          [failed, %{"text" => "The subagent could not finish, so I did."}]
    }

    context
    |> FakeAcp.install("opencode", %{"turns" => [turn | FakeAcp.turns()]}, enabled: true)
    |> FakeAcp.thread(@thread, "full-access")
    |> FakeAcp.send_message("explore it")
    |> Map.put(:thread, @thread)
  end

  step "OpenCode reports an error for the subagent's session", context do
    FakeAcp.await_run(context, "completed")
    context
  end

  step "the subagent's turn fails with that error", context do
    assert [%{"status" => "failed"}] = subagents(context)
    context
  end

  step "the parent thread's OpenCode session is not marked as failed", context do
    state = HalC2.Streams.state(World.thread_id(context, @thread))
    assert [%{"lastError" => last}] = StreamState.list(state, "provider-session")
    assert last == nil
    context
  end

  # --- an agent and variant taken off the thread ----------------------------------------------------------

  defp agent_and_variant(agent, variant) do
    [
      %{
        "id" => "mode",
        "name" => "Mode",
        "type" => "enum",
        "currentValue" => agent,
        "options" => Enum.map(~w(build plan reviewer), &%{"value" => &1, "name" => &1})
      },
      %{
        "id" => "effort",
        "name" => "Effort",
        "type" => "enum",
        "currentValue" => variant,
        "options" => Enum.map(~w(low high), &%{"value" => &1, "name" => &1})
      }
    ]
  end

  step "an OpenCode session that opened on the agent {string} and the {string} variant",
       %{args: [agent, variant]} = context do
    config = %{
      "configOptions" => models(@connected)["configOptions"] ++ agent_and_variant(agent, variant)
    }

    context
    |> FakeAcp.install("opencode", config, enabled: true)
    |> FakeAcp.thread(@thread)
  end

  step "a turn runs with the agent {string} and the {string} variant and the next with neither",
       %{args: [agent, variant]} = context do
    selection = fn options ->
      %{
        "modelSelection" => %{
          "instanceId" => "opencode",
          "model" => elem(hd(@connected), 0),
          "options" => options
        }
      }
    end

    picked = [%{"id" => "agent", "value" => agent}, %{"id" => "variant", "value" => variant}]
    context = FakeAcp.send_message(context, "hello", nil, selection.(picked))
    FakeAcp.await_run(context, "completed")
    context = FakeAcp.send_message(context, "again", nil, selection.([]))
    FakeAcp.await_runs(context, 2)
    Map.put(context, :picked, [{"mode", agent}, {"effort", variant}])
  end

  step "the next turn sets the agent back to {string} and the variant back to {string}",
       %{args: [agent, variant]} = context do
    {first, second} =
      context
      |> FakeAcp.log()
      |> Enum.flat_map(fn
        %{"recv" => %{"method" => "session/prompt"}} ->
          [:prompt]

        %{
          "recv" => %{
            "method" => "session/set_config_option",
            "params" => %{"configId" => id, "value" => value}
          }
        }
        when id in ["mode", "effort"] ->
          [{id, value}]

        _ ->
          []
      end)
      |> Enum.split_while(&(&1 != :prompt))

    assert first == context.picked
    assert Enum.reject(second, &(&1 == :prompt)) == [{"mode", agent}, {"effort", variant}]
    context
  end

  step "OpenCode reports its options in the middle of each turn", context do
    # As OpenCode does when a turn changes them: the session's current agent and variant.
    report = %{
      "update" => %{
        "sessionUpdate" => "config_option_update",
        "configOptions" =>
          models(@connected)["configOptions"] ++ agent_and_variant("reviewer", "high")
      }
    }

    FakeAcp.configure(context, "opencode", fn config ->
      Map.update!(
        config,
        "turns",
        &[%{"match" => "hello", "steps" => [report, %{"text" => "hi"}]} | &1]
      )
    end)
  end

  # --- a variant the next model does not offer ---------------------------------------------------------

  defp variants(current, choices) do
    %{
      "id" => "effort",
      "name" => "Effort",
      "type" => "enum",
      "currentValue" => current,
      "options" => Enum.map(choices, &%{"value" => &1, "name" => &1})
    }
  end

  step "an OpenCode session that opened on {string} at the {string} variant",
       %{args: [model, variant]} = context do
    [other] = for {id, _} <- @connected, id != model, do: id

    config = %{
      "configOptions" =>
        models(Enum.sort_by(@connected, &(elem(&1, 0) != model)))["configOptions"] ++
          [variants(variant, ~w(high max))],
      "modelOptions" => %{
        model => [variants(variant, ~w(high max))],
        other => [variants("medium", ~w(low medium high))]
      },
      "rejectUnknownValues" => true
    }

    context
    |> FakeAcp.install("opencode", config, enabled: true)
    |> FakeAcp.thread(@thread)
    |> Map.put(:other_model, other)
  end

  step "a turn runs on a model that offers no {string} variant, with no variant chosen",
       context do
    selection = %{
      "modelSelection" => %{
        "instanceId" => "opencode",
        "model" => context.other_model,
        "options" => []
      }
    }

    context = FakeAcp.send_message(context, "hello", nil, selection)
    Map.put(context, :run, FakeAcp.await_runs(context, 1))
  end

  step "the turn runs and OpenCode is not asked for the {string} variant",
       %{args: [variant]} = context do
    assert [%{"status" => "completed"}] = HalC2.StreamState.list(context.run, "run")

    refute Enum.any?(
             FakeAcp.received(context, "session/set_config_option"),
             &match?(%{"params" => %{"configId" => "effort", "value" => ^variant}}, &1)
           )

    context
  end

  step "a turn runs on another model at the {string} variant and the next on it with none",
       %{args: [variant]} = context do
    selection = fn options ->
      %{
        "modelSelection" => %{
          "instanceId" => "opencode",
          "model" => context.other_model,
          "options" => options
        }
      }
    end

    picked = [%{"id" => "variant", "value" => variant}]
    context = FakeAcp.send_message(context, "hello", nil, selection.(picked))
    FakeAcp.await_run(context, "completed")
    context = FakeAcp.send_message(context, "again", nil, selection.([]))
    Map.put(context, :run, FakeAcp.await_runs(context, 2))
  end

  step "the next turn sets the variant back to {string}, that model's own",
       %{args: [variant]} = context do
    assert [%{"status" => "completed"}, %{"status" => "completed"}] =
             HalC2.StreamState.list(context.run, "run")

    efforts =
      context
      |> FakeAcp.log()
      |> Enum.flat_map(fn
        %{"recv" => %{"method" => "session/prompt"}} ->
          [:prompt]

        %{
          "recv" => %{
            "method" => "session/set_config_option",
            "params" => %{"configId" => "effort", "value" => value}
          }
        } ->
          [value]

        _ ->
          []
      end)

    assert [_picked, :prompt, ^variant, :prompt] = efforts
    context
  end

  # --- a saved variant the picked model does not have ---------------------------------------------------

  # OpenCode with a model that has `of` as its variants beside one offering "medium".
  defp with_variants(context, model, of) do
    owned = if of == [], do: [], else: [variants("default", ["default" | of])]
    medium = [variants("default", ~w(default low medium high))]
    listed = @connected ++ [{model, "OpenCode/" <> model}]

    config = %{
      "configOptions" => models(listed)["configOptions"] ++ medium,
      "modelOptions" => %{elem(hd(@connected), 0) => medium, model => owned},
      "rejectUnknownValues" => true
    }

    context
    |> FakeAcp.install("opencode", config, enabled: true)
    |> Map.merge(%{picked_model: model, variants: of})
  end

  defp selecting(model, variant),
    do: %{
      "modelSelection" => %{
        "instanceId" => "opencode",
        "model" => model,
        "options" => [%{"id" => "variant", "value" => variant}]
      }
    }

  step "OpenCode's catalog model {string} advertises no reasoning variants",
       %{args: [name]} = context do
    context |> with_variants("zai/" <> name, []) |> FakeAcp.thread(@thread)
  end

  step "the thread had {string} saved from another model", %{args: [variant]} = context do
    selection = selecting(elem(hd(@connected), 0), variant)
    context = FakeAcp.send_message(context, "hello", nil, selection)
    FakeAcp.await_runs(context, 1)
    # The model it was saved from has it: it is set there.
    assert efforts(context) == [variant]
    Map.put(context, :saved_variant, variant)
  end

  step "the user picks {string} and sends a message", %{args: [name]} = context do
    selection = selecting("zai/" <> name, context.saved_variant)
    context = FakeAcp.send_message(context, "again", nil, selection)
    Map.put(context, :run, FakeAcp.await_runs(context, 2))
  end

  step "no reasoning choice is offered for {string}", %{args: [name]} = context do
    {_, context} =
      FakeAcp.await_providers(context, fn providers ->
        match?(%{}, offered_model(providers, "zai/" <> name)) and
          reasoning(providers, "zai/" <> name) == nil
      end)

    # The other models keep theirs.
    assert %{"options" => [_ | _]} = reasoning(context.providers, elem(hd(@connected), 0))
    context
  end

  step "the turn is sent without a variant", context do
    assert Enum.map(StreamState.list(context.run, "run"), & &1["status"]) ==
             ["completed", "completed"]

    assert length(FakeAcp.received(context, "session/prompt")) == 2
    assert efforts(context) == [context.saved_variant]
    context
  end

  step ~r/^an OpenCode Go model offers reasoning variants "(?<a>\w+)", "(?<b>\w+)" and "(?<c>\w+)"$/,
       %{args: of} = context do
    with_variants(context, "opencode-go/glm-5", of)
  end

  step "the user's saved model selection carries variant {string}",
       %{args: [variant]} = context do
    context
    |> Map.put(:saved_variant, variant)
    |> FakeAcp.thread(@thread, "full-access", selecting(context.picked_model, variant))
  end

  step "the MC reads OpenCode's catalog and starts a thread on that model", context do
    {_, context} =
      FakeAcp.await_providers(context, &match?(%{}, offered_model(&1, context.picked_model)))

    context = FakeAcp.send_message(context, "hello")
    Map.put(context, :run, FakeAcp.await_runs(context, 1))
  end

  step "the catalog marks {string} as the model's default variant",
       %{args: [default]} = context do
    {providers, context} =
      FakeAcp.await_providers(context, fn providers ->
        ids = for %{"id" => id} <- reasoning(providers, context.picked_model)["options"], do: id
        ids == context.variants
      end)

    reasoning = reasoning(providers, context.picked_model)
    assert reasoning["currentValue"] == default
    assert [%{"id" => ^default}] = Enum.filter(reasoning["options"], & &1["isDefault"])
    context
  end

  step "the unsupported saved {string} variant is dropped instead of failing the turn",
       %{args: [variant]} = context do
    assert context.saved_variant == variant
    assert [%{"status" => "completed"}] = StreamState.list(context.run, "run")
    assert [_] = FakeAcp.received(context, "session/prompt")
    refute variant in efforts(context)
    context
  end

  defp offered_model(providers, slug),
    do: Enum.find(FakeAcp.find(providers, "opencode")["models"] || [], &(&1["slug"] == slug))

  defp reasoning(providers, slug) do
    descriptors = offered_model(providers, slug)["capabilities"]["optionDescriptors"] || []
    Enum.find(descriptors, &(&1["id"] == "variant"))
  end

  # The variants OpenCode was asked for, in order.
  defp efforts(context) do
    for %{"params" => %{"configId" => "effort", "value" => value}} <-
          FakeAcp.received(context, "session/set_config_option"),
        do: value
  end

  # --- steering keeps the turn's agent and variant ---------------------------------------------------------

  step "an OpenCode turn is running with the agent {string} and the {string} variant in plan mode",
       %{args: [_agent, _variant]} = context do
    # HAL-C2's tools (and with them its instructions) reach the session only
    # while the MCP server runs.
    HalC2.Test.Mc.ensure(HalC2.Mcp)

    turn = %{
      "match" => "plan the work",
      "steps" => [%{"waitFile" => "plan-done"}, %{"text" => " Planned."}]
    }

    context =
      FakeAcp.install(
        context,
        "opencode",
        %{
          "turns" => [turn | FakeAcp.turns()],
          "capabilities" => %{"mcpCapabilities" => %{"http" => true}},
          "configOptions" =>
            models(@connected)["configOptions"] ++
              [
                %{
                  "id" => "mode",
                  "name" => "Mode",
                  "type" => "enum",
                  "currentValue" => "build",
                  "options" =>
                    Enum.map(
                      ~w(build plan reviewer),
                      &%{"value" => &1, "name" => &1}
                    )
                },
                %{
                  "id" => "effort",
                  "name" => "Effort",
                  "type" => "enum",
                  "currentValue" => "low",
                  "options" => Enum.map(~w(low high), &%{"value" => &1, "name" => &1})
                }
              ]
        },
        enabled: true
      )

    context =
      FakeAcp.thread(context, @thread, "full-access", %{
        "modelSelection" => %{
          "instanceId" => "opencode",
          "model" => "fake/one",
          "options" => [
            %{"id" => "agent", "value" => "reviewer"},
            %{"id" => "variant", "value" => "high"}
          ]
        }
      })

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.interaction-mode.set",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, @thread),
        "interactionMode" => "plan"
      })

    context
    |> FakeAcp.send_message("plan the work")
    |> Map.put(:running, %{thread: World.thread_id(context, @thread)})
    |> Map.put(:thread, @thread)
  end

  step "the rest of the turn still runs with the agent {string} and the {string} variant",
       %{args: [agent, variant]} = context do
    calls = FakeAcp.received(context, "session/set_config_option")
    seen = Map.new(calls, &{&1["params"]["configId"], &1["params"]["value"]})
    assert seen["mode"] == agent
    assert seen["effort"] == variant

    # Nothing was set between the turn's prompt and its steering message.
    log = FakeAcp.log(context)
    prompt_at = Enum.find_index(log, &match?(%{"recv" => %{"method" => "session/prompt"}}, &1))

    refute log
           |> Enum.drop(prompt_at + 1)
           |> Enum.any?(&match?(%{"recv" => %{"method" => "session/set_config_option"}}, &1))

    File.write!(Path.join(FakeAcp.fake(context).dir, "plan-done"), "")
    FakeAcp.await_run(context, "completed")
    context
  end

  step "OpenCode still has HAL-C2's plan mode instructions", context do
    assert prompt_text(hd(prompts(context))) =~ "do not edit files"
    context
  end

  # --- a blank reasoning label --------------------------------------------------------------------------------

  step "OpenCode reports a default variant its reasoning menu does not list", context do
    # One model from a provider HAL-C2 has no known default variant for: its
    # menu lists low and high, and neither is the default HAL-C2 would pick.
    options = [
      %{
        "id" => "model",
        "name" => "Model",
        "type" => "select",
        "currentValue" => "acme/thing-1",
        "options" => [%{"value" => "acme/thing-1", "name" => "Acme/Thing 1"}]
      },
      %{
        "id" => "effort",
        "name" => "Effort",
        "type" => "select",
        "currentValue" => "default",
        "options" => for(v <- ~w(default low high), do: %{"value" => v, "name" => v})
      },
      %{
        "id" => "mode",
        "name" => "Mode",
        "type" => "select",
        "currentValue" => "build",
        "options" => for(v <- ~w(build plan), do: %{"value" => v, "name" => v})
      }
    ]

    FakeAcp.install(context, "opencode", %{"configOptions" => options}, enabled: true)
  end

  step "no explicit choice is saved", context do
    context
  end

  step "the reasoning label reads Default rather than blank", context do
    {providers, context} =
      FakeAcp.await_providers(context, fn providers ->
        match?(%{"models" => [_ | _]}, FakeAcp.find(providers, "opencode"))
      end)

    model =
      Enum.find(FakeAcp.find(providers, "opencode")["models"], &(&1["slug"] == "acme/thing-1"))

    variant =
      Enum.find(model["capabilities"]["optionDescriptors"], &(&1["id"] == "variant"))

    assert variant["currentValue"] == "default"

    assert [%{"id" => "default", "label" => "Default"}] =
             Enum.filter(variant["options"], & &1["isDefault"])

    context
  end

  # --- HAL-C2's tools however long the thread's id ----------------------------------------------------------------

  # A session the agent no longer has is loaded again rather than made new;
  # either way it is (re)registered with its MCP servers.
  defp session_new_params(context),
    do: Enum.flat_map(~w(session/new session/load session/resume), &FakeAcp.received(context, &1))

  step "a delegated child thread whose id would make the server's name longer than OpenCode allows",
       context do
    HalC2.Test.Mc.ensure(HalC2.Mcp)

    context
    |> FakeAcp.install("opencode", %{}, enabled: true)
    |> FakeAcp.thread(@thread, "full-access", %{
      "threadId" => "th-delegated-child-#{String.duplicate("a-very-long-thread-", 12)}ends"
    })
    |> Map.put(:thread, @thread)
  end

  step "an OpenCode turn starts in it", context do
    context = FakeAcp.send_message(context, "hello")
    FakeAcp.await_run(context, "completed")
    context
  end

  defp server_names(context) do
    for %{"params" => params} <- session_new_params(context),
        server <- params["mcpServers"] || [],
        do: server["name"]
  end

  step "the HAL-C2 tool server is registered under a shorter name that is the same on every turn",
       context do
    context = FakeAcp.send_message(context, "hello again")
    FakeAcp.await_runs(context, 2)
    names = server_names(context)
    assert [_ | _] = names
    assert Enum.uniq(names) == ["hal-c2"]
    refute Enum.any?(names, &String.contains?(&1, World.thread_id(context, @thread)))
    context
  end

  step "the thread can use the HAL-C2 tools", context do
    news = session_new_params(context)
    assert news != []

    assert Enum.all?(news, fn %{"params" => params} ->
             Enum.any?(params["mcpServers"] || [], &(&1["name"] == "hal-c2"))
           end)

    context
  end

  # --- tools after the project sat idle --------------------------------------------------------------------------------

  step "a thread on OpenCode 2 whose project OpenCode evicted while it sat idle", context do
    HalC2.Test.Mc.ensure(HalC2.Mcp)

    context =
      context
      |> FakeAcp.install(
        "opencode",
        Map.put(%{}, "version", "2.2.0"),
        enabled: true
      )
      |> FakeAcp.thread(@thread)
      |> FakeAcp.send_message("hello")

    FakeAcp.await_run(context, "completed")
    assert server_names(context) == ["hal-c2"]

    # The idle eviction: the thread's agent process is gone. No stream state names it, so
    # the runtime has seen it once the connection is down and the runtime answered after
    # that. A turn sent sooner would go to the connection that is ending.
    [{runtime, _}] = Registry.lookup(HalC2.Acp.Registry, World.thread_id(context, @thread))
    %{conn: conn} = :sys.get_state(runtime)
    %{sub: sub} = :sys.get_state(conn)
    ref = Process.monitor(conn)
    {_, 0} = System.cmd("kill", ["-9", "#{HalC2.Subprocess.os_pid(sub)}"])
    assert_receive {:DOWN, ^ref, _, _, _}, 10_000
    assert %{conn: nil} = :sys.get_state(runtime)

    Map.put(context, :thread, @thread)
  end

  step "the user sends the thread another message", context do
    context = FakeAcp.send_message(context, "still there")
    FakeAcp.await_runs(context, 2)
    context
  end

  step "the HAL-C2 tool server is added to OpenCode again before the turn", context do
    assert server_names(context) == ["hal-c2", "hal-c2"]
    context
  end

  # --- text generation: picked, plain words, timeouts, cancel, no session --------------------------------------------

  # The same setup as "OpenCode is picked for text generation", on 1.x.
  defp picked(context, config) do
    context = FakeAcp.install(context, "opencode", config, enabled: true)

    FakeAcp.settings(
      &Map.put(&1, "textGenerationModelSelection", %{
        "instanceId" => "opencode",
        "model" => "fake/one"
      })
    )

    context
  end

  step "OpenCode 1.x is picked for text generation", context do
    picked(context, %{"version" => "1.14.19"})
  end

  step "OpenCode accepts the request but never answers it", context do
    hang = %{"match" => "keys title and needsRefinement", "steps" => [%{"hang" => true}]}
    World.put_app_env(:text_generation_timeout, 400)
    FakeAcp.configure(context, &Map.update(&1, "turns", [], fn turns -> [hang | turns] end))
  end

  step "within three minutes the title fails with {string}",
       %{args: [message]} = context do
    assert {:error, ^message} = context.title_result
    Map.put(context, :gen_pid, List.last(FakeAcp.starts(context))["pid"])
  end

  step "OpenCode is told to stop generating it", context do
    await_dead(context.gen_pid)
    context
  end

  defp await_dead(pid, left \\ 500) do
    cond do
      not alive?(pid) ->
        :ok

      left <= 0 ->
        flunk("process #{pid} is still alive")

      true ->
        Process.sleep(10)
        await_dead(pid, left - 1)
    end
  end

  step "an OpenCode title generation reached its three-minute limit", context do
    hang = %{"match" => "keys title and needsRefinement", "steps" => [%{"hang" => true}]}
    World.put_app_env(:text_generation_timeout, 300)
    context = picked(context, %{"version" => "1.14.19", "turns" => [hang | FakeAcp.turns()]})

    started = System.monotonic_time(:millisecond)
    result = HalC2.TextGeneration.thread_title(World.project(context).root, "Name this chat")

    context
    |> Map.put(:title_result, result)
    |> Map.put(:gen_elapsed, System.monotonic_time(:millisecond) - started)
  end

  step "OpenCode does not answer the request to stop it", context do
    context
  end

  step "five more seconds pass", context do
    assert context.gen_elapsed < 5_000
    context
  end

  step "the title has failed with {string}", %{args: [message]} = context do
    assert {:error, ^message} = context.title_result
    context
  end

  # A commit-message generation against the picked OpenCode, with `turn`
  # playing its side. Returns the context with `:gen` = the result.
  defp generate_commit(context, turn) do
    context =
      picked(context, %{"version" => "1.14.19", "turns" => [turn | FakeAcp.turns()]})

    result =
      HalC2.TextGeneration.commit_message(
        World.project(context).root,
        "Fix the parser",
        "lib/parser.ex | 2 +-",
        "diff --git a/lib/parser.ex b/lib/parser.ex"
      )

    Map.put(context, :gen, result)
  end

  @gen_failures %{
    "a sign-in error" =>
      {%{"code" => -32603, "message" => "Invalid API key provided: secret-123"}, "secret-123"},
    "HTTP 403" =>
      {%{
         "code" => -32603,
         "message" => "Your key was refused upstream",
         "data" => %{"statusCode" => 403}
       }, "refused upstream"},
    "HTTP 429" =>
      {%{"code" => -32603, "message" => "slow down please", "data" => %{"statusCode" => 429}},
       "slow down"},
    "a context overflow" =>
      {%{"code" => -32603, "message" => "context_length_exceeded: 210000 tokens seen"}, "210000"},
    "an aborted message" =>
      {%{"code" => -32603, "message" => "socket aborted mid-flight xyz"}, "mid-flight"},
    "HTTP 502" =>
      {%{
         "code" => -32603,
         "message" => "upstream exploded <html>trace</html>",
         "data" => %{"statusCode" => 502}
       }, "exploded"},
    "an error body of \"<none>\"" => {%{"code" => -32603, "message" => "<none>"}, "<none>"}
  }

  step ~r/^OpenCode writes a commit message and the model provider fails with (?<failure>.+)$/,
       %{args: [failure]} = context do
    {error, raw} = @gen_failures[String.trim(failure)]
    turn = %{"match" => "concise git commit messages", "steps" => [%{"error" => error}]}

    context
    |> generate_commit(turn)
    |> Map.put(:gen_raw, raw)
  end

  step "the commit message fails with {string}", %{args: [message]} = context do
    assert {:error, ^message} = context.gen
    context
  end

  step "the error carries none of the model provider's own text", context do
    assert {:error, text} = context.gen
    refute text =~ context.gen_raw
    context
  end

  # A generation counts as left behind when a session it opened was never
  # deleted again (the fake's log is its session history here).
  defp assert_no_session_left(context, before_news) do
    await_fake(context, fn _log ->
      length(FakeAcp.received(context, "session/delete")) >=
        length(FakeAcp.received(context, "session/new")) - before_news
    end)

    news = length(FakeAcp.received(context, "session/new")) - before_news
    assert news >= 1
    assert length(FakeAcp.received(context, "session/delete")) >= news
    context
  end

  step "OpenCode writes a commit message and it succeeds", context do
    before = length(FakeAcp.received(context, "session/new"))

    turn = %{
      "match" => "concise git commit messages",
      "steps" => [%{"text" => ~s({"subject": "Fix the parser", "body": ""})}]
    }

    context
    |> generate_commit(turn)
    |> tap(&assert({:ok, _} = &1.gen))
    |> Map.put(:news_before, before)
  end

  step "OpenCode writes a commit message and it fails", context do
    before = length(FakeAcp.received(context, "session/new"))
    {error, _raw} = @gen_failures["HTTP 502"]
    turn = %{"match" => "concise git commit messages", "steps" => [%{"error" => error}]}

    context
    |> generate_commit(turn)
    |> tap(&assert({:error, _} = &1.gen))
    |> Map.put(:news_before, before)
  end

  step "OpenCode writes a commit message and the user cancels it", context do
    before = length(FakeAcp.received(context, "session/new"))
    hang = %{"match" => "concise git commit messages", "steps" => [%{"hang" => true}]}
    context = picked(context, %{"version" => "1.14.19", "turns" => [hang | FakeAcp.turns()]})
    test = self()

    caller =
      spawn(fn ->
        send(
          test,
          {:generated,
           HalC2.TextGeneration.commit_message(
             World.project(context).root,
             "Fix",
             "a.ex | 2 +-",
             "diff"
           )}
        )
      end)

    await_fake(context, fn _log -> FakeAcp.received(context, "session/prompt") != [] end)
    Process.exit(caller, :kill)

    context
    |> Map.put(:news_before, before)
    |> Map.put(:caller, caller)
  end

  step "OpenCode's session history has no session for that generation", context do
    assert_no_session_left(context, context.news_before)
  end

  step "OpenCode is writing a commit message", context do
    hang = %{"match" => "concise git commit messages", "steps" => [%{"hang" => true}]}
    context = picked(context, %{"version" => "1.14.19", "turns" => [hang | FakeAcp.turns()]})
    test = self()

    caller =
      spawn(fn ->
        send(
          test,
          {:generated,
           HalC2.TextGeneration.commit_message(
             World.project(context).root,
             "Fix",
             "a.ex | 2 +-",
             "diff"
           )}
        )
      end)

    await_fake(context, fn _log -> FakeAcp.received(context, "session/prompt") != [] end)
    gen_pid = List.last(FakeAcp.starts(context))["pid"]

    context
    |> Map.put(:caller, caller)
    |> Map.put(:gen_pid, gen_pid)
    |> Map.put(:cancel, fn ctx ->
      Process.exit(ctx.caller, :kill)
      ctx
    end)
  end

  step "OpenCode stops generating it", context do
    await_dead(context.gen_pid)
    context
  end

  step "another generation on the same server still finishes", context do
    context = FakeAcp.configure(context, &Map.put(&1, "turns", FakeAcp.turns()))

    assert {:ok, _} =
             HalC2.TextGeneration.commit_message(
               World.project(context).root,
               "Fix",
               "a.ex | 2 +-",
               "diff"
             )

    context
  end

  # --- background subagents of OpenCode 2 ---------------------------------------------------------------------------

  # OpenCode 2 runs a subagent in the background and acknowledges the spawn in the turn; the
  # child's own updates and its end reach the client after the root turn ended, in OpenCode's
  # `opencode/session/child_update` (packages/cli/src/acp/child.ts).
  defp child_update(child, update) do
    %{
      "rootSessionId" => @root,
      "childSessionId" => child,
      "parentSessionId" => @root,
      "depth" => 1,
      "title" => "Explore",
      "type" => "update",
      "update" => update
    }
  end

  defp child_said(text, child \\ @session, message_id \\ "child-late") do
    child_update(child, %{
      "sessionUpdate" => "agent_message_chunk",
      "messageId" => message_id,
      "content" => %{"type" => "text", "text" => text}
    })
  end

  defp background_thread(context, steps, more \\ []) do
    turn = %{"match" => "work in the background", "steps" => steps ++ [%{"text" => "Started."}]}

    context
    |> opencode_2([turn | more])
    |> FakeAcp.thread(@thread)
    |> Map.put(:thread, @thread)
    |> FakeAcp.send_message("work in the background")
  end

  defp runtime_pid(context) do
    [{pid, _}] = Registry.lookup(HalC2.Acp.Registry, World.thread_id(context, @thread))
    pid
  end

  # OpenCode's `opencode/session/child_update` after the turn, as the agent's connection
  # delivers it, once the runtime has handled it.
  defp child_reports(context, params) do
    pid = runtime_pid(context)

    send(
      pid,
      {:json_rpc, :sys.get_state(pid).conn,
       {:notification, "opencode/session/child_update", params}}
    )

    :sys.get_state(pid)
    context
  end

  defp root_session(context), do: :sys.get_state(runtime_pid(context)).session_id

  defp background_subagents(row),
    do: for(%{"taskType" => "subagent"} = task <- row["runningBackgroundTasks"] || [], do: task)

  # The child's own tool call, as OpenCode 2 names it for the client: under the child's id
  # and title.
  step "an OpenCode 2 subagent queued a background continuation of its nested work", context do
    nested =
      child_update(@session, %{
        "sessionUpdate" => "tool_call",
        "toolCallId" => "#{@session}:read-1",
        "title" => "Explore: read",
        "kind" => "read",
        "status" => "in_progress",
        "rawInput" => %{"filePath" => "lib/app.ex"}
      })

    steps =
      start_in_background("task-1") ++
        [%{"send" => %{"method" => "opencode/session/child_update", "params" => nested}}]

    background_thread(context, steps)
  end

  step "the root turn ends", context do
    FakeAcp.await_run(context, "completed")
    context
  end

  step "the thread still shows an agent working in the background", context do
    World.await_row(
      World.thread_id(context, @thread),
      &(length(background_subagents(&1)) == 1)
    )

    context
  end

  step "the continuation runs and its result reaches the subagent's caller", context do
    context
    |> child_reports(child_said("The nested work is done."))
    |> child_reports(child_status(@root, @session, "completed"))

    World.await_row(World.thread_id(context, @thread), &(background_subagents(&1) == []))

    assert [%{"status" => "completed", "result" => "The nested work is done."}] =
             subagents(context)

    context
  end

  # OpenCode writes the root turn's reply and the subagent's remaining work in one go, so the
  # MC has the turn's end with all of that still to read: a nested subagent of the child ends,
  # the child goes on with what it brought, and ends.
  step "a root OpenCode turn completes while native child continuation work is still queued in the adapter",
       context do
    nested = "ses_9f8e7d6c5b4a39281706f5e4d3"

    queued = [
      child_said("The first half. "),
      child_status(@root, nested, "completed", @session),
      child_said("The nested half."),
      child_status(@root, @session, "completed")
    ]

    reports =
      for params <- queued,
          do: %{"method" => "opencode/session/child_update", "params" => params}

    background_thread(
      context,
      start_in_background("task-1") ++ [%{"stop" => "end_turn", "then" => reports}]
    )
  end

  step "the MC processes the root turn completion", context do
    FakeAcp.await_run(context, "completed")
    context
  end

  # Waits on the thread itself: its sidebar row follows on its own time, and may not list the
  # subagent yet when the turn ends.
  step "ingestion stays open until the owned pending child continuations drain cleanly",
       context do
    World.await_state(context, @thread, fn state ->
      not Enum.any?(StreamState.list(state, "subagent"), &(&1["status"] == "running"))
    end)

    assert [%{"status" => "completed", "result" => "The first half. The nested half."}] =
             subagents(context)

    await_no_background(context)

    # The child's work came after the root turn, which it neither held open nor began again.
    assert [%{"status" => "completed"}] = World.runs(context, @thread)
    context
  end

  # The agent calls the subagent it already started again, to steer it: OpenCode sends the
  # prompt to the child's run and answers as for a background start, asked for one or not.
  defp steer_turn(background?) do
    input = %{
      "agent" => "general",
      "description" => "Again",
      "prompt" => "also this",
      "sessionID" => @session
    }

    input = if background?, do: Map.put(input, "background", true), else: input
    steer_in(subagent_tool("task-2", input, "completed", @in_background))
  end

  defp started_a(context, more), do: started_in_background(context, more)

  defp steer(context) do
    context = FakeAcp.send_message(context, "steer it")
    FakeAcp.await_runs(context, 2)
    context
  end

  defp a_reports(context) do
    context
    |> child_reports(child_said("A's report."))
    |> child_reports(child_status(@root, @session, "completed"))
  end

  defp await_no_background(context) do
    World.await_row(World.thread_id(context, @thread), &(background_subagents(&1) == []))
    context
  end

  step ~r/^an OpenCode 2 turn started the background subagent "A"$/, context do
    started_a(context, [steer_turn(true)])
  end

  step(~r/^the agent steers "A" while it is still running$/, context, do: steer(context))

  step(~r/^"A" reports back once$/, context, do: a_reports(context))

  step "both the subagent call and the steer show \"A\"'s report", context do
    await_no_background(context)
    assert [%{"result" => "A's report."}, %{"result" => "A's report."}] = subagents(context)
    context
  end

  step "the thread is no longer waiting on background work", context do
    await_no_background(context)
  end

  step ~r/^an OpenCode 2 background subagent "A" is running$/, context do
    started_a(context, [steer_turn(false)])
  end

  step(~r/^the agent steers "A" without asking for it to run in the background$/, context,
    do: context
  )

  step("the turn ends before \"A\" reports back", context, do: steer(context))

  step "the steer stays running until \"A\"'s report arrives", context do
    assert [%{"status" => "running"}, %{"status" => "running"}] = subagents(context)
    World.await_row(World.thread_id(context, @thread), &(length(background_subagents(&1)) == 2))

    context = a_reports(context)
    await_no_background(context)
    assert [%{"status" => "completed"}, %{"status" => "completed"}] = subagents(context)
    context
  end

  # --- a resumed call's own report (upstream pingdotgg/t3code#36386) -----------------------------

  # The first call's run said its answer, but OpenCode's report of that run's end never came;
  # the agent then calls the child again by its session, which starts a run of its own.
  step "the completion report for an earlier call to the same child was lost", context do
    context
    |> started_a([steer_turn(true)])
    |> child_reports(child_said("First answer.", @session, "child-run-1"))
    |> steer()
  end

  step "the resumed child reports its result", context do
    context
    |> child_reports(child_said("Second answer.", @session, "child-run-2"))
    |> child_reports(child_status(@root, @session, "completed"))
  end

  step "both calls leave the running list and the resumed call shows its own result", context do
    await_no_background(context)

    results =
      for sub <- subagents(context),
          do: {get_in(sub, ["nativeTaskRef", "nativeId"]), sub["status"], sub["result"]}

    assert Enum.sort(results) == [
             {"call-1", "completed", "First answer."},
             {"task-2", "completed", "Second answer."}
           ]

    context
  end

  # --- HAL-C2's tools on the first turn (upstream pingdotgg/t3code#35084) -------------------------
  #
  # OpenCode takes a session's MCP servers in `session/new` (or `session/load`) and registers
  # each before it answers (its ACP agent awaits `mcp.add` for every server), and the MC
  # prompts only the session that answer names. The first turn is held until the step has
  # called one of HAL-C2's tools with what OpenCode was given.

  step "a new OpenCode 2 thread attaches its per-thread HAL-C2 MCP server", context do
    HalC2.Test.Mc.ensure(HalC2.Mcp)

    turn = %{
      "match" => "first",
      "steps" => [%{"waitFile" => "tools-called"}, %{"text" => "Done."}]
    }

    context |> opencode_2([turn]) |> FakeAcp.thread(@thread) |> Map.put(:thread, @thread)
  end

  step "the first prompt is sent immediately afterward", context do
    context = FakeAcp.send_message(context, "first")
    await_fake(context, fn _log -> prompts(context) != [] end)
    context
  end

  step "HAL-C2 waits for OpenCode's MCP tool list to include the newly attached tools before sending the prompt",
       context do
    methods = for %{"recv" => %{"method" => method}} <- FakeAcp.log(context), do: method
    sessions = Enum.filter(methods, &(&1 in ~w(session/new session/load session/resume)))

    assert ["session/new"] = sessions

    assert Enum.find_index(methods, &(&1 == "session/new")) <
             Enum.find_index(methods, &(&1 == "session/prompt"))

    assert server_names(context) == ["hal-c2"]
    # The prompt names the session OpenCode's answer to `session/new` gave.
    assert [%{"sessionId" => @root}] = prompts(context)
    context
  end

  step "the agent can call HAL-C2's MCP tools on that first turn", context do
    [%{"params" => %{"mcpServers" => servers}}] = FakeAcp.received(context, "session/new")
    server = Enum.find(servers, &(&1["name"] == "hal-c2"))

    body =
      JSON.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{"name" => "hal_c2_thread_list", "arguments" => %{}}
      })

    # The tools find the calling thread through its sidebar row.
    thread_id = World.thread_id(context, @thread)
    :ok = HalC2.Shell.subscribe(self())
    World.await_row(thread_id, & &1)

    assert {200, %{"result" => %{"structuredContent" => listed}}} =
             HalC2.Mcp.handle(mcp_authorization(server), body)

    assert listed["currentThreadId"] == thread_id

    assert [%{"status" => "running"}] =
             thread_id |> HalC2.Streams.state() |> StreamState.list("run")

    File.write!(Path.join(FakeAcp.fake(context).dir, "tools-called"), "")
    FakeAcp.await_run(context, "completed")
    context
  end

  # The credential the `hal-c2` server was given: in a header over HTTP, else in the
  # bridge command's environment.
  defp mcp_authorization(%{"headers" => headers}),
    do: Enum.find_value(headers, &(&1["name"] == "Authorization" && &1["value"]))

  defp mcp_authorization(%{"env" => env}),
    do: Enum.find_value(env, &(&1["name"] == "HAL_C2_ACP_MCP_AUTHORIZATION" && &1["value"]))

  # --- OpenCode 2.2's own subagent shapes ------------------------------------------------------
  #
  # As `opencode acp` 2.2 sends them (packages/cli/src/acp: tool.ts, translate.ts, child.ts): the
  # call is OpenCode's `subagent` tool, it names the child session in `rawOutput.metadata`, and a
  # child's end reaches the client only in OpenCode's `opencode/session/child_update` notification.

  defp subagent_tool(id, input, status, text) do
    [
      %{
        "update" => %{
          "sessionUpdate" => "tool_call",
          "toolCallId" => id,
          "title" => "subagent",
          "kind" => "think",
          "status" => "pending",
          "rawInput" => %{}
        }
      },
      %{
        "update" => %{
          "sessionUpdate" => "tool_call_update",
          "toolCallId" => id,
          "title" => "subagent",
          "kind" => "think",
          "status" => "in_progress",
          "rawInput" => input
        }
      },
      %{
        "update" => %{
          "sessionUpdate" => "tool_call_update",
          "toolCallId" => id,
          "title" => "subagent",
          "kind" => "think",
          "status" => status,
          "rawInput" => input,
          "content" => [
            %{"type" => "content", "content" => %{"type" => "text", "text" => text}}
          ],
          "rawOutput" => %{
            "metadata" => %{
              "sessionID" => @session,
              "status" => if(text =~ ~r/\A<subagent /, do: "completed", else: "running")
            }
          }
        }
      }
    ]
  end

  defp start_in_background(id, input \\ %{}) do
    input =
      Map.merge(
        %{"agent" => "general", "description" => "Explore", "prompt" => "Explore the codebase"},
        Map.put(input, "background", true)
      )

    subagent_tool(id, input, "completed", @in_background)
  end

  defp started_in_background(context, more \\ []) do
    context = background_thread(context, start_in_background("call-1"), more)
    FakeAcp.await_run(context, "completed")
    context
  end

  defp steer_in(steps),
    do: %{"match" => "steer it", "steps" => steps ++ [%{"text" => "Steered."}]}

  step(~r/^the OpenCode 2 subagent "A" runs in the background$/, context,
    do: started_in_background(context)
  )

  # OpenCode 2's `opencode/session/child_update` of a child's status, as the root session's
  # tree reports it: `parent` is the session that started the child (a grandchild's is its
  # parent subagent's).
  defp child_status(root, child, status, parent \\ nil, more \\ %{}) do
    Map.merge(
      %{
        "rootSessionId" => root,
        "childSessionId" => child,
        "parentSessionId" => parent || root,
        "depth" => if(parent, do: 2, else: 1),
        "title" => "Explore",
        "type" => "status",
        "status" => status
      },
      more
    )
  end

  # OpenCode 2 sends the child's failed run (`session.execution.failed`) as the child's status,
  # and nothing to the parent session.
  step ~r/^the turn of "A" fails without reporting back$/, context do
    error = %{"type" => "provider.quota", "message" => "Rate limit exceeded."}
    params = child_status(root_session(context), @session, "failed", nil, %{"error" => error})
    child_reports(context, params)
  end

  # A runtime mode change relaunches OpenCode, which loads the session (this one cannot resume
  # it) and replays, ahead of the load's answer, the end of "A" the thread saw already.
  step "OpenCode reports a finished child status replayed while the session loads", context do
    root = root_session(context)

    replayed = %{
      "method" => "opencode/session/child_update",
      "params" => child_status(root, @session, "completed")
    }

    FakeAcp.configure(context, fn config ->
      Map.merge(config, %{
        "capabilities" => %{"sessionCapabilities" => %{}},
        "loadReplay" => [replayed]
      })
    end)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.runtime-mode.set",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, @thread),
        "runtimeMode" => "approval-required"
      })

    context = FakeAcp.send_message(context, "carry on")
    FakeAcp.await_runs(context, 2)
    assert [%{"params" => %{"sessionId" => ^root}}] = FakeAcp.received(context, "session/load")
    context
  end

  step ~s/OpenCode reports a finished child status from a subagent that "A" started/, context do
    grandchild = "ses_9f8e7d6c5b4a39281706f5e4d3"
    params = child_status(root_session(context), grandchild, "completed", @session)
    context = child_reports(context, params)
    :sys.get_state(runtime_pid(context))
    context
  end

  # The status the runtime handled before this step left the call as it was; the sidebar row
  # follows the thread's stream on its own time.
  step ~s/"A" still runs in the background/, context do
    assert [%{"status" => "running"}] = subagents(context)
    World.await_row(World.thread_id(context, @thread), &(length(background_subagents(&1)) == 1))
    context
  end

  step ~r/^the call to "A" ends as failed$/, context do
    await_no_background(context)
    assert [%{"status" => "failed"}] = subagents(context)
    context
  end

  # A second background call joins the running child (upstream's `callAgain`).
  step ~r/^an OpenCode 2 background subagent "A" that a later turn steers in the background$/,
       context do
    again =
      start_in_background("call-2", %{"description" => "Again", "sessionID" => @session})

    started_in_background(context, [steer_in(again)])
  end

  step "both the subagent call and the steer end as failed", context do
    await_no_background(context)
    assert [%{"status" => "failed"}, %{"status" => "failed"}] = subagents(context)
    context
  end

  # A steer OpenCode could not send to the child fails on its own; the child keeps running.
  step ~r/^an OpenCode 2 background subagent "A" is running and a steer of it fails$/, context do
    input = %{
      "agent" => "general",
      "description" => "Again",
      "prompt" => "also this",
      "sessionID" => @session
    }

    failed = subagent_tool("call-2", input, "failed", "Failed to prompt subagent: #{@session}")
    started_in_background(context, [steer_in(failed)])
  end

  step(~r/^the agent steers "A" and the steer fails$/, context, do: steer(context))

  step "the steer ends as failed while \"A\" keeps running", context do
    assert [%{"status" => "running"}, %{"status" => "failed"}] = subagents(context)
    context
  end

  # --- resuming a stopped turn ----------------------------------------------------

  # The user stops a turn OpenCode had taken up, then resumes the thread with nothing
  # new to say.
  step "the user resumes a stopped OpenCode turn whose input was accepted", context do
    context = context |> World.agents() |> World.launch_on("Resumed", "opencode", "wait for it")

    context = stop_accepted(context, "Resumed")
    [stopped] = World.runs(context, "Resumed")

    context =
      World.dispatch_message(context, "Resumed", "", %{
        "manualContinuationOfRunId" => stopped["id"]
      })

    assert {:ok, _} = context.reply
    Map.put(context, :stopped_run, stopped["id"])
  end

  # Stops the thread's only turn once OpenCode has taken it up.
  defp stop_accepted(context, title) do
    World.await_thread(context, title, fn state ->
      Enum.any?(StreamState.list(state, "run"), &(&1["startedAt"] != nil))
    end)

    [running] = World.runs(context, title)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, title),
        "runId" => running["id"]
      })

    World.await_runs(context, title, ["interrupted"])
    context
  end

  # OpenCode's ACP prompt with no content blocks runs its loop on the session's history
  # without adding a user message.
  step "OpenCode continues its saved session with an empty prompt", context do
    World.await_runs(context, "Resumed", ["interrupted", "completed"])
    [_, resumed] = World.runs(context, "Resumed")
    assert resumed["id"] != context.stopped_run
    [first, again] = World.acp_requests(context, "session/prompt")
    assert again["sessionId"] == first["sessionId"]
    assert again["prompt"] == []

    messages = context |> World.stream("Resumed") |> StreamState.list("message")
    shown = for m <- messages, m["role"] == "user", m["text"] != "", do: m["text"]
    assert shown == ["wait for it"]

    assert Enum.any?(
             messages,
             &(&1["role"] == "assistant" and &1["text"] =~ "continued the stopped turn")
           )

    assert Enum.any?(
             context |> World.stream("Resumed") |> StreamState.list("turn-item"),
             &(&1["type"] == "notification" and &1["summary"] == "Resumed thread")
           )

    context
  end

  step "a stopped OpenCode 2 thread whose input was accepted", context do
    held = %{"match" => "a held task", "steps" => [%{"waitCancel" => true}]}

    context =
      context
      |> opencode_2([held])
      |> FakeAcp.thread("Resumed")
      |> World.dispatch_message("Resumed", "a held task")

    # The MC knows the version from its check of the provider.
    assert FakeAcp.probe("opencode")["version"] == "2.2.0"

    stop_accepted(context, "Resumed")
  end

  step "the user resumes the stopped OpenCode thread", context do
    [stopped] = runs = World.runs(context, "Resumed")

    context
    |> Map.put(:runs_before_resume, runs)
    |> World.dispatch_message("Resumed", "", %{"manualContinuationOfRunId" => stopped["id"]})
  end

  step "the resume is refused, asking for a message to continue", context do
    assert {:error,
            "This provider cannot resume without a new message. Send a message to continue.", _} =
             context.reply

    assert World.runs(context, "Resumed") == context.runs_before_resume
    assert [_] = prompts(context)
    context
  end

  step "the thread no longer shows an agent working in the background", context do
    await_no_background(context)
  end

  # --- a model request OpenCode 2 sends again ------------------------------------------

  # What the fake itself sends is in by then (`await_waiting/1`), so nothing of it reads as
  # the request recovering.
  # A `session/update` as the agent's connection delivers it, once the runtime handled it.
  defp says(context, update) do
    pid = runtime_pid(context)
    %{conn: conn, session_id: session} = :sys.get_state(pid)
    params = %{"sessionId" => session, "update" => update}
    send(pid, {:json_rpc, conn, {:notification, "session/update", params}})
    _ = :sys.get_state(pid)
    context
  end

  # OpenCode takes the last retry back as each attempt's step starts, then says when it
  # tries again.
  defp retries(context, attempt, error) do
    next = DateTime.utc_now() |> DateTime.add(30, :second) |> DateTime.to_iso8601()
    retry = %{"attempt" => attempt, "nextRetryAt" => next, "error" => error}
    said = &%{"sessionUpdate" => "session_info_update", "_meta" => %{"opencode/retry" => &1}}
    context |> says(said.(nil)) |> says(said.(retry))
  end

  defp retry_rows(context),
    do: for(%{"retry" => %{}} = item <- tool_items(context, "error"), do: item)

  @unavailable %{"type" => "provider.server", "message" => "Service unavailable", "status" => 503}

  step "OpenCode schedules a retry of a failed model request", context do
    context |> await_waiting() |> retries(1, @unavailable)
  end

  step "the turn shows one retry row that updates with each attempt", context do
    assert [%{"id" => id, "status" => "running", "title" => "Provider retry"} = row] =
             retry_rows(context)

    assert %{"attempt" => 1, "maxAttempts" => nil, "retryDelayMs" => delay} = row["retry"]
    assert delay in 1..30_000
    assert %{"class" => "provider_error", "message" => "Service unavailable"} = row["failure"]

    retries(context, 2, @unavailable)

    assert [%{"id" => ^id, "status" => "running", "retry" => %{"attempt" => 2}}] =
             retry_rows(context)

    assert [%{"status" => "running"}] = World.runs(context, @thread)
    context
  end

  step "the row settles when the request recovers, fails or is interrupted", context do
    says(context, %{
      "sessionUpdate" => "agent_message_chunk",
      "messageId" => "msg-recovered",
      "content" => %{"type" => "text", "text" => "Back again."}
    })

    assert [%{"status" => "completed", "title" => "Provider recovered"}] = retry_rows(context)

    # Failing: the prompt's own error, once the retries are used up.
    retries(context, 1, @unavailable)
    assert [%{"status" => "running"}] = retry_rows(context)

    fail_waiting(context, %{
      "code" => -32603,
      "message" => "Service unavailable",
      "data" => %{"service" => "session", "errorName" => "provider.server", "status" => 503}
    })

    World.await_runs(context, @thread, ["failed"])
    assert [%{"status" => "failed", "title" => "Provider error"}] = retry_rows(context)

    # Stopped while it waits: nothing it waited for arrives afterwards.
    context = context |> World.post_message(@thread, "wait for me again") |> await_waiting()

    retries(context, 1, @unavailable)
    assert [_, %{"status" => "running"}] = retry_rows(context)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, @thread)
      })

    retries(context, 2, @unavailable)
    World.await_runs(context, @thread, ["failed", "interrupted"])
    retries(context, 3, @unavailable)

    assert [_, %{"title" => "Provider retry stopped", "retry" => %{"attempt" => 1}} = row] =
             retry_rows(context)

    assert row["status"] == "interrupted"
    context
  end

  @rate_limit %{
    "type" => "provider.rate-limit",
    "message" => "Rate limit exceeded. Try again shortly.",
    "status" => 429
  }

  step "an OpenCode 2 turn hits an HTTP 429 rate limit or usage window and schedules a retry",
       context do
    context |> running() |> await_waiting() |> retries(1, @rate_limit)
  end

  step "the client displays the running retry row", context do
    assert [%{"status" => "running", "title" => "Provider retry"} = row] = retry_rows(context)
    Map.put(context, :retry_row, row)
  end

  step "the retry row is classified as a usage-limit warning matching the terminal failure rule",
       context do
    assert %{"class" => "usage_limit", "message" => message} = context.retry_row["failure"]

    # The same error ending the turn reads the same.
    fail_waiting(context, %{
      "code" => -32603,
      "message" => @rate_limit["message"],
      "data" => %{
        "service" => "session",
        "errorName" => @rate_limit["type"],
        "status" => @rate_limit["status"]
      }
    })

    limited(context)
    assert [%{"status" => "failed", "failure" => failure}] = retry_rows(context)
    assert %{"class" => "usage_limit", "message" => ^message} = failure
    context
  end

  step "an HTTP 402 quota error is not classified as a usage limit", context do
    context = context |> World.post_message(@thread, "wait for me again") |> await_waiting()

    retries(context, 1, %{
      "type" => "provider.quota",
      "message" => "Insufficient credits",
      "status" => 402
    })

    assert [_, %{"status" => "running", "failure" => failure}] = retry_rows(context)
    assert %{"class" => "provider_error", "message" => "Insufficient credits"} = failure
    context
  end

  # --- a command longer than a request's wait -------------------------------------------

  step "OpenCode is running a command that takes longer than one request may wait", context do
    command =
      opencode_tool("call-1", "execute", "bash", %{"command" => "make all"}, completed("built"))

    {started, [done]} = Enum.split(command, 2)

    steps =
      Enum.map(started, &%{"update" => &1}) ++
        [%{"waitFile" => "built"}, %{"update" => done}, %{"text" => "Built."}]

    context =
      context
      |> opencode_2([%{"match" => "build it all", "steps" => steps}])
      |> FakeAcp.thread(@thread)
      |> FakeAcp.send_message("hello")

    # The session is open before a request's wait is cut down, so only the turn meets it.
    FakeAcp.await_run(context, "completed")
    Application.put_env(:hal_c2, :json_rpc_call_ms, 1_000)
    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:hal_c2, :json_rpc_call_ms) end)
    context = FakeAcp.send_message(context, "build it all")

    World.await_value(context, @thread, fn state ->
      Enum.any?(
        StreamState.list(state, "turn-item"),
        &match?(%{"type" => "command_execution", "status" => "running"}, &1)
      )
    end)

    context
  end

  # Sent after the prompt and never answered: its wait ending says the prompt's would have.
  step "the request's wait runs out", context do
    conn = :sys.get_state(runtime_pid(context)).conn
    assert {:timeout, _} = catch_exit(HalC2.JsonRpc.Connection.call(conn, "session/list", %{}))
    context
  end

  step "the turn keeps running until OpenCode reports the command finished", context do
    assert %{"status" => "running"} = World.latest_run(context, @thread)
    assert [%{"status" => "running"}] = tool_items(context, "command_execution")
    File.write!(Path.join(FakeAcp.fake(context).dir, "built"), "")
    FakeAcp.await_run(context, "completed")

    assert [%{"status" => "completed", "output" => "built" <> _}] =
             tool_items(context, "command_execution")

    context
  end

  # --- questions OpenCode 2 asks as forms -----------------------------------------------

  # The question tool's form for one question (`elicitation/create`, OpenCode 2.4.5).
  defp question_form(fields, required \\ []) do
    %{
      "mode" => "form",
      "toolCallId" => "call-ask",
      "message" => "Questions",
      "requestedSchema" => %{
        "type" => "object",
        "properties" => fields,
        "required" => required
      }
    }
  end

  @database %{
    "type" => "string",
    "title" => "Database",
    "description" => "Which database should it use?",
    "oneOf" => [
      %{"const" => "SQLite", "title" => "SQLite", "description" => "One file"},
      %{"const" => "Postgres", "title" => "Postgres", "description" => "A server"}
    ]
  }

  @typed %{"type" => "string", "title" => "Database (custom)"}

  defp asks(form),
    do: %{"request" => %{"method" => "elicitation/create", "params" => form}}

  # A turn in which OpenCode's question tool asks `form`, its call reported around it.
  defp ask_in_turn(context, form) do
    [pending, running, done] =
      opencode_tool("call-ask", "other", "question", %{"questions" => []}, completed("answered"))

    steps = [
      %{"update" => pending},
      %{"update" => running},
      asks(form),
      %{"update" => done},
      %{"text" => "Done."}
    ]

    context
    |> opencode_2([%{"match" => "ask me", "steps" => steps}])
    |> FakeAcp.thread(@thread)
    |> FakeAcp.send_message("ask me")
    |> asked()
  end

  defp asked(context), do: Map.put(context, :request, FakeAcp.await_request(context))

  defp question(context) do
    assert [%{"questions" => [question]}] = tool_items(context, "user_input_request")
    question
  end

  step "OpenCode started a turn on its own, without a message from the user", context do
    [pending, running, done] =
      opencode_tool("call-ask", "other", "question", %{"questions" => []}, completed("answered"))

    steps = [
      %{"text" => "Started the build."},
      %{"answer" => true},
      %{"waitFile" => "woken"},
      %{"update" => pending},
      %{"update" => running},
      asks(question_form(%{"q0" => @database, "q0_custom" => @typed})),
      %{"update" => done},
      # What it does with the answer, in a file as its own turns are not shown (#3324).
      %{"writeFile" => "answered"}
    ]

    context =
      context
      |> opencode_2([%{"match" => "build it", "steps" => steps}])
      |> FakeAcp.thread(@thread)
      |> FakeAcp.send_message("build it")

    FakeAcp.await_run(context, "completed")
    context
  end

  step "it asks the user a question in that turn", context do
    File.write!(Path.join(FakeAcp.fake(context).dir, "woken"), "")
    asked(context)
  end

  step "the question is shown and can be answered", context do
    assert %{"kind" => "user_input", "status" => "pending"} = context.request

    assert %{
             "header" => "Database",
             "question" => "Which database should it use?",
             "options" => [%{"label" => "SQLite"}, %{"label" => "Postgres"}],
             "allowCustomAnswer" => true
           } = question(context)

    assert [%{"status" => "completed"}] = World.runs(context, @thread)

    FakeAcp.respond(context, context.request["id"], %{"answers" => %{"q0" => ["Postgres"]}})

    World.await_value(context, @thread, fn state ->
      match?([%{"status" => "resolved"}], StreamState.list(state, "runtime-request"))
    end)

    assert [%{"status" => "completed"}] = tool_items(context, "user_input_request")

    # The next message goes through once OpenCode is done with the answer.
    FakeAcp.send_message(context, "hello")
    FakeAcp.await_runs(context, 2)
    assert [%{"result" => result}] = FakeAcp.answers(context)
    assert result == %{"action" => "accept", "content" => %{"q0" => "Postgres"}}
    context
  end

  step "OpenCode asks the user a question", context do
    ask_in_turn(context, question_form(%{"q0" => @database}))
  end

  step "the thread shows the question to answer", context do
    assert %{"kind" => "user_input", "status" => "pending"} = context.request
    assert %{"id" => "q0", "question" => "Which database should it use?"} = question(context)
    context
  end

  step "no separate tool entry for it", context do
    assert tool_items(context, "dynamic_tool") == []
    FakeAcp.respond(context, context.request["id"], %{"answers" => %{"q0" => ["SQLite"]}})
    FakeAcp.await_run(context, "completed")
    assert tool_items(context, "dynamic_tool") == []
    context
  end

  step "OpenCode asks a question that allows several answers and no typed answer", context do
    checks = %{
      "type" => "array",
      "title" => "Checks",
      "description" => "Which checks should it run?",
      "items" => %{
        "anyOf" => for(name <- ~w(Lint Types Tests), do: %{"const" => name, "title" => name})
      }
    }

    context = ask_in_turn(context, question_form(%{"q0" => checks}))

    typed =
      HalC2.Orchestration.dispatch(%{
        "type" => "runtime-request.respond",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, @thread),
        "requestId" => context.request["id"],
        "answers" => %{"q0" => ["Whatever is quickest"]}
      })

    Map.merge(context, %{typed: typed, answers: %{"q0" => ["Lint", "Tests"]}})
  end

  step "several options can be picked", context do
    assert question(context)["multiSelect"] == true
    FakeAcp.await_run(context, "completed")
    assert [%{"result" => result}] = FakeAcp.answers(context)
    assert result == %{"action" => "accept", "content" => %{"q0" => ["Lint", "Tests"]}}
    context
  end

  step "no typed answer is offered", context do
    assert question(context)["allowCustomAnswer"] == false
    assert {:error, _} = context.typed
    context
  end

  step ~r/^OpenCode asks a question whose (?<part>heading|text|option label|option description) is blank$/,
       %{args: [part]} = context do
    [first | rest] = @database["oneOf"]

    field =
      case part do
        "heading" ->
          %{@database | "title" => " "}

        "text" ->
          %{@database | "description" => ""}

        "option label" ->
          %{@database | "oneOf" => [%{first | "title" => "", "const" => ""} | rest]}

        "option description" ->
          %{@database | "oneOf" => [%{first | "description" => " "} | rest]}
      end

    ask_in_turn(context, question_form(%{"q0" => field}))
  end

  step ~r/^the question is headed by its position, "Question 1"$/, context do
    assert %{"header" => "Question 1", "question" => "Which database should it use?"} =
             question(context)

    context
  end

  step "the heading is shown as the question", context do
    assert %{"header" => "Database", "question" => "Database"} = question(context)
    context
  end

  step ~r/^the option reads "Option"$/, context do
    assert %{"options" => [%{"label" => "Option"}, %{"label" => "Postgres"}]} = question(context)
    context
  end

  step "the option's label is shown as its description", context do
    assert [%{"label" => "SQLite", "description" => "SQLite"} | _] = question(context)["options"]
    context
  end

  # --- the to-dos OpenCode keeps with its own tool --------------------------------------

  # OpenCode's `todowrite` call: neither version sends an ACP `plan`, and OpenCode 1
  # retitles the finished call.
  defp todowrite(id, entries, done \\ nil) do
    todos = for {text, status} <- entries, do: %{"content" => text, "status" => status}
    result = completed(JSON.encode!(todos), %{"todos" => todos})
    done = done || Map.put(result, "title", "#{length(todos)} todos")
    opencode_tool(id, "other", "todowrite", %{"todos" => todos}, done)
  end

  step "OpenCode's to-do list is shown in the thread", context do
    context =
      run_tools(
        context,
        todowrite("todo-1", [{"Read the code", "in_progress"}, {"Write the test", "pending"}]),
        %{
          "carry on" =>
            todowrite("todo-2", [
              {"Read the code", "completed"},
              {"Write the test", "in_progress"}
            ]),
          "never mind" => todowrite("todo-3", []),
          "once more" =>
            todowrite("todo-4", [{"Ship it", "pending"}], %{
              "status" => "failed",
              "content" => [
                %{"type" => "content", "content" => %{"type" => "text", "text" => "Disk is full"}}
              ],
              "rawOutput" => %{"error" => "Disk is full"}
            })
        }
      )

    assert shown_todos(context) == [{"Read the code", "running"}, {"Write the test", "pending"}]
    assert tool_items(context, "dynamic_tool") == []
    context
  end

  # The list the thread shows as its current one.
  defp shown_todos(context) do
    list = context |> tool_items("todo_list") |> Enum.max_by(& &1["ordinal"])
    for step <- list["steps"], do: {step["text"], step["status"]}
  end

  step "the MC reconnects to OpenCode", context do
    session = :sys.get_state(runtime_pid(context)).session_id
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}
    assert shown_todos(context) == [{"Read the code", "running"}, {"Write the test", "pending"}]
    context = FakeAcp.send_message(context, "carry on")
    FakeAcp.await_runs(context, 2)
    assert :sys.get_state(runtime_pid(context)).session_id == session
    context
  end

  step "the list shows OpenCode's latest to-dos", context do
    assert shown_todos(context) == [{"Read the code", "completed"}, {"Write the test", "running"}]
    assert [_] = for(%{"status" => "active"} = list <- todo_lists(context), do: list)
    context
  end

  step "when OpenCode clears its to-dos the list is cleared", context do
    context = FakeAcp.send_message(context, "never mind")
    FakeAcp.await_runs(context, 3)
    assert shown_todos(context) == []
    assert for(%{"status" => "active"} = list <- todo_lists(context), do: list) == []
    context
  end

  step "a failed to-do update is shown as a failed tool call", context do
    context = FakeAcp.send_message(context, "once more")
    FakeAcp.await_runs(context, 4)
    assert [%{"status" => "failed"} = item] = tool_items(context, "dynamic_tool")
    assert item["toolName"] == "todowrite"
    assert shown_todos(context) == []
    context
  end

  # --- a Task subagent the parent resumes (upstream pingdotgg/t3code#34961) ---------------
  #
  # Each call is a turn of the subagent, and on the MC a record of its own: a place in the
  # parent's order, and a thread with that call's prompt and answer. OpenCode 1 resumes a
  # subagent by the `task_id` its first call answered with.
  defp task_turn(id, prompt, answer, more \\ %{}) do
    input =
      Map.merge(
        %{"description" => "Explore", "prompt" => prompt, "subagent_type" => "general"},
        more
      )

    output =
      "<task id=\"#{@session}\" state=\"completed\">\n<task_result>\n#{answer}\n</task_result>\n</task>"

    done =
      completed(output, %{"parentSessionId" => @root, "sessionId" => @session})
      |> Map.put("title", "Explore")

    opencode_tool(id, "other", "task", input, done)
  end

  step "an OpenCode Task subagent completed its first turn", context do
    resumed = %{"task_id" => @session}

    context =
      run_tools(context, task_turn("task-1", "Look around", "First answer."), %{
        "again" => task_turn("task-2", "Look closer", "Second answer.", resumed),
        "once more" => task_turn("task-3", "Look again", "Third answer.", resumed)
      })

    assert [%{"status" => "completed"}] = subagents(context)
    context
  end

  step "the parent resumes that same Task subagent for another turn, including after an MC restart",
       context do
    context = FakeAcp.send_message(context, "again")
    FakeAcp.await_runs(context, 2)
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}
    context = FakeAcp.send_message(context, "once more")
    FakeAcp.await_runs(context, 3)
    context
  end

  step "the resumed turn gets the next monotonic turn ordinal without colliding with turn 1",
       context do
    turns = context |> tool_items("subagent") |> Enum.sort_by(& &1["ordinal"])

    assert Enum.map(turns, &{&1["prompt"], &1["status"], &1["result"]}) == [
             {"Look around", "completed", "First answer."},
             {"Look closer", "completed", "Second answer."},
             {"Look again", "completed", "Third answer."}
           ]

    assert turns |> Enum.map(& &1["ordinal"]) |> Enum.uniq() |> length() == 3

    # Nor does one's thread take another's words.
    for turn <- turns do
      messages = turn["childThreadId"] |> HalC2.Streams.state() |> StreamState.list("message")
      assert Enum.map(messages, & &1["text"]) == [turn["prompt"], turn["result"]]
    end

    context
  end

  # --- a background subagent of OpenCode 1 (upstream pingdotgg/t3code#36887, #36523) ------
  #
  # OpenCode 1.19 with its experimental background subagents on. Its server's events say how
  # the sessions go; ACP says nothing of them.
  defp opencode_1_background(context, turns) do
    turns =
      for {match, steps} <- turns, do: %{"match" => match, "steps" => List.flatten(steps)}

    context
    |> FakeAcp.install("opencode", %{"version" => "1.19.0", "turns" => turns}, enabled: true)
  end

  # Lets the fake go on from `{"waitFile": name}`.
  defp let(context, name), do: File.write!(Path.join(FakeAcp.fake(context).dir, name), "")

  defp await_subagents(context, title, status) do
    World.await_value(context, title, fn state ->
      match?([%{"status" => ^status}], StreamState.list(state, "subagent"))
    end)
  end

  step "an OpenCode 1.x background agent finishes after the foreground run has settled",
       context do
    context =
      opencode_1_background(context, [
        {"in the background",
         [
           OpencodeBackground.launch("Started."),
           %{"waitFile" => "child-ends"},
           OpencodeBackground.child_ends("CHILD_OK"),
           %{"waitFile" => "follow-up"},
           OpencodeBackground.wakes("CHILD_OK"),
           OpencodeBackground.said("The subagent "),
           # ACP is behind the server's word that the reply is whole.
           OpencodeBackground.replied("The subagent says OK."),
           OpencodeBackground.said("says OK.")
         ]}
      ])
      |> FakeAcp.thread(@thread)
      |> FakeAcp.send_message("work in the background")

    World.await_runs(context, @thread, ["completed"])
    assert [%{"status" => "running"}] = subagents(context)
    let(context, "child-ends")
    await_subagents(context, @thread, "completed")
    assert [%{"result" => "CHILD_OK"}] = subagents(context)
    assert [_the_users] = World.runs(context, @thread)
    context
  end

  step "OpenCode follows up in the parent session", context do
    let(context, "follow-up")
    context
  end

  step "a new run shows the follow-up once in the parent thread", context do
    state = World.await_runs(context, @thread, ["completed", "completed"])
    [first, second] = state |> StreamState.list("run") |> Enum.sort_by(& &1["ordinal"])

    said =
      for %{"type" => "assistant_message"} = item <- StreamState.list(state, "turn-item"),
          do: {item["runId"], item["text"]}

    assert Enum.sort(said) ==
             Enum.sort([{first["id"], "Started."}, {second["id"], "The subagent says OK."}])

    # OpenCode follows up by itself: the MC asks for nothing.
    assert [_the_users] = prompts(context)
    context
  end

  # --- the server's events, followed again (upstream pingdotgg/t3code#25596) --------------
  #
  # OpenCode 1, whose server the MC owns and follows the events of. It drops them mid-turn,
  # then answers 503, and then takes the request for the asks it holds and does not answer.
  # The turn itself goes over ACP. OpenCode 2 has no such server.

  @unready 7

  step "a HAL-C2-owned OpenCode server is still alive but slow to respond during recovery",
       context do
    World.put_app_env(:opencode_asks_pause_ms, 5)

    steps = [
      %{"followed" => true},
      # A finished paragraph, so it shows while the turn runs.
      %{"text" => "Working.\n\n"},
      %{"waitFile" => "drop"},
      %{"hangUp" => true},
      %{"waitCancel" => true}
    ]

    opencode_1_background(context, [{"take a while", steps}])
  end

  step "recovery retries more than five times while a turn is active", context do
    context = context |> FakeAcp.thread(@thread) |> FakeAcp.send_message("take a while")

    World.await_value(context, @thread, fn state ->
      reply(state) =~ "Working."
    end)

    unready = List.duplicate(503, @unready)

    FakeAcp.configure(
      context,
      &Map.put(&1, "asksFail", %{"session" => unready, "list" => "hold"})
    )

    let(context, "drop")
    await_fake(context, fn _log -> unserved(context, "list") != [] end)
    context
  end

  step "recovery keeps retrying with capped backoff instead of failing the active turn",
       context do
    asked = unserved(context, "session")
    assert length(asked) == @unready
    assert Enum.all?(asked, &(&1["status"] == 503))

    # Each pause is twice the one before, the first being 5 ms; the asking itself takes some
    # of the time between two, so half the pause is what is sure. That it stops growing at 30
    # seconds is `HalC2.Acp.OpencodeAsksTest`'s to show.
    gaps = asked |> Enum.map(& &1["at"]) |> Enum.chunk_every(2, 1, :discard)

    for {[one, next], n} <- Enum.with_index(gaps),
        do: assert((next - one) * 1_000 >= 5 * 2 ** n / 2)

    assert [%{"status" => "running"}] = World.runs(context, @thread)
    context
  end

  step "stopping the turn is not blocked while recovery reads history", context do
    stop_accepted(context, @thread)
    # The read was never answered: the turn ended without it.
    assert [_] = unserved(context, "list")
    refute File.exists?(Path.join(FakeAcp.fake(context).dir, "answers"))
    context
  end

  defp unserved(context, endpoint),
    do: for(%{"unserved" => ^endpoint} = entry <- FakeAcp.log(context), do: entry)

  # Each way for the subagent to end, and what it is then reported as.
  @child_ends [
    {"finishes", "completed", OpencodeBackground.child_ends("CHILD_OK")},
    {"is aborted", "interrupted",
     OpencodeBackground.child_ends("", %{"name" => "MessageAbortedError"})},
    {"disconnects", "failed", [%{"exit" => 1}]}
  ]

  step "an OpenCode 1.x thread launches a background subagent session", context do
    turns =
      for {how, _status, ends} <- @child_ends,
          do: {how, [OpencodeBackground.launch("Started."), %{"waitFile" => how}, ends]}

    context = opencode_1_background(context, turns)

    for {how, _status, _ends} <- @child_ends, reduce: context do
      context -> context |> FakeAcp.thread(how) |> FakeAcp.send_message(how, how)
    end
  end

  step "the launch call returns while the child session is still active", context do
    for {how, _status, _ends} <- @child_ends,
        do: World.await_runs(context, how, ["completed"])

    context
  end

  step "the subagent stays reported as running until the child session finishes, aborts or disconnects",
       context do
    for {how, status, _ends} <- @child_ends do
      assert [%{"status" => "running", "completedAt" => nil}] = subagents(context, how)
      let(context, how)
      await_subagents(context, how, status)
    end

    assert [%{"result" => "CHILD_OK"}] = subagents(context, "finishes")
    context
  end
end
