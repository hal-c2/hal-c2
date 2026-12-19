defmodule HalC2.MarkedSessionTurnStartTest do
  # hal-c2#3048, which `prop/hal_c2/rotated_sessions_prop_test.exs` covers too: a session
  # whose secrets changed mid-turn is marked to stop once that turn ends
  # (`Orchestration.release_instances/2`), and the release runs off the finishing runtime
  # (`HalC2.Streams.Tasks`). A turn that starts before that release ran must not go on in
  # the marked session.
  use ExUnit.Case, async: false

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Orchestration.IdleSessions

  @moduletag :tmp_dir
  @fake_codex Path.expand("../support/fake_codex.py", __DIR__)
  @reason "Its secrets changed."

  setup %{tmp_dir: dir} do
    work = Path.join(dir, "work")
    gate = Path.join(dir, "gate")
    File.mkdir_p!(work)
    File.mkdir_p!(gate)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    Application.put_env(:hal_c2, :home, dir)

    Application.put_env(:hal_c2, :codex_command, [
      "env",
      "FAKE_CODEX_GATE=#{gate}",
      "python3",
      "-u",
      @fake_codex
    ])

    on_exit(fn -> Application.delete_env(:hal_c2, :codex_command) end)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(HalC2.Settings)
    start_supervised!(HalC2.Orchestration.IdleSessions)
    start_supervised!({Registry, keys: :unique, name: HalC2.Codex.Registry})
    start_supervised!({DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one})

    thread_id = "thread-#{System.unique_integer([:positive])}"
    :ok = HalC2.Streams.subscribe(thread_id, self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => thread_id,
        "projectId" => "project-1",
        "title" => "Rotated",
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    %{thread_id: thread_id, gate: gate}
  end

  test "a message sent before a marked session's release starts in a new session",
       %{thread_id: thread_id, gate: gate} do
    {:ok, _} = send_message(thread_id, "m1")
    await_statuses(thread_id, ["running"])
    old = runtime(thread_id)

    # The secrets change mid-turn: the session is marked, not stopped.
    assert Orchestration.release_instances(["codex"], @reason) == []
    assert IdleSessions.marked(thread_id) != nil

    # The turn ends with `HalC2.Streams.Tasks` down, so what follows its end, the
    # marked session's release among it, has not run when the next message comes.
    tasks = Process.whereis(HalC2.Streams.Tasks)
    Process.unregister(HalC2.Streams.Tasks)
    on_exit(fn -> if Process.alive?(tasks), do: register(tasks) end)

    File.write!(Path.join(gate, "g-m1"), "")
    await_statuses(thread_id, ["completed"])
    assert Process.alive?(old)

    {:ok, _} = send_message(thread_id, "m2")
    await_statuses(thread_id, ["completed", "running"])

    new = runtime(thread_id)
    assert new != old
    refute Process.alive?(old)
    assert IdleSessions.marked(thread_id) == nil

    # The turn's end work running late finds nothing left to stop.
    register(tasks)
    assert Orchestration.start_next(thread_id) == :ok
    assert runtime(thread_id) == new
    assert ["completed", "running"] = statuses(current(thread_id))

    File.write!(Path.join(gate, "g-m2"), "")
    await_statuses(thread_id, ["completed", "completed"])
  end

  defp register(tasks) do
    if Process.whereis(HalC2.Streams.Tasks) == nil,
      do: Process.register(tasks, HalC2.Streams.Tasks)
  end

  defp send_message(thread_id, message_id) do
    Orchestration.dispatch(%{
      "type" => "message.dispatch",
      "threadId" => thread_id,
      "messageId" => message_id,
      "text" => "answer from gate file g-#{message_id}",
      "attachments" => [],
      "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
      "dispatchMode" => %{"type" => "start_immediately"}
    })
  end

  defp runtime(thread_id) do
    [{pid, _}] = Registry.lookup(HalC2.Codex.Registry, thread_id)
    pid
  end

  defp current(thread_id), do: HalC2.Streams.Server.state(HalC2.Streams.ensure(thread_id))

  defp statuses(state),
    do:
      state
      |> StreamState.list("run")
      |> Enum.sort_by(& &1["ordinal"])
      |> Enum.map(& &1["status"])

  # Waits on the thread's stream until its runs have `wanted` statuses, in order.
  defp await_statuses(thread_id, wanted) do
    if statuses(current(thread_id)) == wanted do
      :ok
    else
      receive do
        {:hal_c2_stream, ^thread_id, _} -> await_statuses(thread_id, wanted)
      after
        15_000 -> flunk("#{thread_id} never had runs #{inspect(wanted)}")
      end
    end
  end
end
