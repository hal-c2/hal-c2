defmodule HalC2.ClaudePdfTest do
  # A PDF attached to a message reaches Claude as a document while the conversation has
  # room for it (`HalC2.Claude.ConversationLoad`), whatever became of the conversation
  # since: a restart, a rewind, a fork, a compaction, `/clear`.
  use ExUnit.Case, async: false

  alias HalC2.StreamState
  alias HalC2.Test.{Mc, Pdf}
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Build"
  @mib 1024 * 1024

  setup %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()
      |> World.log_claude_blocks()
      |> World.launch_on(@thread, "claudeAgent", "hello")

    World.await_latest_run(context, @thread, "completed")
    {:ok, world: context}
  end

  test "a document is sent once, and counts in the turns after it", %{world: world} do
    assert sent(world, "read this", 60) == 1
    assert sent(world, "what does it say?") == 0
    assert load(world)["pages"] == 60

    assert sent(world, "and this", 41) == 0
    assert said(world) =~ ~r/\[Attached file "spec\.pdf" is saved at: .+\]/
    assert load(world)["pages"] == 60

    assert sent(world, "and this", 40) == 1
    assert load(world)["pages"] == 100
  end

  test "a restart of Claude or of the MC forgets nothing", %{world: world} do
    assert sent(world, "read this", 60) == 1
    release(world)
    assert sent(world, "and this", 60) == 0

    world = Mc.restart(world.mc) |> then(&%{world | mc: &1})
    assert sent(world, "and this", 60) == 0
    assert load(world)["pages"] == 60
  end

  test "a rewind drops the documents of the turns it undoes", %{world: world} do
    assert sent(world, "read this", 60) == 1
    assert sent(world, "and this", 30) == 1

    rewind(world, 2)
    assert sent(world, "once more", 41) == 0
    assert sent(world, "once more", 40) == 1

    rewind(world, 1)
    assert sent(world, "from the start", 100) == 1
  end

  test "a fork holds what its source did at that turn", %{world: world} do
    assert sent(world, "read this", 60) == 1
    assert sent(world, "and this", 30) == 1

    world = World.fork(world, @thread, 2, "Fork")
    assert {:ok, _} = world.reply
    assert sent(world, "and this", 41, "Fork") == 0
    assert sent(world, "and this", 40, "Fork") == 1
    # The source goes on with its own.
    assert load(world)["pages"] == 90
  end

  test "Claude instances on one home share what the conversation holds", %{
    world: world,
    tmp_dir: dir
  } do
    home = Path.join(dir, "claude-home")
    File.mkdir_p!(home)

    World.update_settings(world, %{
      "providerInstances" =>
        for(
          id <- ~w(work personal),
          into: %{},
          do:
            {id,
             %{"driver" => "claudeAgent", "enabled" => true, "config" => %{"homePath" => home}}}
        )
    })

    world = World.launch_on(world, "Shared", "work", "hello")
    World.await_latest_run(world, "Shared", "completed")
    assert sent(world, "read this", 60, "Shared") == 1

    assert {:ok, _} =
             HalC2.Orchestration.dispatch(%{
               "type" => "provider.switch",
               "commandId" => "switch",
               "threadId" => World.thread_id(world, "Shared"),
               "modelSelection" => %{"instanceId" => "personal", "model" => "sonnet"}
             })

    assert sent(world, "and this", 41, "Shared") == 0
    assert World.latest_run(world, "Shared")["providerInstanceId"] == "personal"
    # Both messages went to one Claude session.
    assert [session, session] =
             world |> World.claude_messages() |> Enum.take(-2) |> Enum.map(& &1["session"])

    assert sent(world, "and this", 40, "Shared") == 1
  end

  test "a compaction and /clear make room", %{world: world} do
    assert sent(world, "read this", 100) == 1
    assert sent(world, "and this", 100) == 0

    sent(world, "/compact")
    assert load(world)["pages"] == 0
    assert sent(world, "again", 100) == 1

    sent(world, "/clear")
    assert load(world)["pages"] == 0
    assert sent(world, "again", 100) == 1

    # Back in the conversation it cleared, after the compaction.
    rewind(world, 5)
    assert sent(world, "and this", 1) == 0
  end

  test "a steer's document counts in the turn it joins", %{world: world} do
    World.post_message(world, @thread, "answer halfway", %{"attachments" => [pdf(60)]})
    World.await_latest_run(world, @thread, "running")

    # The second one ends the turn, answered.
    for {text, pages} <- [{"and this, and keep going", 41}, {"and this", 40}] do
      World.post_message(world, @thread, text, %{
        "attachments" => [pdf(pages)],
        "dispatchMode" => %{"type" => "steer_active"}
      })
    end

    World.await_latest_run(world, @thread, "completed")
    assert [_hello, first, second, third] = World.claude_messages(world)
    assert Enum.map([first, second, third], &documents/1) == [1, 0, 1]
    assert load(world)["pages"] == 100
  end

  test "a message Claude never took leaves nothing in the conversation", %{world: world} do
    release(world)
    System.put_env("FAKE_CLAUDE_EXIT_ON_PROMPT", "1")
    World.post_message(world, @thread, "read this", %{"attachments" => [pdf(60)]})
    World.await_latest_run(world, @thread, "failed")
    System.delete_env("FAKE_CLAUDE_EXIT_ON_PROMPT")
    assert load(world)["pages"] == 0

    assert sent(world, "read this", 100) == 1
  after
    System.delete_env("FAKE_CLAUDE_EXIT_ON_PROMPT")
  end

  test "a conversation from before loads were recorded counts its images", %{world: world} do
    World.post_message(world, @thread, "look", %{"attachments" => pictures(2)})
    World.await_latest_run(world, @thread, "completed")
    release(world)
    unrecord(world, 1..2)
    assert load(world) == nil

    World.post_message(world, @thread, "read this", %{"attachments" => [large(19)]})
    World.await_latest_run(world, @thread, "completed")
    assert documents(List.last(World.claude_messages(world))) == 0
    assert load(world)["bytes"] in (10 * @mib)..(11 * @mib)
  end

  test "images sent by an older MC, after a downgrade, count with what was recorded before", %{
    world: world
  } do
    assert sent(world, "read this", 3) == 1
    World.post_message(world, @thread, "look", %{"attachments" => pictures(2)})
    World.await_latest_run(world, @thread, "completed")
    release(world)
    unrecord(world, [3])

    World.post_message(world, @thread, "read this", %{"attachments" => [large(19)]})
    World.await_latest_run(world, @thread, "completed")
    assert documents(List.last(World.claude_messages(world))) == 0
    assert %{"pages" => 3, "bytes" => bytes} = load(world)
    assert bytes in (10 * @mib)..(11 * @mib)
  end

  test "a turn that ran through an upgrade counts the images it had sent", %{world: world} do
    World.post_message(world, @thread, "answer halfway", %{"attachments" => pictures(2)})
    World.await_latest_run(world, @thread, "running")
    unrecord(world, [2])
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(world, @thread))
    :sys.replace_state(pid, &%{&1 | turn: Map.delete(&1.turn, :load)})

    # The steer's own image counts once, though it is in the thread by then.
    World.post_message(world, @thread, "and this", %{
      "attachments" => pictures(1) ++ [large(15)],
      "dispatchMode" => %{"type" => "steer_active"}
    })

    World.await_latest_run(world, @thread, "completed")
    assert documents(List.last(World.claude_messages(world))) == 0
    assert load(world)["bytes"] in (16 * @mib)..(17 * @mib)
  end

  # How many documents came with a message carrying a PDF of `pages`, once it is answered.
  defp sent(world, text, pages \\ nil, title \\ @thread) do
    before = length(World.claude_messages(world))
    attachments = if pages, do: [pdf(pages)], else: []
    World.post_message(world, title, text, %{"attachments" => attachments})
    World.await_latest_run(world, title, "completed")
    assert [message] = Enum.drop(World.claude_messages(world), before)
    documents(message)
  end

  defp documents(message), do: Enum.count(message["blocks"], &(&1["type"] == "document"))

  defp said(world),
    do: Enum.map_join(List.last(World.claude_messages(world))["blocks"], & &1["text"])

  defp pdf(pages), do: World.upload("spec.pdf", "application/pdf", Pdf.bytes(pages))

  defp large(mib),
    do: World.upload("spec.pdf", "application/pdf", Pdf.bytes(1, size: mib * @mib))

  # Images of 4 MiB, 5.3 in base64, of bytes no compression makes smaller.
  defp pictures(count) do
    for n <- 1..count,
        do: World.upload("#{n}.png", "image/png", :crypto.strong_rand_bytes(4 * @mib))
  end

  # Leaves the turns of the runs `ordinals` as an MC from before loads were recorded does.
  defp unrecord(world, ordinals) do
    HalC2.Streams.transact(World.thread_id(world, @thread), :thread, fn stream ->
      {for(
         %{"id" => id, "ordinal" => ordinal} <- StreamState.list(stream, "provider-turn"),
         ordinal in ordinals,
         do:
           HalC2.Orchestration.upsert(
             stream,
             "provider-turn",
             id,
             &Map.delete(&1, "conversationLoad")
           )
       ), :ok}
    end)
  end

  # What the thread's latest turn says the conversation holds.
  defp load(world) do
    world
    |> World.stream(@thread)
    |> StreamState.list("provider-turn")
    |> Enum.max_by(& &1["ordinal"])
    |> Map.get("conversationLoad")
  end

  defp rewind(world, ordinal) do
    assert {:ok, _} =
             World.rollback(world, @thread, ordinal, %{"restoreFiles" => false}).reply
  end

  # The idle sweep lets go of the thread's Claude process.
  defp release(world) do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(world, @thread))
    ref = Process.monitor(pid)
    :ok = GenServer.call(pid, :release)
    assert_receive {:DOWN, ^ref, :process, _, _}, HalC2.Test.Wait.ms()
  end
end
