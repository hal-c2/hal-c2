defmodule HalC2.Acp.AntigravityTurnsTest do
  # What happens within one Antigravity turn, which the scripted agent leaves running
  # while the test sends the runtime what Antigravity would.
  use ExUnit.Case, async: false

  alias HalC2.{Orchestration, StreamState}

  @moduletag :tmp_dir
  @script Path.expand("../support/fake_acp_scripted.py", __DIR__)
  @model %{"instanceId" => "antigravity", "model" => "antigravity-default"}
  @tid "antigravity-turns-thread"

  setup %{tmp_dir: dir} do
    work = Path.join(dir, "work")
    home = Path.join(dir, "home")
    for path <- [work, home], do: File.mkdir_p!(path)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    # Where `python3` is a version manager's, it is found by the real home.
    {python, 0} = System.cmd("python3", ["-c", "import sys; print(sys.executable)"])
    user_home = System.get_env("HOME")
    System.put_env("HOME", home)
    HalC2.Test.Env.put_app(:home, dir)
    File.write!(Path.join(dir, "config.json"), "{}")
    Application.put_env(:hal_c2, :settings_check_ms, nil)

    fake = Path.join(dir, "fake")
    bin = Path.join([fake, "bin", "agy_acp_server.par"])
    File.mkdir_p!(Path.dirname(bin))

    File.write!(
      Path.join(fake, "config.json"),
      JSON.encode!(%{
        "googleAuth" => true,
        "turns" => [%{"match" => "work", "steps" => [%{"waitFile" => "release"}]}]
      })
    )

    File.write!(bin, """
    #!/bin/sh
    export FAKE_DIR='#{fake}' FAKE_BIN="$0"
    exec '#{String.trim(python)}' -u '#{@script}' "$@"
    """)

    File.chmod!(bin, 0o755)
    harness = Path.join(Path.dirname(bin), "localharness_external")
    File.write!(harness, "#!/bin/sh\n")
    File.chmod!(harness, 0o755)

    start_supervised!(HalC2.Settings)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(HalC2.Orchestration.TurnWatch)
    start_supervised!(HalC2.Mcp)
    start_supervised!({Registry, keys: :unique, name: HalC2.Codex.Registry})

    for registry <- [HalC2.Claude.Registry, HalC2.Acp.Registry, HalC2.Pi.Registry],
        do: start_supervised!({Registry, keys: :unique, name: registry}, id: registry)

    start_supervised!({DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one})
    start_supervised!(HalC2.Acp.UrlAuth)

    token = HalC2.Acp.Antigravity.token_path("antigravity")
    File.mkdir_p!(Path.dirname(token))
    File.write!(token, JSON.encode!(%{"account" => "user@example.com"}))
    HalC2.Acp.forget("antigravity")

    on_exit(fn ->
      System.put_env("HOME", user_home)
      Application.delete_env(:hal_c2, :settings_check_ms)
      HalC2.Acp.forget("antigravity")
    end)

    {settings, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(
        put_in(settings, [Access.key("providers", %{}), Access.key("antigravity", %{})], %{
          "enabled" => true,
          "binaryPath" => bin
        }),
        version
      )

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "Antigravity turns",
        "modelSelection" => @model,
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)
    %{work: work, home: home, fake: fake}
  end

  describe "a file HAL-C2 serves" do
    test "completes its read, whatever Antigravity says of it later", %{work: work} do
      File.write!(Path.join(work, "a.ts"), "one\n")
      start_turn()
      read("r1", Path.join(work, "a.ts"))
      assert status("r1") == "running"

      # Asked for by another spelling of the same file.
      ask("a.ts")
      assert status("r1") == "completed"

      report("r1", "failed")
      assert status("r1") == "completed"
    end

    test "completes one read of it at a time, first come first served", %{work: work} do
      File.write!(Path.join(work, "a.ts"), "one\n")
      start_turn()
      for id <- ~w(r1 r2), do: read(id, Path.join(work, "a.ts"))

      ask("a.ts")
      assert {status("r1"), status("r2")} == {"completed", "running"}

      report("r2", "failed")
      assert {status("r1"), status("r2")} == {"completed", "failed"}
    end

    test "completes the read Antigravity asked for again, not the one that failed", ctx do
      file = Path.join(ctx.work, "a.ts")
      start_turn()

      for {id, status} <- [{"r1", "completed"}, {"r2", "failed"}] do
        read(id, file)
        report(id, status)
      end

      read("r3", file)
      File.write!(file, "one\n")
      ask("a.ts")
      assert Enum.map(~w(r1 r2 r3), &status/1) == ~w(completed failed completed)

      # With no other waiting, the served read was the one reported failed.
      ask("a.ts")
      assert Enum.map(~w(r1 r2 r3), &status/1) == ~w(completed completed completed)
    end

    test "leaves a read HAL-C2 refused to what Antigravity reports", %{work: work} do
      start_turn()
      read("r1", Path.join(work, "missing.ts"))
      ask("missing.ts")
      assert status("r1") == "running"
      report("r1", "failed")
      assert status("r1") == "failed"
    end
  end

  # Asked again, it is allowed without the user, but only as Antigravity offers to: once.
  test "an edit allowed for the session ends when Antigravity cannot be told so", ctx do
    file = Path.join(ctx.work, "a.ts")
    start_turn()

    permission("e1", file, "allow_always")
    {_, %{requests: requests}} = runtime()
    [request] = Map.keys(requests)
    accepted = %{"decision" => "acceptForSession"}
    :ok = HalC2.Acp.ThreadRuntime.respond(@tid, request, accepted)
    assert status("e1") == "running"

    permission("e2", file, "allow_once")
    assert status("e2") == "running"

    permission("e3", file, "allow_always")
    assert status("e3") == "cancelled"
    assert {_, %{requests: none}} = runtime()
    assert none == %{}
  end

  describe "what Antigravity recorded of a turn" do
    @spent "request failed (code 429): Individual quota reached. Resets in 1h0m0s."

    test "fails it when the last thing recorded is an error", %{fake: fake} do
      record(fake, [[14, "work"], [17, @spent]])
      assert %{"status" => "failed"} = finished_turn("m1")
      assert %{"class" => "usage_limit", "resetAt" => at} = failure()
      assert is_binary(at)
    end

    test "leaves it when Antigravity went on after the error", %{fake: fake} do
      record(fake, [[14, "work"], [17, @spent], [15, "Done."]])
      assert %{"status" => "completed"} = finished_turn("m1")
    end

    # A conversation whose checkpoint Antigravity lost can never run again: every
    # later prompt dies in its checkpoint validation before any work. It is dropped,
    # and the next message starts a new one.
    test "a lost checkpoint drops the conversation instead of resuming it", %{fake: fake} do
      lost = "agent executor error: could not find doneCh for checkpoint"
      record(fake, [[14, "work"], [17, lost]])
      assert %{"status" => "failed"} = finished_turn("m1")
      assert %{"code" => "checkpoint_lost"} = failure()

      [thread] = entities("provider-thread")
      # The key stays, nulled: clients decode it as a required nullable field.
      assert %{"nativeThreadRef" => nil} = thread

      record(fake, [])
      assert %{"status" => "completed"} = finished_turn("m2")
      assert length(session_news(fake)) == 2

      [thread] = entities("provider-thread")
      assert is_binary(get_in(thread, ["nativeThreadRef", "nativeId"]))
    end

    test "fails only the turn that recorded it", %{fake: fake} do
      record(fake, [[14, "work"], [17, @spent]])
      assert %{"status" => "failed"} = finished_turn("m1")

      # Any other recorded failure keeps its conversation: only a lost checkpoint
      # drops it.
      [thread] = entities("provider-thread")
      assert is_binary(get_in(thread, ["nativeThreadRef", "nativeId"]))

      # Nothing recorded for the second: the session's last step is still the error.
      record(fake, [])
      assert %{"status" => "completed"} = finished_turn("m2")
      assert length(session_news(fake)) == 1
    end

    test "is not read through a link put in its place", %{fake: fake} do
      record(fake, [])
      assert %{"status" => "completed"} = finished_turn("m1")
      {_, %{session_id: session}} = runtime()

      db =
        Path.join([
          HalC2.Acp.Antigravity.profile("antigravity"),
          "antigravity-acp/conversations",
          session <> ".db"
        ])

      other = Path.join(fake, "other.db")
      File.rename!(db, other)
      File.ln_s!(other, db)
      record(fake, [[14, "work"], [17, @spent]])
      assert %{"status" => "completed"} = finished_turn("m2")
    end
  end

  describe "a turn that says nothing" do
    test "fails with its process stopped, and the next message starts another" do
      start_turn()
      {_, %{conn: conn}} = runtime()
      ref = Process.monitor(conn)
      silent()

      assert_receive {:DOWN, ^ref, :process, _, _}, HalC2.Test.Wait.ms()
      assert run("m1")["status"] == "failed"
      assert run("m1")["failure"] =~ "Antigravity stopped responding"
      assert {_, %{conn: nil, turn: nil, session_id: nil}} = runtime()

      start_turn("m2")
      assert run("m2")["status"] == "running"
    end

    test "goes on when it said something since" do
      start_turn()
      {_, %{turn: %{ids: %{run: run}}}} = runtime()
      quiet()

      update(%{
        "sessionUpdate" => "agent_message_chunk",
        "content" => %{"type" => "text", "text" => "Still here."}
      })

      check(run)
      assert run("m1")["status"] == "running"

      # What is no work of the turn does not count.
      quiet()
      update(%{"sessionUpdate" => "available_commands_update", "availableCommands" => []})
      check(run)
      assert run("m1")["status"] == "failed"
    end

    test "is told by the error it recorded, when there is one", %{fake: fake} do
      hold = %{"waitFile" => "release"}
      steps = [%{"recordSteps" => [[17, @spent]]}, %{"text" => "Recorded."}, hold]
      turns(fake, steps)
      start_turn()
      await(fn -> Enum.any?(entities("turn-item"), &(&1["type"] == "assistant_message")) end)
      silent()
      assert %{"class" => "usage_limit"} = failure()
      # When the error came is not known, so neither is the reset it counts from there.
      assert failure()["resetAt"] == nil
    end

    test "a silent turn whose checkpoint was lost drops the conversation", %{fake: fake} do
      lost = "agent executor error: could not find doneCh for checkpoint"
      hold = %{"waitFile" => "release"}
      steps = [%{"recordSteps" => [[17, lost]]}, %{"text" => "Recorded."}, hold]
      turns(fake, steps)
      start_turn()
      await(fn -> Enum.any?(entities("turn-item"), &(&1["type"] == "assistant_message")) end)
      silent()
      assert %{"code" => "checkpoint_lost"} = failure()

      [thread] = entities("provider-thread")
      assert %{"nativeThreadRef" => nil} = thread
    end

    test "is not timed out by the limit of an earlier turn", %{fake: fake} do
      turns(fake, [%{"text" => "Done."}])
      assert %{"status" => "completed"} = finished_turn("m1")
      earlier = run("m1")["id"]
      turns(fake, [%{"waitFile" => "release"}])
      start_turn("m2")
      quiet()
      check(earlier)
      assert run("m2")["status"] == "running"
    end
  end

  # Upstream #27153: a link to a folder that is not there kept Antigravity from starting.
  test "skill folders of the user are linked while they are there", %{home: home} do
    skills = Path.join([home, ".gemini", "config", "skills"])
    link = Path.join([HalC2.Acp.Antigravity.profile("antigravity"), "config", "skills"])

    start_turn()
    assert {:error, :enoent} = File.lstat(link)

    File.mkdir_p!(skills)
    restart("m2")
    assert File.read_link(link) == {:ok, skills}

    File.rm_rf!(skills)
    restart("m3")
    assert {:error, :enoent} = File.lstat(link)
  end

  # Upstream #26876: threads and settings hold ids of a model and its level in one.
  test "text is generated on the model and level a saved id names", %{work: work, fake: fake} do
    levels = for level <- ~w(low high), do: %{"value" => level, "name" => level}

    options = [
      %{
        "id" => "model",
        "category" => "model",
        "currentValue" => "gemini-pro",
        "options" => for(id <- ~w(gemini-pro gemini-flash), do: %{"value" => id, "name" => id})
      },
      %{
        "id" => "level",
        "category" => "thought_level",
        "currentValue" => "high",
        "options" => levels
      }
    ]

    answer = %{"text" => ~s({"title": "Fix the parser", "needsRefinement": false})}

    config = %{
      "googleAuth" => true,
      "configOptions" => options,
      "turns" => [%{"match" => "", "steps" => [answer]}]
    }

    File.write!(Path.join(fake, "config.json"), JSON.encode!(config))
    {settings, version} = HalC2.Settings.get()
    saved = %{"instanceId" => "antigravity", "model" => "gemini-flash-low"}

    {:ok, _} =
      HalC2.Settings.put(Map.put(settings, "textGenerationModelSelection", saved), version)

    assert {:ok, _} = HalC2.TextGeneration.thread_title(work, "Fix the parser")

    set =
      for line <- File.stream!(Path.join(fake, "log.jsonl")),
          %{"recv" => %{"method" => "session/set_config_option", "params" => params}} <-
            [JSON.decode!(line)],
          do: {params["configId"], params["value"]}

    assert set == [{"model", "gemini-flash"}, {"level", "low"}]
  end

  # Review of #4466: with an API key, too, it said to check the Google sign-in.
  test "a model refresh that timed out says what lets this instance in", %{fake: fake} do
    HalC2.Test.Env.put_app(:antigravity_model_refresh_timeout_ms, 1_500)
    configure(fake, %{"hangMethods" => ["session/new"]})

    for {method, check} <- [
          {"oauth-personal", "Google sign-in"},
          {"gemini-api-key", "the API key in provider settings"},
          {"agent-platform", "the API key or GCP project in provider settings"}
        ] do
      {settings, version} = HalC2.Settings.get()
      fields = %{"authMethod" => method, "apiKey" => "made-up"}
      settings = update_in(settings, ["providers", "antigravity"], &Map.merge(&1, fields))
      {:ok, _} = HalC2.Settings.put(settings, version)

      assert HalC2.Acp.Antigravity.refresh_models("antigravity") ==
               {:error, "Antigravity model refresh timed out. Try again or check #{check}."}
    end
  end

  # Upstream #26876: Antigravity names the levels of the model its session is on alone.
  describe "the thinking levels read with the models" do
    defp levels(own) do
      %{
        "id" => "thinking_level",
        "name" => "Thinking Level",
        "category" => "thought_level",
        "type" => "select",
        "currentValue" => own,
        "options" => for(level <- ~w(low high), do: %{"value" => level, "name" => level})
      }
    end

    defp account(fake, config) do
      models = for id <- ~w(pro flash plain), do: %{"value" => id, "name" => id}

      model = %{
        "id" => "model",
        "category" => "model",
        "currentValue" => "pro",
        "options" => models
      }

      configure(fake, Map.merge(%{"configOptions" => [model, levels("high")]}, config))
      assert :ok = HalC2.Acp.Antigravity.refresh_models("antigravity")

      for model <- HalC2.Acp.Antigravity.account("antigravity")["models"], into: %{} do
        own =
          for option <- model["capabilities"]["optionDescriptors"] || [],
              do: option["currentValue"]

        {model["slug"], own}
      end
    end

    test "belong to each model, and a model without any has none", %{fake: fake} do
      own = %{"pro" => [levels("high")], "flash" => [levels("low")], "plain" => []}

      assert account(fake, %{"modelOptions" => own}) == %{
               "pro" => ["high"],
               "flash" => ["low"],
               "plain" => []
             }
    end

    test "leave every model listed when Antigravity does not answer for them", %{fake: fake} do
      HalC2.Test.Env.put_app(:antigravity_level_ms, 100)
      gone = %{"pro" => [], "flash" => [], "plain" => []}
      assert account(fake, %{"hangMethods" => ["session/set_config_option"]}) == gone
      assert account(fake, %{"hangMethods" => [], "die" => ["session/set_config_option"]}) == gone
    end

    test "are not asked for where Antigravity has none apart from the model", %{fake: fake} do
      model = %{
        "id" => "model",
        "currentValue" => "pro-high",
        "options" => [%{"value" => "pro-high", "name" => "Pro"}]
      }

      assert account(fake, %{"configOptions" => [model]}) == %{"pro-high" => []}
      refute File.read!(Path.join(fake, "log.jsonl")) =~ "set_config_option"
    end
  end

  # A level the model does not offer never reaches Antigravity, and neither does a mode: the
  # thread's access decides that one.
  test "a turn sets a level its model offers, and nothing else picked", %{fake: fake} do
    mode = %{
      "id" => "mode",
      "category" => "mode",
      "type" => "select",
      "currentValue" => "default",
      "options" => [%{"value" => "default", "name" => "D"}, %{"value" => "yolo", "name" => "Y"}]
    }

    model = %{
      "id" => "model",
      "currentValue" => "pro",
      "options" => [%{"value" => "pro", "name" => "Pro"}]
    }

    configure(fake, %{"configOptions" => [model, levels("high"), mode]})
    record(fake, [])

    pick = fn options ->
      Map.merge(@model, %{
        "options" => for({id, value} <- options, do: %{"id" => id, "value" => value})
      })
    end

    assert finished_turn("m1", pick.(%{"thinking_level" => "low", "mode" => "yolo"}))["status"] ==
             "completed"

    assert finished_turn("m2", pick.(%{"thinking_level" => "huge"}))["status"] == "failed"

    asked =
      for line <- File.stream!(Path.join(fake, "log.jsonl")),
          %{"recv" => %{"method" => "session/set_config_option", "params" => params}} <- [
            JSON.decode!(line)
          ],
          params["configId"] == "thinking_level" or params["value"] in ["yolo", "huge"],
          do: {params["configId"], params["value"]}

    assert asked == [{"thinking_level", "low"}]
  end

  defp configure(fake, fields) do
    path = Path.join(fake, "config.json")
    config = path |> File.read!() |> JSON.decode!() |> Map.merge(fields)
    File.write!(path, JSON.encode!(config))
  end

  defp turns(fake, steps) do
    path = Path.join(fake, "config.json")
    config = path |> File.read!() |> JSON.decode!()
    turns = [%{"match" => "work", "steps" => steps}]
    File.write!(path, JSON.encode!(Map.put(config, "turns", turns)))
  end

  # The `session/new`s the agent was asked for, from the fake's log of what it got.
  defp session_news(fake) do
    for line <- File.stream!(Path.join(fake, "log.jsonl")),
        %{"recv" => %{"method" => "session/new"}} <- [JSON.decode!(line)],
        do: line
  end

  defp record(fake, steps),
    do: turns(fake, [%{"recordSteps" => steps}, %{"text" => "The reply."}])

  defp finished_turn(message, model \\ @model) do
    send_message(message, model)
    await(fn -> run(message)["status"] in ~w(completed failed interrupted) end)
    run(message)
  end

  defp run(message),
    do: Enum.find(entities("run"), &(&1["userMessageId"] == message))

  defp failure, do: Enum.find_value(entities("turn-item"), & &1["failure"])

  # The turn has said nothing for as long as it may, and its count ends.
  defp silent do
    quiet()
    {_, %{turn: %{ids: %{run: run}}}} = runtime()
    check(run)
  end

  defp quiet do
    {pid, _} = runtime()
    ago = System.monotonic_time(:millisecond) - HalC2.Acp.Antigravity.silence_timeout()
    :sys.replace_state(pid, &put_in(&1.turn[:heard_at], ago))
  end

  defp check(run) do
    {pid, _} = runtime()
    send(pid, {:antigravity_silence, run})
    :sys.get_state(pid, HalC2.Test.Wait.ms())
  end

  defp start_turn(message \\ "m1") do
    send_message(message)
    await(fn -> match?({_, %{prompt: true}}, runtime()) end)
  end

  defp send_message(message, model \\ @model) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => message,
        "text" => "work",
        "attachments" => [],
        "modelSelection" => model,
        "dispatchMode" => %{"type" => "start_immediately"}
      })
  end

  defp restart(message) do
    {pid, _} = runtime()
    :ok = GenServer.call(pid, :close)
    await(fn -> Enum.all?(entities("run"), &(&1["status"] not in ~w(starting running))) end)
    start_turn(message)
  end

  defp read(id, path) do
    update(%{
      "sessionUpdate" => "tool_call",
      "toolCallId" => id,
      "title" => "Read #{id}",
      "kind" => "read",
      "status" => "in_progress",
      "locations" => [%{"path" => path}]
    })
  end

  defp report(id, status),
    do: update(%{"sessionUpdate" => "tool_call_update", "toolCallId" => id, "status" => status})

  defp ask(path), do: agent({:request, "ask-#{path}", "fs/read_text_file", %{"path" => path}})

  defp permission(id, path, kind) do
    {_, state} = runtime()

    call = %{
      "toolCallId" => id,
      "title" => "Edit #{Path.basename(path)}",
      "kind" => "edit",
      "status" => "pending",
      "content" => [%{"type" => "diff", "path" => path, "oldText" => nil, "newText" => "one"}]
    }

    params = %{
      "sessionId" => state.session_id,
      "toolCall" => call,
      "options" => [%{"optionId" => "allow", "name" => "Allow", "kind" => kind}]
    }

    agent({:request, "ask-#{id}", "session/request_permission", params})
  end

  defp update(update) do
    {_, state} = runtime()

    agent(
      {:notification, "session/update", %{"sessionId" => state.session_id, "update" => update}}
    )
  end

  # Hands the runtime what its connection would, and waits until it has taken it.
  defp agent(message) do
    {pid, state} = runtime()
    send(pid, {:json_rpc, state.conn, message})
    :sys.get_state(pid, HalC2.Test.Wait.ms())
  end

  defp status(id) do
    {_, state} = runtime()
    item = state.items[id].id
    Enum.find_value(entities("turn-item"), &(&1["id"] == item && &1["status"]))
  end

  defp entities(kind),
    do: @tid |> HalC2.Streams.ensure() |> HalC2.Streams.Server.state() |> StreamState.list(kind)

  defp runtime do
    case Registry.lookup(HalC2.Acp.Registry, @tid) do
      [{pid, _}] -> {pid, :sys.get_state(pid, HalC2.Test.Wait.ms())}
      [] -> nil
    end
  end

  # Waits on the thread's own events for `fun` to hold.
  defp await(fun) do
    if fun.() do
      :ok
    else
      receive do
        {:hal_c2_stream, @tid, _} -> await(fun)
      after
        HalC2.Test.Wait.ms() -> flunk("timed out")
      end
    end
  end
end
