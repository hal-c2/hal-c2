defmodule HalC2.AcpModelSwitchTest do
  # Regression HalC2.AcpModelSwitchPropTest found: a session the agent lost was never
  # handed the thread when the first turn after the loss failed to switch models.
  use ExUnit.Case, async: false

  alias HalC2.{Orchestration, StreamState}

  @moduletag :tmp_dir
  @tid "model-switch-thread"
  @fake Path.expand("../support/fake_acme_agent.py", __DIR__)

  setup %{tmp_dir: dir} do
    work = Path.join(dir, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)

    control = %{
      "refuseModels" => ["acme/broken"],
      "takeThenFail" => ["acme/taken"],
      "reasoning" => %{"acme/fast" => "medium", "acme/smart" => "high"},
      "loseSessions" => true
    }

    File.write!(Path.join(dir, "control.json"), JSON.encode!(%{"grok" => control}))
    Application.put_env(:hal_c2, :home, dir)

    Application.put_env(:hal_c2, :acp_commands, %{
      "grok" => ["python3", "-u", @fake, "--control", dir, "--name", "grok"]
    })

    start_supervised!(HalC2.Settings)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!({Registry, keys: :unique, name: HalC2.Acp.Registry})
    start_supervised!({DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one})

    HalC2.Acp.forget("grok")

    on_exit(fn ->
      HalC2.Acp.forget("grok")
      Application.delete_env(:hal_c2, :acp_commands)
    end)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "Model switch",
        "modelSelection" => %{"instanceId" => "grok", "model" => "acme/fast"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)
    {:ok, dir: dir}
  end

  test "a lost session is handed the thread after a turn whose model switch failed", %{dir: dir} do
    assert turn("m0", "acme/smart", "which model", "max") ==
             {"completed", "model: acme/smart at max"}

    # The agent loses its sessions with the runtime.
    File.write!(Path.join(dir, "grok.lost"), "")
    [{pid, _}] = Registry.lookup(HalC2.Acp.Registry, @tid)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}

    # The new session will not switch to this model: the turn is never sent.
    assert {"failed", ""} = turn("m1", "acme/broken", "try the broken model", nil)

    assert turn("m2", "acme/fast", "which model", "low") ==
             {"completed", "model: acme/fast at low with 1 earlier turns"}
  end

  test "a lost session is handed the thread after a failed switch and a stopped session",
       %{dir: dir} do
    assert {"completed", _} = turn("m0", "acme/smart", "which model", "low")
    assert {"failed", ""} = turn("m1", "acme/broken", "try the broken model", nil)
    assert {"completed", _} = turn("m2", "acme/smart", "which model", "low")

    # The agent loses its sessions with the runtime.
    File.write!(Path.join(dir, "grok.lost"), "")
    [{pid, _}] = Registry.lookup(HalC2.Acp.Registry, @tid)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}

    # The new session will not switch to this model: the turn is never sent.
    assert {"failed", ""} = turn("m3", "acme/broken", "try the broken model", nil)

    # "Stop session" before the next turn.
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "provider-session.detach",
        "threadId" => @tid,
        "providerSessionId" => HalC2.Orchestration.Entities.provider_session_id("grok", @tid)
      })

    assert turn("m4", "acme/fast", "which model", "low") ==
             {"completed", "model: acme/fast at low with 2 earlier turns"}
  end

  # The agent took the model and then answered the switch with an error, so the model the
  # session had before is not the one it is on (upstream's failed `setModel`).
  test "switching back to a model after a failed switch away from it applies it again" do
    assert turn("m0", "acme/fast", "which model", nil) ==
             {"completed", "model: acme/fast at medium"}

    assert {"failed", ""} = turn("m1", "acme/taken", "try the taken model", nil)

    # The session goes on and has read m0; only m1, which it never got, goes along.
    assert turn("m2", "acme/fast", "which model", nil) ==
             {"completed", "model: acme/fast at medium with 0 earlier turns"}
  end

  # The prompt that was to hand the new session the thread never reached it: the agent
  # exited first. The run began a turn and failed, so its conversation is unconfirmed
  # (`HalC2.Orchestration.Handoff`'s `new_conversation`) and the next turn opens another
  # session with the thread rather than resuming that empty one.
  test "a lost session is handed the thread after the agent exited before the prompt",
       %{dir: dir} do
    assert turn("m0", "acme/smart", "which model", "max") ==
             {"completed", "model: acme/smart at max"}

    File.write!(Path.join(dir, "grok.lost"), "")
    [{pid, _}] = Registry.lookup(HalC2.Acp.Registry, @tid)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}

    File.write!(Path.join(dir, "grok.crash"), "")
    assert {"failed", ""} = turn("m1", "acme/smart", "which model", "max")

    assert {"completed", "model: acme/fast at low with " <> _} =
             turn("m2", "acme/fast", "which model", "low")
  end

  defp turn(id, model, text, level) do
    options = if level, do: [%{"id" => "reasoningEffort", "value" => level}], else: []

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => id,
        "text" => text,
        "modelSelection" => %{"instanceId" => "grok", "model" => model, "options" => options}
      })

    await_turn(id)
  end

  defp await_turn(id) do
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))
    run = state |> StreamState.list("run") |> Enum.find(&(&1["userMessageId"] == id))

    if run && run["status"] in ~w(completed failed) do
      text =
        state
        |> StreamState.list("message")
        |> Enum.filter(&(&1["role"] == "assistant" and &1["runId"] == run["id"]))
        |> Enum.map_join(&(&1["text"] || ""))

      {run["status"], text}
    else
      receive do
        {:hal_c2_stream, @tid, _} -> await_turn(id)
      after
        10_000 -> flunk("turn #{id} did not finish")
      end
    end
  end
end
