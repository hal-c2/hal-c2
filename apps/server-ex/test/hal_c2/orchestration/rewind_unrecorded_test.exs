defmodule HalC2.Orchestration.RewindUnrecordedTest do
  # #3738: a rewind restores the files, has the provider drop the later turns, then records
  # it on the thread. When the store refused that record, or the MC stopped before it, the
  # whole rewind ran again: the provider was asked twice, and the snapshot of the user's
  # uncommitted work was left in git with nothing saying so.
  use ExUnit.Case, async: false

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Orchestration.Effects
  alias HalC2.Test.Machines

  @moduletag :tmp_dir
  @moduletag capture_log: true
  @fake_codex Path.expand("../../support/fake_codex.py", __DIR__)
  @undo "refs/hal-c2/orchestration-v2/rewind-undo"

  setup %{tmp_dir: dir} do
    work = Path.join(dir, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    log = Path.join(dir, "codex.log")

    Application.put_env(:hal_c2, :home, dir)
    codex(log, [])
    Application.put_env(:hal_c2, :effect_retry_ms, 1)

    on_exit(fn ->
      for key <- [:codex_command, :effect_retry_ms, :effects_hook, :effects_timer, :store_hook],
          do: Application.delete_env(:hal_c2, key)
    end)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(Effects)
    start_supervised!({Registry, keys: :unique, name: HalC2.Codex.Registry})

    start_supervised!({Registry, keys: :unique, name: HalC2.Claude.Registry},
      id: :claude_registry
    )

    start_supervised!({Registry, keys: :unique, name: HalC2.Acp.Registry}, id: :acp_registry)
    start_supervised!({DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one})
    %{work: work, log: log}
  end

  describe "a store that refuses the rewind's record" do
    test "for a while: the rewind is recorded once it takes it, and nothing runs twice",
         %{work: work, log: log} do
      id = two_turns(work)
      Machines.refuse_changes(id)
      hook(:accept_on_try, [3])

      assert {:ok, _} = rewind(id)

      assert statuses(id) == ["completed", "rolled_back"]
      assert reverts(log) == 1
      assert undo_refs(work) == []
      refute File.exists?(Path.join(work, "b.txt"))
    end

    test "for good: says what state things are in and keeps the user's files in git",
         %{work: work, log: log} do
      id = two_turns(work)
      File.write!(Path.join(work, "notes.txt"), "the user's notes\n")
      Machines.refuse_changes(id)

      assert {:error, message} = rewind(id)

      assert message =~ "Your files and the agent's conversation were rewound"
      assert message =~ "could not be recorded: the disk is full"
      assert message =~ "still shows the later turns"
      assert message =~ "with your next message here, or when HAL-C2 restarts"
      assert [ref] = undo_refs(work)
      assert message =~ "`git restore --source=#{ref} -- .` in #{work}"
      {_, 0} = System.cmd("git", ["restore", "--source=#{ref}", "--", "."], cd: work)
      assert File.read!(Path.join(work, "notes.txt")) == "the user's notes\n"

      # Nothing goes on trying.
      assert Effects.drain(id, 1_000) == :ok
      assert statuses(id) == ["completed", "completed"]
      assert reverts(log) == 1
    end

    test "for good: the next message finishes it, and keeps what was done since",
         %{work: work, log: log} do
      id = two_turns(work)
      Machines.refuse_changes(id)
      assert {:error, _} = rewind(id)
      File.write!(Path.join(work, "a.txt"), "a newer edit\n")
      Machines.refuse_changes(nil)

      send_message(id, "msg-3", "write c.txt")

      state = await_statuses(id, ["completed", "rolled_back", "completed"])
      assert reverts(log) == 1
      assert undo_refs(work) == []
      assert File.read!(Path.join(work, "a.txt")) == "a newer edit\n"
      assert File.exists?(Path.join(work, "c.txt"))

      # The new turn went on in the conversation the rewind left.
      assert [%{"lastRunOrdinal" => 3, "nativeThreadRef" => %{"nativeId" => native}}] =
               StreamState.list(state, "provider-thread")

      assert native == "native-thread-1-before-native-turn-2"
      assert Effects.effects(id) == []
    end

    test "for good: the next rewind finishes it first", %{work: work} do
      id = two_turns(work)
      Machines.refuse_changes(id)
      assert {:error, _} = rewind(id)
      Machines.refuse_changes(nil)

      assert {:ok, _} = rewind(id)

      assert statuses(id) == ["completed", "rolled_back"]
      assert undo_refs(work) == []
      assert Effects.effects(id) == []
    end

    test "for good: a fork finishes it first, and starts without the dropped turns",
         %{work: work} do
      id = two_turns(work)
      Machines.refuse_changes(id)
      assert {:error, _} = rewind(id)

      # Not while it cannot be: the fork would show turns the agent no longer knows.
      assert_raise HalC2.Streams.Unrecorded, fn -> fork(id, "early-fork") end
      assert StreamState.get(current("early-fork"), "thread") == %{}

      Machines.refuse_changes(nil)
      assert {:ok, _} = fork(id, "fork")

      assert statuses(id) == ["completed", "rolled_back"]
      assert Effects.effects(id) == []
      assert undo_refs(work) == []
      assert statuses("fork") == ["completed"]
      assert asked(current("fork")) == ["write a.txt"]
    end

    test "for good: a fork merged back finishes it first, and hands over no dropped turn",
         %{work: work} do
      parent = two_turns(work)
      [first | _] = runs(current(parent))
      assert {:ok, _} = fork(parent, "fork", %{"type" => "run", "runId" => first["id"]})
      :ok = HalC2.Streams.subscribe("fork", self(), nil)
      send_message("fork", "msg-3", "write c.txt")
      await_statuses("fork", ["completed", "completed"])
      send_message("fork", "msg-4", "write d.txt")
      [_, kept, _] = runs(await_statuses("fork", ~w(completed completed completed)))
      :ok = Effects.drain("fork")
      Machines.refuse_changes("fork")
      checkpoint = HalC2.Checkpoint.checkpoint_id(HalC2.Checkpoint.scope_id("fork"), 2)

      assert {:error, message} =
               rewind("fork", %{"checkpointId" => checkpoint, "restoreFiles" => false})

      assert message =~ "could not be recorded"
      Machines.refuse_changes(nil)

      assert {:ok, _} =
               Orchestration.dispatch(%{
                 "type" => "thread.merge_back",
                 "commandId" => "cmd-merge-back",
                 "sourceThreadId" => "fork",
                 "targetThreadId" => parent,
                 "sourcePoint" => %{"type" => "latest_stable"}
               })

      assert statuses("fork") == ["completed", "completed", "rolled_back"]

      assert [%{"sourcePoint" => %{"runId" => merged}}] =
               current(parent)
               |> StreamState.list("context-transfer")
               |> Enum.filter(&(&1["type"] == "merge_back"))

      assert merged == kept["id"]
    end

    test "for good: a restart finishes it, and keeps what was done since",
         %{work: work, log: log} do
      id = two_turns(work)
      Machines.refuse_changes(id)
      assert {:error, _} = rewind(id)
      File.write!(Path.join(work, "a.txt"), "a newer edit\n")
      Machines.refuse_changes(nil)

      restart(id)

      assert statuses(id) == ["completed", "rolled_back"]
      assert reverts(log) == 1
      assert undo_refs(work) == []
      assert File.read!(Path.join(work, "a.txt")) == "a newer edit\n"
      assert Effects.effects(id) == []
    end

    test "a deleted thread's rewind is not kept", %{work: work} do
      id = two_turns(work)
      Machines.refuse_changes(id)
      assert {:error, _} = rewind(id)
      Machines.refuse_changes(nil)
      {:ok, _} = Orchestration.dispatch(%{"type" => "thread.delete", "threadId" => id})

      assert Effects.drain(id, 5_000) == :ok
      assert Effects.unfinished(id) == []
      refute Enum.any?(Effects.effects(id), &(&1["type"] == "provider-thread.rollback"))
    end
  end

  describe "an MC that stops during a rewind" do
    test "after the provider rewound: the restart records it, and nothing runs twice",
         %{work: work, log: log} do
      id = two_turns(work)
      File.write!(Path.join(work, "notes.txt"), "the user's notes\n")
      # The first try of the record fails, and the MC stops before the next.
      Application.put_env(:hal_c2, :effects_timer, {__MODULE__, :waiting, [self()]})
      Machines.refuse_changes(id)
      asked = ask_to_rewind(id)
      assert_receive {:waiting, {:retry, _}}, 15_000
      :ok = stop_supervised(Effects)
      Task.await(asked)
      Application.delete_env(:hal_c2, :effects_timer)
      File.write!(Path.join(work, "a.txt"), "a newer edit\n")
      Machines.refuse_changes(nil)

      start_supervised!(Effects)
      assert Effects.drain(id) == :ok

      assert statuses(id) == ["completed", "rolled_back"]
      assert reverts(log) == 1
      assert undo_refs(work) == []
      assert File.read!(Path.join(work, "a.txt")) == "a newer edit\n"
      assert notices(id) == []
    end

    test "while the provider was being asked: the thread says it cannot know",
         %{work: work, log: log, tmp_dir: dir} do
      hold = Path.join(dir, "hold")
      File.mkdir_p!(hold)
      for fifo <- ~w(notify gate), do: {_, 0} = System.cmd("mkfifo", [Path.join(hold, fifo)])
      codex(log, ["FAKE_CODEX_HOLD_REVERT=" <> hold])
      id = two_turns(work)
      File.write!(Path.join(work, "notes.txt"), "the user's notes\n")
      cat = System.find_executable("cat")
      args = [Path.join(hold, "notify")]
      port = Port.open({:spawn_executable, cat}, [:binary, :exit_status, args: args])
      asked = ask_to_rewind(id)
      assert_receive {^port, {:data, "held\n"}}, 15_000
      :ok = stop_supervised(Effects)
      Task.await(asked)
      File.write!(Path.join(work, "a.txt"), "a newer edit\n")

      start_supervised!(Effects)
      assert Effects.drain(id) == :ok

      assert statuses(id) == ["completed", "completed"]
      assert reverts(log) == 1
      assert File.read!(Path.join(work, "a.txt")) == "a newer edit\n"
      assert [ref] = undo_refs(work)
      assert [notice] = notices(id)
      assert notice =~ "HAL-C2 cannot tell whether the agent's conversation was rewound"
      assert notice =~ "still shows the later turns"
      assert notice =~ "`git restore --source=#{ref} -- .` in #{work}"
      assert notice =~ "deletes a git repository standing where one of those files was"
      {_, 0} = System.cmd("git", ["restore", "--source=#{ref}", "--", "."], cd: work)
      assert File.read!(Path.join(work, "notes.txt")) == "the user's notes\n"

      # Said once.
      restart(id)
      assert length(notices(id)) == 1
      File.write!(Path.join(hold, "gate"), "go\n")
    end

    test "before the files were touched: they are left alone, and the thread says so",
         %{work: work, log: log} do
      id = two_turns(work)
      asked = stopped_before_anything(id, %{})
      Task.await(asked)
      File.write!(Path.join(work, "a.txt"), "a newer edit\n")

      start_supervised!(Effects)
      assert Effects.drain(id) == :ok

      assert statuses(id) == ["completed", "completed"]
      assert reverts(log) == 0
      assert undo_refs(work) == []
      assert File.read!(Path.join(work, "a.txt")) == "a newer edit\n"
      assert File.exists?(Path.join(work, "b.txt"))
      assert [notice] = notices(id)
      assert notice =~ "Nothing was changed"
    end

    test "the conversation alone rewinds again, as nothing of the user's is at stake",
         %{work: work, log: log} do
      id = two_turns(work)
      asked = stopped_before_anything(id, %{"restoreFiles" => false})
      Task.await(asked)

      start_supervised!(Effects)
      assert Effects.drain(id) == :ok

      assert statuses(id) == ["completed", "rolled_back"]
      assert reverts(log) == 1
      assert notices(id) == []
    end

    test "a Codex that drops turns by count is not asked again: it could drop others",
         %{work: work, log: log} do
      codex(log, ["FAKE_CODEX_LEGACY=1", "FAKE_CODEX_NO_REVERT=1"])
      id = two_turns(work)
      asked = stopped_before_anything(id, %{"restoreFiles" => false})
      Task.await(asked)

      start_supervised!(Effects)
      assert Effects.drain(id) == :ok

      assert statuses(id) == ["completed", "completed"]
      assert asked_of(log, "thread/rollback") == 0
      assert [notice] = notices(id)
      assert notice =~ "HAL-C2 cannot tell whether the agent's conversation was rewound"
    end

    test "a notice the store refuses is posted with the next message", %{work: work} do
      id = two_turns(work)
      asked = stopped_before_anything(id, %{})
      Task.await(asked)
      Machines.refuse_changes(id)
      start_supervised!(Effects)
      assert Effects.drain(id) == :ok
      assert notices(id) == []
      Machines.refuse_changes(nil)

      send_message(id, "msg-3", "write c.txt")

      await_statuses(id, ["completed", "completed", "completed"])
      assert [notice] = notices(id)
      assert notice =~ "Nothing was changed"
      assert Effects.unfinished(id) == []
    end
  end

  describe "what a rewind left as it was, as no checkpoint holds it" do
    test "is said once, on the run it went back to", %{work: work} do
      id = two_turns(work)
      build_cache(work)

      assert {:ok, _} = rewind(id)

      assert statuses(id) == ["completed", "rolled_back"]
      assert File.exists?(Path.join(work, "target/app.o"))
      [run | _] = runs(current(id))
      assert [notice] = notice_items(id)
      assert notice["title"] == "Not kept in this checkpoint"
      assert notice["runId"] == run["id"]
      refute notice["level"]

      assert notice["message"] ==
               "Checkpoints leave out build caches and untracked files over 50 MB, so the " <>
                 "rewind left these as they are: target/ (build cache)."
    end

    test "is said on the thread when no run is left", %{work: work} do
      id = two_turns(work)
      build_cache(work)
      first = HalC2.Checkpoint.checkpoint_id(HalC2.Checkpoint.scope_id(id), 0)

      assert {:ok, _} = rewind(id, %{"checkpointId" => first})

      assert statuses(id) == ["rolled_back", "rolled_back"]
      assert [%{"runId" => nil, "threadId" => ^id, "message" => message}] = notice_items(id)
      assert message =~ "target/ (build cache)"
    end

    test "is said when the record is caught up on", %{work: work} do
      id = two_turns(work)
      build_cache(work)
      Machines.refuse_changes(id)
      assert {:error, _} = rewind(id)
      Machines.refuse_changes(nil)
      assert notices(id) == []

      send_message(id, "msg-3", "write c.txt")

      await_statuses(id, ["completed", "rolled_back", "completed"])
      assert [message] = notices(id)
      assert message =~ "target/ (build cache)"
    end

    test "is not said without any, nor when the files are not restored", %{work: work} do
      id = two_turns(work)
      assert {:ok, _} = rewind(id)
      assert notices(id) == []

      send_message(id, "msg-3", "write c.txt")
      await_statuses(id, ["completed", "rolled_back", "completed"])
      build_cache(work)
      assert {:ok, _} = rewind(id, %{"restoreFiles" => false})
      assert notices(id) == []
    end
  end

  @doc false
  def accept_on_try(tries, :execute, %{"type" => "provider-thread.rollback"} = effect),
    do: if(effect["attempts"] == tries, do: Machines.refuse_changes(nil))

  def accept_on_try(_tries, _stage, _effect), do: :ok

  @doc false
  def held(test, :execute, %{"type" => "provider-thread.rollback"}) do
    send(test, :rewind_held)
    # The worker's stop ends this process.
    receive do: (:never -> :ok), after: (60_000 -> raise("the worker was never stopped"))
  end

  def held(_test, _stage, _effect), do: :ok

  defp hook(name, args),
    do: Application.put_env(:hal_c2, :effects_hook, {__MODULE__, name, args})

  # Asks for a rewind whose effect the MC's stop catches before its first step.
  defp stopped_before_anything(id, extra) do
    hook(:held, [self()])
    asked = ask_to_rewind(id, extra)
    assert_receive :rewind_held, 15_000
    :ok = stop_supervised(Effects)
    Application.delete_env(:hal_c2, :effects_hook)
    asked
  end

  defp codex(log, env) do
    command = ["env", "FAKE_CODEX_LOG=" <> log | env] ++ ["python3", "-u", @fake_codex]
    Application.put_env(:hal_c2, :codex_command, command)
  end

  # The MC's effects worker as a restart leaves it: what it had in memory is gone.
  defp restart(id) do
    :ok = stop_supervised(Effects)
    start_supervised!(Effects)
    assert Effects.drain(id) == :ok
  end

  # A thread working in `work`, whose two turns wrote a.txt and b.txt.
  defp two_turns(work) do
    id = "thread-#{System.unique_integer([:positive])}"
    :ok = HalC2.Streams.subscribe(id, self(), nil)

    {:ok, _} =
      Orchestration.launch_thread(%{
        "commandId" => "cmd-#{id}",
        "threadId" => id,
        "projectId" => "project-1",
        "title" => "Rewind",
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "workspaceStrategy" => %{
          "type" => "existing_worktree",
          "worktreePath" => work,
          "branch" => "main"
        },
        "initialMessage" => %{
          "messageId" => "msg-1",
          "text" => "write a.txt",
          "attachments" => []
        }
      })

    await_statuses(id, ["completed"])
    send_message(id, "msg-2", "write b.txt")
    await_statuses(id, ["completed", "completed"])
    :ok = Effects.drain(id)
    id
  end

  defp send_message(id, message_id, text) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => id,
        "messageId" => message_id,
        "text" => text,
        "attachments" => [],
        "dispatchMode" => %{"type" => "queue_after_active"}
      })
  end

  defp rewind(id, extra \\ %{}) do
    scope = HalC2.Checkpoint.scope_id(id)

    Orchestration.dispatch(
      Map.merge(
        %{
          "type" => "checkpoint.rollback",
          "threadId" => id,
          "scopeId" => scope,
          "checkpointId" => HalC2.Checkpoint.checkpoint_id(scope, 1)
        },
        extra
      )
    )
  end

  defp fork(id, target_id, point \\ %{"type" => "latest_stable"}) do
    Orchestration.dispatch(%{
      "type" => "thread.fork",
      "commandId" => "cmd-#{target_id}",
      "sourceThreadId" => id,
      "targetThreadId" => target_id,
      "sourcePoint" => point
    })
  end

  # A rewind whose caller the MC's stop takes with it.
  defp ask_to_rewind(id, extra \\ %{}) do
    Task.async(fn ->
      try do
        rewind(id, extra)
      catch
        :exit, _ -> :stopped
      end
    end)
  end

  @doc false
  # The worker's clock, stopped: a try that failed waits for its next one for good.
  def waiting(test, _ms, message), do: send(test, {:waiting, message})

  defp statuses(id), do: Enum.map(runs(current(id)), & &1["status"])

  defp notices(id), do: Enum.map(notice_items(id), & &1["message"])

  defp notice_items(id) do
    for %{"type" => "system_notice"} = item <- StreamState.list(current(id), "turn-item"),
        do: item
  end

  defp build_cache(work) do
    target = Path.join(work, "target")
    File.mkdir_p!(target)
    File.write!(Path.join(target, "CACHEDIR.TAG"), "Signature: 8a477f597d28d172789f06886806bc55")
    File.write!(Path.join(target, "app.o"), "built")
  end

  defp asked(state),
    do: for(%{"role" => "user"} = m <- StreamState.list(state, "message"), do: m["text"])

  defp current(id), do: HalC2.Streams.Server.state(HalC2.Streams.ensure(id))
  defp runs(state), do: state |> StreamState.list("run") |> Enum.sort_by(& &1["ordinal"])

  defp await_statuses(id, statuses) do
    state = current(id)

    if Enum.map(runs(state), & &1["status"]) == statuses do
      state
    else
      receive do
        {:hal_c2_stream, ^id, _} -> await_statuses(id, statuses)
      after
        15_000 -> flunk("the runs are #{inspect(statuses(id))}, not #{inspect(statuses)}")
      end
    end
  end

  defp reverts(log), do: asked_of(log, "thread/revert")

  defp asked_of(log, method) do
    log
    |> File.stream!()
    |> Enum.count(&(JSON.decode!(&1)["method"] == method))
  end

  defp undo_refs(work) do
    {refs, 0} = System.cmd("git", ["for-each-ref", "--format=%(refname)", @undo], cd: work)
    String.split(refs, "\n", trim: true)
  end
end
