defmodule HalC2.MuseModelSwitchTest do
  import HalC2.Test.Shell, only: [sh: 1]
  # A session Muse lost is handed the thread by the first turn that reaches Muse, not
  # by one whose model switch failed (HalC2.AcpModelSwitchPropTest found it in ACP).
  use ExUnit.Case, async: false

  alias HalC2.{Orchestration, StreamState}

  @moduletag :tmp_dir
  @tid "muse-switch-thread"
  @fake Path.expand("../support/fake_muse_msp.py", __DIR__)

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, dir)

    on_exit(fn ->
      HalC2.Acp.forget("muse")
      if previous, do: Application.put_env(:hal_c2, :home, previous)
    end)

    work = Path.join(dir, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(HalC2.Orchestration.TurnWatch)
    start_supervised!({Registry, keys: :unique, name: HalC2.Muse.Registry})

    for {name, id} <- [
          {HalC2.Codex.Registry, :codex},
          {HalC2.Claude.Registry, :claude},
          {HalC2.Acp.Registry, :acp},
          {HalC2.Pi.Registry, :pi}
        ],
        do: start_supervised!({Registry, keys: :unique, name: name}, id: id)

    start_supervised!({DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one})
    start_supervised!(HalC2.Settings)
    HalC2.Acp.forget("muse")

    fake = Path.join(dir, "fake-muse")
    File.mkdir_p!(Path.join(fake, "bin"))

    File.write!(
      Path.join(fake, "config.json"),
      JSON.encode!(%{"refuseModels" => ["fake/broken"]})
    )

    bin = Path.join([fake, "bin", "muse"])

    File.write!(
      bin,
      "#!/bin/sh\nexport FAKE_DIR=#{sh(fake)}\nexec python3 -u #{sh(@fake)} \"$@\"\n"
    )

    File.chmod!(bin, 0o755)

    {:ok, _} =
      HalC2.Settings.put(
        %{"providers" => %{"muse" => %{"enabled" => true, "binaryPath" => bin}}},
        elem(HalC2.Settings.get(), 1)
      )

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "Muse",
        "modelSelection" => %{"instanceId" => "muse", "model" => "fake/one"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)
    {:ok, fake: fake}
  end

  test "a lost session is handed the thread after a turn whose model switch failed",
       %{fake: fake} do
    assert {"completed", _} = turn("m1", "fake/one", "remember the walrus")

    # Muse loses its sessions, with the runtime that had one open.
    File.rm_rf!(Path.join(fake, "sessions"))
    kill_runtime()

    assert {"failed", ""} = turn("m2", "fake/broken", "try the broken model")
    assert {"completed", reply} = turn("m3", "fake/one", "what was it")
    assert reply =~ "remember the walrus"
  end

  # hal-c2#4185: Muse refused the model before the turn was sent, so it has not read it.
  test "a message whose model switch failed goes along with the next one, once",
       %{fake: fake} do
    assert {"completed", _} = turn("m1", "fake/one", "remember the walrus")
    assert {"failed", ""} = turn("m2", "fake/broken", "never sent")
    refute sent(fake) =~ "never sent"

    assert {"completed", _} = turn("m3", "fake/one", "what was it")
    assert [_before, told] = String.split(sent(fake), "never sent")
    assert told =~ "what was it"

    assert {"completed", _} = turn("m4", "fake/one", "and now")
    assert [_before, _after] = String.split(sent(fake), "never sent")
  end

  # Muse answered the turn's start with a refusal, so it has not read the message either.
  test "a message Muse refused goes along with the next one, once", %{fake: fake} do
    assert {"completed", _} = turn("m1", "fake/one", "remember the walrus")

    config(fake, %{"refuseStart" => %{"message" => "The session is busy."}})
    assert {"failed", ""} = turn("m2", "fake/one", "refused one")
    assert run("m2")["unsent"] == true
    asked = length(starts(fake))

    config(fake, %{})
    assert {"completed", _} = turn("m3", "fake/one", "what was it")
    assert [told] = Enum.drop(starts(fake), asked)
    assert [_before, after_it] = String.split(told, "refused one")
    assert after_it =~ "what was it"

    assert {"completed", _} = turn("m4", "fake/one", "and now")
    assert [_, last] = Enum.drop(starts(fake), asked)
    refute last =~ "refused one"
  end

  # An internal error says nothing of whether Muse took the turn: told again, it could
  # do the work twice.
  test "a message Muse may have read is not told again", %{fake: fake} do
    assert {"completed", _} = turn("m1", "fake/one", "remember the walrus")

    config(fake, %{"refuseStart" => %{"message" => "Internal error", "code" => -32603}})
    assert {"failed", ""} = turn("m2", "fake/one", "refused one")
    refute run("m2")["unsent"]
    asked = length(starts(fake))

    config(fake, %{})
    assert {"completed", _} = turn("m3", "fake/one", "what was it")
    assert [told] = Enum.drop(starts(fake), asked)
    refute told =~ "refused one"
  end

  # HalC2.AcpModelSwitchPropTest found it in ACP: "Stop session" took the runtime that
  # still owed the new session the thread, and the next turn resumed that session.
  test "a lost session is handed the thread after a failed switch and a stopped session",
       %{fake: fake} do
    assert {"completed", _} = turn("m1", "fake/one", "remember the walrus")

    File.rm_rf!(Path.join(fake, "sessions"))
    kill_runtime()

    assert {"failed", ""} = turn("m2", "fake/broken", "try the broken model")

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "provider-session.detach",
        "threadId" => @tid,
        "providerSessionId" => HalC2.Orchestration.Entities.provider_session_id("muse", @tid)
      })

    assert {"completed", reply} = turn("m3", "fake/one", "what was it")
    assert reply =~ "remember the walrus"
  end

  # Muse has the session and tells nothing of a turn in it: one started there never ends.
  test "a session Muse cannot show is left for one that is handed the thread, and never gone back to",
       %{fake: fake} do
    assert {"completed", _} = turn("m1", "fake/one", "remember the walrus")
    config(fake, %{"noView" => "session/resume", "refuseModels" => ["fake/broken"]})
    kill_runtime()

    assert {"failed", ""} = turn("m2", "fake/broken", "try the broken model")
    assert {"completed", reply} = turn("m3", "fake/one", "what was it")
    assert reply =~ "remember the walrus"
  end

  test "a session Muse starts and cannot show fails the turn, not the next", %{fake: fake} do
    config(fake, %{"noView" => "session/start"})
    assert {"failed", ""} = turn("m1", "fake/one", "remember the walrus")
    assert run("m1")["failure"] =~ "cannot show what goes on"

    config(fake, %{})
    assert {"completed", _} = turn("m2", "fake/one", "hello again")
  end

  defp config(fake, config),
    do: File.write!(Path.join(fake, "config.json"), JSON.encode!(config))

  defp kill_runtime do
    [{pid, _}] = Registry.lookup(HalC2.Muse.Registry, @tid)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}
  end

  defp run(message) do
    HalC2.Streams.ensure(@tid)
    |> HalC2.Streams.Server.state()
    |> StreamState.list("run")
    |> Enum.find(&(&1["userMessageId"] == message))
  end

  # What Muse was asked to start turns with, those it refused too.
  defp sent(fake), do: Enum.join(starts(fake), "\n")

  defp starts(fake) do
    Path.join(fake, "log.jsonl")
    |> File.read!()
    |> HalC2.Test.Jsonl.decode()
    |> Enum.filter(&(get_in(&1, ["recv", "method"]) == "turn/start"))
    |> Enum.map(&JSON.encode!(get_in(&1, ["recv", "params", "input"])))
  end

  defp turn(id, model, text) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => id,
        "text" => text,
        "attachments" => [],
        "modelSelection" => %{"instanceId" => "muse", "model" => model},
        "dispatchMode" => %{"type" => "queue_after_active"},
        "deliveryIntent" => "auto"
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
        15_000 -> flunk("turn #{id} did not finish")
      end
    end
  end
end
