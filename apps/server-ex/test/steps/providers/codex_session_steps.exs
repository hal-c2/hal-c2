defmodule HalC2.Steps.Providers.CodexSession do
  @moduledoc """
  Steps for a Codex thread's session in `features/providers/codex.feature`: what keeps
  its app-server, what ends it, and what goes with it. Codex runs on `fake_codex.py`.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions
  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.JsonRpc.Connection
  alias HalC2.StreamState
  alias HalC2.Subprocess.Orphans
  alias HalC2.Test.Mc.World

  @thread "Codex work"

  # --- the effort --------------------------------------------------------------------

  step "a Codex thread with a session running at high effort", context do
    context = open_session(World.fake_providers(context), effort: "high")
    [turn] = turn_starts(context)
    assert turn["effort"] == "high"
    context
  end

  step "the user switches the effort to low and sends a message", context do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.model-selection.set",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, @thread),
        "modelSelection" => selection("low")
      })

    context = World.post_message(context, @thread, "again")
    World.await_idle(context, @thread)
    context
  end

  step "the message goes to the same Codex session at low effort", context do
    [first, second] = turn_starts(context)
    assert second["effort"] == "low"
    assert second["threadId"] == first["threadId"]
    assert [%{"type" => "text", "text" => "again"}] = second["input"]

    # The app-server that ran the first turn ran this one, in the conversation it had open.
    {pid, runtime} = World.codex_runtime(context, @thread)
    assert {pid, runtime.conn, Connection.os_pid(runtime.conn)} == context.session
    assert count(context, "thread/start") == 1
    assert count(context, "thread/resume") == 0
    context
  end

  # --- resuming a stopped turn -------------------------------------------------------

  # The user stops a turn Codex had taken up, then resumes the thread with nothing new
  # to say.
  step "the user resumes a stopped Codex turn whose input was accepted", context do
    context = context |> World.agents() |> World.launch_on("Resumed", "codex", "wait for it")

    World.await_thread(context, "Resumed", fn state ->
      Enum.any?(StreamState.list(state, "run"), &(&1["startedAt"] != nil))
    end)

    [running] = World.runs(context, "Resumed")

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, "Resumed"),
        "runId" => running["id"]
      })

    World.await_runs(context, "Resumed", ["interrupted"])

    context =
      World.dispatch_message(context, "Resumed", "", %{
        "manualContinuationOfRunId" => running["id"]
      })

    assert {:ok, _} = context.reply
    Map.put(context, :stopped_run, running["id"])
  end

  step "Codex continues its saved session with an empty prompt", context do
    World.await_runs(context, "Resumed", ["interrupted", "completed"])
    [_, resumed] = World.runs(context, "Resumed")
    assert resumed["id"] != context.stopped_run
    [first, again] = World.codex_requests(context, "turn/start")
    assert again["threadId"] == first["threadId"]
    assert again["input"] == []

    messages = context |> World.stream("Resumed") |> StreamState.list("message")
    shown = for m <- messages, m["role"] == "user", m["text"] != "", do: m["text"]
    assert shown == ["wait for it"]
    assert answers(context, "Resumed") == ["continued the stopped turn"]

    assert Enum.any?(
             context |> World.stream("Resumed") |> StreamState.list("turn-item"),
             &(&1["type"] == "notification" and &1["summary"] == "Resumed thread")
           )

    context
  end

  # --- what its configuration says -----------------------------------------------------

  step ~r/^the workspace's Codex configuration has (?<config>.+)$/, %{args: [config]} = context do
    toml =
      case config do
        "model_reasoning_summary set to none" -> ~s(model_reasoning_summary = "none"\n)
        "no model_reasoning_summary set" -> ~s(model = "gpt-6-luna"\n)
        "a configuration that fails to read" -> "model_reasoning_summary = \n"
      end

    configure(context, toml)
    context
  end

  step ~r/^Codex is asked for "(?<summary>.+)" reasoning summaries$/,
       %{args: [summary]} = context do
    assert [%{"summary" => ^summary}] = turn_starts(context)
    context
  end

  defp configure(context, toml) do
    File.mkdir_p!(Path.dirname(config_path(context)))
    File.write!(config_path(context), toml)
  end

  defp config_path(context), do: Path.join(World.project(context).root, ".codex/config.toml")

  # --- a launcher that fails -----------------------------------------------------------

  step "the launcher Codex runs through prints a DNS error and then {string}",
       %{args: [generic]} = context do
    context = World.fake_providers(context)
    [codex] = Application.fetch_env!(:hal_c2, :codex_command)
    launcher = Path.join(context.mc.home, "codex-launcher")
    dns = "getaddrinfo ENOTFOUND plugins.example.com"

    # It runs Codex for anything but a session, as `--version`.
    File.write!(launcher, """
    #!/bin/sh
    if [ "$1" = app-server ]; then
      printf '%s\\n' #{sh(dns)} #{sh(generic)} >&2
      exit 1
    fi
    exec #{sh(codex)} "$@"
    """)

    File.chmod!(launcher, 0o755)
    World.put_app_env(:codex_command, [launcher, "app-server"])
    Map.put(context, :launcher_said, [dns, generic])
  end

  step "Codex fails to start", context do
    context = World.launch_on(context, @thread, "codex", "hello", %{})
    World.await_latest_run(context, @thread, "failed")
    context
  end

  step "the thread's error shows the DNS error ahead of the generic one", context do
    [session] =
      context
      |> World.thread_id(@thread)
      |> HalC2.Streams.state()
      |> HalC2.StreamState.list("provider-session")

    assert String.ends_with?(session["lastError"], Enum.join(context.launcher_said, "\n"))
    context
  end

  # --- MCP servers still starting ------------------------------------------------------

  step "the user has an MCP server that takes five seconds to start", context do
    slow_servers(World.fake_providers(context), "docs 5000")
  end

  step "a new Codex thread starts its first turn", context do
    open_session(context, text: "which MCP servers do you have")
  end

  step "Codex waits up to ten seconds for it", context do
    assert [%{"config" => %{"mcp_optional_startup_grace_ms" => 10_000}}] =
             requests(context, "thread/start")

    context
  end

  step "the server's tools are in the first turn", context do
    assert answers(context, @thread) == ["docs"]
    context
  end

  step "a server that takes longer is left out of the first turn and joins a later one",
       context do
    title = "Slower server"
    context = slow_servers(context, "docs 5000\narchive 10001")
    context = World.launch_on(context, title, "codex", "which MCP servers do you have")
    World.await_runs(context, title, ["completed"])
    assert answers(context, title) == ["docs"]

    context = World.post_message(context, title, "which MCP servers do you have now")
    World.await_runs(context, title, ["completed", "completed"])
    assert answers(context, title) == ["docs", "docs archive"]
    context
  end

  step "a wait the user's Codex configuration sets is kept", context do
    title = "Own wait"
    configure(context, "mcp_optional_startup_grace_ms = 60000\n")
    context = World.launch_on(context, title, "codex", "which MCP servers do you have")
    World.await_runs(context, title, ["completed"])
    assert answers(context, title) == ["docs archive"]

    # Also when Codex could not tell the MC what it sets: the thread then names no wait.
    title = "Unreadable wait"
    configure(context, "mcp_optional_startup_grace_ms = 60000\nmodel_reasoning_summary =\n")
    context = World.launch_on(context, title, "codex", "which MCP servers do you have")
    World.await_runs(context, title, ["completed"])
    assert answers(context, title) == ["docs archive"]
    File.rm!(config_path(context))
    context
  end

  # Codex has started the turn and waits before it asks the model for anything.
  step "the user can still stop the turn while Codex waits", context do
    title = "Stopped while waiting"
    context = World.launch_on(context, title, "codex", "wait for the servers")
    run = World.await_running(context, title)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, title),
        "runId" => run["id"]
      })

    World.await_runs(context, title, ["interrupted"])
    context
  end

  # --- stopping ----------------------------------------------------------------------

  step "a Codex session whose app-server ignores being asked to stop", context do
    context = context |> World.fake_providers() |> durable()
    File.write!(Path.join(World.project(context).root, "will-not-exit"), "")
    open_session(context)
  end

  step "the MC stops the session", context do
    # The app-server itself, not the shim that leads its process group.
    %{"pid" => os_pid} = World.await_provider_log(context, "codex", &is_map_key(&1, "pid"))
    thread = World.thread_id(context, @thread)
    asked = System.monotonic_time(:millisecond)
    release = Task.async(fn -> HalC2.Orchestration.release_session(thread) end)
    lived = await_gone(os_pid, asked)
    assert Task.await(release, 30_000) == :ok
    Map.put(context, :app_server_lived, lived)
  end

  step "the app-server is killed two seconds later", context do
    # Never before it had its two seconds; the rest is room for a busy machine.
    assert context.app_server_lived in 2_000..8_000
    context
  end

  # --- its MCP servers ---------------------------------------------------------------

  # The fake starts them as Codex does: children over stdio, each in a process group of
  # its own, which end when their input closes.
  step "a Codex thread has started stdio MCP servers", context do
    context = context |> World.fake_providers() |> durable()
    root = World.project(context).root
    File.write!(Path.join(root, "stdio-mcp-servers"), "docs\nsearch\n")
    context = open_session(context)

    servers =
      for name <- ~w(docs search),
          do: root |> Path.join("mcp-#{name}.pid") |> File.read!() |> String.to_integer()

    for pid <- servers, do: refute(Orphans.gone?(pid))
    Map.merge(context, %{thread: @thread, mcp_servers: servers})
  end

  step "those stdio MCP servers are stopped right away", context do
    settled = System.monotonic_time(:millisecond)
    # Long before an idle thread's session is released (`provider_idle_ms`).
    for pid <- context.mcp_servers, do: assert(await_gone(pid, settled) < 10_000)
    context
  end

  # --- a background command the user stops ---------------------------------------------

  step "a Codex thread started a background dev server", context do
    context = World.fake_providers(context)
    World.provider_services()
    HalC2.Test.Mc.ensure(HalC2.Diagnostics)
    root = World.project(context).root
    File.write!(Path.join(root, "real-background"), "")
    context = open_session(context, text: "run the dev server in the background")
    server = root |> Path.join("background.pid") |> File.read!() |> String.to_integer()
    refute Orphans.gone?(server)
    Map.put(context, :dev_server, server)
  end

  step "the user or HAL-C2 intentionally stops that background server", context do
    {:ok, %{"processes" => processes}} = HalC2.Diagnostics.processes()
    process = Enum.find(processes, &(&1["pid"] == context.dev_server))

    {stopped, context} =
      World.call!(context, "server.signalProcess", %{
        "pid" => context.dev_server,
        "startTimeMs" => process["startTimeMs"],
        "signal" => "SIGINT"
      })

    assert stopped["signaled"]
    context
  end

  step "Codex is not woken with a command-crashed notification", context do
    # The server's end reached the thread: its command is over.
    World.await_value(
      context,
      @thread,
      fn state ->
        Enum.find(
          HalC2.StreamState.list(state, "turn-item"),
          &(&1["type"] == "command_execution" and &1["status"] != "running")
        )
      end,
      10_000
    )

    {runtime, _} = World.codex_runtime(context, @thread)
    assert :sys.get_state(runtime).background == %{}
    :ok = HalC2.Orchestration.Wake.drain()
    assert [_only_the_users] = turn_starts(context)
    World.await_runs(context, @thread, ["completed"])
    context
  end

  # --- shared ------------------------------------------------------------------------

  # An installed MC runs a thread's app-server as a program that outlives the MC, which
  # has a stop of its own (`HalC2.Subprocess.Durable.stop/2`); tests run without.
  defp durable(context) do
    World.put_app_env(:durable_programs, true)
    root = HalC2.Subprocess.Durable.root()
    ExUnit.Callbacks.on_exit(fn -> HalC2.Subprocess.Durable.stop_all(root) end)
    context
  end

  # --- Cyber Access ------------------------------------------------------------------

  @daybreak_only "gpt-6-luna-daybreak"

  # GPT-6 Luna offers Standard and both Daybreak programs, and its sibling runs only under
  # Daybreak. GPT-5.5 has no programs.
  step "a catalog Codex model advertises Daybreak cyber access programs", context do
    context = World.fake_providers(context)

    models =
      for {slug, programs} <- [
            {"gpt-6-luna", ~w(standard daybreakBlue daybreakRed)},
            {@daybreak_only, ~w(daybreakBlue daybreakRed)},
            {"gpt-5.5", nil}
          ] do
        %{
          "id" => slug,
          "model" => slug,
          "displayName" => slug,
          "isDefault" => slug == "gpt-6-luna",
          "supportedReasoningEfforts" => [%{"reasoningEffort" => "high"}],
          "availableAccessPrograms" => programs && %{"cyber" => programs}
        }
      end

    World.put_os_env("FAKE_CODEX_MODELS", JSON.encode!(models))
    context
  end

  step "the user selects that model for a thread", context do
    {models, context} = codex_models(context)

    context =
      World.launch_on(context, @thread, "codex", "hello", %{
        "modelSelection" => cyber_selection("gpt-6-luna", "daybreakRed")
      })

    World.await_runs(context, @thread, ["completed"])
    Map.put(context, :codex_models, models)
  end

  step "the model controls offer a Cyber Access choice that defaults to Standard unless Daybreak is configured or required",
       context do
    choice = cyber(context.codex_models, "gpt-6-luna")
    assert choice["label"] == "Cyber Access"

    assert for(o <- choice["options"], do: {o["id"], o["label"]}) == [
             {"standard", "Standard"},
             {"daybreakBlue", "Daybreak Blue"},
             {"daybreakRed", "Daybreak Red"}
           ]

    assert cyber_default(context.codex_models, "gpt-6-luna") == "standard"
    # Required: this one runs only under Daybreak.
    assert cyber_default(context.codex_models, @daybreak_only) == "daybreakBlue"
    assert cyber(context.codex_models, "gpt-5.5") == nil

    # Configured: Codex's own `daybreak = true`.
    World.put_os_env("FAKE_CODEX_CONFIG", JSON.encode!(%{"daybreak" => true}))
    {models, context} = codex_models(context)
    assert cyber_default(models, "gpt-6-luna") == "daybreakBlue"

    World.put_os_env("FAKE_CODEX_CONFIG", nil)
    {models, context} = codex_models(context)
    assert cyber_default(models, "gpt-6-luna") == "standard"
    context
  end

  step "each started turn sends the selected cyber access program to Codex", context do
    context = World.post_message(context, @thread, "again")
    World.await_runs(context, @thread, ["completed", "completed"])

    # A thread that picks none sends its model's default, and one whose model has no
    # programs sends none, not even what was picked for another model.
    context =
      for {title, model, picked} <- [
            {"Unpicked", "gpt-6-luna", nil},
            {"Daybreak only", @daybreak_only, nil},
            {"No programs", "gpt-5.5", "daybreakRed"}
          ],
          reduce: context do
        context ->
          context =
            World.launch_on(context, title, "codex", "hello", %{
              "modelSelection" => cyber_selection(model, picked)
            })

          World.await_runs(context, title, ["completed"])
          context
      end

    assert for(turn <- turn_starts(context), do: Map.fetch(turn, "cyberAccessProgram")) == [
             {:ok, "daybreakRed"},
             {:ok, "daybreakRed"},
             {:ok, "standard"},
             {:ok, "daybreakBlue"},
             :error
           ]

    context
  end

  step "custom models or API-key logins with cyber access disabled do not show the selector",
       context do
    World.merge_settings(%{"providers" => %{"codex" => %{"customModels" => ["my-codex"]}}})
    {models, context} = codex_models(context)
    assert cyber(models, "gpt-6-luna")
    # The custom model still borrows the catalog model's other options.
    assert ["reasoningEffort"] = for(d <- descriptors(models, "my-codex"), do: d["id"])

    # An API key keeps the choice until Codex's config turns the programs off.
    World.put_os_env("FAKE_CODEX_ACCOUNT", "apiKey")
    {models, context} = codex_models(context)
    assert cyber(models, "gpt-6-luna")

    off = JSON.encode!(%{"features" => %{"api_key_cyber_access_programs" => false}})
    World.put_os_env("FAKE_CODEX_CONFIG", off)
    {models, context} = codex_models(context)
    assert cyber(models, "gpt-6-luna") == nil
    assert cyber(models, @daybreak_only) == nil

    # The same setting says nothing of a ChatGPT sign-in.
    World.put_os_env("FAKE_CODEX_ACCOUNT", "chatgpt")
    {models, context} = codex_models(context)
    assert cyber(models, "gpt-6-luna")
    context
  end

  # The models clients get for Codex once the MC has checked it again.
  defp codex_models(context) do
    HalC2.Codex.Provider.load()
    {providers, context} = World.provider_list(context)
    {Enum.find(providers, &(&1["instanceId"] == "codex"))["models"], context}
  end

  defp descriptors(models, slug) do
    model = Enum.find(models, &(&1["slug"] == slug))
    assert model, "no model #{slug}"
    model["capabilities"]["optionDescriptors"]
  end

  defp cyber(models, slug),
    do: Enum.find(descriptors(models, slug), &(&1["id"] == "cyberAccessProgram"))

  defp cyber_default(models, slug) do
    choice = cyber(models, slug)
    assert [%{"id" => id}] = Enum.filter(choice["options"], & &1["isDefault"])
    assert choice["currentValue"] == id
    id
  end

  defp cyber_selection(model, picked) do
    options = if picked, do: [%{"id" => "cyberAccessProgram", "value" => picked}], else: []
    %{"instanceId" => "codex", "model" => model, "options" => options}
  end

  # A Codex thread whose first turn is over, with the process that ran it.
  defp open_session(context, opts \\ []) do
    context =
      World.launch_on(context, @thread, "codex", opts[:text] || "hello", %{
        "modelSelection" => selection(opts[:effort])
      })

    World.await_idle(context, @thread)
    {pid, runtime} = World.codex_runtime(context, @thread)
    Map.put(context, :session, {pid, runtime.conn, Connection.os_pid(runtime.conn)})
  end

  defp selection(nil), do: %{"instanceId" => "codex", "model" => "gpt-6-luna"}

  defp selection(effort),
    do: Map.put(selection(nil), "options", [%{"id" => "reasoningEffort", "value" => effort}])

  defp turn_starts(context), do: requests(context, "turn/start")

  # The params of every `method` request Codex got.
  defp requests(context, method) do
    for %{"in" => %{"method" => ^method, "params" => params}} <-
          World.provider_log(context, "codex"),
        do: params
  end

  defp count(context, method), do: length(requests(context, method))

  defp slow_servers(context, servers) do
    File.write!(Path.join(World.project(context).root, "slow-mcp-servers"), servers)
    context
  end

  # What the agent said in the thread, in order.
  defp answers(context, title) do
    context
    |> World.thread_id(title)
    |> HalC2.Streams.state()
    |> HalC2.StreamState.list("turn-item")
    |> Enum.filter(&(&1["type"] == "assistant_message"))
    |> Enum.sort_by(& &1["ordinal"])
    |> Enum.map(& &1["text"])
  end

  # How long after `since` the process was gone. An outside process's end reaches the test
  # no other way than looking.
  defp await_gone(pid, since, tries \\ 3_000) do
    cond do
      Orphans.gone?(pid) ->
        System.monotonic_time(:millisecond) - since

      tries == 0 ->
        flunk("process #{pid} did not end")

      true ->
        Process.sleep(10)
        await_gone(pid, since, tries - 1)
    end
  end
end
