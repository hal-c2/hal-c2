defmodule HalC2.OrchestrationSettleTest do
  use ExUnit.Case, async: false

  alias HalC2.{Orchestration, StreamState}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)

    thread_id = "thread-#{System.unique_integer([:positive])}"

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => thread_id,
        "projectId" => "project-1",
        "title" => "Settle me",
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default"
      })

    wake = "#{Date.add(Date.utc_today(), 1)}T09:00:00.000Z"

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.snooze",
        "threadId" => thread_id,
        "snoozedUntil" => wake
      })

    %{thread_id: thread_id}
  end

  defp stream(thread_id), do: HalC2.Streams.Server.state(HalC2.Streams.ensure(thread_id))
  defp thread(thread_id), do: StreamState.get(stream(thread_id), "thread")[thread_id]

  # A client answers a token refresh by itself (`Shell.user_requests/1`), so it is no
  # approval the user leaves behind.
  test "a provider's token refresh does not refuse a snooze; an approval does", %{
    thread_id: thread_id
  } do
    ask = fn kind ->
      {:ok, _} =
        HalC2.Streams.commit(thread_id, :thread, [
          {"runtime-request", "request-1",
           %{
             "s" => %{
               "id" => "request-1",
               "kind" => kind,
               "status" => "pending",
               "responseCapability" => %{"type" => "live"},
               "createdAt" => "2026-01-01T00:00:00.000Z"
             }
           }}
        ])
    end

    snooze = %{
      "type" => "thread.snooze",
      "threadId" => thread_id,
      "snoozedUntil" => "#{Date.add(Date.utc_today(), 2)}T09:00:00.000Z"
    }

    ask.("auth_refresh")
    assert {:ok, _} = Orchestration.dispatch(snooze)

    ask.("command_execution_approval")
    assert {:error, reason} = Orchestration.dispatch(snooze)
    assert inspect(reason) =~ "has a pending approval"
  end

  # Settling emits thread.unsnoozed after thread.settled, and the
  # desktop's undo snoozes again because the MC ended the snooze.
  test "settling a snoozed thread ends its snooze", %{thread_id: thread_id} do
    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.settle", "threadId" => thread_id})

    assert %{"settledOverride" => "settled", "snoozedUntil" => nil, "snoozedAt" => nil} =
             thread(thread_id)
  end

  test "an automatic settle of a snoozed thread ends its snooze", %{thread_id: thread_id} do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.auto-settle",
        "threadId" => thread_id,
        "snapshotAt" => HalC2.Projection.JS.iso(stream(thread_id).row_updated_at),
        "settledAt" => "2026-01-01T00:00:00.000Z"
      })

    assert %{
             "settledOverride" => "settled",
             "settledAt" => "2026-01-01T00:00:00.000Z",
             "snoozedUntil" => nil,
             "snoozedAt" => nil
           } = thread(thread_id)
  end

  # `Settlement` counts inactivity from when a snoozed thread woke (upstream #16674).
  test "waking a snoozed thread records when, and one that was not snoozed records nothing",
       %{thread_id: thread_id} do
    before = System.os_time(:millisecond)
    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.pin", "threadId" => thread_id})
    woke = thread(thread_id)["lastSnoozeWakeAt"]
    assert HalC2.Projection.JS.epoch_ms(woke) >= before

    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.unsnooze", "threadId" => thread_id})
    assert thread(thread_id)["lastSnoozeWakeAt"] == woke
  end

  test "a snooze that had run out woke when it did, not when it is cleared", %{
    thread_id: thread_id
  } do
    ended = "2026-01-01T09:00:00.000Z"

    {:ok, _} =
      HalC2.Streams.commit(thread_id, :thread, [
        {"thread", thread_id, %{"s" => %{"snoozedUntil" => ended}}}
      ])

    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.unsnooze", "threadId" => thread_id})
    assert %{"snoozedUntil" => nil, "lastSnoozeWakeAt" => ^ended} = thread(thread_id)
  end

  test "a delegated task's result the thread was not given holds back an automatic settle only",
       %{thread_id: thread_id} do
    task = fn delivery ->
      {:ok, _} =
        HalC2.Streams.commit(thread_id, :thread, [
          {"subagent", "task",
           %{
             "s" => %{
               "id" => "task",
               "threadId" => thread_id,
               "origin" => "app_owned",
               "status" => "completed",
               "completionDelivery" => %{"state" => delivery}
             }
           }}
        ])
    end

    task.("pending")
    assert {:error, reason} = auto_settle(thread_id)
    assert reason =~ "delegated task's result"

    task.("delivered")
    assert {:ok, _} = auto_settle(thread_id)

    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.unsettle", "threadId" => thread_id})
    task.("pending")

    assert {:ok, _} =
             Orchestration.dispatch(%{"type" => "thread.settle", "threadId" => thread_id})
  end

  # The receipt is committed with the snooze (hal-c2/hal-c2#1743): an MC that stops
  # after the commit and before the outcome is recorded still answers the retry.
  test "a snooze retried after a stop between its commit and its outcome keeps when it was snoozed",
       %{thread_id: thread_id} do
    command = %{
      "type" => "thread.snooze",
      "commandId" => "snooze-#{thread_id}",
      "threadId" => thread_id,
      # Another wake time than setup's, so the snooze changes the thread even when it
      # lands in the same millisecond, and the store has a commit to stop in.
      "snoozedUntil" => "#{Date.add(Date.utc_today(), 2)}T09:00:00.000Z"
    }

    :crashed = dispatch_and_stop(thread_id, command)
    stamped = thread(thread_id)["snoozedAt"]

    assert {:ok, %{"sequence" => _}} = Orchestration.dispatch_once(command)
    assert thread(thread_id)["snoozedAt"] == stamped
  end

  test "a snooze retried after a stop and an unsnooze does not snooze again", %{
    thread_id: thread_id
  } do
    command = %{
      "type" => "thread.snooze",
      "commandId" => "snooze-#{thread_id}",
      "threadId" => thread_id,
      "snoozedUntil" => "#{Date.add(Date.utc_today(), 7)}T09:00:00.000Z"
    }

    :crashed = dispatch_and_stop(thread_id, command)
    assert thread(thread_id)["snoozedUntil"] == command["snoozedUntil"]

    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.unsnooze", "threadId" => thread_id})
    assert {:ok, _} = Orchestration.dispatch_once(command)
    assert %{"snoozedUntil" => nil, "snoozedAt" => nil} = thread(thread_id)
  end

  # Dispatches `command` in a process that is killed once the store is writing its
  # commit to `thread_id`, before it hears back: what an MC that stops between the
  # stream's commit and the outcome's receipt leaves behind.
  defp dispatch_and_stop(thread_id, command) do
    Application.put_env(:hal_c2, :store_hook, {__MODULE__, :hold_append, [thread_id, self()]})
    {pid, ref} = spawn_monitor(fn -> exit({:done, Orchestration.dispatch_once(command)}) end)

    receive do
      {:appending, store} ->
        Process.exit(pid, :kill)
        assert_receive {:DOWN, ^ref, _, _, :killed}
        Application.delete_env(:hal_c2, :store_hook)
        send(store, :go)
        # The stream has applied the commit once it answers.
        _ = stream(thread_id)
        :crashed

      {:DOWN, ^ref, _, _, {:done, reply}} ->
        Application.delete_env(:hal_c2, :store_hook)
        reply
    after
      HalC2.Test.Wait.ms() ->
        Application.delete_env(:hal_c2, :store_hook)
        flunk("#{command["type"]} neither reached the store's append nor replied")
    end
  end

  @doc false
  def hold_append(thread_id, test, :append_change, thread_id) do
    send(test, {:appending, self()})
    HalC2.Test.Hold.until(:go, test)
  end

  def hold_append(_thread_id, _test, _stage, _stream), do: :ok

  defp auto_settle(thread_id),
    do:
      Orchestration.dispatch(%{
        "type" => "thread.auto-settle",
        "threadId" => thread_id,
        "snapshotAt" => HalC2.Projection.JS.iso(stream(thread_id).row_updated_at),
        "settledAt" => "2026-01-01T00:00:00.000Z"
      })

  defp auto_settle_set(thread_id, enabled),
    do:
      Orchestration.dispatch(%{
        "type" => "thread.auto-settle.set",
        "threadId" => thread_id,
        "enabled" => enabled
      })

  describe "per-thread auto-settle (thread.auto-settle.set)" do
    test "turning it off keeps automatic settlement away until it is turned on", %{
      thread_id: thread_id
    } do
      {:ok, _} = auto_settle_set(thread_id, false)
      assert %{"autoSettleDisabledAt" => off} = thread(thread_id)
      assert off != nil
      assert {:error, _} = auto_settle(thread_id)
      assert thread(thread_id)["settledOverride"] == nil

      # Turning it off again keeps when it was first turned off.
      {:ok, _} = auto_settle_set(thread_id, false)
      assert thread(thread_id)["autoSettleDisabledAt"] == off

      {:ok, _} = auto_settle_set(thread_id, true)
      assert thread(thread_id)["autoSettleDisabledAt"] == nil
      assert {:ok, _} = auto_settle(thread_id)
      assert thread(thread_id)["settledOverride"] == "settled"
    end

    test "turning it off and on is not activity", %{thread_id: thread_id} do
      before = stream(thread_id).updated_at
      {:ok, _} = auto_settle_set(thread_id, false)
      assert stream(thread_id).updated_at == before
      {:ok, _} = auto_settle_set(thread_id, true)
      assert stream(thread_id).updated_at == before
    end

    test "settling and un-settling by hand still work and keep it off", %{thread_id: thread_id} do
      {:ok, _} = auto_settle_set(thread_id, false)
      {:ok, _} = Orchestration.dispatch(%{"type" => "thread.settle", "threadId" => thread_id})
      assert %{"settledOverride" => "settled", "autoSettleDisabledAt" => off} = thread(thread_id)
      assert off != nil

      {:ok, _} =
        Orchestration.dispatch(%{
          "type" => "thread.unsettle",
          "threadId" => thread_id,
          "reason" => "user"
        })

      assert %{"settledOverride" => "active", "autoSettleDisabledAt" => ^off} = thread(thread_id)
    end

    test "the sidebar row carries it, and settlement names it as the blocker", %{
      thread_id: thread_id
    } do
      {:ok, _} = auto_settle_set(thread_id, false)
      row = HalC2.Projection.Shell.thread_shell(stream(thread_id))
      assert row["autoSettleDisabledAt"] != nil

      assert HalC2.Orchestration.Settlement.blocker(row, System.system_time(:millisecond)) =~
               "auto-settle"
    end

    test "an archived thread refuses it", %{thread_id: thread_id} do
      {:ok, _} = Orchestration.dispatch(%{"type" => "thread.archive", "threadId" => thread_id})
      assert {:error, _} = auto_settle_set(thread_id, false)
    end

    test "it needs enabled", %{thread_id: thread_id} do
      assert {:error, _} =
               Orchestration.dispatch(%{
                 "type" => "thread.auto-settle.set",
                 "threadId" => thread_id
               })
    end
  end

  # Upstream #24610: only Claude and OpenCode 2 take `await_background/3`
  # (`hal_c2_background_wait`). On the other adapters (Codex here; the ACP
  # adapter behind Grok, Cursor and Antigravity is the same) the
  # mark is refused as unsupported, so a running command or monitor can never
  # hold the thread: settlement must not answer "has background work" for it,
  # and the thread may auto-settle while it runs. The work still counts as
  # running (`runningBackgroundTasks`), which is what the idle-session pin
  # and recovery read, so its process and files stay alive. A subagent holds
  # on every provider.
  test "a non-Claude provider's running background command does not block settlement", %{
    thread_id: thread_id
  } do
    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.unsnooze", "threadId" => thread_id})

    item = fn id, type ->
      {"turn-item", id,
       %{
         "s" => %{
           "id" => id,
           "threadId" => thread_id,
           "runId" => "run-1",
           "type" => type,
           "status" => "running"
         }
       }}
    end

    {:ok, _} =
      HalC2.Streams.commit(thread_id, :thread, [
        {"run", "run-1", %{"s" => %{"id" => "run-1", "ordinal" => 1, "status" => "completed"}}},
        item.("cmd-1", "command_execution"),
        item.("mon-1", "dynamic_tool")
      ])

    row = HalC2.Projection.Shell.thread_shell(stream(thread_id))

    assert Enum.map(row["runningBackgroundTasks"], & &1["taskId"]) |> Enum.sort() ==
             ["cmd-1", "mon-1"]

    assert row["pendingBackgroundTasks"] == []
    assert HalC2.Orchestration.Settlement.blocker(row, System.system_time(:millisecond)) == nil
    assert {:ok, _} = auto_settle(thread_id)
    assert thread(thread_id)["settledOverride"] == "settled"

    # The running work is still listed after the settle, for idle release and recovery.
    row = HalC2.Projection.Shell.thread_shell(stream(thread_id))
    assert length(row["runningBackgroundTasks"]) == 2
  end

  test "a non-Claude provider's running subagent still blocks settlement", %{
    thread_id: thread_id
  } do
    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.unsnooze", "threadId" => thread_id})

    {:ok, _} =
      HalC2.Streams.commit(thread_id, :thread, [
        {"run", "run-1", %{"s" => %{"id" => "run-1", "ordinal" => 1, "status" => "completed"}}},
        {"turn-item", "sub-1",
         %{
           "s" => %{
             "id" => "sub-1",
             "threadId" => thread_id,
             "runId" => "run-1",
             "type" => "subagent",
             "status" => "running"
           }
         }}
      ])

    row = HalC2.Projection.Shell.thread_shell(stream(thread_id))
    assert [%{"taskId" => "sub-1"}] = row["pendingBackgroundTasks"]

    assert HalC2.Orchestration.Settlement.blocker(row, System.system_time(:millisecond)) ==
             "has background work"
  end

  # hal-c2#3521: an import brings a provider thread's roster (`pendingBackgroundTasks`)
  # in from its source, work that source's runtime ran and none here owns or ends.
  # Settling the thread, or releasing its session, ends it with the session's other
  # work; a roster on a thread that is not released stays.
  for how <- [:settled, :released] do
    test "an imported roster ends when the thread is #{how}", %{thread_id: thread_id} do
      {:ok, _} = Orchestration.dispatch(%{"type" => "thread.unsnooze", "threadId" => thread_id})

      {:ok, _} =
        HalC2.Streams.commit(thread_id, :thread, [
          {"run", "run-1", %{"s" => %{"id" => "run-1", "ordinal" => 1, "status" => "completed"}}},
          {"provider-thread", "pt-1",
           %{
             "s" => %{
               "id" => "pt-1",
               "appThreadId" => thread_id,
               "pendingBackgroundTasks" => [
                 %{"taskId" => "src-agent", "taskType" => "local_agent"},
                 %{"taskId" => "src-bash", "taskType" => "local_bash"}
               ]
             }
           }}
        ])

      :ok = HalC2.Streams.flush_shell(thread_id)
      {"thread", row} = HalC2.Shell.row(node(), thread_id)
      assert [%{"taskId" => "src-agent"}] = row["pendingBackgroundTasks"]
      assert length(row["runningBackgroundTasks"]) == 2

      end_session(unquote(how), thread_id)
      :ok = HalC2.Streams.flush_shell(thread_id)

      assert StreamState.get(stream(thread_id), "provider-thread")["pt-1"][
               "pendingBackgroundTasks"
             ] == []

      {"thread", row} = HalC2.Shell.row(node(), thread_id)
      assert row["pendingBackgroundTasks"] == []
      assert row["runningBackgroundTasks"] == []
    end
  end

  # hal-c2#3653: the row lists only the active provider thread's roster, and a roster
  # on another one (an import whose other provider ran work, or a switch since) still
  # counts as running to a handoff (`Handoff.background?/3`). It ends all the same.
  for how <- [:settled, :released] do
    test "an imported roster on an inactive provider thread ends when the thread is #{how}",
         %{thread_id: thread_id} do
      {:ok, _} = Orchestration.dispatch(%{"type" => "thread.unsnooze", "threadId" => thread_id})

      {:ok, _} =
        HalC2.Streams.commit(thread_id, :thread, [
          {"run", "run-1", %{"s" => %{"id" => "run-1", "ordinal" => 1, "status" => "completed"}}},
          {"provider-thread", "pt-old",
           %{
             "s" => %{
               "id" => "pt-old",
               "appThreadId" => thread_id,
               "pendingBackgroundTasks" => [
                 %{"taskId" => "src-agent", "taskType" => "local_agent"}
               ]
             }
           }},
          {"provider-thread", "pt-new",
           %{"s" => %{"id" => "pt-new", "appThreadId" => thread_id}}},
          {"thread", thread_id, %{"s" => %{"activeProviderThreadId" => "pt-new"}}}
        ])

      :ok = HalC2.Streams.flush_shell(thread_id)
      {"thread", row} = HalC2.Shell.row(node(), thread_id)
      assert row["runningBackgroundTasks"] == []
      old = StreamState.get(stream(thread_id), "provider-thread")["pt-old"]
      assert HalC2.Orchestration.Handoff.background?(stream(thread_id), old, "run-2")

      end_session(unquote(how), thread_id)

      old = StreamState.get(stream(thread_id), "provider-thread")["pt-old"]
      assert old["pendingBackgroundTasks"] == []
      refute HalC2.Orchestration.Handoff.background?(stream(thread_id), old, "run-2")
    end
  end

  # A roster is no run's work, so ending it alone leaves the child threads of the
  # thread's native subagents be: one a replacement session resumed runs its work there
  # (the sweep that ends a dead session's would end it too).
  test "ending only an imported roster leaves a native subagent's child thread running", %{
    thread_id: thread_id
  } do
    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.unsnooze", "threadId" => thread_id})
    child = "#{thread_id}-child"

    {:ok, _} =
      HalC2.Streams.commit(thread_id, :thread, [
        {"run", "run-1", %{"s" => %{"id" => "run-1", "ordinal" => 1, "status" => "completed"}}},
        {"subagent", "sub-1",
         %{
           "s" => %{
             "id" => "sub-1",
             "origin" => "provider_native",
             "status" => "completed",
             "childThreadId" => child
           }
         }},
        {"provider-thread", "pt-1",
         %{
           "s" => %{
             "id" => "pt-1",
             "appThreadId" => thread_id,
             "pendingBackgroundTasks" => [%{"taskId" => "src-bash", "taskType" => "local_bash"}]
           }
         }}
      ])

    {:ok, _} =
      HalC2.Streams.commit(child, :thread, [
        {"turn-item", "child-work",
         %{"s" => %{"id" => "child-work", "threadId" => child, "status" => "running"}}}
      ])

    :ok = HalC2.Streams.flush_shell(thread_id)
    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.settle", "threadId" => thread_id})

    assert StreamState.get(stream(thread_id), "provider-thread")["pt-1"][
             "pendingBackgroundTasks"
           ] == []

    assert StreamState.get(stream(child), "turn-item")["child-work"]["status"] == "running"
  end

  defp end_session(:settled, thread_id),
    do: {:ok, _} = Orchestration.dispatch(%{"type" => "thread.settle", "threadId" => thread_id})

  defp end_session(:released, thread_id), do: :ok = Orchestration.release_session(thread_id)

  # A question the agent asked in the background is answered with a message, so it does
  # not block settling; settling dismisses it unanswered.
  test "settling dismisses questions the agent asked in the background", %{thread_id: thread_id} do
    {:ok, _} =
      HalC2.Streams.commit(thread_id, :thread, [
        {"runtime-request", "runtime-request:codex:bg",
         %{
           "s" => %{
             "id" => "runtime-request:codex:bg",
             "status" => "pending",
             "nodeId" => "node:approval:bg",
             "responseCapability" => %{"type" => "message"}
           }
         }},
        {"turn-item", "turn-item:approval:bg",
         %{"s" => %{"id" => "turn-item:approval:bg", "status" => "running", "ordinal" => 0}}}
      ])

    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.settle", "threadId" => thread_id})

    state = stream(thread_id)

    assert %{"status" => "cancelled"} =
             StreamState.get(state, "runtime-request")["runtime-request:codex:bg"]

    assert %{"status" => "cancelled"} =
             StreamState.get(state, "turn-item")["turn-item:approval:bg"]

    assert thread(thread_id)["settledOverride"] == "settled"
  end

  # A settle the agent asked for during its turn is carried out when the turn ends, as a
  # `thread.settle` then: a thread archived, deleted or moving meanwhile is left as it is,
  # and the request dropped.
  test "a settle asked for during a turn keeps to the guards of a settle when it ends", %{
    thread_id: thread_id
  } do
    {:ok, _} =
      HalC2.Streams.commit(thread_id, :thread, [
        {"run", "run-1",
         %{
           "s" => %{
             "id" => "run-1",
             "threadId" => thread_id,
             "ordinal" => 1,
             "status" => "running"
           }
         }}
      ])

    edit = fn fields ->
      state = stream(thread_id)
      change = Orchestration.upsert(state, "thread", thread_id, &Map.merge(&1, fields))
      {:ok, _} = HalC2.Streams.commit(thread_id, :thread, [change])
    end

    at = HalC2.Projection.JS.iso(System.os_time(:millisecond))

    for state <- [
          %{"archivedAt" => at},
          %{"deletedAt" => at},
          %{"moving" => %{"label" => "Elsewhere"}}
        ] do
      edit.(Map.put(state, "settleRequest", %{"requestedAt" => at}))

      assert [{"thread", ^thread_id, patch}] =
               Orchestration.requested_settle(
                 stream(thread_id),
                 thread_id,
                 "run-1",
                 "completed",
                 at
               )

      assert patch == %{"s" => %{"settleRequest" => nil}}
      edit.(Map.new(state, fn {key, _} -> {key, nil} end))
    end

    # Untouched, it settles: the request the last round left is still there.

    changes =
      Orchestration.requested_settle(stream(thread_id), thread_id, "run-1", "completed", at)

    assert [{"thread", ^thread_id, %{"s" => %{"settledOverride" => "settled"}}}] = changes
  end

  # Asked again in the same millisecond, the request changes nothing; it used to hand
  # the store a nil change and fail (found by the thread organization property).
  test "a settle asked for again during a turn is answered alike", %{thread_id: thread_id} do
    {:ok, _} =
      HalC2.Streams.commit(thread_id, :thread, [
        {"run", "run-1",
         %{
           "s" => %{
             "id" => "run-1",
             "threadId" => thread_id,
             "ordinal" => 1,
             "status" => "running"
           }
         }}
      ])

    command = %{"type" => "thread.settle", "threadId" => thread_id, "whenTurnEnds" => true}

    # Back to back, some of these land in the same millisecond as the one before.
    for _ <- 1..50,
        do: assert({:ok, %{"settlesWhenTurnEnds" => true}} = Orchestration.dispatch(command))

    assert %{"requestedAt" => _} = thread(thread_id)["settleRequest"]
  end

  # This process stands for the thread's terminal: `HalC2.Terminal.close_idle/2` asks it.
  describe "a settled thread's idle terminals" do
    setup %{thread_id: thread_id} do
      start_supervised!({Registry, keys: :unique, name: HalC2.Terminal.Registry})
      {:ok, _} = Registry.register(HalC2.Terminal.Registry, {thread_id, "term-1"}, nil)
      :ok
    end

    defp unsettle!(thread_id) do
      {:ok, _} =
        Orchestration.dispatch(%{
          "type" => "thread.unsettle",
          "threadId" => thread_id,
          "reason" => "user"
        })
    end

    test "are closed when the user settles it, unless it is unsettled by then", %{
      thread_id: thread_id
    } do
      {:ok, _} = Orchestration.dispatch(%{"type" => "thread.settle", "threadId" => thread_id})
      assert_received {:close_idle, wanted?}
      assert wanted?.()

      unsettle!(thread_id)
      refute wanted?.()
      refute_received {:close_idle, _}
    end

    test "are closed when it settles by itself, as when its pull request merges", %{
      thread_id: thread_id
    } do
      {:ok, _} =
        Orchestration.dispatch(%{
          "type" => "thread.auto-settle",
          "threadId" => thread_id,
          "snapshotAt" => HalC2.Projection.JS.iso(stream(thread_id).row_updated_at),
          "settledAt" => "2026-01-01T00:00:00.000Z"
        })

      assert_received {:close_idle, wanted?}
      assert wanted?.()
    end

    test "are closed when the plugin that started it settles it", %{thread_id: thread_id} do
      {:ok, _} =
        HalC2.Streams.commit(thread_id, :thread, [
          {"thread", thread_id, %{"s" => %{"plugin" => %{"id" => "acme", "listed" => true}}}}
        ])

      organize = &Orchestration.organize_plugin_thread(thread_id, "acme", &1)
      assert :ok = organize.(%{"settled" => true})
      assert_received {:close_idle, wanted?}
      assert wanted?.()

      # Listing it says nothing of its terminals.
      assert :ok = organize.(%{"listed" => false})
      assert :ok = organize.(%{"settled" => false})
      refute_received {:close_idle, _}
    end

    test "are left to the agent that asked to settle it until its turn ends", %{
      thread_id: thread_id
    } do
      running!(thread_id)
      refute_received {:close_idle, _}
    end

    test "stay when the turn that ended is not what settled it", %{thread_id: thread_id} do
      {:ok, _} = Orchestration.dispatch(%{"type" => "thread.settle", "threadId" => thread_id})
      assert_received {:close_idle, _}
      %{"settledAt" => settled_at} = thread(thread_id)

      :ok = Orchestration.thread_settled(thread_id, "2026-01-01T00:00:00.000Z")
      refute_received {:close_idle, _}
      :ok = Orchestration.thread_settled(thread_id, settled_at)
      assert_received {:close_idle, _}
    end
  end

  describe "a settled thread's agent" do
    # Stands for the runtime of the thread's provider, which leaves as it is told to.
    defmodule Runtime do
      use GenServer
      def start_link(thread_id), do: GenServer.start_link(__MODULE__, thread_id)

      def init(thread_id) do
        {:ok, _} = Registry.register(HalC2.Codex.Registry, thread_id, nil)
        {:ok, nil}
      end

      def handle_call(:release, _from, state), do: {:stop, :normal, :ok, state}
    end

    setup %{thread_id: thread_id} do
      start_supervised!({Registry, keys: :unique, name: HalC2.Codex.Registry})

      runtime =
        start_supervised!(Supervisor.child_spec({Runtime, thread_id}, restart: :temporary))

      session = %{"id" => "s1", "providerInstanceId" => "codex", "status" => "ready"}
      plugin = %{"plugin" => %{"id" => "acme", "listed" => true}}

      {:ok, _} =
        HalC2.Streams.commit(thread_id, :thread, [
          {"provider-session", "s1", %{"s" => session}},
          {"thread", thread_id, %{"s" => plugin}}
        ])

      %{runtime: runtime}
    end

    defp session(thread_id), do: StreamState.get(stream(thread_id), "provider-session")["s1"]

    test "is let go when the plugin that started the thread settles it", %{
      thread_id: thread_id,
      runtime: runtime
    } do
      assert :ok =
               Orchestration.organize_plugin_thread(thread_id, "acme", %{"settled" => true})

      assert %{"status" => "stopped", "stopReason" => "Thread settled."} = session(thread_id)
      refute Process.alive?(runtime)
    end

    test "is let go when the turn that ends settles the thread, and not for an earlier settle",
         %{thread_id: thread_id, runtime: runtime} do
      at = "2026-01-02T00:00:00.000Z"
      settled = %{"settledOverride" => "settled", "settledAt" => at}

      {:ok, _} =
        HalC2.Streams.commit(thread_id, :thread, [{"thread", thread_id, %{"s" => settled}}])

      :ok = Orchestration.thread_settled(thread_id, "2026-01-01T00:00:00.000Z")
      assert %{"status" => "ready"} = session(thread_id)
      assert Process.alive?(runtime)

      :ok = Orchestration.thread_settled(thread_id, at)
      assert %{"status" => "stopped"} = session(thread_id)
      refute Process.alive?(runtime)
    end

    test "stays for a thread that is not settled", %{thread_id: thread_id, runtime: runtime} do
      :ok = Orchestration.thread_settled(thread_id)
      assert %{"status" => "ready"} = session(thread_id)
      assert Process.alive?(runtime)
    end
  end

  defp running!(thread_id) do
    {:ok, _} =
      HalC2.Streams.commit(thread_id, :thread, [
        {"run", "run-1",
         %{
           "s" => %{
             "id" => "run-1",
             "threadId" => thread_id,
             "ordinal" => 1,
             "status" => "running"
           }
         }}
      ])

    settle_at_turn_end!(thread_id)
  end

  defp settle_at_turn_end!(thread_id) do
    {:ok, %{"settlesWhenTurnEnds" => true}} =
      Orchestration.dispatch(%{
        "type" => "thread.settle",
        "threadId" => thread_id,
        "whenTurnEnds" => true
      })

    assert %{"requestedAt" => _} = thread(thread_id)["settleRequest"]
  end

  defp pull_request(number, extra) do
    Map.merge(
      %{
        "host" => "github.com",
        "repository" => "acme/app",
        "number" => number,
        "url" => "https://github.com/acme/app/pull/#{number}"
      },
      extra
    )
  end

  defp link!(thread_id, number, extra) do
    {:ok, _} =
      Orchestration.dispatch(
        pull_request(number, extra)
        |> Map.merge(%{"type" => "thread.pull-request.link", "threadId" => thread_id})
      )
  end

  defp notify!(thread_id, number, change) do
    {:ok, _} =
      Orchestration.dispatch(
        pull_request(number, change)
        |> Map.merge(%{"type" => "thread.pull-request-link.notify", "threadId" => thread_id})
      )
  end

  # Upstream #34884: a watch started after the agent asked to settle at its turn's end
  # drops the request, or turn end settles the thread and stops the watch. Asking again
  # after it settles as before.
  test "a pull request linked during a turn drops the settle asked for in it", %{
    thread_id: thread_id
  } do
    running!(thread_id)
    link!(thread_id, 5, %{"source" => "agent"})
    assert thread(thread_id)["settleRequest"] == nil

    settle_at_turn_end!(thread_id)
    at = HalC2.Projection.JS.iso(System.os_time(:millisecond))

    assert [{"thread", ^thread_id, %{"s" => %{"settledOverride" => "settled"}}}] =
             Orchestration.requested_settle(
               stream(thread_id),
               thread_id,
               "run-1",
               "completed",
               at
             )
  end

  test "a subscription during a turn drops the settle; a link that watches nothing keeps it",
       %{thread_id: thread_id} do
    running!(thread_id)

    # Linked by the MC on its own, or linked for no news: no watch started.
    link!(thread_id, 6, %{"source" => "created", "automatic" => true})
    link!(thread_id, 7, %{"source" => "manual", "notify" => []})
    # Linking one already linked changes nothing.
    link!(thread_id, 6, %{"source" => "agent"})
    # Dropping news watches less.
    notify!(thread_id, 6, %{"drop" => ["checks"]})
    notify!(thread_id, 7, %{"notify" => []})
    assert %{"requestedAt" => _} = thread(thread_id)["settleRequest"]

    notify!(thread_id, 7, %{"notify" => ["reviews"]})
    assert thread(thread_id)["settleRequest"] == nil
  end

  # The sweep's command is the MC's own, so it never dismisses what a manual settle
  # would: a question answered by message stays pending.
  test "an automatic settle leaves a background question pending", %{thread_id: thread_id} do
    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.unsnooze", "threadId" => thread_id})

    {:ok, _} =
      HalC2.Streams.commit(thread_id, :thread, [
        {"runtime-request", "runtime-request:codex:bg",
         %{
           "s" => %{
             "id" => "runtime-request:codex:bg",
             "status" => "pending",
             "responseCapability" => %{"type" => "message"}
           }
         }}
      ])

    assert {:error, "Thread " <> _} = auto_settle(thread_id)

    assert %{"status" => "pending"} =
             StreamState.get(stream(thread_id), "runtime-request")["runtime-request:codex:bg"]

    assert thread(thread_id)["settledOverride"] == nil
  end

  # `Settlement.queued_turn_start?/2`'s window, read on the stream: a message no turn
  # took holds the thread within two minutes either way of now, unless it was imported.
  test "a message no turn took holds a manual settle only within two minutes", %{
    thread_id: thread_id
  } do
    message = fn id, offset ->
      at = HalC2.Projection.JS.iso(System.os_time(:millisecond) + offset)

      {"message", id,
       %{
         "s" => %{
           "id" => id,
           "threadId" => thread_id,
           "role" => "user",
           "createdAt" => at,
           "updatedAt" => at
         }
       }}
    end

    settle = fn ->
      Orchestration.dispatch(%{"type" => "thread.settle", "threadId" => thread_id})
    end

    {:ok, _} = HalC2.Streams.commit(thread_id, :thread, [message.("old", -300_000)])
    assert {:ok, _} = settle.()

    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.unsettle", "threadId" => thread_id})
    {:ok, _} = HalC2.Streams.commit(thread_id, :thread, [message.("new", 30_000)])
    assert {:error, "Thread " <> _} = settle.()

    # Its run was cancelled before it started, so it waits for none.
    cancelled = %{
      "id" => "cancelled",
      "ordinal" => 9,
      "status" => "cancelled",
      "userMessageId" => "new",
      "startedAt" => nil
    }

    {:ok, _} =
      HalC2.Streams.commit(thread_id, :thread, [{"run", "cancelled", %{"s" => cancelled}}])

    assert {:ok, _} = settle.()
    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.unsettle", "threadId" => thread_id})

    # Imported from an agent's history (`HalC2.AgentSessions`): it waits for nothing.
    {:ok, _} =
      HalC2.Streams.commit(thread_id, :thread, [
        {"message", "new", HalC2.Patch.delete()},
        message.("#{thread_id}:000001", -30_000),
        {"turn-item", "agent-session-import:turn-item:#{thread_id}:000001",
         %{"s" => %{"id" => "agent-session-import:turn-item:#{thread_id}:000001"}}}
      ])

    assert {:ok, _} = settle.()
  end
end
