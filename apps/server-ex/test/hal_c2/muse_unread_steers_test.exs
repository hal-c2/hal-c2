defmodule HalC2.MuseUnreadSteersTest do
  import HalC2.Test.Shell, only: [sh: 1]
  # hal-c2#3469: Muse queues a steer until its turn takes it in, and a turn that fails
  # before that drops it, as a stopped one does (hal-c2#3340). The failed turn quotes each
  # steer Muse never took in, and only those. Driven through the fake `muse serve`, whose
  # waiting turn fails on SIGUSR1.
  use ExUnit.Case, async: false

  alias HalC2.{Orchestration, StreamState}

  @moduletag :tmp_dir
  @tid "muse-unread-thread"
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

    {:ok, %{work: work, fake: Path.join(dir, "fake-muse")}}
  end

  test "a failed turn quotes the steers Muse never took in", context do
    muse(context.fake, %{"queueSteers" => true})
    start_turn(context.work)
    steer("use the staging database")
    fail(context.fake)

    assert [notice] = notices()
    assert notice["title"] == "Muse Code never read your steer"

    assert notice["message"] ==
             ~s(The turn failed before Muse Code read "use the staging database". ) <>
               "Send it again if you still need it."
  end

  test "a failed turn whose steers Muse took in says nothing of them", context do
    muse(context.fake, %{})
    start_turn(context.work)
    steer("read this one")
    await(&Enum.any?(messages(&1), fn m -> m["text"] == "steered: read this one" end))
    fail(context.fake)

    assert notices() == []
  end

  # The turn says it is working, then waits twice: the first wait takes a steer in (or,
  # with "queueSteers", keeps it queued), and either fails on SIGUSR1.
  defp muse(fake, config) do
    File.mkdir_p!(Path.join(fake, "bin"))

    turns = [
      %{
        "match" => "wait",
        "steps" => [
          %{"text" => "Working on it."},
          %{"waitInterrupt" => true},
          %{"waitInterrupt" => true}
        ]
      }
    ]

    File.write!(
      Path.join(fake, "config.json"),
      JSON.encode!(Map.put(config, "turns", turns))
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
  end

  defp start_turn(work) do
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
    {:ok, _} = Orchestration.dispatch(message("m1", "wait for me", "queue_after_active"))
    await(&Enum.any?(messages(&1), fn m -> m["text"] == "Working on it." end))
  end

  # Muse accepts the steer before the dispatch returns.
  defp steer(text) do
    id = "m#{System.unique_integer([:positive])}"
    {:ok, _} = Orchestration.dispatch(message(id, text, "start_immediately"))
  end

  # The fake's thread host ends its waiting turn failed.
  defp fail(fake) do
    log = File.read!(Path.join(fake, "log.jsonl"))

    %{"pid" => pid} =
      for %{"start" => %{"argv" => argv} = start} <- HalC2.Test.Jsonl.decode(log),
          "--disable-write" not in argv,
          reduce: nil,
          do: (_ -> start)

    {_, 0} = System.cmd("kill", ["-USR1", "#{pid}"])
    await(&Enum.any?(StreamState.list(&1, "run"), fn run -> run["status"] == "failed" end))
  end

  defp message(id, text, mode) do
    %{
      "type" => "message.dispatch",
      "threadId" => @tid,
      "messageId" => id,
      "text" => text,
      "attachments" => [],
      "modelSelection" => %{"instanceId" => "muse", "model" => "fake/one"},
      "dispatchMode" => %{"type" => mode},
      "deliveryIntent" => "auto"
    }
  end

  defp notices do
    for item <- StreamState.list(state(), "turn-item"),
        item["type"] == "system_notice",
        String.starts_with?(item["title"] || "", "Muse Code never read"),
        do: item
  end

  defp messages(state), do: StreamState.list(state, "message")

  defp state, do: HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))

  defp await(done?) do
    state = state()

    if done?.(state) do
      state
    else
      receive do
        {:hal_c2_stream, @tid, _} -> await(done?)
      after
        15_000 -> flunk("the thread never got there")
      end
    end
  end
end
