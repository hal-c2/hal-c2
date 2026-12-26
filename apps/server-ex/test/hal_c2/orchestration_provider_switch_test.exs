defmodule HalC2.OrchestrationProviderSwitchTest do
  # A provider the project turned off refuses what would start or steer a turn on it;
  # `prop/hal_c2/orchestration_prop_test.exs` models the rest.
  use ExUnit.Case, async: false

  alias HalC2.{Orchestration, StreamState}

  @moduletag :tmp_dir
  @fake_codex Path.expand("../support/fake_codex.py", __DIR__)

  setup %{tmp_dir: dir} do
    work = Path.join(dir, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :codex_command, ["python3", "-u", @fake_codex])
    on_exit(fn -> Application.delete_env(:hal_c2, :codex_command) end)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(HalC2.Settings)
    start_supervised!({Registry, keys: :unique, name: HalC2.Codex.Registry})
    start_supervised!({DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one})

    thread_id = "thread-#{System.unique_integer([:positive])}"
    :ok = HalC2.Streams.subscribe(thread_id, self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => thread_id,
        "projectId" => "project-1",
        "title" => "Guards",
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    %{thread_id: thread_id}
  end

  test "a queued message for a provider the project turned off is not promoted",
       %{thread_id: thread_id} do
    {:ok, _} = send_message(thread_id, "m1")
    [running] = await_statuses(thread_id, ["running"])
    {:ok, _} = send_message(thread_id, "m2")
    [_, queued] = await_statuses(thread_id, ["running", "queued"])
    turn_off("codex")

    assert {:error, "Codex is turned off for this project." <> _} =
             Orchestration.dispatch(%{
               "type" => "queued-message.promote-to-steer",
               "threadId" => thread_id,
               "queuedRunId" => queued["id"],
               "targetRunId" => running["id"]
             })

    assert ["running", "queued"] = Enum.map(runs(current(thread_id)), & &1["status"])
  end

  test "a thread is not switched to a provider the project turned off",
       %{thread_id: thread_id} do
    {:ok, _} =
      HalC2.Settings.update(
        &Map.put(&1, "providerInstances", %{"codex-work" => %{"driver" => "codex"}})
      )

    turn_off("codex-work")

    for type <- ~w(provider.switch thread.model-selection.set) do
      assert {:error, "Codex" <> _ = reason} =
               Orchestration.dispatch(%{
                 "type" => type,
                 "threadId" => thread_id,
                 "modelSelection" => %{"instanceId" => "codex-work", "model" => "gpt-5.4"}
               })

      assert reason =~ "turned off for this project"
    end

    thread = StreamState.get(current(thread_id), "thread")[thread_id]
    assert thread["modelSelection"]["instanceId"] == "codex"
  end

  test "a switch to an instance the MC turned off goes through when the project turns it on",
       %{thread_id: thread_id} do
    {:ok, _} =
      HalC2.Settings.update(fn settings ->
        settings
        |> Map.put("providerInstances", %{
          "codex-work" => %{"driver" => "codex", "enabled" => false}
        })
        |> Map.put("projectSettingsOverrides", %{
          "project-1" => %{"providerInstances" => %{"codex-work" => %{"enabled" => true}}}
        })
      end)

    assert {:ok, _} =
             Orchestration.dispatch(%{
               "type" => "provider.switch",
               "threadId" => thread_id,
               "modelSelection" => %{"instanceId" => "codex-work", "model" => "gpt-5.4"}
             })

    thread = StreamState.get(current(thread_id), "thread")[thread_id]
    assert thread["modelSelection"]["instanceId"] == "codex-work"
  end

  test "a turn on an instance whose configuration is invalid fails with the reason",
       %{thread_id: thread_id} do
    {:ok, _} =
      HalC2.Settings.update(
        &Map.put(&1, "providerInstances", %{
          "codex-work" => %{"driver" => "codex", "config" => %{"binaryPath" => 424_242}}
        })
      )

    {:ok, _} = send_message(thread_id, "m1", nil, "queue_after_active", "codex-work")
    [%{"failure" => failure}] = await_statuses(thread_id, ["failed"])
    assert "codex-work: Its configuration is invalid" <> _ = failure
    refute failure =~ "424242"

    {:ok, _} = send_message(thread_id, "m2", nil, "queue_after_active", "codex")
    await_statuses(thread_id, ["failed", "running"])
  end

  test "an answer by message to a provider the project turned off keeps the question open",
       %{thread_id: thread_id} do
    {:ok, _} = send_message(thread_id, "m1")
    await_statuses(thread_id, ["running"])
    request = ask_by_message(thread_id, "ask-1")
    turn_off("codex")

    assert {:error, "Codex is turned off for this project." <> _} =
             Orchestration.dispatch(%{
               "type" => "runtime-request.respond",
               "threadId" => thread_id,
               "requestId" => request["id"],
               "answers" => %{"0" => "Red"}
             })

    assert %{"status" => "pending"} =
             StreamState.get(current(thread_id), "runtime-request")[request["id"]]
  end

  test "a released prepared run says its provider is off, not an older failure",
       %{thread_id: thread_id} do
    at = DateTime.utc_now() |> DateTime.to_iso8601()

    :ok =
      HalC2.Streams.transact(thread_id, :thread, fn state ->
        message = %{
          "id" => "prep-msg",
          "threadId" => thread_id,
          "role" => "user",
          "createdBy" => "user",
          "creationSource" => "web",
          "text" => "hello",
          "attachments" => [],
          "streaming" => false,
          "createdAt" => at,
          "updatedAt" => at
        }

        run = %{
          "id" => "prep-run",
          "threadId" => thread_id,
          "ordinal" => 1,
          "status" => "preparing",
          "providerInstanceId" => "codex",
          "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
          "userMessageId" => "prep-msg",
          "startedAt" => nil
        }

        # An earlier session's failure must not stand for this refusal.
        stale = %{"id" => "a-stale", "threadId" => thread_id, "lastError" => "stale failure"}

        changes =
          for {kind, entity} <- [{"message", message}, {"run", run}, {"provider-session", stale}],
              do: Orchestration.upsert(state, kind, entity["id"], fn _ -> entity end)

        {changes, :ok}
      end)

    turn_off("codex")

    assert {:error, "Codex is turned off for this project." <> _} =
             Orchestration.release_prepared(thread_id, "prep-run")

    assert %{"status" => "failed"} = StreamState.get(current(thread_id), "run")["prep-run"]
  end

  # The property's counterexample (`prop/hal_c2/orchestration_prop_test.exs`): a held
  # queue resumed after the project turned its first message's instance off. That run
  # fails as it starts, inside the resume, and the next starts once its end returns.
  test "a resumed queue goes on past a message whose provider the project turned off",
       %{thread_id: thread_id} do
    {:ok, _} =
      HalC2.Settings.update(
        &put_in(&1, ["providerInstances"], %{
          "codex" => %{},
          "codex-work" => %{"driver" => "codex", "enabled" => true}
        })
      )

    {:ok, _} = send_message(thread_id, "m1")
    await_statuses(thread_id, ["running"])
    {:ok, _} = send_message(thread_id, "m2", nil, "queue_after_active", "codex-work")
    {:ok, _} = send_message(thread_id, "m3", nil, "queue_after_active", "codex")
    await_statuses(thread_id, ["running", "queued", "queued"])

    {:ok, _} = Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => thread_id})
    await_statuses(thread_id, ["interrupted", "queued", "queued"])
    turn_off("codex-work")

    {:ok, _} = Orchestration.dispatch(%{"type" => "queue.resume", "threadId" => thread_id})
    [_, failed, running] = await_statuses(thread_id, ["interrupted", "failed", "running"])

    assert %{"userMessageId" => "m2", "failure" => "Codex is turned off for this project." <> _} =
             failed

    assert %{"userMessageId" => "m3", "providerInstanceId" => "codex"} = running
  end

  # The running turn's agent asks a question it is answered by message.
  defp ask_by_message(thread_id, rid) do
    [{pid, _}] = Registry.lookup(HalC2.Codex.Registry, thread_id)
    runtime = :sys.get_state(pid)

    send(
      pid,
      {:json_rpc, runtime.conn,
       {:notification, "item/completed",
        %{
          "threadId" => runtime.native_thread_id,
          "turnId" => runtime.turn.native_turn_id,
          "item" => %{
            "type" => "agentMessage",
            "id" => rid,
            "delivery" => "async",
            "text" => "",
            "questions" => [%{"title" => "wait #{rid}", "options" => ["Red"]}]
          }
        }}}
    )

    await_request(thread_id, "runtime-request:codex:async:" <> rid)
  end

  defp await_request(thread_id, id) do
    case StreamState.get(current(thread_id), "runtime-request")[id] do
      %{"status" => "pending"} = request ->
        request

      _ ->
        receive do
          {:hal_c2_stream, ^thread_id, _} -> await_request(thread_id, id)
        after
          5_000 -> flunk("#{id} was never asked")
        end
    end
  end

  defp send_message(
         thread_id,
         message_id,
         text \\ nil,
         mode \\ "queue_after_active",
         instance \\ nil
       ) do
    command = %{
      "type" => "message.dispatch",
      "threadId" => thread_id,
      "messageId" => message_id,
      "text" => text || "wait #{message_id}",
      "attachments" => [],
      "dispatchMode" => %{"type" => mode}
    }

    Orchestration.dispatch(
      if instance,
        do: Map.put(command, "modelSelection", %{"instanceId" => instance, "model" => "gpt-5.4"}),
        else: command
    )
  end

  defp turn_off(instance) do
    {:ok, _} =
      HalC2.Settings.update(
        &put_in(&1, ["projectSettingsOverrides"], %{
          "project-1" => %{"providerInstances" => %{instance => %{"enabled" => false}}}
        })
      )
  end

  defp current(thread_id), do: HalC2.Streams.Server.state(HalC2.Streams.ensure(thread_id))

  defp runs(state), do: state |> StreamState.list("run") |> Enum.sort_by(& &1["ordinal"])

  # Waits until the thread's runs, in order, have these statuses; returns the runs.
  defp await_statuses(thread_id, statuses) do
    runs = runs(current(thread_id))

    if Enum.map(runs, & &1["status"]) == statuses do
      runs
    else
      receive do
        {:hal_c2_stream, ^thread_id, _} -> await_statuses(thread_id, statuses)
      after
        5_000 -> flunk("runs never reached #{inspect(statuses)}")
      end
    end
  end
end
