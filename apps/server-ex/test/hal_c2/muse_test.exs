defmodule HalC2.MuseTest do
  # One test sets META_API_KEY for the whole VM.
  use ExUnit.Case, async: false

  alias HalC2.Muse
  alias HalC2.Muse.ThreadRuntime
  alias HalC2.Orchestration.{NativeSubagent, TurnWriter}
  alias HalC2.StreamState

  test "command ids are UUIDv7s that sort by time" do
    ids = for _ <- 1..3, do: Muse.command_id()

    for id <- ids,
        do:
          assert(id =~ ~r/^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/)

    assert length(Enum.uniq(ids)) == 3
    assert binary_part(hd(ids), 0, 8) <= binary_part(List.last(ids), 0, 8)
  end

  test "the catalog keeps Meta's models once each and refuses another provider's" do
    assert {:ok,
            [%{"slug" => "m1", "name" => "Model One", "isDefault" => true}, %{"name" => "m2"}]} =
             Muse.models(%{
               "providerId" => "meta",
               "models" => [
                 %{
                   "modelId" => "m1",
                   "providerId" => "meta",
                   "displayLabel" => "Model One",
                   "isDefault" => true
                 },
                 %{"modelId" => "m1", "providerId" => "meta"},
                 %{"modelId" => "m2", "providerId" => "meta", "displayLabel" => " "},
                 %{"modelId" => "x", "providerId" => "other"}
               ]
             })

    # Muse labels its own models with their ids, or not at all; a label it chose stands.
    names = fn models -> with {:ok, models} <- models, do: Enum.map(models, & &1["name"]) end

    assert ["Muse Wonder Full 1.0", "Muse Spark", "muse one", "fake-one"] =
             names.(
               Muse.models(%{
                 "providerId" => "meta",
                 "models" =>
                   for {id, label} <- [
                         {"muse-wonder-full-1.0", "muse-wonder-full-1.0"},
                         {"muse-spark", nil},
                         {"muse-one", "muse one"},
                         {"fake-one", "fake-one"}
                       ] do
                     %{"modelId" => id, "providerId" => "meta", "displayLabel" => label}
                   end
               })
             )

    # A malformed label or tier list does not cost the catalog.
    assert {:ok, [%{"slug" => "m3", "name" => "m3", "capabilities" => %{}}]} =
             Muse.models(%{
               "providerId" => "meta",
               "models" => [
                 %{
                   "modelId" => "m3",
                   "providerId" => "meta",
                   "displayLabel" => 3,
                   "variants" => ["low"],
                   "reasoningEffortVariants" => "low"
                 }
               ]
             })

    assert {:error, _} = Muse.models(%{"providerId" => "other", "models" => []})
    assert {:error, _} = Muse.models(%{})
  end

  test "a model's efforts and descriptions become its reasoning picker" do
    assert %{"optionDescriptors" => [%{"currentValue" => "medium", "options" => options}]} =
             Muse.capabilities(%{
               "variants" => ["low", "medium", "bogus"],
               "defaultReasoningEffort" => "medium",
               "reasoningEffortVariants" => [%{"tier" => "low", "description" => "Fast"}]
             })

    assert [
             %{"id" => "low", "label" => "Low", "description" => "Fast"},
             %{"id" => "medium", "isDefault" => true}
           ] = options

    assert %{"optionDescriptors" => []} = Muse.capabilities(%{"variants" => []})
  end

  test "an effort the model does not offer is left to Muse" do
    capabilities = Muse.capabilities(%{"variants" => ["low", "high"]})
    assert Muse.effort("high", capabilities) == "high"
    assert Muse.effort("max", capabilities) == nil
    assert Muse.effort(nil, capabilities) == nil
    assert Muse.effort("high", Muse.capabilities(%{"variants" => []})) == nil
  end

  test "full access allows all; everything else prompts" do
    assert Muse.approval_mode("full-access") == "allowAll"
    assert Muse.approval_mode("approval-required") == "promptUnmatched"
    assert Muse.permission_profile("full-access") == ":unrestricted"

    # Never Muse's own reviewer.
    for mode <- ~w(approval-required auto-accept-edits),
        do: assert(Muse.permission_profile(mode) == ":ask-me")
  end

  test "the host never inherits META_API_KEY and never updates itself" do
    previous = System.get_env("META_API_KEY")
    System.put_env("META_API_KEY", "secret")

    try do
      {:ok, argv, env} = Muse.launch("muse", runtime_mode: "full-access")

      assert [
               "env",
               "-u",
               "META_API_KEY",
               _bin,
               "serve",
               "--trust-workspace",
               "--disable-sandbox"
             ] = argv

      assert {"MUSE_NO_AUTO_UPDATE", "1"} in env
      refute Enum.any?(env, fn {key, _} -> String.upcase(key) == "META_API_KEY" end)
    after
      if previous,
        do: System.put_env("META_API_KEY", previous),
        else: System.delete_env("META_API_KEY")
    end
  end

  # The installer leaves `muse.cmd` on Windows' PATH: it is found without its extension,
  # started by its path, and the Meta key is blanked since Windows has no `env -u`.
  test "on Windows the installer's muse.cmd is found and the key is blanked" do
    dir = Path.join(System.tmp_dir!(), "muse-win-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    cmd = Path.join(dir, "muse.cmd")
    File.write!(cmd, "#!/bin/sh\n")
    File.chmod!(cmd, 0o755)

    path = System.get_env("PATH")
    key = System.get_env("META_API_KEY")
    System.put_env("PATH", dir)
    System.put_env("META_API_KEY", "secret")
    Application.put_env(:hal_c2, :os_type, {:win32, :nt})

    on_exit(fn ->
      Application.delete_env(:hal_c2, :os_type)
      System.put_env("PATH", path)
      if key, do: System.put_env("META_API_KEY", key), else: System.delete_env("META_API_KEY")
      File.rm_rf!(dir)
    end)

    assert HalC2.Acp.find_executable("muse") == cmd
    {:ok, argv, env} = Muse.launch("muse", runtime_mode: "approval-required")
    assert [^cmd, "serve" | _] = argv
    assert {"META_API_KEY", ""} in env
    assert {"MUSE_NO_AUTO_UPDATE", "1"} in env

    Application.delete_env(:hal_c2, :os_type)
    assert HalC2.Acp.find_executable("muse") == nil
  end

  test "an untrusted project's host does not trust the workspace" do
    {:ok, argv, _env} = Muse.launch("muse", runtime_mode: "approval-required", trusted: false)
    assert "serve" in argv
    refute "--trust-workspace" in argv

    {:ok, argv, _env} = Muse.launch("muse", runtime_mode: "approval-required", trusted: true)
    assert "--trust-workspace" in argv
  end

  # A host a v4 runtime started was started trusted, so it serves on until the
  # project's trust says otherwise.
  test "a v4 runtime's host keeps serving a trusted project after a hot update" do
    assert {:ok, %{v: 8, host: {"muse", "full-access", "/w", true}}} =
             ThreadRuntime.code_change(
               4,
               %{v: 4, host: {"muse", "full-access", "/w"}, turn: nil},
               nil
             )
  end

  test "a v1 runtime state keeps working after a hot update" do
    assert {:ok, %{v: 8, last_ids: nil, usage_ids: nil, started: true, subs: %{}} = state} =
             ThreadRuntime.code_change(1, %{v: 1, last_turn: "provider-turn:x", turn: nil}, nil)

    refute Map.has_key?(state, :last_turn)
  end

  test "a v7 runtime's last run is still the one its late usage goes to after a hot update" do
    ids = %{run: "run-1", provider_turn: "provider-turn:x"}

    assert {:ok, %{v: 8, last_ids: ^ids, usage_ids: ^ids}} =
             ThreadRuntime.code_change(7, %{v: 7, last_ids: ids, turn: nil}, nil)
  end

  # The migrated `:tool` routing itself: a later revision of that subagent is shown
  # as the tool call the v3 runtime started, and no subagent is created for it.
  @tag :tmp_dir
  test "a subagent migrated to a tool call finishes as one, not also as a subagent",
       %{tmp_dir: dir} do
    start_streams(dir)
    started = subagent_item(%{"status" => "inProgress", "revision" => 1})

    {:ok, state} =
      ThreadRuntime.code_change(3, shown_as_tool(%{v: 3, muse: %{"sa" => started}}), nil)

    {:noreply, _state} = item_completed(state, %{"revision" => 2})
    stream = HalC2.Streams.Server.state(HalC2.Streams.ensure("thread-1"))
    assert StreamState.list(stream, "subagent") == []

    assert [%{"type" => "dynamic_tool", "status" => "completed"}] =
             StreamState.list(stream, "turn-item")
  end

  # v7 keeps a subagent past its turn: one a v6 runtime had running goes on as the same.
  @tag :tmp_dir
  test "a subagent a v6 runtime had running answers after its turn", %{tmp_dir: dir} do
    start_streams(dir)
    started = subagent_item(%{"status" => "inProgress", "revision" => 1})
    request = {:approval, %{"approvalId" => "a1"}}

    {:ok, state} =
      ThreadRuntime.code_change(6, Map.put(v6(started), :requests, %{"r1" => request}), nil)

    assert %{v: 8, answered: [], requests: %{"r1" => {:approval, %{ids: %{run: "run-1"}}}}} =
             state

    {:noreply, state} = ended(%{state | requests: %{}}, "turn-1")
    {:noreply, _state} = item_completed(state, %{"revision" => 2})

    stream = HalC2.Streams.Server.state(HalC2.Streams.ensure("thread-1"))

    assert [%{"status" => "completed", "result" => "Done."}] =
             StreamState.list(stream, "subagent")
  end

  @tag :tmp_dir
  test "a subagent a v6 runtime had seen end stays ended", %{tmp_dir: dir} do
    start_streams(dir)
    old = v6(subagent_item(%{"revision" => 2}))
    NativeSubagent.finish(old.subs["sa"].sub, "completed", "Done.")
    {:ok, state} = ThreadRuntime.code_change(6, old, nil)
    assert state.subs == %{}

    late = %{"revision" => 3, "status" => "inProgress", "result" => nil}
    {:noreply, _state} = item_event(state, "item/updated", late)
    stream = HalC2.Streams.Server.state(HalC2.Streams.ensure("thread-1"))

    assert [%{"status" => "completed", "result" => "Done."}] =
             StreamState.list(stream, "subagent")
  end

  @tag :tmp_dir
  test "a subagent a v6 runtime had running keeps the task it was given", %{tmp_dir: dir} do
    start_streams(dir)
    unnamed = %{"status" => "inProgress", "objective" => nil}
    {:ok, state} = ThreadRuntime.code_change(6, v6(subagent_item(unnamed)), nil)
    said = Map.merge(unnamed, %{"revision" => 2, "fallbackText" => "Reading"})
    {:noreply, _state} = item_event(state, "item/updated", said)
    stream = HalC2.Streams.state("thread-1")
    assert [%{"prompt" => "Review the diff"}] = StreamState.list(stream, "subagent")
  end

  # The two together: a subagent migrated to `:tool` by the hot update, whose
  # completing revision is misshapen, finishes as that tool call (its role for
  # a title), not as a crashed turn.
  @tag :tmp_dir
  test "a migrated subagent completed with misshapen fields finishes as a tool call",
       %{tmp_dir: dir} do
    start_streams(dir)
    started = subagent_item(%{"status" => "inProgress", "revision" => 1})

    {:ok, state} =
      ThreadRuntime.code_change(3, shown_as_tool(%{v: 3, muse: %{"sa" => started}}), nil)

    {:noreply, _state} =
      item_completed(state, %{
        "revision" => 2,
        "objective" => 123,
        "result" => "just text"
      })

    stream = HalC2.Streams.Server.state(HalC2.Streams.ensure("thread-1"))
    assert StreamState.list(stream, "subagent") == []

    assert [%{"type" => "dynamic_tool", "status" => "completed", "title" => "reviewer"}] =
             StreamState.list(stream, "turn-item")
  end

  # No objective to name the task with: what Muse says it is doing is the
  # child's prompt instead of a blank message, its role still the title
  # (upstream's `objective ?? fallbackText ?? ""`).
  @tag :tmp_dir
  test "a subagent whose objective is blank is tasked with what Muse says it is doing",
       %{tmp_dir: dir} do
    start_streams(dir)

    {:noreply, _state} =
      item_completed(runtime_state(), %{
        "objective" => "   ",
        "fallbackText" => "Reading the diff"
      })

    stream = HalC2.Streams.Server.state(HalC2.Streams.ensure("thread-1"))

    assert [%{"status" => "completed", "title" => "reviewer", "prompt" => "Reading the diff"}] =
             StreamState.list(stream, "subagent")
  end

  # The started item names no objective and says nothing yet: the first
  # progress Muse reports fills the child's prompt it was started without.
  @tag :tmp_dir
  test "a subagent started with a blank objective is tasked by its first progress",
       %{tmp_dir: dir} do
    start_streams(dir)
    state = runtime_state()

    {:noreply, state} =
      item_event(state, "item/started", %{"status" => "inProgress", "objective" => "   "})

    {:noreply, state} =
      item_event(state, "item/updated", %{
        "status" => "inProgress",
        "revision" => 2,
        "objective" => "   ",
        "fallbackText" => "Reading the diff"
      })

    {:noreply, _state} =
      item_event(state, "item/completed", %{
        "revision" => 3,
        "objective" => "   ",
        "fallbackText" => "Reading the diff"
      })

    stream = HalC2.Streams.Server.state(HalC2.Streams.ensure("thread-1"))

    assert [%{"status" => "completed", "prompt" => "Reading the diff"} = subagent] =
             StreamState.list(stream, "subagent")

    child = HalC2.Streams.Server.state(HalC2.Streams.ensure(subagent["childThreadId"]))

    assert [%{"role" => "user", "text" => "Reading the diff"}] =
             child
             |> StreamState.list("message")
             |> Enum.filter(&(&1["role"] == "user"))
  end

  # A field in a shape Muse has not sent before degrades the one subagent (its role
  # for a title, no answer to read), not the turn carrying it.
  @tag :tmp_dir
  test "a subagent whose objective and result are not text and a map still ends",
       %{tmp_dir: dir} do
    start_streams(dir)

    {:noreply, _state} =
      item_completed(runtime_state(), %{"objective" => 123, "result" => "just text"})

    stream = HalC2.Streams.Server.state(HalC2.Streams.ensure("thread-1"))

    assert [%{"status" => "completed", "title" => "reviewer", "prompt" => ""} = subagent] =
             StreamState.list(stream, "subagent")

    assert subagent["result"] in [nil, ""]
  end

  # #1233: Muse answers `turn/start` for a turn it only queued; `turn/started` says it
  # took the prompt, and the history the run handed over with it.
  @tag :tmp_dir
  test "Muse starting the run's turn confirms its handoff", %{tmp_dir: dir} do
    start_streams(dir)
    provider_thread = "provider-thread:muse:thread-1"

    {:ok, _} =
      HalC2.Streams.commit("thread-1", :thread, [
        {"provider-thread", provider_thread,
         %{"s" => %{"id" => provider_thread, "unconfirmedRunId" => "run-1"}}}
      ])

    mark = fn ->
      stream = HalC2.Streams.Server.state(HalC2.Streams.ensure("thread-1"))
      StreamState.get(stream, "provider-thread")[provider_thread]["unconfirmedRunId"]
    end

    started = fn state, turn ->
      params = %{"sessionId" => "session-1", "turnId" => turn}

      ThreadRuntime.handle_info(
        {:json_rpc, self(), {:notification, "turn/started", params}},
        state
      )
    end

    # A turn Muse started by itself, as a workflow ends, is not the run's.
    {:noreply, state} = started.(runtime_state(), "turn-of-its-own")
    assert mark.() == "run-1"

    {:noreply, _state} = started.(state, "turn-1")
    assert mark.() == nil
  end

  # hal-c2#3340: Muse queues a steer until its turn takes it in, echoing the steer's
  # command id on the `userMessage` it records; a stop before that drops it. The
  # stopped turn quotes each steer Muse never took in, and only those.
  @tag :tmp_dir
  test "a stop quotes the steers Muse never took in", %{tmp_dir: dir} do
    start_streams(dir)
    state = runtime_state(%{interrupted: true})
    steers = [{"cmd-read", "read this one"}, {"cmd-queued", "use the staging database"}]
    state = %{state | turn: Map.put(state.turn, :unread_steers, steers)}

    took_in = %{
      "itemId" => "user-steer-1",
      "kind" => "userMessage",
      "status" => "completed",
      "turnId" => "turn-1",
      "revision" => 1,
      "commandId" => "cmd-read",
      "steered" => true
    }

    {:noreply, state} = notify(state, "item/completed", %{"item" => took_in})

    {:noreply, _} =
      notify(state, "turn/completed", %{"turnId" => "turn-1", "terminal" => "cancelled"})

    stream = HalC2.Streams.Server.state(HalC2.Streams.ensure("thread-1"))
    notices = Enum.filter(StreamState.list(stream, "turn-item"), &(&1["type"] == "system_notice"))

    assert [%{"title" => "Muse Code never read your steer", "message" => message}] = notices
    assert message =~ ~s("use the staging database")
    refute message =~ "read this one"
  end

  describe "a retry" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir}, do: start_streams(dir) && :ok

    # Muse counts the first request as an attempt too.
    test "of a request to the model counts the retries, and says what failed" do
      failed = %{"attempt" => 2, "maxAttempts" => 10, "retryDelayMs" => 1500.4}
      by_status = Map.merge(failed, %{"httpStatus" => 529, "errorKind" => "overloaded"})
      state = retried(runtime_state(), "turn/modelRetryScheduled", by_status)

      assert {%{"attempt" => 2, "maxAttempts" => 9, "retryDelayMs" => 1500},
              %{"message" => "Model request failed (HTTP 529).", "code" => "overloaded"}} =
               shown_retry()

      by_kind = Map.merge(failed, %{"attempt" => 3, "errorKind" => "network"})
      state = retried(state, "turn/modelRetryScheduled", by_kind)

      assert {%{"attempt" => 3}, %{"message" => "Model request failed (network)."}} =
               shown_retry()

      retried(state, "turn/modelRetryScheduled", %{"attempt" => 4})

      assert {%{"attempt" => 4, "maxAttempts" => 4}, %{"message" => "Model request failed."}} =
               shown_retry()
    end

    test "of the turn says why" do
      params = %{"attempt" => 1, "maxAttempts" => 3, "reason" => "The stream broke off."}
      retried(runtime_state(), "turn/retryScheduled", params)

      assert {%{"attempt" => 1, "maxAttempts" => 2}, %{"message" => "The stream broke off."}} =
               shown_retry()
    end

    test "an older Muse names the attempt to come of" do
      retried(runtime_state(), "turn/retryScheduled", %{"nextAttempt" => 3, "maxAttempts" => 4})
      assert {%{"attempt" => 2, "maxAttempts" => 3}, _} = shown_retry()
    end

    # Its window would otherwise stop the healthy turn when it closes.
    test "is over once Muse starts a subagent or a workflow" do
      for {kind, id} <- [{"subagent", "sa"}, {"workflow", "wf"}], reduce: runtime_state() do
        state ->
          state = retried(state, "turn/modelRetryScheduled", %{"attempt" => 1})
          assert %{turn: %{retry_window: %{}}} = state
          item = %{"itemId" => id, "kind" => kind, "status" => "inProgress"}
          {:noreply, state} = item_event(state, "item/started", item)
          refute Map.has_key?(state.turn, :retry_window)
          assert %{"title" => "Provider recovered", "status" => "completed"} = List.last(errors())
          state
      end
    end

    test "of a turn that is not the run's is not the run's" do
      params = %{"turnId" => "turn-0", "attempt" => 1, "maxAttempts" => 3}
      {:noreply, _} = notify(runtime_state(), "turn/modelRetryScheduled", params)
      assert errors() == []
    end

    defp retried(state, method, params) do
      {:noreply, state} = notify(state, method, Map.put(params, "turnId", "turn-1"))
      state
    end

    defp shown_retry do
      assert [%{"title" => "Provider retry", "status" => "running"} = item] = errors()
      {item["retry"], item["failure"]}
    end

    defp errors do
      "thread-1"
      |> HalC2.Streams.ensure()
      |> HalC2.Streams.Server.state()
      |> StreamState.list("turn-item")
      |> Enum.filter(&(&1["type"] == "error"))
    end
  end

  # hal-c2#1684: a turn Muse starts by itself becomes a run of its own only when no run
  # shows it (`muse_own_turns_test.exs` drives the whole of it).
  describe "a turn Muse starts by itself" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      start_streams(dir)
      start_supervised!(HalC2.Orchestration.Wake)
      HalC2.Test.Env.put_app(:wake_hook, {__MODULE__, :take_wake, [self()]})
      :ok
    end

    test "to compact in is over with the compaction" do
      state = runtime_state(%{compact: true})
      {:noreply, state} = notify(state, "turn/started", %{"turnId" => "compacting"})

      item = %{
        "itemId" => "c",
        "kind" => "compaction",
        "turnId" => "compacting",
        "revision" => 1,
        "status" => "completed",
        "outcome" => "compacted"
      }

      {:noreply, state} = notify(state, "item/completed", %{"item" => item})
      assert %{turn: nil, wakes: []} = state

      {:noreply, state} = ended(state, "compacting")
      assert %{turn: nil, wakes: []} = state
      assert wakes() == 0
    end

    test "while a run ran goes on in a run of its own once that run ends" do
      {:noreply, state} = notify(runtime_state(), "turn/started", %{"turnId" => "own"})
      {:noreply, state} = ended(state, "turn-1")
      assert %{turn: nil, wakes: [%{id: "own", open: true, by: %{run: "run-1"}}]} = state

      # Muse saying so again asks for no second run.
      {:noreply, state} = notify(state, "turn/started", %{"turnId" => "own"})
      assert [_] = state.wakes
      {:noreply, state} = ended(state, "own")
      assert [%{open: false}] = state.wakes
      assert wakes() == 1
    end

    test "that ended while a run ran asks for none" do
      {:noreply, state} = notify(runtime_state(), "turn/started", %{"turnId" => "own"})
      {:noreply, state} = ended(state, "own")
      {:noreply, state} = ended(state, "turn-1")
      {:noreply, state} = notify(state, "turn/started", %{"turnId" => "own"})
      assert %{turn: nil, wakes: []} = state
      assert wakes() == 0
    end

    test "is told from one a v5 runtime had seen end" do
      v5 =
        runtime_state(%{v: 5, turn: nil, joined: MapSet.new(["joined"])})
        |> Map.drop([:wakes, :ended])

      assert {:ok, %{v: 8} = state} = ThreadRuntime.code_change(5, v5, nil)

      state =
        for id <- ["turn-1", "joined"], reduce: state do
          state ->
            {:noreply, state} = notify(state, "turn/started", %{"turnId" => id})
            {:noreply, state} = ended(state, id)
            state
        end

      assert wakes() == 0
      {:noreply, state} = notify(state, "turn/started", %{"turnId" => "own"})
      assert [%{id: "own"}] = state.wakes
      assert wakes() == 1
    end
  end

  @doc false
  # Stands in for the engine taking a wake.
  def take_wake(test, command) do
    send(test, {:wake, command})
    {:ok, :sent}
  end

  # How many wakes were sent.
  defp wakes(count \\ 0) do
    :ok = HalC2.Orchestration.Wake.drain()

    receive do
      {:wake, _} -> wakes(count + 1)
    after
      0 -> count
    end
  end

  defp ended(state, turn),
    do: notify(state, "turn/completed", %{"turnId" => turn, "terminal" => "completed"})

  defp notify(state, method, params) do
    params = Map.put(params, "sessionId", "session-1")
    ThreadRuntime.handle_info({:json_rpc, self(), {:notification, method, params}}, state)
  end

  defp start_streams(dir) do
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
  end

  # A runtime mid-turn on thread-1, as `init/1` and a started turn leave it but for
  # the connection and the Muse host behind it.
  defp runtime_state(fields \\ %{}) do
    {:ok, state} = ThreadRuntime.init("thread-1")

    ids = %{
      driver: "muse",
      instance: "muse",
      thread: "thread-1",
      run: "run-1",
      attempt: nil,
      root_node: "node:root",
      provider_thread: "provider-thread:muse:thread-1",
      provider_turn: "provider-turn:muse:run-1",
      message: "m1"
    }

    Map.merge(
      %{state | conn: self(), session: "session-1", native: "turn-1", turn: %{ids: ids}},
      fields
    )
  end

  defp subagent_item(fields) do
    Map.merge(
      %{
        "itemId" => "sa",
        "kind" => "subagent",
        "status" => "completed",
        "turnId" => "turn-1",
        "revision" => 1,
        "objective" => "Review the diff",
        "role" => "reviewer",
        "result" => %{"text" => "Done."}
      },
      fields
    )
  end

  # A runtime that shows the subagent "sa" as a tool call, as one before v4 did.
  defp shown_as_tool(fields),
    do: fields |> runtime_state() |> TurnWriter.ensure_item("run-1:sa", :tool, %{"title" => "sa"})

  # A v6 runtime at a turn with the subagent "sa" running.
  defp v6(item) do
    state = runtime_state()
    task = %{"title" => "Review the diff", "prompt" => "Review the diff"}
    sub = NativeSubagent.start(state.turn.ids, "run-1:sa", task)
    entry = %{sub: sub, progress: nil, prompt: "Review the diff", done: false}

    state
    |> Map.drop([:children, :answered])
    |> Map.merge(%{v: 6, muse: %{"sa" => item}, subs: %{"sa" => entry}})
  end

  defp item_completed(state, fields), do: item_event(state, "item/completed", fields)

  defp item_event(state, method, fields) do
    params = %{"sessionId" => "session-1", "item" => subagent_item(fields)}

    ThreadRuntime.handle_info({:json_rpc, self(), {:notification, method, params}}, state)
  end

  describe "approvals" do
    @choices [
      %{
        "choiceId" => "always",
        "decision" => "approvedPolicyAmendment",
        "scope" => "localPersistent"
      },
      %{
        "choiceId" => "session-rule",
        "decision" => "approvedPolicyAmendment",
        "scope" => "session"
      },
      %{"choiceId" => "session", "decision" => "approvedForSession", "scope" => "session"},
      %{"choiceId" => "once", "decision" => "approved", "scope" => "once"},
      %{"choiceId" => "reject", "decision" => "abort", "scope" => "once"}
    ]

    test "each decision takes the narrowest choice that grants it" do
      choices = ThreadRuntime.choices(%{"availableChoices" => @choices})

      assert %{
               "accept" => %{"choiceId" => "once"},
               "acceptForSession" => %{"choiceId" => "session"},
               "acceptAlways" => %{"choiceId" => "always"},
               "cancel" => %{"choiceId" => "reject"},
               # Shell approvals have no "denied"; declining aborts.
               "decline" => %{"choiceId" => "reject"}
             } = choices
    end

    test "a real denial wins over abort" do
      choices =
        ThreadRuntime.choices(%{
          "availableChoices" => [
            %{"choiceId" => "deny", "decision" => "denied", "scope" => "once"},
            %{"choiceId" => "reject", "decision" => "abort", "scope" => "once"}
          ]
        })

      assert %{"decline" => %{"choiceId" => "deny"}, "cancel" => %{"choiceId" => "reject"}} =
               choices
    end

    test "subjects map to request kinds" do
      assert ThreadRuntime.request_kind(%{"kind" => "shell"}) == "command"

      assert ThreadRuntime.request_kind(%{"kind" => "fileAccess", "access" => "read"}) ==
               "file-read"

      assert ThreadRuntime.request_kind(%{"kind" => "fileAccess", "access" => "write"}) ==
               "file-change"

      assert ThreadRuntime.request_kind(%{"kind" => "network"}) == "permission"
    end
  end

  describe "answers" do
    @single %{
      "id" => "q",
      "options" => [%{"label" => "red"}, %{"label" => "green"}],
      "selection" => %{"mode" => "single"}
    }
    @multiple %{
      "id" => "m",
      "options" => [%{"label" => "a"}, %{"label" => "b"}, %{"label" => "c"}],
      "selection" => %{"mode" => "multiple", "maxSelections" => 2}
    }

    test "labels are selections and anything else is free text" do
      assert {:ok, [%{"questionId" => "q", "selectedLabel" => "red"}]} =
               ThreadRuntime.answers([@single], %{"q" => "red"})

      assert {:ok, [%{"questionId" => "q", "freeText" => "purple"}]} =
               ThreadRuntime.answers([@single], %{"q" => "purple"})

      assert {:ok, [%{"selectedLabel" => "green", "note" => "dark"}]} =
               ThreadRuntime.answers([@single], %{"q" => ["green", "dark"]})

      assert {:ok, [%{"selectedLabels" => ["a", "b"]}]} =
               ThreadRuntime.answers([@multiple], %{"m" => ["a", "b"]})
    end

    test "missing, oversized and miscounted answers are refused" do
      assert {:error, _} = ThreadRuntime.answers([@single], %{})
      assert {:error, _} = ThreadRuntime.answers([@single], %{"q" => ["red", "green"]})
      assert {:error, _} = ThreadRuntime.answers([@multiple], %{"m" => ["a", "b", "c"]})
      assert {:error, _} = ThreadRuntime.answers([@single], %{"q" => String.duplicate("x", 501)})
      # Muse counts UTF-16 code units: each of these emoji is two.
      assert {:error, _} = ThreadRuntime.answers([@single], %{"q" => String.duplicate("😀", 251)})
      assert {:ok, _} = ThreadRuntime.answers([@single], %{"q" => String.duplicate("😀", 250)})
    end
  end

  describe "items" do
    test "terminal states never read as success unless Muse says so" do
      assert ThreadRuntime.status(%{"status" => "inProgress"}) == "running"
      assert ThreadRuntime.status(%{"status" => "completed"}) == "completed"
      assert ThreadRuntime.status(%{"status" => "cancelled"}) == "cancelled"
      assert ThreadRuntime.status(%{"status" => "canceled"}) == "cancelled"
      assert ThreadRuntime.status(%{"status" => "failed"}) == "failed"
      assert ThreadRuntime.status(%{"status" => "declined"}) == "failed"

      assert ThreadRuntime.status(%{
               "status" => "completed",
               "kind" => "compaction",
               "outcome" => "skipped"
             }) ==
               "failed"
    end

    test "shell, edit, web and other tools become their turn items" do
      assert {:command, %{"input" => "npm test", "output" => "ok", "exitCode" => 0}} =
               ThreadRuntime.tool(
                 %{
                   "kind" => "toolCall",
                   "tool" => "shell",
                   "args" => ~s({"command":"npm test"}),
                   "visibleOutput" => "ok",
                   "exitCode" => 0
                 },
                 "completed"
               )

      assert {:file, %{"fileName" => "src/a.ts", "oldStr" => "a", "newStr" => "b"} = file} =
               ThreadRuntime.tool(
                 %{
                   "kind" => "toolCall",
                   "tool" => "edit_file",
                   "args" => ~s({"file_path":"src/a.ts","old_string":"a","new_string":"b"})
                 },
                 "completed"
               )

      assert %{"additions" => 1, "deletions" => 1, "diffStr" => "diff --git " <> _ = diff} = file
      assert diff =~ "-a\n+b\n"

      assert {:web,
              %{"patterns" => ["elixir"], "results" => [%{"url" => "https://x", "title" => "X"}]}} =
               ThreadRuntime.tool(
                 %{
                   "kind" => "toolCall",
                   "tool" => "web_search",
                   "args" => ~s({"query":"elixir"}),
                   "visibleOutput" =>
                     ~s({"results":[{"url":"https://x","title":"X","snippet":" "}]})
                 },
                 "completed"
               )

      # A hit that says nothing is none, and what the others say is trimmed.
      hits = [%{"url" => " https://x ", "title" => "X"}, %{"url" => "", "title" => 3}, "y"]

      assert {:web, %{"results" => [%{"url" => "https://x", "title" => "X"} = hit]}} =
               ThreadRuntime.tool(
                 %{
                   "kind" => "toolCall",
                   "tool" => "web_search",
                   "args" => "{}",
                   "visibleOutput" => JSON.encode!(%{"results" => hits})
                 },
                 "completed"
               )

      assert map_size(hit) == 2

      # A page fetch links its page, once it says what the page holds.
      fetch = %{
        "kind" => "toolCall",
        "tool" => "web_fetch",
        "args" => ~s({"url":" https://example.com/docs "})
      }

      assert {:web, %{"results" => [%{"url" => "https://example.com/docs", "snippet" => "Hi"}]}} =
               ThreadRuntime.tool(Map.put(fetch, "visibleOutput", "Hi"), "completed")

      assert {:web, running} = ThreadRuntime.tool(fetch, "running")
      refute running["results"]

      # Arguments still streaming are not JSON yet.
      assert {:tool, %{"toolName" => "grep", "input" => ~s({"pat)}} =
               ThreadRuntime.tool(
                 %{"kind" => "toolCall", "tool" => "grep", "args" => ~s({"pat)},
                 "running"
               )

      # A subagent a v3 runtime showed as a tool call still renders as one.
      assert {:tool, %{"title" => "Muse agent: boom", "output" => "boom"}} =
               ThreadRuntime.tool(%{"kind" => "subagent", "failureReason" => "boom"}, "failed")
    end

    # Every field `tool/2` reads may arrive in a shape Muse has not sent before;
    # each degrades to its fallback instead of raising on the turn.
    test "misshapen fields degrade the item, not the turn" do
      assert {:tool,
              %{
                "title" => "Muse agent: Muse reported failed.",
                "output" => "Muse reported failed.\nok"
              }} =
               ThreadRuntime.tool(
                 %{
                   "kind" => "subagent",
                   "objective" => 123,
                   "role" => %{},
                   "summary" => ["ok", 5],
                   "failureReason" => %{},
                   "result" => "just text",
                   "fallbackText" => 7
                 },
                 "failed"
               )

      assert {:tool, %{"title" => "Workflow", "output" => ""}} =
               ThreadRuntime.tool(
                 %{"kind" => "workflow", "entryId" => 42, "fallbackText" => %{}},
                 "completed"
               )

      assert {:tool, %{"output" => ""}} =
               ThreadRuntime.tool(%{"kind" => 7, "tool" => %{}}, "running")
    end
  end
end
