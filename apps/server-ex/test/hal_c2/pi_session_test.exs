defmodule HalC2.PiSessionTest do
  # What a thread keeps of its Pi's session: the statuses its extensions set (upstream
  # #23901) and the members of the runs its subagents work on in the background (#36599),
  # beyond the scenarios of `features/providers/pi.feature`.
  use ExUnit.Case, async: false
  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.{Orchestration, Pi, StreamState}
  alias HalC2.Orchestration.Recovery
  alias HalC2.Pi.{AsyncSubagents, ExtensionStatus}
  alias HalC2.Test.{CallTrace, Env}

  @moduletag :tmp_dir
  @fake_pi Path.expand("../support/fake_pi_rpc.py", __DIR__)
  @wait 10_000

  describe "read/1" do
    test "keeps one line of plain text" do
      assert {"k", "red bold next"} =
               read("\e[31mred\e[0m \e]8;;http://x\e\\bold\e]8;;\a\nnext ")
    end

    test "clears a key set to nothing" do
      for text <- [nil, "", " \n ", "\e[0m"], do: assert({"k", nil} = read(text))
      assert {"k", nil} = ExtensionStatus.read(%{"statusKey" => "k"})
    end

    test "ignores what is no status" do
      for key <- [nil, "", "  ", 4, String.duplicate("k", 257)],
          do: assert(:ignore = ExtensionStatus.read(%{"statusKey" => key, "statusText" => "x"}))

      assert :ignore = read(%{"a" => 1})
    end

    test "cuts a long text as clients count it, never inside a character" do
      {"k", text} = read("a" <> String.duplicate("😀", 5_000))
      assert text == "a" <> String.duplicate("😀", 2_047)
    end
  end

  test "put/2 replaces in place, and takes no more keys than a client does" do
    full = ExtensionStatus.put([], for(n <- 1..33, do: {"k#{n}", "t"}))
    assert length(full) == 32
    refute Enum.any?(full, &(&1["key"] == "k33"))

    assert [%{"key" => "k1", "text" => "new"}, %{"key" => "k3"} | _] =
             ExtensionStatus.put(full, [{"k1", "new"}, {"k2", nil}, {"gone", nil}])
  end

  describe "a background run's report" do
    test "names each member that has an agent and a known state" do
      children = [
        child("a", "queued"),
        child("b", "paused", %{"model" => "m"}),
        child("c", "partial"),
        child("d", "rejected"),
        child("e", "stopped"),
        child("f", "dreaming"),
        child("g", "running", %{"kind" => "phase"}),
        child("h", "running", %{"agent" => nil}),
        "none"
      ]

      assert %{"run-1" => %{ended: false, members: members}} =
               AsyncSubagents.snapshot(report("running", children))

      assert Enum.map(members, &{&1.id, &1.model, &1.status}) == [
               {"a", nil, "pending"},
               {"b", "m", "waiting"},
               {"c", nil, "completed"},
               {"d", nil, "failed"},
               {"e", nil, "interrupted"}
             ]

      for state <- ~w(complete failed stopped),
          do: assert(%{"run-1" => %{ended: true}} = AsyncSubagents.snapshot(report(state, nil)))
    end

    test "is no other widget, and nothing unreadable" do
      report = report("running", [])
      assert AsyncSubagents.snapshot(%{report | "widgetKey" => "w1"}) == nil
      assert AsyncSubagents.snapshot(%{report | "widgetLines" => nil}) == nil

      for line <- ["a line", 4, "PI_SUBAGENT_ASYNC_JSON:{", "PI_SUBAGENT_ASYNC_JSON:[1]"],
          do: assert(AsyncSubagents.snapshot(%{report | "widgetLines" => [line]}) == nil)
    end

    test "is awaited from a tool that launched one, and no other" do
      launch = %{"result" => %{"details" => %{"asyncId" => "run-1", "results" => []}}}
      assert AsyncSubagents.launched(launch) == "run-1"
      assert AsyncSubagents.launched(Map.put(launch, "isError", true)) == nil
      assert AsyncSubagents.launched(put_in(launch["result"]["details"]["results"], [%{}])) == nil
      assert AsyncSubagents.launched(%{"result" => "text"}) == nil
    end
  end

  describe "in a thread" do
    setup :thread_setup

    test "an extension that redraws its status writes few of them, and the last one", %{
      work: work
    } do
      thread_id = create_thread(work)
      {:ok, _} = dispatch(thread_id, "m1", "spin", %{"type" => "queue_after_active"})
      await(thread_id, &(shown(&1) == ["Frame 200"]))
      # Two hundred of them, and the log has each write that was made.
      assert writes(thread_id) in 1..5
    end

    test "a status is no activity of the thread", %{work: work} do
      thread_id = create_thread(work)
      {:ok, _} = dispatch(thread_id, "m1", "hello", %{"type" => "queue_after_active"})
      await(thread_id, &completed?/1)
      before = row(thread_id)
      emit(thread_id, "plan", "Planning")
      await(thread_id, &(shown(&1) == ["Planning"]))

      assert %{"extensionStatuses" => true} = after_status = row(thread_id)
      assert Map.delete(after_status, "extensionStatuses") == before
      emit(thread_id, "plan", nil)
      await(thread_id, &(shown(&1) == []))
      assert row(thread_id) == before
    end

    test "a status still waiting to be written goes with its Pi", %{work: work} do
      thread_id = create_thread(work)
      {:ok, _} = dispatch(thread_id, "m1", "hello", %{"type" => "queue_after_active"})
      await(thread_id, &completed?/1)
      emit(thread_id, "plan", "One")
      emit(thread_id, "plan", "Two")
      runtime = runtime(thread_id)
      assert %{statuses: [{"plan", "Two"}]} = :sys.get_state(runtime)
      Process.exit(:sys.get_state(runtime).conn, :kill)
      await(thread_id, &(shown(&1) == []))
      assert %{statuses: [], conn: nil} = :sys.get_state(runtime)
      send(runtime, :extension_statuses)
      assert %{status_due: false} = :sys.get_state(runtime)
      assert shown(state(thread_id)) == []
    end

    test "a Pi still stopping leaves the statuses of the next one", %{work: work} do
      thread_id = create_thread(work)
      {:ok, _} = dispatch(thread_id, "m1", "hello", %{"type" => "queue_after_active"})
      await(thread_id, &completed?/1)
      emit(thread_id, "plan", "Planning")
      await(thread_id, &(shown(&1) == ["Planning"]))

      stopped = release_slowly(thread_id)
      assert shown(state(thread_id)) == []
      {:ok, _} = dispatch(thread_id, "m2", "again", %{"type" => "queue_after_active"})

      await(
        thread_id,
        &(Enum.map(runs(&1), fn run -> run["status"] end) == ~w(completed completed))
      )

      emit(thread_id, "plan", "Next")
      await(thread_id, &(shown(&1) == ["Next"]))
      stopped.()
      assert shown(state(thread_id)) == ["Next"]
    end

    test "a Pi too busy to be let go keeps its statuses, and changes them", %{work: work} do
      thread_id = create_thread(work)
      {:ok, _} = dispatch(thread_id, "m1", "hello", %{"type" => "queue_after_active"})
      await(thread_id, &completed?/1)
      emit(thread_id, "plan", "Planning")
      await(thread_id, &(shown(&1) == ["Planning"]))

      # Pi says it works on something no turn shows, which only the runtime learns of.
      :sys.replace_state(runtime(thread_id), &%{&1 | compacting: true})
      assert :busy = Orchestration.release_session(thread_id)
      assert shown(state(thread_id)) == ["Planning"]
      emit(thread_id, "plan", "Compacted")
      await(thread_id, &(shown(&1) == ["Compacted"]))

      :sys.replace_state(runtime(thread_id), &%{&1 | compacting: false})
      assert :ok = Orchestration.release_session(thread_id)
      assert shown(state(thread_id)) == []
    end

    test "a dead Pi's statuses go with a release, whatever else is live", %{work: work} do
      thread_id = showing(work)
      kill(runtime(thread_id))
      assert shown(state(thread_id)) == ["Planning"]
      claude = claude_runtime(thread_id)
      assert :ok = Orchestration.release_session(thread_id)
      assert_receive {:DOWN, ^claude, _, _, :normal}, @wait
      assert shown(state(thread_id)) == []
    end

    test "a Pi that died after it refused a release leaves none to the next", %{work: work} do
      thread_id = showing(work)
      :sys.replace_state(runtime(thread_id), &%{&1 | compacting: true})
      assert :busy = Orchestration.release_session(thread_id)
      # The refused release marked it so, and is what the next one finds.
      assert [%{"status" => "stopped"}] = StreamState.list(state(thread_id), "provider-session")
      kill(runtime(thread_id))
      assert shown(state(thread_id)) == ["Planning"]
      assert :ok = Orchestration.release_session(thread_id)
      assert shown(state(thread_id)) == []
    end

    test "a dead Pi's statuses go as its thread is settled", %{work: work} do
      thread_id = showing(work)
      runtime = runtime(thread_id)
      kill(runtime)
      # The registry has handled its exit too, so the settle finds no runtime.
      for {_, partition, _, _} <- Supervisor.which_children(HalC2.Pi.Registry),
          do: :sys.get_state(partition)

      assert Registry.lookup(HalC2.Pi.Registry, thread_id) == []

      {:ok, _} = Orchestration.dispatch(%{"type" => "thread.settle", "threadId" => thread_id})
      assert shown(state(thread_id)) == []
    end

    test "an MC that crashed leaves none for the next one", %{work: work} do
      thread_id = create_thread(work)
      {:ok, _} = dispatch(thread_id, "m1", "hello", %{"type" => "queue_after_active"})
      await(thread_id, &completed?/1)
      emit(thread_id, "plan", "Planning")
      await(thread_id, &(shown(&1) == ["Planning"]))
      runtime = runtime(thread_id)
      ref = Process.monitor(runtime)
      Process.exit(runtime, :kill)
      assert_receive {:DOWN, ^ref, _, _, _}, @wait
      assert shown(state(thread_id)) == ["Planning"]
      assert %{"extensionStatuses" => true} = row(thread_id)
      Recovery.run()
      assert shown(state(thread_id)) == []
    end

    test "a state from before statuses still takes them", %{work: work} do
      thread_id = create_thread(work)
      {:ok, _} = dispatch(thread_id, "m1", "hello", %{"type" => "queue_after_active"})
      await(thread_id, &completed?/1)
      runtime = runtime(thread_id)
      :sys.suspend(runtime)

      :sys.replace_state(runtime, fn state ->
        state |> Map.drop([:statuses, :status_due]) |> Map.put(:v, 14)
      end)

      :ok = :sys.change_code(runtime, HalC2.Pi.ThreadRuntime, nil, [])
      :sys.resume(runtime)
      emit(thread_id, "plan", "Planning")
      await(thread_id, &(shown(&1) == ["Planning"]))
    end
  end

  # Pi's edit tool gives what it did as a patch (its `EditToolDetails`); its write gives none.
  test "an edit keeps Pi's own patch, and a write only what the tool said",
       %{tmp_dir: dir} = context do
    %{work: work} = thread_setup(context)
    patch = "--- src/a.ts\n+++ src/a.ts\n@@ -4,1 +4,1 @@\n-old\n+new\n"
    said = "Successfully replaced 1 block(s) in src/a.ts."

    configure(dir, %{
      "version" => "0.84.4",
      "turns" => [
        %{
          "match" => "edit",
          "steps" => [
            %{
              "tool" => "edit",
              "args" => %{"path" => "src/a.ts", "edits" => []},
              "output" => said,
              "details" => %{"diff" => "-4 old\n+4 new", "patch" => patch}
            },
            %{
              "tool" => "write",
              "args" => %{"path" => "src/b.ts", "content" => "x"},
              "output" => "Wrote src/b.ts"
            },
            %{"text" => "Done."}
          ]
        }
      ]
    })

    thread_id = create_thread(work)
    {:ok, _} = dispatch(thread_id, "m1", "edit", %{"type" => "queue_after_active"})
    state = await(thread_id, &completed?/1)

    assert [edit, write] =
             state
             |> StreamState.list("turn-item")
             |> Enum.filter(&(&1["type"] == "file_change"))
             |> Enum.sort_by(& &1["fileName"])

    assert %{"status" => "completed", "output" => ^said, "diffStr" => diff} = edit
    assert diff =~ "diff --git a/src/a.ts b/src/a.ts\n"
    assert diff =~ "@@ -4,1 +4,1 @@\n-old\n+new"
    assert %{"status" => "completed", "output" => "Wrote src/b.ts"} = write
    refute Map.has_key?(write, "diffStr")
  end

  # The copy is made by a Pi of its own, in the folder the thread moved to.
  test "a moved thread's session is copied with no more trust than its project has",
       %{tmp_dir: dir} = context do
    %{work: work} = thread_setup(context)
    Env.put_system("FAKE_SESSIONS", "1")
    Env.put_system("PI_CODING_AGENT_DIR", Path.join(dir, "pi-agent"))
    project = %{"id" => "project-1", "workspaceRoot" => work, "trusted" => false}

    {:ok, _} =
      HalC2.Streams.commit("project-1", :project, [{"project", "project-1", %{"s" => project}}])

    {:ok, _} = HalC2.Settings.update(&put_in(&1, ["providers", "pi", "launchArgs"], "--approve"))

    thread_id = create_thread(work)
    {:ok, _} = dispatch(thread_id, "m1", "hello", %{"type" => "queue_after_active"})
    await(thread_id, &completed?/1)
    moved = Path.join(dir, "moved")
    File.mkdir_p!(moved)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.metadata.update",
        "commandId" => "cmd-move",
        "threadId" => thread_id,
        "branch" => "moved",
        "worktreePath" => moved
      })

    {:ok, _} = dispatch(thread_id, "m2", "again", %{"type" => "queue_after_active"})

    await(
      thread_id,
      &(Enum.map(runs(&1), fn run -> run["status"] end) == ~w(completed completed))
    )

    starts = for %{"start" => %{"argv" => argv}} <- log(dir), do: argv
    assert [copy] = Enum.filter(starts, &("--fork" in &1))

    for flag <- ~w(--no-approve --no-mcp --no-context-files --no-extensions),
        do: assert(flag in copy)

    refute "--approve" in copy
    # As the thread's own Pi is started. The MC asks Pi its version and its models whenever
    # it likes, so those starts may come last.
    own = Enum.filter(starts, &("--mode" in &1 and "--no-session" not in &1))
    assert "--no-approve" in List.last(own)
  end

  describe "members of a background run" do
    setup :launched

    test "outlive their turn, and each changes as the run reports it", %{thread_id: thread_id} do
      before = state(thread_id)
      assert members(before) == [{"scout-a", "running"}, {"scout-b", "pending"}]
      assert [%{"id" => run}] = StreamState.list(before, "run")
      assert Enum.all?(items(before), &(&1["runId"] == run and &1["completedAt"] == nil))
      # They hold the thread at work, so nothing lets go of the Pi that runs them.
      assert %{"runningBackgroundTasks" => tasks} = row(thread_id)
      assert Enum.map(tasks, & &1["description"]) == ["scout-a", "scout-b"]

      say(thread_id, report("running", [child("a", "complete"), child("b", "running")]))

      state =
        await(thread_id, &(members(&1) == [{"scout-a", "completed"}, {"scout-b", "running"}]))

      assert [%{"completedAt" => at}, %{"completedAt" => nil}] = items(state)
      assert at
      # The same report again writes nothing.
      say(thread_id, report("running", [child("a", "complete"), child("b", "running")]))
      :sys.get_state(runtime(thread_id))
      assert items(state(thread_id)) == items(state)
    end

    test "still open as the run ends end with it", %{thread_id: thread_id} do
      say(thread_id, report("failed", [child("a", "failed"), child("b", "queued")]))
      await(thread_id, &(members(&1) == [{"scout-a", "failed"}, {"scout-b", "interrupted"}]))
      assert %{async_runs: runs} = :sys.get_state(runtime(thread_id))
      assert runs == %{}
    end

    test "end with the Pi that ran them", %{thread_id: thread_id} do
      Process.exit(:sys.get_state(runtime(thread_id)).conn, :kill)

      state =
        await(
          thread_id,
          &(members(&1) == [{"scout-a", "interrupted"}, {"scout-b", "interrupted"}])
        )

      assert Enum.all?(items(state), &Recovery.cut_off?/1)
      assert Enum.map(StreamState.list(state, "run"), & &1["status"]) == ["completed"]
    end

    test "end as the thread's session is released", %{thread_id: thread_id} do
      assert :ok = Orchestration.release_session(thread_id)
      ended = [{"scout-a", "interrupted"}, {"scout-b", "interrupted"}]
      assert members(state(thread_id)) == ended
    end
  end

  # A finished turn once read "Pi process exited unexpectedly." whenever Pi, compacting
  # right after it say, took over two seconds to say what it used.
  describe "a Pi slow to say what a turn used" do
    setup %{tmp_dir: dir} = context do
      %{work: work} = thread_setup(context)
      path = Path.join(dir, "config.json")
      config = path |> File.read!() |> JSON.decode!()
      config = Map.put(config, "commandDelays", %{"get_session_stats" => 2.5})
      File.write!(path, JSON.encode!(config))
      %{work: work}
    end

    test "leaves the turn completed", %{work: work} do
      thread_id = create_thread(work)
      {:ok, _} = dispatch(thread_id, "m1", "hello", %{"type" => "queue_after_active"})
      state = await(thread_id, &ended?/1)
      assert [%{"status" => "completed"}] = runs(state)
    end
  end

  describe "the models Pi writes text with" do
    setup :thread_setup

    @one %{"provider" => "fake", "id" => "one", "name" => "One"}
    @ext %{"provider" => "ext", "id" => "only", "name" => "Only"}

    test "leave out those only an extension provides", %{work: work, tmp_dir: dir} do
      configure(dir, %{"models" => [@one], "extensionModels" => [@ext]})
      assert {:ok, %{writes_text: true, models: [one, ext]}} = Pi.discover("pi", work)
      refute Map.has_key?(one, "supportsTextGeneration")
      assert %{"slug" => "ext/only", "supportsTextGeneration" => false} = ext
    end

    test "are none for a Pi that has or runs with none of its own", %{work: work, tmp_dir: dir} do
      for config <- [%{"models" => []}, %{"models" => [@one], "needsExtensions" => true}] do
        configure(dir, Map.put(config, "extensionModels", [@ext]))
        assert {:ok, %{writes_text: false, models: [_ | _] = models}} = Pi.discover("pi", work)
        assert Enum.all?(models, &(&1["supportsTextGeneration"] == false))
      end
    end

    test "are not known of a Pi that is slow to say, which holds up nothing", %{
      work: work,
      tmp_dir: dir
    } do
      previous = Application.get_env(:hal_c2, :pi_text_models_ms)
      Application.put_env(:hal_c2, :pi_text_models_ms, 0)
      on_exit(fn -> Application.put_env(:hal_c2, :pi_text_models_ms, previous) end)
      configure(dir, %{"models" => [@one], "extensionModels" => [@ext]})
      assert {:ok, %{writes_text: true, models: [_, _] = models}} = Pi.discover("pi", work)
      refute Enum.any?(models, &Map.has_key?(&1, "supportsTextGeneration"))
    end

    # Setting it would change the user's own setting, in a Pi from before 0.84.3.
    test "write without a chosen level when the Pi does not say its version", %{
      work: work,
      tmp_dir: dir
    } do
      turn = %{"match" => "User message:", "steps" => [%{"text" => ~s({"title":"Login fix"})}]}
      deep = Map.put(@one, "reasoning", true)
      config = %{"version" => "0.84.4", "models" => [deep], "turns" => [turn]}
      configure(dir, config)
      options = [%{"id" => "thinking", "value" => "high"}]
      selection = %{"instanceId" => "pi", "model" => "fake/one", "options" => options}
      {:ok, _} = HalC2.Settings.update(&Map.put(&1, "textGenerationModelSelection", selection))
      HalC2.Acp.reload("pi")

      levels = fn ->
        for %{"recv" => %{"type" => "set_thinking_level"} = set} <- log(dir), do: set["level"]
      end

      assert {:ok, %{"title" => "Login fix"}} =
               HalC2.TextGeneration.thread_title(work, "Fix login")

      assert levels.() == ["high"]

      # Another Pi was put in its place since, which does not say what it is.
      configure(dir, Map.put(config, "version", "unknown"))
      pi = Path.join([dir, "bin", "pi"])
      File.cp!(pi, pi <> "-next")
      File.rename!(pi <> "-next", pi)

      assert {:ok, %{"title" => "Login fix"}} =
               HalC2.TextGeneration.thread_title(work, "Fix login")

      assert levels.() == ["high"]
    end

    # A listing starts Pi's first read in the background, as a client that connects does.
    test "are known once a reload returns, a first read being under way or not", %{tmp_dir: dir} do
      configure(dir, %{"models" => [@one], "extensionModels" => [@ext]})
      HalC2.Acp.forget("pi")
      assert %{"message" => "Checking Pi CLI availability..."} = HalC2.Acp.entry("pi")
      HalC2.Acp.reload("pi")
      assert HalC2.Acp.pi_writes?("pi", "fake/one")
      refute HalC2.Acp.pi_writes?("pi", "ext/only")
    end

    test "are not read by the first read of a Pi switched off since, once refreshed" do
      HalC2.Acp.forget("pi")
      assert %{"message" => "Checking Pi CLI availability..."} = HalC2.Acp.entry("pi")
      {:ok, _} = HalC2.Settings.update(&put_in(&1, ["providers", "pi", "enabled"], false))
      HalC2.Acp.refresh("pi")
      # No read may publish now: one does only under the generation it was started in.
      assert :persistent_term.get({HalC2.Acp, "pi", :generation}, nil) == nil
    end

    test "give way to Pi's own, and to the reason once it has none", %{work: work, tmp_dir: dir} do
      for command <- [:text_claude_command, :text_codex_command] do
        previous = Application.get_env(:hal_c2, command)
        Application.put_env(:hal_c2, command, "hal-c2-test-no-cli")
        on_exit(fn -> Application.put_env(:hal_c2, command, previous) end)
      end

      {:ok, _} =
        HalC2.Settings.update(
          &Map.put(&1, "textGenerationModelSelection", %{
            "instanceId" => "pi",
            "model" => "ext/only"
          })
        )

      configure(dir, %{"models" => [@one], "extensionModels" => [@ext]})
      HalC2.Acp.reload("pi")

      assert %{"instanceId" => "pi", "model" => "default"} =
               HalC2.TextGeneration.model_selection(work, :text)

      configure(dir, %{"needsExtensions" => true})
      HalC2.Acp.reload("pi")
      assert {:error, message} = HalC2.TextGeneration.thread_title(work, "Fix the login form")
      assert message =~ "Pi has no model it can use without its extensions"
    end
  end

  # What the fake Pi noted: its starts, and the commands it got.
  defp log(dir), do: dir |> Path.join("log.jsonl") |> File.read!() |> HalC2.Test.Jsonl.decode()

  defp configure(dir, config),
    do: File.write!(Path.join(dir, "config.json"), JSON.encode!(config))

  defp thread_setup(%{tmp_dir: dir}) do
    work = Path.join(dir, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    Application.put_env(:hal_c2, :home, dir)

    pi = Path.join([dir, "bin", "pi"])
    File.mkdir_p!(Path.dirname(pi))
    File.write!(pi, "#!/bin/sh\nFAKE_DIR=#{sh(dir)} exec python3 -u #{sh(@fake_pi)} \"$@\"\n")
    File.chmod!(pi, 0o755)

    File.write!(
      Path.join(dir, "config.json"),
      JSON.encode!(%{
        "version" => "0.84.4",
        "turns" => [
          %{"match" => "exit", "steps" => [%{"exit" => 3}]},
          %{
            "match" => "launch",
            "steps" => [
              %{"uiEmit" => report("running", [child("a", "running"), child("b", "queued")])},
              %{"event" => Map.put(launch(), "type", "tool_execution_start")},
              %{"event" => Map.put(launch(), "type", "tool_execution_end")},
              %{"text" => "Launched."}
            ]
          },
          %{
            "match" => "spin",
            "steps" =>
              for n <- 1..200 do
                %{"uiEmit" => status("spin", "Frame #{n}")}
              end ++ [%{"text" => "Spun."}]
          }
        ]
      })
    )

    Application.put_env(:hal_c2, :settings_check_ms, nil)
    start_supervised!(HalC2.Settings)
    {settings, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(
        Map.put(settings, "providers", %{"pi" => %{"enabled" => true, "binaryPath" => pi}}),
        version
      )

    HalC2.Acp.forget("pi")

    on_exit(fn ->
      Application.delete_env(:hal_c2, :settings_check_ms)
      HalC2.Acp.forget("pi")
      Recovery.leaving(false)
    end)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(HalC2.Orchestration.TurnWatch)
    start_supervised!({Registry, keys: :unique, name: HalC2.Codex.Registry})

    for registry <- [HalC2.Claude.Registry, HalC2.Acp.Registry, HalC2.Pi.Registry],
        do: start_supervised!({Registry, keys: :unique, name: registry}, id: registry)

    start_supervised!({DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one})

    %{work: work}
  end

  defp launched(context) do
    %{work: work} = thread_setup(context)
    thread_id = create_thread(work)
    {:ok, _} = dispatch(thread_id, "m1", "launch", %{"type" => "queue_after_active"})
    await(thread_id, &completed?/1)
    %{thread_id: thread_id}
  end

  # As `pi-subagents` 0.88.1 reports a workflow (upstream's adapter test).
  defp report(state, children) do
    run = %{"id" => "run-1", "kind" => "workflow", "state" => state, "children" => children}
    json = JSON.encode!(%{"version" => 1, "runs" => [run]})

    %{
      "method" => "setWidget",
      "widgetKey" => "subagent-async",
      "widgetLines" => ["PI_SUBAGENT_ASYNC_JSON:" <> json]
    }
  end

  defp child(id, state, fields \\ %{}),
    do:
      Map.merge(
        %{"id" => id, "kind" => "step", "state" => state, "agent" => "scout-#{id}"},
        fields
      )

  defp launch do
    %{
      "toolCallId" => "call-1",
      "toolName" => "subagent",
      "args" => %{},
      "result" => %{
        "content" => [%{"type" => "text", "text" => "Started run-1"}],
        "details" => %{"mode" => "workflow", "asyncId" => "run-1", "results" => []}
      }
    }
  end

  defp items(state) do
    state
    |> StreamState.list("turn-item")
    |> Enum.filter(&(&1["type"] == "subagent"))
    |> Enum.sort_by(& &1["title"])
  end

  defp members(state), do: for(item <- items(state), do: {item["title"], item["status"]})

  defp read(text), do: ExtensionStatus.read(%{"statusKey" => "k", "statusText" => text})

  defp status(key, text),
    do: %{"method" => "setStatus", "statusKey" => key, "statusText" => text}

  # As the thread's Pi says it.
  defp emit(thread_id, key, text), do: say(thread_id, status(key, text))

  defp say(thread_id, request) do
    runtime = runtime(thread_id)
    %{conn: conn} = :sys.get_state(runtime)
    send(runtime, {:json_rpc, conn, {:notification, "extension_ui_request", request}})
  end

  defp runtime(thread_id) do
    [{runtime, _}] = Registry.lookup(HalC2.Pi.Registry, thread_id)
    runtime
  end

  defp completed?(state), do: Enum.map(runs(state), & &1["status"]) == ["completed"]
  defp ended?(state), do: match?([%{"status" => s}] when s in ~w(completed failed), runs(state))
  defp runs(state), do: StreamState.list(state, "run")

  defp shown(state) do
    for session <- StreamState.list(state, "provider-session"),
        %{"text" => text} <- session["extensionStatuses"] || [],
        do: text
  end

  defp state(thread_id), do: HalC2.Streams.state(thread_id)

  # How many of the stream's patches set the statuses.
  defp writes(thread_id) do
    HalC2.Store.reduce_stream(HalC2.Store.path(), thread_id, 0, 0, fn event, count ->
      if inspect(event.patch, limit: :infinity) =~ "extensionStatuses", do: count + 1, else: count
    end)
  end

  # Lets the thread's idle Pi go, as `Orchestration.release_session/2` does, but with its
  # connection held up: once this returns it no longer serves the thread, and is still
  # stopping until the function it returns is called.
  defp release_slowly(thread_id) do
    runtime = runtime(thread_id)
    %{conn: conn} = :sys.get_state(runtime)
    ref = Process.monitor(runtime)
    :erlang.suspend_process(conn)
    # It stops once it has left the registry, and answers once it has stopped.
    :ok = CallTrace.calls({HalC2.Pi.ThreadRuntime, :terminate, 2}, [:_], runtime)
    let_go = Task.async(fn -> GenServer.call(runtime, :release, @wait) end)
    assert_receive {:trace, ^runtime, :call, {_, :terminate, _}}, @wait
    assert Registry.lookup(HalC2.Pi.Registry, thread_id) == []

    fn ->
      assert Process.alive?(runtime)
      :erlang.resume_process(conn)
      assert :ok = Task.await(let_go, @wait)
      assert_receive {:DOWN, ^ref, _, _, _}, @wait
    end
  end

  # A thread whose idle Pi shows a status.
  defp showing(work) do
    thread_id = create_thread(work)
    {:ok, _} = dispatch(thread_id, "m1", "hello", %{"type" => "queue_after_active"})
    await(thread_id, &completed?/1)
    emit(thread_id, "plan", "Planning")
    await(thread_id, &(shown(&1) == ["Planning"]))
    thread_id
  end

  defp kill(runtime) do
    ref = Process.monitor(runtime)
    Process.exit(runtime, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}, @wait
  end

  # Stands in for a live, idle Claude runtime of the thread, which goes when it is let go.
  # Returns its monitor.
  defp claude_runtime(thread_id) do
    test = self()

    {pid, ref} =
      spawn_monitor(fn ->
        {:ok, _} = Registry.register(HalC2.Claude.Registry, thread_id, nil)
        send(test, {:registered, self()})
        assert_receive {:"$gen_call", from, :release}, @wait
        GenServer.reply(from, :ok)
      end)

    assert_receive {:registered, ^pid}, @wait
    ref
  end

  # The stream puts its row after a debounce, which the flush skips.
  defp row(thread_id) do
    :ok = HalC2.Streams.flush_shell(thread_id)
    {_kind, row} = HalC2.Shell.row(node(), thread_id)
    row
  end

  defp create_thread(work) do
    thread_id = "thread-#{System.unique_integer([:positive])}"
    :ok = HalC2.Streams.subscribe(thread_id, self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => thread_id,
        "projectId" => "project-1",
        "title" => "Statuses",
        "modelSelection" => %{"instanceId" => "pi", "model" => "default"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    thread_id
  end

  defp dispatch(thread_id, message_id, text, mode, attachments \\ []) do
    command = %{
      "type" => "message.dispatch",
      "commandId" => "cmd-#{message_id}",
      "threadId" => thread_id,
      "messageId" => message_id,
      "text" => text,
      "attachments" => attachments
    }

    command =
      if mode,
        do: Map.put(command, "dispatchMode", mode),
        else: Map.put(command, "deliveryIntent", "steer")

    Orchestration.dispatch(command)
  end

  # The thread's state once `done?` holds, read again on each of its stream's events.
  defp await(thread_id, done?) do
    state = HalC2.Streams.ensure(thread_id) |> HalC2.Streams.Server.state()

    if done?.(state) do
      state
    else
      receive do
        {:hal_c2_stream, ^thread_id, _} -> await(thread_id, done?)
      after
        @wait -> flunk("the thread never got there: #{inspect(StreamState.list(state, "run"))}")
      end
    end
  end
end
