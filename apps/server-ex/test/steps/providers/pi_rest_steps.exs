defmodule HalC2.Steps.Providers.PiRest do
  @moduledoc """
  Steps for what `features/providers/pi.feature` says of Pi's error output, the helpers its
  extensions start, the session a thread opens, its models and thinking levels, a steer it
  has yet to read, and what it writes text with.
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.{AcpFixtures, FakeAcp, Mc}
  alias HalC2.Test.Mc.World

  defp install(context, config), do: FakeAcp.install_pi(context, config, enabled: true)

  defp with_turns(context, turns, config \\ %{}),
    do: install(context, Map.put(config, "turns", turns ++ FakeAcp.pi_turns()))

  defp stream(context), do: World.stream(context, context.thread)

  # Sends `text` and waits for the run it started to end as `status`.
  defp turn(context, text, status \\ "completed", fields \\ %{}) do
    before = context |> stream() |> StreamState.list("run") |> Enum.map(& &1["id"])
    context = FakeAcp.send_message(context, text, nil, fields)

    run =
      World.await_stream(World.thread_id(context, context.thread), fn state ->
        state
        |> StreamState.list("run")
        |> Enum.find(&(&1["id"] not in before and &1["status"] in ~w(completed failed)))
      end)

    assert run["status"] == status
    context
  end

  defp replies(context) do
    for m <- context |> stream() |> StreamState.list("message") |> Enum.sort_by(& &1["createdAt"]),
        m["role"] == "assistant",
        do: m["text"]
  end

  defp session_file(context) do
    state = stream(context)
    thread = StreamState.get(state, "thread")[World.thread_id(context, context.thread)]
    provider_thread = StreamState.get(state, "provider-thread")[thread["activeProviderThreadId"]]
    get_in(provider_thread, ["nativeThreadRef", "nativeId"])
  end

  # The Pi processes that served threads, not those that read models or copied a session.
  defp served(context) do
    Enum.filter(
      FakeAcp.starts(context),
      &("rpc" in &1["argv"] and "--no-session" not in &1["argv"] and "--fork" not in &1["argv"])
    )
  end

  defp attached(start) do
    case Enum.find_index(start["argv"], &(&1 == "--session")) do
      nil -> nil
      at -> Enum.at(start["argv"], at + 1)
    end
  end

  defp release(context) do
    [{runtime, _}] =
      Registry.lookup(HalC2.Pi.Registry, World.thread_id(context, context.thread))

    GenServer.call(runtime, :release)
  end

  # Lets a fake waiting for the file `name` go on.
  defp allow(context, name), do: File.write!(Path.join(FakeAcp.fake(context).dir, name), "")

  # --- error output ---

  @said "sk-live-4242 was refused while answering: my private prompt"

  # A Pi that works on and is stopped, one that dies in a turn, one that dies as it starts
  # a thread and one that dies as its models are read.
  step "Pi writes text to its error output", context do
    Logger.put_module_level(HalC2.JsonRpc.Connection, :info)
    ExUnit.Callbacks.on_exit(fn -> Logger.delete_module_level(HalC2.JsonRpc.Connection) end)

    turns = [
      %{"match" => "say it", "steps" => [%{"stderr" => @said}, %{"text" => "Said."}]},
      %{"match" => "die of it", "steps" => [%{"stderr" => @said}, %{"exit" => 3}]}
    ]

    context =
      context |> with_turns(turns) |> World.capture_log() |> FakeAcp.thread() |> turn("say it")

    [%{"pid" => pid}] = served(context)
    assert :ok = release(context)
    Mc.Terminal.await_exit(pid)

    context = turn(context, "die of it", "failed")
    FakeAcp.configure(context, &Map.put(&1, "startStderr", @said))
    context = turn(context, "hello", "failed")
    assert FakeAcp.probe("pi")["message"] =~ "could not refresh its models"
    context
  end

  step "the logs record only how much was written", context do
    bytes = byte_size(@said) + 1

    written =
      for [_, who, count] <- Regex.scan(~r/pi (\S.*): wrote (\d+) bytes/, World.logged(context)),
          do: {who, String.to_integer(count)}

    id = World.thread_id(context, context.thread)
    # Stopped, dead in a turn, and dead twice as it started: with the session, and afresh.
    assert [_, _, _, _] = for({^id, ^bytes} <- written, do: :logged)
    assert {"model discovery", bytes} in written
    context
  end

  step "never the text, which may hold credentials or prompt text", context do
    logged = World.logged(context)
    # The deaths themselves are logged.
    assert logged =~ "the session ended during its turn"
    assert logged =~ "pi turn failed to start"
    refute logged =~ "sk-live"
    refute logged =~ "private prompt"
    context
  end

  # --- what extensions start ---

  # Pi as the MC runs it outside the tests. The helper ignores the request to stop, and
  # so does Pi for longer than it is given.
  step "a Pi extension started a helper process", context do
    Application.put_env(:hal_c2, :durable_programs, true)
    ExUnit.Callbacks.on_exit(fn -> Application.put_env(:hal_c2, :durable_programs, false) end)
    start = "(trap '' TERM; exec sleep 600) >/dev/null 2>&1 & printf %s $!"

    context =
      context
      |> with_turns([%{"match" => "start it", "steps" => [%{"shell" => start}]}], %{
        "shutdownWork" => 1.6
      })
      |> FakeAcp.thread()
      |> turn("start it")

    Map.put(context, :helper, String.to_integer(List.last(replies(context))))
  end

  step "Pi and the helper process are both gone", context do
    [%{"pid" => pid}] = served(context)
    Mc.Terminal.await_exit(pid)
    Mc.Terminal.await_exit(context.helper)
    context
  end

  # Its shutdown work takes longer than the second, and never got to its end.
  step "Pi is asked to stop and is killed if still alive a second later", context do
    assert ["asked"] = for(%{"shutdown" => at} <- FakeAcp.log(context), do: at)
    context
  end

  # --- which session a thread opens ---

  step "Pi reuses the previous thread's file for a new thread", context do
    context = context |> install(%{}) |> FakeAcp.thread("First") |> turn("hello Pi")
    file = session_file(context)
    kept = File.read!(file)
    FakeAcp.configure(context, &Map.put(&1, "reuseSession", file))
    context = context |> FakeAcp.thread("Second") |> turn("hello again", "failed")

    assert File.read!(file) == kept
    context
  end

  step "a Pi thread has a persisted session file and needs a cold resume after restart",
       context do
    context = context |> install(%{}) |> FakeAcp.thread() |> turn("first")
    context |> Map.put(:pi_session, session_file(context)) |> restart()
  end

  # The MC and the thread's Pi are both gone; the next one starts with nothing open.
  defp restart(context) do
    pids = for %{"pid" => pid} <- served(context), do: pid
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}
    Enum.each(pids, &Mc.Terminal.await_exit/1)
    context
  end

  step("the Pi adapter spawns the session process", context, do: turn(context, "second"))

  step "it attaches directly to the persisted session without an extra switch_session extension reload",
       context do
    assert [_first, resumed] = served(context)
    assert attached(resumed) == context.pi_session
    assert FakeAcp.received_type(context, "switch_session") == []
    assert session_file(context) == context.pi_session
    assert List.last(replies(context)) == "Reply to second after [first]"
    context
  end

  step "if that initial persisted process exits before its first RPC succeeds, it retires it and retries once fresh",
       context do
    context = restart(context)
    FakeAcp.configure(context, &Map.put(&1, "attachExit", true))
    context = turn(context, "third")

    file = context.pi_session
    assert [_, _, died, fresh] = served(context)
    assert attached(died) == file
    assert attached(fresh) == nil
    assert [%{"sessionPath" => ^file}] = FakeAcp.received_type(context, "switch_session")
    assert List.last(replies(context)) == "Reply to third after [first | second]"
    Mc.Terminal.await_exit(died["pid"])
    context
  end

  # --- models and thinking ---

  defp model(provider, id, fields \\ %{}) do
    Map.merge(
      %{
        "provider" => provider,
        "id" => id,
        "name" => String.capitalize(id),
        "reasoning" => false,
        "contextWindow" => 200_000
      },
      fields
    )
  end

  defp offered(context) do
    FakeAcp.probe("pi")
    {providers, context} = FakeAcp.open_config(context)
    {FakeAcp.find(providers, "pi")["models"], context}
  end

  defp pick(slug, options \\ nil) do
    selection = %{"instanceId" => "pi", "model" => slug}

    %{
      "modelSelection" => if(options, do: Map.put(selection, "options", options), else: selection)
    }
  end

  step "a Pi model offers low, high and max thinking without a default level", context do
    levels = %{"off" => nil, "minimal" => nil, "medium" => nil, "max" => "max"}
    deep = model("fake", "deep", %{"reasoning" => true, "thinkingLevelMap" => levels})
    install(context, %{"models" => [model("fake", "one"), deep]})
  end

  @doc "The user picks the model offered with thinking levels, for a thread of their own."
  def pick_model(context) do
    {models, context} = offered(context)
    deep = Enum.find(models, &(&1["slug"] == "fake/deep"))

    context
    |> Map.put(:thinking, deep["capabilities"]["optionDescriptors"])
    |> FakeAcp.thread()
    |> turn("hello Pi", "completed", pick("fake/deep"))
  end

  # What the control draws from: its name, the levels, and none of them marked.
  step "the composer's thinking control reads {string} and no level is marked chosen",
       %{args: [label]} = context do
    assert [%{"id" => "thinking", "label" => ^label, "options" => options} = control] =
             context.thinking

    assert Enum.map(options, & &1["label"]) == ["Low", "High", "Max"]
    refute Enum.any?(options, &Map.has_key?(&1, "isDefault"))
    refute Map.has_key?(control, "currentValue")
    assert context |> selection() |> Map.get("options", []) == []
    assert FakeAcp.received_type(context, "set_thinking_level") == []
    context
  end

  step "once the user picks {string} the control reads {string}",
       %{args: [level, level]} = context do
    [%{"options" => options}] = context.thinking
    %{"id" => value} = Enum.find(options, &(&1["label"] == level))
    picked = [%{"id" => "thinking", "value" => value}]
    context = turn(context, "think", "completed", pick("fake/deep", picked))

    assert selection(context)["options"] == picked
    assert [%{"level" => ^value}] = FakeAcp.received_type(context, "set_thinking_level")
    context
  end

  defp selection(context) do
    id = World.thread_id(context, context.thread)
    StreamState.get(stream(context), "thread")[id]["modelSelection"]
  end

  step "Pi offers a model from the provider {string}", %{args: [provider]} = context do
    install(context, %{"models" => [model("fake", "one"), model(provider, "claude")]})
  end

  step "the user picks it", context do
    {models, context} = offered(context)
    assert [slug] = for(%{"slug" => slug} <- models, slug =~ "claude", do: slug)
    context |> FakeAcp.thread() |> turn("hello Pi", "completed", pick(slug))
  end

  step "the thread runs on it", context do
    assert [%{"provider" => "openrouter/anthropic", "modelId" => "claude"}] =
             FakeAcp.received_type(context, "set_model")

    assert selection(context)["model"] == "openrouter/anthropic/claude"
    assert List.last(replies(context)) =~ "Reply to hello Pi"
    context
  end

  step "the MC started in a folder with an unapproved project MCP configuration", context do
    folder = Mc.tmp_dir(context.mc, "started-in")
    File.write!(Path.join(folder, ".mcp.json"), ~s({"mcpServers":{"db":{"command":"db-mcp"}}}))
    started_in = File.cwd!()
    ExUnit.Callbacks.on_exit(fn -> File.cd!(started_in) end)

    context =
      install(context, %{
        "asksForProjectMcp" => true,
        "models" => [model("fake", "one"), model("fake", "two")]
      })

    File.cd!(folder)
    context
  end

  step "the user lists Pi models", context do
    {models, context} = offered(context)
    Map.put(context, :models, models)
  end

  step "all available models appear without requiring project approval", context do
    slugs = Enum.map(context.models, & &1["slug"])
    assert "fake/one" in slugs and "fake/two" in slugs
    {providers, context} = FakeAcp.open_config(context)
    assert FakeAcp.find(providers, "pi")["status"] != "error"
    context
  end

  # --- steering ---

  step "Pi is running a long command", context do
    steps = [
      %{"text" => "Working."},
      %{"queuedSteers" => 1},
      %{"deliverSteers" => "read"},
      %{"until" => "end"}
    ]

    context
    |> with_turns([%{"match" => "run it", "steps" => steps}], %{"queueSteers" => true})
    |> FakeAcp.thread()
    |> FakeAcp.send_message("run it")
    |> tap(&FakeAcp.await_run(&1, "running"))
  end

  # The agent the scenario started says how it is steered, when it is not Pi.
  step "the user steers it", context do
    case context do
      %{steer: steer} -> steer.(context)
      _ -> steer_pi(context)
    end
  end

  defp steer_pi(context) do
    # The turn takes a steer once its prompt reached Pi, which its first words show.
    World.await_stream(World.thread_id(context, context.thread), fn state ->
      Enum.find(StreamState.list(state, "message"), &(&1["role"] == "assistant"))
    end)

    assert {:ok, %{"confirmed" => true}} =
             HalC2.Orchestration.dispatch(%{
               "type" => "message.dispatch",
               "commandId" => "cmd-#{System.unique_integer([:positive])}",
               "threadId" => World.thread_id(context, context.thread),
               "messageId" => "msg-#{System.unique_integer([:positive])}",
               "text" => "use the other file",
               "attachments" => [],
               "deliveryIntent" => "steer"
             })

    context
  end

  defp steer_mark(state) do
    message = Enum.find(StreamState.list(state, "message"), &(&1["text"] == "use the other file"))
    message && {:mark, message["steer"], message["steerWaiting"]}
  end

  step "the steer shows as waiting until Pi reads it", context do
    assert steer_mark(stream(context)) == {:mark, nil, true}
    assert for(%{"delivered" => text} <- FakeAcp.log(context), do: text) == []
    allow(context, "read")
    context
  end

  step "it shows as steered once Pi reads it", context do
    World.await_stream(World.thread_id(context, context.thread), fn state ->
      if steer_mark(state) == {:mark, nil, nil}, do: :read
    end)

    # The turn still runs: it was the reading that took the mark off.
    assert [%{"status" => "running"}] = StreamState.list(stream(context), "run")
    allow(context, "end")
    FakeAcp.await_run(context, "completed")
    context
  end

  # --- commands ---

  defp command_event(type, fields) do
    %{
      "event" =>
        Map.merge(
          %{
            "type" => "tool_execution_#{type}",
            "toolCallId" => "call-build",
            "toolName" => "bash",
            "args" => %{"command" => "make"}
          },
          fields
        )
    }
  end

  defp output(text), do: %{"content" => [%{"type" => "text", "text" => text}], "details" => %{}}

  step "a running Pi command produces many partial updates", context do
    updates =
      for n <- 1..40, do: command_event("update", %{"partialResult" => output("partial #{n}")})

    finished = %{"result" => output("built 40 files"), "isError" => false}

    steps =
      [command_event("start", %{})] ++
        updates ++
        [%{"text" => "Building."}, %{"until" => "built"}, command_event("end", finished)]

    context =
      context |> with_turns([%{"match" => "build it", "steps" => steps}]) |> FakeAcp.thread()

    context = FakeAcp.send_message(context, "build it")

    # Pi says this once it sent every update.
    World.await_stream(World.thread_id(context, context.thread), fn state ->
      Enum.find(StreamState.list(state, "message"), &(&1["role"] == "assistant"))
    end)

    context
  end

  @doc "Pi's running command finishes, and its turn with it."
  def finish_command(context) do
    allow(context, "built")
    FakeAcp.await_run(context, "completed")
  end

  step "the command history contains just the start and completion with the final output",
       context do
    [item] =
      for %{"type" => "command_execution"} = item <-
            StreamState.list(stream(context), "turn-item"),
          do: item

    assert %{"status" => "completed", "input" => "make", "output" => "built 40 files"} = item

    # Every change the thread's log holds of it.
    changes = for {"turn-item", id, patch} <- recorded(context), id == item["id"], do: patch
    assert [_start, completion] = changes
    assert inspect(completion) =~ "built 40 files"
    refute inspect(changes, limit: :infinity) =~ "partial"
    context
  end

  # Everything the thread's log holds, as `{kind, id, patch}`.
  defp recorded(context) do
    id = World.thread_id(context, context.thread)

    HalC2.Store.reduce_stream(HalC2.Store.path(), id, 0, [], fn event, changes ->
      changes ++ [{event.kind, event.entity, event.patch}]
    end)
  end

  # --- writing text ---

  defp text_pi(context, version) do
    title = %{
      "match" => "User message:",
      "steps" => [%{"text" => ~s({"title":"Login form fix","needsRefinement":false})}]
    }

    context =
      with_turns(context, [title], %{
        "version" => version,
        "models" => [model("fake", "deep", %{"reasoning" => true})]
      })

    assert %{"version" => ^version} = FakeAcp.probe("pi")
    options = [%{"id" => "thinking", "value" => "high"}]
    selection = %{"instanceId" => "pi", "model" => "fake/deep", "options" => options}
    FakeAcp.settings(&Map.put(&1, "textGenerationModelSelection", selection))
    context
  end

  defp ask_title(context) do
    root = World.project(context).root
    Map.put(context, :title_result, HalC2.TextGeneration.thread_title(root, "Fix the login form"))
  end

  step(
    "the project's Pi is at least 0.84.3 and the user saved a thinking level for text generation",
    context,
    do: text_pi(context, "0.84.3")
  )

  step("the MC generates text with Pi", context, do: ask_title(context))

  step "Pi uses the chosen thinking level", context do
    assert {:ok, %{"title" => "Login form fix"}} = context.title_result

    # After the model, whose own level Pi applies as it changes, and before the prompt.
    asked = for %{"recv" => %{"type" => type} = msg} <- FakeAcp.log(context), do: {type, msg}
    kinds = for {type, _} <- asked, type in ~w(set_model set_thinking_level prompt), do: type
    assert kinds == ~w(set_model set_thinking_level prompt)
    assert [%{"level" => "high"}] = FakeAcp.received_type(context, "set_thinking_level")
    context
  end

  step("the configured Pi in the project is older than 0.84.3", context,
    do: text_pi(context, "0.84.2")
  )

  step("the user requests text generation with a saved thinking level", context,
    do: ask_title(context)
  )

  step "generation is refused with a request to update Pi", context do
    assert {:error, message} = context.title_result
    assert message =~ "Update to Pi 0.84.3 or newer"
    assert FakeAcp.received_type(context, "set_thinking_level") == []
    assert FakeAcp.received_type(context, "prompt") == []
    context
  end

  # --- a tool run through another ---

  @script "call_script"

  defp tool_event(type, id, caller, fields) do
    event = Map.merge(%{"type" => "tool_execution_" <> type, "toolCallId" => id}, fields)
    %{"event" => if(caller, do: Map.put(event, "parentToolCallId", caller), else: event)}
  end

  defp tool_call(id, caller, name, args, output) do
    tool = %{"toolName" => name, "args" => args}
    result = %{"content" => [%{"type" => "text", "text" => output}]}

    [
      tool_event("start", id, caller, tool),
      tool_event("update", id, caller, Map.put(tool, "partialResult", result)),
      tool_event("end", id, caller, %{"toolName" => name, "result" => result, "isError" => false})
    ]
  end

  step "Pi runs a script that calls two tools", context do
    script = %{"toolName" => "script", "args" => %{"code" => "await both()"}}
    result = %{"content" => [%{"type" => "text", "text" => "both ran"}]}
    ended = %{"toolName" => "script", "result" => result, "isError" => false}

    steps =
      [tool_event("start", @script, nil, script)] ++
        tool_call("call_a", @script, "bash", %{"command" => "make a"}, "made a") ++
        tool_call("call_b", @script, "lookup", %{"name" => "b"}, "found b") ++
        [tool_event("end", @script, nil, ended)] ++
        tool_call("call_own", nil, "bash", %{"command" => "make own"}, "made own")

    with_turns(context, [%{"match" => "run it", "steps" => steps ++ [%{"text" => "Ran."}]}])
  end

  step("the tools start, update and finish", context,
    do: context |> FakeAcp.thread() |> turn("run it")
  )

  defp work(context) do
    for item <- context |> stream() |> StreamState.list("turn-item"),
        item["type"] in ~w(command_execution dynamic_tool),
        do: item
  end

  step "both tools show inside the script's entry in the work log", context do
    assert [script] = Enum.filter(work(context), &(&1["toolName"] == "script"))
    inside = Enum.filter(work(context), &(&1["parentItemId"] == script["id"]))
    assert Enum.sort(Enum.map(inside, & &1["output"])) == ["found b", "made a"]
    assert Enum.all?([script | inside], &(&1["status"] == "completed"))
    context
  end

  step "a tool Pi calls on its own shows at the top of the turn", context do
    assert [own] = Enum.filter(work(context), &(&1["output"] == "made own"))
    assert own["parentItemId"] == nil
    assert [_, _] = Enum.filter(work(context), &(&1["parentItemId"] == nil))
    context
  end

  # --- a thread that has moved ---

  # With sessions kept as Pi keeps them: Pi works in the folder a session names, wherever
  # it is started.
  step "a thread has moved from its original checkout to a worktree", context do
    World.put_os_env("FAKE_SESSIONS", "1")
    World.put_os_env("PI_CODING_AGENT_DIR", Mc.tmp_dir(context.mc, "pi-agent"))
    where = %{"match" => "where", "steps" => [%{"shell" => "pwd"}]}
    context = context |> with_turns([where]) |> FakeAcp.thread() |> turn("first") |> turn("where")
    root = World.project(context).root
    assert String.trim(List.last(replies(context))) == real(root)

    context = Map.put(context, :pi_session, session_file(context))

    Map.put(
      context,
      :moved,
      AcpFixtures.move_to_worktree(context, context.thread, "hal-c2/pi-moved")
    )
  end

  step "the user resumes the thread with Pi", context do
    kept = File.read!(context.pi_session)
    # Once with the Pi of the old checkout still up, and once from nothing.
    context = context |> turn("where now") |> turn("second") |> restart() |> turn("where then")
    assert File.read!(context.pi_session) == kept
    context
  end

  step "Pi works in that worktree", context do
    assert [_first, _root, now, second, later] = replies(context)
    assert String.trim(now) == real(context.moved.worktree)
    assert String.trim(later) == real(context.moved.worktree)
    # The conversation came along, and moves no more than once.
    assert second == "Reply to second after [first | where | where now]"
    copies = Enum.filter(FakeAcp.starts(context), &("--fork" in &1["argv"]))
    assert [%{"cwd" => cwd}] = copies
    assert real(cwd) == real(context.moved.worktree)
    context
  end

  defp real(path), do: HalC2.AgentSessions.real_path(path)

  # --- what an extension's status reads ---

  @failed_reply %{
    "type" => "message_end",
    "message" => %{
      "role" => "assistant",
      "stopReason" => "error",
      "errorMessage" => "model overloaded"
    }
  }

  defp set_status(key, text),
    do: %{"uiEmit" => %{"method" => "setStatus", "statusKey" => key, "statusText" => text}}

  # The turn works on through all three, each as its Then has been seen.
  step ~r/^a Pi extension sets its status "(?<key>[^"]+)" to "(?<text>[^"]+)"$/,
       %{args: [key, text]} = context do
    steps = [
      set_status(key, text),
      %{"until" => "again"},
      set_status(key, "Planning step 3 of 4"),
      %{"until" => "clear"},
      %{"uiEmit" => %{"method" => "setStatus", "statusKey" => key}},
      %{"text" => "Planned."}
    ]

    context
    |> with_turns([%{"match" => "plan it", "steps" => steps}])
    |> FakeAcp.thread()
    |> FakeAcp.send_message("plan it")
    |> Map.put(:status_key, key)
  end

  step(
    ~r/^the thread shows "(?<text>[^"]+)" above the composer, on the phone in its floating control$/,
    %{args: [text]} = context,
    do: await_statuses(context, [%{"key" => context.status_key, "text" => text}])
  )

  # The fake says the text as it is told to go on.
  step ~r/^the extension sets "(?<key>[^"]+)" to "(?<text>Planning step 3 of 4)"$/,
       %{args: [key, _text]} = context do
    assert key == context.status_key
    allow(context, "again")
    context
  end

  step(
    ~r/^that status reads "(?<text>[^"]+)" in place of the old one$/,
    %{args: [text]} = context,
    do: await_statuses(context, [%{"key" => context.status_key, "text" => text}])
  )

  step "the extension clears {string}", %{args: [key]} = context do
    assert key == context.status_key
    allow(context, "clear")
    context
  end

  step("the status is gone", context, do: await_statuses(context, nil))

  step "a Pi extension set a status in the thread", context do
    turns = [
      %{"match" => "plan it", "steps" => [set_status("plan", "Planning"), %{"text" => "Ok."}]},
      %{"match" => "fail it", "steps" => [%{"event" => @failed_reply}]}
    ]

    context |> with_turns(turns) |> FakeAcp.thread() |> turn("plan it") |> await_planning()
  end

  step "a turn fails and Pi's session can still be used", context do
    context = turn(context, "fail it", "failed")
    # The next turn runs on the same Pi.
    context = turn(context, "hello")
    assert [_only] = served(context)
    turn(context, "fail it", "failed")
  end

  step "the status is still shown, and an idle thread does not read {string}",
       %{args: ["Working"]} = context do
    assert statuses(context) == [[%{"key" => "plan", "text" => "Planning"}]]

    :ok = HalC2.Streams.flush_shell(World.thread_id(context, context.thread))
    row = World.row(context, context.thread)
    assert row["activeRunId"] == nil
    refute row["status"] in ~w(preparing starting running waiting)
    context
  end

  # Let go while idle, ended by itself in a turn, and dead with the MC that ran it.
  step "once Pi's session ends, or the MC restarts with that session dead, the status is gone",
       context do
    assert :ok = release(context)
    context = context |> await_statuses(nil) |> turn("plan it") |> await_planning()

    FakeAcp.configure(
      context,
      &Map.update!(&1, "turns", fn turns ->
        [%{"match" => "die", "steps" => [%{"exit" => 3}]} | turns]
      end)
    )

    context = context |> turn("die", "failed") |> await_statuses(nil)
    context = context |> turn("plan it") |> await_planning()

    # The MC leaves as one going down does, so nothing it still runs drops the status.
    HalC2.Orchestration.Recovery.leaving(true)
    ExUnit.Callbacks.on_exit(fn -> HalC2.Orchestration.Recovery.leaving(false) end)
    context |> restart() |> await_statuses(nil)
  end

  defp await_planning(context),
    do: await_statuses(context, [%{"key" => "plan", "text" => "Planning"}])

  # What each of the thread's sessions shows, as its clients read it.
  defp statuses(context),
    do: shown_statuses(stream(context))

  defp shown_statuses(state) do
    for %{"extensionStatuses" => shown} <- StreamState.list(state, "provider-session"), do: shown
  end

  defp await_statuses(context, expected) do
    World.await_stream(
      World.thread_id(context, context.thread),
      &(shown_statuses(&1) == List.wrap(expected && [expected]))
    )

    context
  end

  # --- members of a background run ---

  @group_kinds ~w(workflow chain parallel)

  # Reported before the tool that launched it ends, as `pi-subagents` does.
  step "Pi starts a background workflow, chain or parallel group", context do
    steps =
      Enum.flat_map(@group_kinds, fn kind ->
        call = %{"toolCallId" => "call-#{kind}", "toolName" => "subagent"}

        result = %{
          "content" => [%{"type" => "text", "text" => "Started #{kind}"}],
          "details" => %{"mode" => kind, "asyncId" => "run-#{kind}", "results" => []}
        }

        [
          %{"event" => Map.merge(call, %{"type" => "tool_execution_start", "args" => %{}})},
          background_report(kind, "running", ["running", "queued"]),
          %{"event" => Map.merge(call, %{"type" => "tool_execution_end", "result" => result})}
        ]
      end)

    context
    |> with_turns([%{"match" => "fan it out", "steps" => steps ++ [%{"text" => "Started."}]}])
    |> FakeAcp.thread()
    |> turn("fan it out")
  end

  # The turn that launched them has ended, and they are at work.
  step "the thread shows each member as a subagent", context do
    entries =
      for %{"type" => "subagent"} = item <- StreamState.list(stream(context), "turn-item"),
          do: item

    assert entries |> Enum.map(&{&1["title"], &1["model"], &1["status"]}) |> Enum.sort() ==
             Enum.sort(
               for kind <- @group_kinds, {n, status} <- [{1, "running"}, {2, "pending"}] do
                 {"#{kind}-scout-#{n}", "fake/one", status}
               end
             )

    assert Enum.all?(entries, &(&1["origin"] == "provider_native" and &1["completedAt"] == nil))
    context
  end

  defp background_report(kind, state, members) do
    children =
      for {status, n} <- Enum.with_index(members, 1) do
        %{
          "id" => "#{kind}-#{n}",
          "kind" => "step",
          "state" => status,
          "agent" => "#{kind}-scout-#{n}",
          "model" => "fake/one"
        }
      end

    run = %{"id" => "run-#{kind}", "kind" => kind, "state" => state, "children" => children}
    json = JSON.encode!(%{"version" => 1, "runs" => [run]})

    %{
      "uiEmit" => %{
        "method" => "setWidget",
        "widgetKey" => "subagent-async",
        "widgetLines" => ["PI_SUBAGENT_ASYNC_JSON:" <> json]
      }
    }
  end

  # --- models only an extension provides, and text ---

  step "Pi has a model registered only by an extension or provider package", context do
    title = %{"match" => "User message:", "steps" => [%{"text" => ~s({"title":"Pi title"})}]}

    context
    |> World.text_writers([:codex], %{"title" => "Codex title", "needsRefinement" => false})
    |> with_turns([title], %{
      "models" => [model("fake", "one")],
      "extensionModels" => [model("ext", "only-model")]
    })
  end

  step "the user opens a text-generation model picker", context do
    {models, context} = offered(context)
    Map.put(context, :models, models)
  end

  # A picker for text leaves out what is marked false; the one for new threads does not.
  step "that extension-only Pi model is omitted while remaining available in the new-thread model picker",
       context do
    assert %{"supportsTextGeneration" => true} = FakeAcp.find(context.providers, "pi")

    assert for(m <- context.models, do: {m["slug"], m["supportsTextGeneration"] != false}) ==
             [{"default", true}, {"fake/one", true}, {"ext/only-model", false}]

    assert writer(context, "fake/one") == "pi"
    assert writer(context, "ext/only-model") == "codex"

    context
    |> FakeAcp.thread()
    |> turn("hello Pi", "completed", pick("ext/only-model"))
  end

  step "if a saved text-generation selection points to a Pi provider that cannot run without extensions, the MC falls back to a ready provider",
       context do
    assert writer(context, "default") == "pi"
    FakeAcp.configure(context, &Map.put(&1, "needsExtensions", true))
    assert %{"status" => "ready", "supportsTextGeneration" => false} = FakeAcp.probe("pi")
    assert writer(context, "default") == "codex"
    assert {:ok, %{"title" => "Codex title"}} = ask_title(context).title_result
    context
  end

  # The provider that writes text while the saved selection is Pi's `model`.
  defp writer(context, model) do
    World.update_settings(context, %{
      "textGenerationModelSelection" => %{"instanceId" => "pi", "model" => model}
    })

    HalC2.TextGeneration.model_selection(World.project(context).root, :text)["instanceId"]
  end

  # --- how serious a notice is ---

  step "a Pi extension emits a system notification with level {string}",
       %{args: [level]} = context do
    notices =
      for type <- [level, "warning", "error", nil] do
        notice = %{"method" => "notify", "message" => "#{type || "plain"} notice"}
        %{"uiEmit" => if(type, do: Map.put(notice, "notifyType", type), else: notice)}
      end

    context
    |> with_turns([%{"match" => "notify me", "steps" => notices ++ [%{"text" => "Done."}]}])
    |> FakeAcp.thread()
  end

  step("the notification appears in the thread timeline", context, do: turn(context, "notify me"))

  step "it is styled as an informational notice rather than an orange warning alert", context do
    levels =
      for %{"type" => "system_notice"} = item <- StreamState.list(stream(context), "turn-item"),
          into: %{},
          do: {item["message"], {item["level"], item["tone"]}}

    assert levels == %{
             "info notice" => {nil, "info"},
             "warning notice" => {nil, "warning"},
             "error notice" => {"error", nil},
             "plain notice" => {nil, "info"}
           }

    context
  end
end
