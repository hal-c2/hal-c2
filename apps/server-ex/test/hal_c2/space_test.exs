defmodule HalC2.SpaceTest do
  # The commands of `HalC2.Space` on a real store and streams. The scenarios in
  # `features/space/pages.feature` cover the same ground through the RPCs; these pin
  # the edges: what each refusal leaves, what a delete takes with it, and that a
  # block placed between others is the only block written.
  use ExUnit.Case

  alias HalC2.{Space, Streams}
  alias HalC2.Space.{Blocks, Decks, ImageFile, Images, Markdown, Order, PageAgent, Sites}

  # A one-pixel PNG, as a client sends an image inline.
  @image %{
    "type" => "image",
    "name" => "sketch.png",
    "mimeType" => "image/png",
    "sizeBytes" => 68,
    "dataUrl" =>
      "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAAC0lEQVR42mNkAAIAAAoAAv/lxKUAAAAASUVORK5CYII="
  }

  @moduletag :tmp_dir
  setup %{tmp_dir: dir} do
    # Images go to the home's attachments: this test's own, not what another left set.
    home = Application.get_env(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, dir)
    on_exit(fn -> Application.put_env(:hal_c2, :home, home) end)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    {:ok, space} = Space.create("Research")
    %{space: space["id"]}
  end

  defp page!(space, title, parent \\ nil) do
    {:ok, page} = Space.create_page(space, title, parent)
    page["id"]
  end

  defp block!(space, page, text, kind \\ "paragraph", after_id \\ :last) do
    {:ok, block} = Space.insert_block(space, page, %{"kind" => kind, "text" => text}, after_id)
    block["id"]
  end

  # What `HalC2.Space.Schedule.remove/2` does to the page, with no scheduler to ask.
  defp remove_update!(space, page_id) do
    {:ok, _} =
      Space.transact(space, fn state ->
        specs =
          case Enum.find(Space.Blocks.of_page(state, page_id), &(&1["kind"] == "generated")) do
            nil -> []
            block -> Space.written(state, block["text"])
          end

        released = Space.Blocks.release_generated(state, page_id, specs, %{"type" => "schedule"})
        {[{"page", page_id, %{"s" => %{"schedule" => nil}}} | released], {:ok, nil}}
      end)
  end

  defp texts(space, page) do
    {:ok, %{blocks: blocks}} = Space.page(space, page)
    Enum.map(blocks, & &1["text"])
  end

  defp page_agent(space, page),
    do: HalC2.StreamState.get(Streams.state(Space.stream_id(space)), "pageAgent")[page]

  defp await_page_agent(stream, page, status) do
    case HalC2.StreamState.get(Streams.state(stream), "pageAgent")[page] do
      %{"status" => ^status} ->
        :ok

      _ ->
        receive do
          {:hal_c2_stream, ^stream, _} -> await_page_agent(stream, page, status)
        after
          5_000 -> flunk("the page's agent never said #{status}")
        end
    end
  end

  describe "the agent asked on a page" do
    # A second stop found the first still waiting for the run, and wrote an empty patch
    # that took the Space's stream down.
    test "stopping twice while its run ends leaves the page saying stopping", %{space: space} do
      page = page!(space, "Roadmap")
      test = self()

      launch = fn %{"threadId" => thread} ->
        run = %{"id" => "run", "threadId" => thread, "ordinal" => 1, "status" => "running"}

        Streams.transact(thread, :thread, fn _ ->
          {[
             {"thread", thread, HalC2.Patch.diff(nil, %{"id" => thread})},
             {"run", "run", HalC2.Patch.diff(nil, run)}
           ], :ok}
        end)

        send(test, :launched)
        {:ok, %{}}
      end

      Application.put_env(:hal_c2, :page_agent_launch, launch)
      on_exit(fn -> Application.delete_env(:hal_c2, :page_agent_launch) end)

      target = fn _ ->
        {:ok, %{project_id: nil, model: nil, runtime_mode: nil, interaction_mode: nil}}
      end

      {:ok, _} = Space.PageAgent.ask(space, page, "tidy", %{}, target)
      assert_receive :launched

      assert {:ok, %{"status" => "stopping"}} = Space.stop_page_agent(space, page)
      assert {:ok, %{"status" => "stopping"}} = Space.stop_page_agent(space, page)
    end

    test "a preview comment over the limit refuses the ask, and nothing is recorded",
         %{space: space} do
      page = page!(space, "Roadmap")
      test = self()

      launch = fn input ->
        send(test, {:launched, input})
        receive do: (:never -> {:ok, nil})
      end

      Application.put_env(:hal_c2, :page_agent_launch, launch)
      on_exit(fn -> Application.delete_env(:hal_c2, :page_agent_launch) end)

      target = fn _ ->
        {:ok, %{project_id: nil, model: nil, runtime_mode: nil, interaction_mode: nil}}
      end

      ask = fn comment ->
        record = %{"contextId" => "a1", "kind" => "preview-annotation", "comment" => comment}
        choices = %{"context" => %{"version" => 1, "records" => [record]}}
        Space.PageAgent.ask(space, page, "tidy", choices, target)
      end

      assert ask.(String.duplicate("a", 7_999) <> "😀") ==
               {:error, :invalid,
                "A preview annotation's comment can be at most 8,000 characters."}

      # As is any other kind's (#3785).
      excerpt = %{
        "contextId" => "t1",
        "kind" => "terminal",
        "text" => String.duplicate("a", 64_001)
      }

      choices = %{"context" => %{"version" => 1, "records" => [excerpt]}}

      assert Space.PageAgent.ask(space, page, "tidy", choices, target) ==
               {:error, :invalid, "A terminal excerpt's text can be at most 64,000 characters."}

      refute_received {:launched, _}

      # Nothing was recorded on the page, so it is free for the ask at the limit.
      assert {:ok, _} = ask.(String.duplicate("a", 7_998) <> "😀")
      assert_receive {:launched, _}
    end

    test "what the page's prompt chose reaches the thread, and a refused ask keeps no image",
         %{space: space, tmp_dir: dir} do
      page = page!(space, "Roadmap")
      test = self()
      home = Application.get_env(:hal_c2, :home)
      Application.put_env(:hal_c2, :home, dir)
      # The launch waits, so the page's agent is still at work for the second ask.
      Application.put_env(:hal_c2, :page_agent_launch, fn input ->
        send(test, {:launched, input})
        receive do: (:never -> {:ok, nil})
      end)

      on_exit(fn ->
        Application.put_env(:hal_c2, :home, home)
        Application.delete_env(:hal_c2, :page_agent_launch)
      end)

      target = fn choices ->
        {:ok,
         %{
           project_id: "shop",
           model: choices["modelSelection"],
           runtime_mode: choices["runtimeMode"],
           interaction_mode: choices["interactionMode"]
         }}
      end

      file = %{"type" => "file", "id" => "pending-x", "name" => "notes.pdf", "sizeBytes" => 3}
      context = %{"version" => 1, "records" => [%{"kind" => "skill", "contextId" => "c1"}]}

      choices = %{
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "runtimeMode" => "approval-required",
        "interactionMode" => "plan",
        "attachments" => [@image, file],
        "context" => context
      }

      {:ok, _} = Space.PageAgent.ask(space, page, "tidy", choices, target)
      assert_receive {:launched, input}

      assert %{
               "modelSelection" => %{"model" => "gpt-5.4"},
               "runtimeMode" => "approval-required",
               "interactionMode" => "plan",
               "initialMessage" => %{
                 "attachments" => [saved, ^file],
                 "context" => ^context
               }
             } = input

      assert %{"name" => "sketch.png", "sizeBytes" => 68} = saved
      assert HalC2.Attachments.path(saved)
      kept = Path.wildcard(Path.join(HalC2.Attachments.dir(), "*"))

      # The page's agent is at work, so a second ask is refused, and its image with it.
      assert {:error, :invalid, _} =
               Space.PageAgent.ask(space, page, "again", %{"attachments" => [@image]}, target)

      assert Path.wildcard(Path.join(HalC2.Attachments.dir(), "*")) == kept
    end

    test "an ask whose thread cannot start keeps no image", %{space: space, tmp_dir: dir} do
      page = page!(space, "Roadmap")
      home = Application.get_env(:hal_c2, :home)
      Application.put_env(:hal_c2, :home, dir)
      Application.put_env(:hal_c2, :page_agent_launch, fn _ -> {:error, "No provider."} end)

      on_exit(fn ->
        Application.put_env(:hal_c2, :home, home)
        Application.delete_env(:hal_c2, :page_agent_launch)
      end)

      target = fn _ ->
        {:ok, %{project_id: nil, model: nil, runtime_mode: nil, interaction_mode: nil}}
      end

      stream = Space.stream_id(space)
      :ok = Streams.subscribe(stream, self(), nil)
      {:ok, _} = Space.PageAgent.ask(space, page, "tidy", %{"attachments" => [@image]}, target)
      await_page_agent(stream, page, "failed")

      assert Path.wildcard(Path.join(HalC2.Attachments.dir(), "*")) == []
    end

    # The MC listens before its reconciliation runs, so an ask can come in between, with
    # its launch still writing the thread: the reconciliation took it for one a crash lost,
    # said the agent failed and deleted its image. Going by the clock instead left an ask
    # lost after the clock was pulled back working for good, and its page with it.
    test "the reconciliation settles the asks of earlier starts, whatever the clock says",
         %{space: space, tmp_dir: dir} do
      page = page!(space, "Roadmap")
      test = self()
      home = Application.get_env(:hal_c2, :home)
      Application.put_env(:hal_c2, :home, dir)

      Application.put_env(:hal_c2, :page_agent_launch, fn _ ->
        send(test, :launching)
        receive do: (:never -> {:ok, nil})
      end)

      on_exit(fn ->
        Application.put_env(:hal_c2, :home, home)
        Application.delete_env(:hal_c2, :page_agent_launch)
        :persistent_term.erase({Space.PageAgent, :boot})
      end)

      target = fn _ ->
        {:ok, %{project_id: nil, model: nil, runtime_mode: nil, interaction_mode: nil}}
      end

      Space.PageAgent.boot()
      {:ok, _} = Space.PageAgent.ask(space, page, "tidy", %{"attachments" => [@image]}, target)
      assert_receive :launching
      saved = Path.wildcard(Path.join(HalC2.Attachments.dir(), "*"))

      :ok = Space.PageAgent.reconcile()

      assert %{"status" => "running"} = page_agent(space, page)
      assert saved != []
      assert Path.wildcard(Path.join(HalC2.Attachments.dir(), "*")) == saved

      # The MC goes down with the launch, and comes back with its clock a day behind.
      {:ok, _} =
        Space.transact(space, fn state ->
          agent = HalC2.StreamState.get(state, "pageAgent")[page]
          later = DateTime.utc_now() |> DateTime.add(1, :day) |> DateTime.to_iso8601()

          {[{"pageAgent", page, HalC2.Patch.diff(agent, %{agent | "startedAt" => later})}],
           {:ok, nil}}
        end)

      Space.PageAgent.boot()
      :ok = Space.PageAgent.reconcile()

      assert %{"status" => "failed"} = page_agent(space, page)
      assert Path.wildcard(Path.join(HalC2.Attachments.dir(), "*")) == []
    end
  end

  describe "the agent asked from a comment or on a deck" do
    # Launches go to the test and stay open, so an agent asked is still at work.
    setup do
      test = self()

      Application.put_env(:hal_c2, :page_agent_launch, fn input ->
        send(test, {:launched, input})
        receive do: (:never -> {:ok, nil})
      end)

      on_exit(fn -> Application.delete_env(:hal_c2, :page_agent_launch) end)

      where = %{project_id: nil, model: nil, runtime_mode: nil, interaction_mode: nil}
      %{target: fn _ -> {:ok, where} end}
    end

    test "only words after a leading @agent ask one" do
      for body <- ["@agent reword this", "  @Agent, reword", "@agent"],
          do: assert(Space.PageAgent.asks?(body))

      for body <- ["reword this", "ask @agent", "@agents reword", "mail@agent", "", nil],
          do: refute(Space.PageAgent.asks?(body))
    end

    test "the comment and the ask are one step, and the agent is told which to answer", ctx do
      page = page!(ctx.space, "Roadmap")
      block = block!(ctx.space, page, "Draft")
      seq = Streams.sequence(Space.stream_id(ctx.space))
      body = "@agent reword this"

      assert {:ok, comment} =
               PageAgent.ask_in_comment(ctx.space, page, block, body, Space.user(), ctx.target)

      assert %{"body" => ^body, "blockId" => ^block, "resolvedAt" => nil} = comment
      assert Streams.sequence(Space.stream_id(ctx.space)) == seq + 2

      assert %{"status" => "running", "request" => "reword this", "commentId" => id} =
               page_agent(ctx.space, page)

      assert id == comment["id"]
      assert_receive {:launched, %{"spacePage" => asked_on, "initialMessage" => message}}
      assert asked_on == %{"spaceId" => ctx.space, "pageId" => page}
      assert String.starts_with?(message["text"], "reword this\n\n")

      for known <- [
            "(commentId #{id}) on the block #{block}, which reads:\n\nDraft\n\n",
            "hal_c2_page_comment_reply",
            "(pageId #{page})"
          ],
          do: assert(message["text"] =~ known)
    end

    test "an ask that is refused leaves no comment waiting for an agent", ctx do
      page = page!(ctx.space, "Roadmap")

      ask =
        &PageAgent.ask_in_comment(ctx.space, page, &1, &2, Space.user(), ctx.target)

      none = fn -> Space.page(ctx.space, page) |> elem(1) |> Map.fetch!(:comments) end

      assert {:error, :invalid, "Say what the agent should do."} = ask.(nil, " @agent ")
      assert {:error, :not_found, _} = ask.("elsewhere", "@agent reword this")
      assert none.() == []

      {:ok, _} = PageAgent.ask(ctx.space, page, "tidy", %{}, ctx.target)
      assert {:error, :invalid, "An agent is already working" <> _} = ask.(nil, "@agent reword")
      assert none.() == []
      assert page_agent(ctx.space, page)["request"] == "tidy"

      {:ok, _} = Space.trash_page(ctx.space, page)
      assert {:error, :trashed, _} = ask.(nil, "@agent reword this")
    end

    test "a deck has one agent at a time, noted as it edits and gone with the deck", ctx do
      {:ok, %{"id" => deck}} = Space.create_deck(ctx.space, "Launch")
      ask = &PageAgent.ask_deck(ctx.space, deck, &1, %{}, ctx.target)

      assert {:ok, %{"deckId" => ^deck, "threadId" => thread, "edited" => false}} =
               ask.("@agent tighten these")

      assert_receive {:launched, %{"spaceDeck" => asked_on} = input}
      assert asked_on == %{"spaceId" => ctx.space, "deckId" => deck}
      refute Map.has_key?(input, "spacePage")
      assert input["initialMessage"]["text"] =~ "(deckId #{deck})"

      assert {:error, :invalid, "An agent is already working on this deck." <> _} = ask.("again")
      assert {:error, :invalid, _} = Space.dismiss_page_agent(ctx.space, deck)

      # Someone else's edit is not its own.
      {:ok, _} = Space.insert_slide(ctx.space, deck, %{}, :last, Space.agent("another"))
      refute deck_agent(ctx.space, deck)["edited"]
      {:ok, _} = Space.insert_slide(ctx.space, deck, %{}, :last, Space.agent(thread, "run-1"))
      assert deck_agent(ctx.space, deck)["edited"]

      {:ok, _} = Space.trash_deck(ctx.space, deck)
      {:ok, _} = Space.delete_deck(ctx.space, deck)
      assert deck_agent(ctx.space, deck) == nil
    end

    # A stop sent as the agent ended, or from a client that had not seen the next ask.
    test "a stop or a dismissal naming an ask that is over leaves the one there now", ctx do
      page = page!(ctx.space, "Roadmap")
      {:ok, %{"id" => deck}} = Space.create_deck(ctx.space, "Launch")

      for {on, ask, agent} <- [
            {page, &PageAgent.ask/5, &page_agent/2},
            {deck, &PageAgent.ask_deck/5, &deck_agent/2}
          ] do
        ask = fn -> ask.(ctx.space, on, "tidy", %{}, ctx.target) end
        now = fn -> agent.(ctx.space, on) end
        over = "That agent's work was already over. Nothing was changed."
        since = "Another agent was asked here since. Nothing was changed."

        {:ok, %{"threadId" => first}} = ask.()
        # It has no thread yet, so a stop of it is a stop at once.
        assert {:ok, _} = Space.stop_page_agent(ctx.space, on, first)
        assert %{"status" => "stopped"} = stopped = now.()
        assert Space.stop_page_agent(ctx.space, on, first) == {:error, :invalid, over}
        assert now.() == stopped

        {:ok, %{"threadId" => second}} = ask.()
        assert Space.stop_page_agent(ctx.space, on, first) == {:error, :invalid, over}
        assert Space.dismiss_page_agent(ctx.space, on, first) == {:error, :invalid, since}
        assert %{"status" => "running", "threadId" => ^second} = now.()

        # Naming none means whichever is there, as before.
        assert {:ok, _} = Space.stop_page_agent(ctx.space, on)
        assert %{"status" => "stopped"} = now.()
        assert Space.dismiss_page_agent(ctx.space, on, first) == {:error, :invalid, since}
        assert {:ok, _} = Space.dismiss_page_agent(ctx.space, on, second)
        assert now.() == nil
      end
    end

    test "a deck in the trash or not there has no agent", ctx do
      {:ok, %{"id" => deck}} = Space.create_deck(ctx.space, "Launch")
      {:ok, _} = Space.trash_deck(ctx.space, deck)
      ask = &PageAgent.ask_deck(ctx.space, &1, "tighten these", %{}, ctx.target)

      assert {:error, :trashed, _} = ask.(deck)
      assert {:error, :not_found, _} = ask.("elsewhere")
      assert {:error, :not_found, _} = Space.stop_page_agent(ctx.space, deck)
      refute_received {:launched, _}
    end

    defp deck_agent(space, deck) do
      {:ok, state} = Space.state(space)
      HalC2.StreamState.get(state, "deckAgent")[deck]
    end
  end

  describe "an agent's slide tools" do
    defp tool(name, args) do
      caller = %{thread_id: "t1", row: %{"activeRunId" => "r1"}}
      HalC2.Mcp.Tools.Pages.run(name, args, caller)
    end

    defp image!(space, name) do
      {:ok, image} = Space.add_image(space, upload(), name)
      image["id"]
    end

    test "put an image of the Space on a slide, take it off, and take no other", %{space: space} do
      {:ok, %{"id" => deck}} = Space.create_deck(space, "Launch")
      image = image!(space, "cat.png")
      {:ok, other} = Space.create("Other")
      foreign = image!(other["id"], "dog.png")
      trashed = image!(space, "old.png")
      {:ok, _} = Space.trash_image(space, trashed)
      ref = %{"spaceId" => space, "deckId" => deck}

      assert {:ok, %{"slides" => [slide], "images" => images}} = tool("hal_c2_deck_read", ref)
      assert images == [%{"id" => image, "name" => "cat.png"}]

      set =
        &tool("hal_c2_deck_slide_update", %{
          "spaceId" => space,
          "slideId" => slide["id"],
          "imageId" => &1
        })

      shown = fn -> with {:ok, %{slides: [slide | _]}} <- Space.deck(space, deck), do: slide end

      assert {:ok, _} = set.(image)
      assert %{"imageId" => ^image, "title" => ""} = shown.()
      assert shown.()["updatedBy"]["threadId"] == "t1"

      for id <- [foreign, trashed, "nowhere"] do
        assert {:error, "invalid_request", _} = set.(id)
        assert shown.()["imageId"] == image
      end

      assert {:ok, _} = set.(nil)
      assert shown.()["imageId"] == nil

      # As a new slide may from the start.
      insert =
        &tool("hal_c2_deck_slide_insert", Map.merge(ref, %{"title" => "New", "imageId" => &1}))

      assert {:ok, _} = insert.(image)
      assert {:error, "invalid_request", _} = insert.(foreign)

      assert {:ok, %{slides: [_, %{"title" => "New", "imageId" => ^image}]}} =
               Space.deck(space, deck)
    end
  end

  describe "Spaces" do
    test "Personal is made with the first Space, and again only when none are left",
         %{space: space} do
      assert {:ok, [%{"name" => "Personal"} = personal, %{"id" => ^space}]} = Space.list()

      {:ok, _} = Space.delete(space)
      {:ok, _} = Space.delete(personal["id"])
      assert {:ok, [%{"name" => "Personal"} = again]} = Space.list()
      assert again["id"] != personal["id"]
      assert {:ok, [^again]} = Space.list()
    end

    test "ids are random, not counted" do
      {:ok, a} = Space.create("A")
      {:ok, b} = Space.create("B")
      uuid = ~r/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/
      assert a["id"] =~ uuid and b["id"] =~ uuid and a["id"] != b["id"]
    end

    test "a blank name is refused and changes nothing", %{space: space} do
      assert {:error, :invalid, _} = Space.create("  ")
      assert {:error, :invalid, _} = Space.rename(space, "")
      assert {:ok, [_personal, %{"name" => "Research"}]} = Space.list()
    end

    test "a Space with a page, even in the trash, is not deleted", %{space: space} do
      page = page!(space, "Notes")
      {:ok, _} = Space.trash_page(space, page)
      assert {:error, :not_empty, _} = Space.delete(space)

      {:ok, _} = Space.delete_page(space, page)
      assert {:ok, ^space} = Space.delete(space)
      assert {:error, :not_found, _} = Space.create_page(space, "Late")
    end
  end

  describe "a page's history" do
    # Found by the property in prop/hal_c2/space_prop_test.exs: a page patch that
    # changes nothing crashed the stream that applied it.
    test "a restore in the millisecond the page was written leaves the page out", %{space: space} do
      page_id = page!(space, "Roadmap")
      block!(space, page_id, "Later")
      {:ok, state} = Space.state(space)
      page = Space.Pages.get(state, page_id)
      version = %{version: 1, at: page["updatedAt"], title: page["title"], blocks: []}

      {changes, {:ok, _page}} =
        Space.History.restore(state, page_id, version, %{"type" => "user"}, page["updatedAt"])

      assert Enum.all?(changes, fn {_kind, _id, patch} -> is_map(patch) end)

      assert [{"page", ^page_id, %{"s" => _}}, {"block", _, _}, {"page", ^page_id, %{"u" => _}}] =
               changes
    end

    # A version's generated part brought back to a page with no update is released as it
    # comes, so restoring it once more is the page as it is: no edit, no version.
    test "a run's words restored to a page with no update are its own, and stay so",
         %{space: space} do
      page_id = page!(space, "Roadmap")
      block!(space, page_id, "Final")
      ref = %{"spaceId" => space, "pageId" => page_id}
      :ok = Space.Schedule.show(ref, %{"instruction" => "Summarise", "enabled" => true})
      {:ok, generated} = Space.Schedule.write(space, page_id, "Three threads moved forward")
      {:ok, %{versions: [%{version: version} | _]}} = Space.page_versions(space, page_id)
      {:ok, _} = Space.delete_block(space, generated["id"])
      :ok = Space.Schedule.show(ref, nil)

      assert {:ok, _} = Space.restore_page_version(space, page_id, version)
      {:ok, state} = Space.state(space)
      assert [_final, released] = Space.Blocks.of_page(state, page_id)

      assert Map.take(released, ~w(id kind text)) == %{
               "id" => generated["id"],
               "kind" => "paragraph",
               "text" => "Three threads moved forward"
             }

      seq = Streams.sequence(Space.stream_id(space))
      {:ok, %{versions: versions}} = Space.page_versions(space, page_id)
      assert {:ok, _} = Space.restore_page_version(space, page_id, version)
      assert Streams.sequence(Space.stream_id(space)) == seq
      assert {:ok, %{versions: ^versions}} = Space.page_versions(space, page_id)
    end

    # The page as it stood when the run wrote is the page as removing the update left
    # it: restoring it writes nothing, and no generated part comes back.
    test "a version from before the update was removed is the page it left", %{space: space} do
      page_id = page!(space, "Roadmap")
      block!(space, page_id, "Final")
      ref = %{"spaceId" => space, "pageId" => page_id}
      :ok = Space.Schedule.show(ref, %{"instruction" => "Summarise", "enabled" => true})
      {:ok, _} = Space.Schedule.write(space, page_id, "## Moves\n\nThree threads moved forward")
      {:ok, %{versions: [%{version: version} | _]}} = Space.page_versions(space, page_id)
      remove_update!(space, page_id)
      {:ok, state} = Space.state(space)
      released = Space.Blocks.of_page(state, page_id)

      seq = Streams.sequence(Space.stream_id(space))
      assert {:ok, _} = Space.restore_page_version(space, page_id, version)
      assert Streams.sequence(Space.stream_id(space)) == seq
      {:ok, state} = Space.state(space)
      assert Space.Blocks.of_page(state, page_id) == released
      assert Enum.map(released, & &1["kind"]) == ~w(paragraph heading paragraph)
    end

    # A block the user wrote is theirs whatever it says: a restore does not take it, and
    # its comment, for a run's words.
    test "a restore takes back what release left, not a block the user wrote with its words",
         %{space: space} do
      page_id = page!(space, "Roadmap")
      block!(space, page_id, "Final")
      ref = %{"spaceId" => space, "pageId" => page_id}
      :ok = Space.Schedule.show(ref, %{"instruction" => "Summarise", "enabled" => true})
      {:ok, _} = Space.Schedule.write(space, page_id, "## Moves\n\nThree threads moved forward")
      {:ok, %{versions: [%{version: version} | _]}} = Space.page_versions(space, page_id)
      remove_update!(space, page_id)
      {:ok, state} = Space.state(space)
      released = Space.Blocks.of_page(state, page_id) |> Enum.map(& &1["id"])
      hand = block!(space, page_id, "Three threads moved forward", "paragraph", nil)
      {:ok, _} = Space.add_comment(space, page_id, hand, "Mine")

      assert {:ok, _} = Space.restore_page_version(space, page_id, version)
      {:ok, state} = Space.state(space)
      assert Enum.map(Space.Blocks.of_page(state, page_id), & &1["id"]) == released
      assert texts(space, page_id) == ["Final", "Moves", "Three threads moved forward"]
    end

    # Two runs writing the same words within a millisecond once committed an empty patch,
    # which crashed the Space's stream.
    test "a run that writes the same words leaves the generated part as it is",
         %{space: space} do
      page_id = page!(space, "Roadmap")
      ref = %{"spaceId" => space, "pageId" => page_id}
      :ok = Space.Schedule.show(ref, %{"instruction" => "Summarise", "enabled" => true})
      {:ok, generated} = Space.Schedule.write(space, page_id, "Three threads moved forward")

      assert {:ok, ^generated} =
               Space.Schedule.write(space, page_id, "Three threads moved forward")

      {:ok, state} = Space.state(space)
      assert [^generated] = Space.Blocks.of_page(state, page_id)
    end

    test "a restore while the page updates itself leaves the generated part alone",
         %{space: space} do
      page_id = page!(space, "Roadmap")
      final = block!(space, page_id, "Final")
      ref = %{"spaceId" => space, "pageId" => page_id}
      :ok = Space.Schedule.show(ref, %{"instruction" => "Summarise", "enabled" => true})
      {:ok, _} = Space.Schedule.write(space, page_id, "Three threads moved forward")
      {:ok, %{versions: [%{version: version} | _]}} = Space.page_versions(space, page_id)
      {:ok, generated} = Space.Schedule.write(space, page_id, "Five threads moved forward")
      {:ok, _} = Space.update_block(space, final, "Changed")

      assert {:ok, _} = Space.restore_page_version(space, page_id, version)
      {:ok, state} = Space.state(space)
      assert [%{"text" => "Final"}, part] = Space.Blocks.of_page(state, page_id)
      assert part == generated
      assert part["text"] == "Five threads moved forward"
    end

    # A link to a page that is gone turns into a paragraph; a block on an image that
    # left stays one and says what became of it.
    test "a restore brings an image's block back after the image was deleted", %{space: space} do
      page_id = page!(space, "Roadmap")
      {:ok, image} = Space.add_image(space, upload(), "cat.png")

      {:ok, block} =
        Space.insert_block(space, page_id, %{"kind" => "image", "imageId" => image["id"]})

      {:ok, %{versions: [%{version: version} | _]}} = Space.page_versions(space, page_id)
      {:ok, _} = Space.delete_block(space, block["id"])
      {:ok, _} = Space.trash_image(space, image["id"])
      {:ok, _} = Space.delete_image(space, image["id"])

      assert {:ok, _} = Space.restore_page_version(space, page_id, version)

      {:ok, state} = Space.state(space)
      assert [restored] = Space.Blocks.of_page(state, page_id)
      assert restored["id"] == block["id"]
      assert restored["kind"] == "image"
      assert restored["imageId"] == image["id"]
    end
  end

  describe "pages" do
    test "a page cannot move inside itself or below its own subpage", %{space: space} do
      top = page!(space, "Roadmap")
      mid = page!(space, "Q3", top)
      low = page!(space, "Week 1", mid)

      assert {:error, :cycle, _} = Space.move_page(space, top, top)
      assert {:error, :cycle, _} = Space.move_page(space, top, low)
      assert {:ok, %{"parentPageId" => nil}} = Space.move_page(space, low, nil)
      assert {:ok, %{"parentPageId" => ^low}} = Space.move_page(space, top, low)
    end

    test "trash hides subpages; a restored page whose parent is still trashed goes to the top",
         %{space: space} do
      top = page!(space, "Roadmap")
      sub = page!(space, "Q3", top)
      {:ok, _} = Space.trash_page(space, sub)
      {:ok, _} = Space.trash_page(space, top)

      assert {:error, :trashed, _} = Space.rename_page(space, sub, "Q4")
      assert {:error, :trashed, _} = Space.create_page(space, "Child", top)

      assert {:ok, %{"parentPageId" => nil, "trashedAt" => nil}} = Space.restore_page(space, sub)
      assert {:ok, %{"parentPageId" => nil}} = Space.restore_page(space, top)
      assert {:error, :invalid, _} = Space.restore_page(space, top)
    end

    test "deleting a trashed page takes its subpages, blocks, comments and links to them",
         %{space: space} do
      top = page!(space, "Roadmap")
      sub = page!(space, "Q3", top)
      other = page!(space, "Index")
      block = block!(space, sub, "Ship")
      {:ok, _} = Space.add_comment(space, sub, block, "When?")

      {:ok, link} =
        Space.insert_block(space, other, %{"kind" => "subpage_link", "linkedPageId" => sub})

      {:ok, _} = Space.add_comment(space, other, link["id"], "Still needed?")

      assert {:error, :invalid, _} = Space.delete_page(space, top)
      {:ok, _} = Space.trash_page(space, top)
      assert {:ok, deleted} = Space.delete_page(space, top)
      assert Enum.sort(deleted) == Enum.sort([top, sub])

      state = Streams.state(Space.stream_id(space))
      assert Map.keys(HalC2.StreamState.get(state, "page")) == [other]
      assert HalC2.StreamState.get(state, "block") == %{}
      assert HalC2.StreamState.get(state, "comment") == %{}
    end
  end

  describe "blocks" do
    setup %{space: space}, do: %{page: page!(space, "Roadmap")}

    test "a block placed between two others is the only one written", %{space: space, page: page} do
      one = block!(space, page, "One")
      three = block!(space, page, "Three")
      stream = Space.stream_id(space)
      before = Streams.sequence(stream)

      _two = block!(space, page, "Two", "paragraph", one)
      assert Streams.sequence(stream) == before + 1
      assert texts(space, page) == ~w(One Two Three)

      {:ok, _} = Space.move_block(space, three, nil)
      assert Streams.sequence(stream) == before + 2
      assert texts(space, page) == ~w(Three One Two)
    end

    test "a block cannot go after itself or a block of another page", %{space: space, page: page} do
      one = block!(space, page, "One")
      elsewhere = block!(space, page!(space, "Other"), "There")

      assert {:error, :invalid, _} = Space.move_block(space, one, one)
      assert {:error, :not_found, _} = Space.move_block(space, one, elsewhere)
    end

    test "only a checklist item is ticked, and ticking it again changes nothing",
         %{space: space, page: page} do
      plain = block!(space, page, "Plain")
      item = block!(space, page, "Ship", "checklist")

      assert {:error, :invalid, _} = Space.set_checked(space, plain, true)
      assert {:ok, %{"checked" => true}} = Space.set_checked(space, item, true)
      seq = Streams.sequence(Space.stream_id(space))
      assert {:ok, %{"checked" => true}} = Space.set_checked(space, item, true)
      assert Streams.sequence(Space.stream_id(space)) == seq
    end

    test "a table's text that is not a table, or has a cell of two lines, is refused",
         %{space: space, page: page} do
      {:ok, table} =
        Space.insert_block(space, page, %{"kind" => "table", "table" => %{"rows" => [["Step"]]}})

      for text <- ["| a | b |\n|---|---|\n|a\rb|c|", "| Step |\n| --- |\n\nNotes for later"] do
        assert {:error, :invalid, "A table's text is a table" <> _} =
                 Space.update_block(space, table["id"], text)
      end

      assert [%{"table" => %{"rows" => [["Step"]]}}] =
               Blocks.of_page(Streams.state(Space.stream_id(space)), page)
    end

    test "an agent's edit names its thread", %{space: space, page: page} do
      block = block!(space, page, "Draft")
      agent = Space.agent("thread-1")

      assert {:ok, %{"createdBy" => %{"type" => "user"}, "updatedBy" => ^agent}} =
               Space.update_block(space, block, "Final", agent)
    end

    test "a subpage link needs a page of the Space", %{space: space, page: page} do
      assert {:error, :invalid, _} =
               Space.insert_block(space, page, %{"kind" => "subpage_link", "linkedPageId" => "x"})

      assert {:error, :invalid, _} = Space.insert_block(space, page, %{"kind" => "table"})
    end
  end

  describe "comments" do
    test "resolve and reopen are each other's way back, and repeating one changes nothing",
         %{space: space} do
      page = page!(space, "Roadmap")
      {:ok, comment} = Space.add_comment(space, page, nil, "Why?")
      id = comment["id"]

      assert {:ok, %{"resolvedAt" => at}} = Space.resolve_comment(space, id)
      assert at != nil
      assert {:ok, %{"resolvedAt" => ^at}} = Space.resolve_comment(space, id)
      assert {:ok, %{"resolvedAt" => nil}} = Space.reopen_comment(space, id)
      assert {:error, :invalid, _} = Space.add_comment(space, page, nil, " ")
    end

    test "an answer joins the thread of the first comment, and resolves with it",
         %{space: space} do
      page = page!(space, "Roadmap")
      block = block!(space, page, "Draft")
      {:ok, %{"id" => first}} = Space.add_comment(space, page, block, "Why?")
      {:ok, %{"id" => other}} = Space.add_comment(space, page, block, "And this?")
      author = Space.agent("thread-1")

      assert {:ok, %{"replyTo" => ^first, "blockId" => ^block, "author" => ^author} = answer} =
               Space.reply_to_comment(space, first, " Because. ", author)

      assert answer["body"] == "Because."

      # An answer to an answer is in the same thread; one starting `@agent` is only words.
      assert {:ok, %{"replyTo" => ^first}} =
               Space.reply_to_comment(space, answer["id"], "@agent go on", author)

      assert page_agent(space, page) == nil

      resolved = fn ->
        {:ok, %{comments: comments}} = Space.page(space, page)
        for c <- comments, do: {c["replyTo"] || c["id"], c["resolvedAt"] != nil}
      end

      {:ok, %{"id" => ^first}} = Space.resolve_comment(space, first)
      thread = List.duplicate({first, true}, 3)
      assert Enum.sort(resolved.()) == Enum.sort([{other, false} | thread])
      {:ok, _} = Space.reopen_comment(space, first)
      refute Enum.any?(resolved.(), &elem(&1, 1))

      assert {:error, :invalid, _} = Space.reply_to_comment(space, first, " ", author)
      assert {:error, :not_found, _} = Space.reply_to_comment(space, "elsewhere", "Hm", author)
      {:ok, _} = Space.trash_page(space, page)
      assert {:error, :trashed, _} = Space.reply_to_comment(space, first, "Late", author)
    end
  end

  describe "decks" do
    defp slides(space, deck) do
      {:ok, state} = Space.state(space)
      Decks.slides(state, deck)
    end

    defp slide!(space, deck, title, after_id \\ :last) do
      {:ok, slide} = Space.insert_slide(space, deck, %{"title" => title}, after_id)
      slide["id"]
    end

    test "a page's link and blocks become a slide's lines, heading by heading",
         %{space: space} do
      page = page!(space, "Roadmap")
      sub = page!(space, "Q3", page)
      block!(space, page, "Goals", "heading")

      {:ok, _} =
        Space.insert_block(space, page, %{"kind" => "subpage_link", "linkedPageId" => sub})

      block!(space, page, "Risks", "heading")
      block!(space, page, "", "heading")

      {:ok, deck} = Space.create_deck_from_page(space, page)

      assert [{"Goals", "Q3"}, {"Risks", ""}, {"", ""}] =
               Enum.map(slides(space, deck["id"]), &{&1["title"], &1["body"]})
    end

    test "an image on the page is marked on its slide, with its caption", %{space: space} do
      page = page!(space, "Roadmap")
      {:ok, image} = Space.add_image(space, upload(), "cat.png")

      {:ok, _} =
        Space.insert_block(space, page, %{
          "kind" => "image",
          "text" => "The cat",
          "imageId" => image["id"]
        })

      {:ok, deck} = Space.create_deck_from_page(space, page)
      assert [%{"title" => "Roadmap", "body" => "[image: The cat]"}] = slides(space, deck["id"])
    end

    test "an empty page makes one blank slide under its title", %{space: space} do
      {:ok, deck} = Space.create_deck_from_page(space, page!(space, "Roadmap"))
      assert [%{"title" => "Roadmap", "body" => ""}] = slides(space, deck["id"])
    end

    test "a slide placed or moved between others is the only one written", %{space: space} do
      {:ok, deck} = Space.create_deck(space, "Pitch")
      [blank] = slides(space, deck["id"])
      three = slide!(space, deck["id"], "Three")
      stream = Space.stream_id(space)
      before = Streams.sequence(stream)

      slide!(space, deck["id"], "Two", blank["id"])
      assert Streams.sequence(stream) == before + 1

      {:ok, _} = Space.move_slide(space, three, nil)
      assert Streams.sequence(stream) == before + 2
      assert ["Three", "", "Two"] = Enum.map(slides(space, deck["id"]), & &1["title"])
    end

    test "a slide cannot go after itself or a slide of another deck", %{space: space} do
      {:ok, deck} = Space.create_deck(space, "Pitch")
      {:ok, other} = Space.create_deck(space, "Other")
      [mine] = slides(space, deck["id"])
      [theirs] = slides(space, other["id"])

      assert {:error, :invalid, _} = Space.move_slide(space, mine["id"], mine["id"])
      assert {:error, :not_found, _} = Space.move_slide(space, mine["id"], theirs["id"])
    end

    test "an edit that changes nothing writes nothing; a title must be a string", %{space: space} do
      {:ok, deck} = Space.create_deck(space, "Pitch")
      [slide] = slides(space, deck["id"])
      seq = Streams.sequence(Space.stream_id(space))

      assert {:ok, _} = Space.update_slide(space, slide["id"], %{"title" => "", "body" => ""})
      assert {:error, :invalid, _} = Space.update_slide(space, slide["id"], %{"title" => 1})
      assert Streams.sequence(Space.stream_id(space)) == seq
    end

    test "a deck and its slides say who made them and who changed them last", %{space: space} do
      agent = Space.agent("thread-1")
      user = Space.user()
      {:ok, deck} = Space.create_deck(space, "Pitch", agent)
      assert %{"createdBy" => ^agent, "updatedBy" => ^agent} = deck
      [slide] = slides(space, deck["id"])
      assert %{"createdBy" => ^agent, "updatedBy" => ^agent} = slide

      {:ok, slide} = Space.update_slide(space, slide["id"], %{"title" => "One"})
      assert %{"createdBy" => ^agent, "updatedBy" => ^user} = slide
      # The words it has already are no edit, so the user's name stays.
      {:ok, same} = Space.update_slide(space, slide["id"], %{"title" => "One"}, agent)
      assert same["updatedBy"] == user

      # A deleted slide cannot say who took it, so the deck does.
      {:ok, _} = Space.delete_slide(space, slide["id"])
      {:ok, %{deck: deck, slides: []}} = Space.deck(space, deck["id"])
      assert %{"createdBy" => ^agent, "updatedBy" => ^user} = deck
    end

    test "a Space with a deck, even in the trash, is not deleted", %{space: space} do
      {:ok, deck} = Space.create_deck(space, "Pitch")
      assert {:error, :not_empty, _} = Space.delete(space)
      {:ok, _} = Space.trash_deck(space, deck["id"])
      assert {:error, :not_empty, _} = Space.delete(space)
      {:ok, _} = Space.delete_deck(space, deck["id"])
      assert {:ok, ^space} = Space.delete(space)
    end
  end

  describe "Markdown" do
    test "an exported page imports back as the same blocks", %{space: space} do
      page = page!(space, "Roadmap")
      sub = page!(space, "Q3", page)
      block!(space, page, "Goals", "heading")
      block!(space, page, "Ship pages\nthen slides")
      {:ok, item} = Space.insert_block(space, page, %{"kind" => "checklist", "text" => "MC"})
      {:ok, _} = Space.set_checked(space, item["id"], true)
      block!(space, page, "Mind\nthe trash", "callout")

      {:ok, _} =
        Space.insert_block(space, page, %{"kind" => "subpage_link", "linkedPageId" => sub})

      {:ok, markdown} = Space.export_markdown(space, page)
      {:ok, copy} = Space.import_markdown(space, markdown)

      shape = fn id ->
        {:ok, %{page: page, blocks: blocks}} = Space.page(space, id)
        {page["title"], Enum.map(blocks, &Map.take(&1, ~w(kind text checked linkedPageId)))}
      end

      {title, blocks} = shape.(page)
      # A link's text is the linked page's title, which the export writes out.
      blocks =
        Enum.map(blocks, &if(&1["kind"] == "subpage_link", do: %{&1 | "text" => "Q3"}, else: &1))

      assert shape.(copy["id"]) == {title, blocks}
    end

    test "blocks are apart by a blank line, checklist items only by a line break" do
      blocks = [
        %{"id" => "a", "kind" => "heading", "text" => "Goals"},
        %{"id" => "b", "kind" => "paragraph", "text" => "Ship"},
        %{"id" => "c", "kind" => "paragraph", "text" => "Then rest"},
        %{"id" => "d", "kind" => "checklist", "text" => "MC", "checked" => true},
        %{"id" => "e", "kind" => "checklist", "text" => "QML", "checked" => false}
      ]

      assert Markdown.export(%{"title" => "Plan"}, blocks, fn _ -> nil end) ==
               "# Plan\n\n## Goals\n\nShip\n\nThen rest\n\n- [x] MC\n- [ ] QML\n"
    end

    test "a second top heading is a heading, and a link keeps its page id" do
      assert {"Plan", [%{"kind" => "heading", "text" => "Plan"}]} =
               Markdown.parse("# Plan\n\n# Plan")

      assert {nil, [%{"kind" => "subpage_link", "linkedPageId" => "gone"}]} =
               Markdown.parse("[Old](#gone)")
    end

    test "a blank top heading imports as Untitled", %{space: space} do
      {:ok, page} = Space.import_markdown(space, "#  \n\nShip")
      assert page["title"] == "Untitled"
    end

    test "a page exports the Markdown it was imported from, spacing and all", %{space: space} do
      markdown = "# Plan\nRight under\n\n\n| a |\n|---|\n\n```\ncode\n```\n\n### Three\n"
      {:ok, page} = Space.import_markdown(space, markdown)
      assert Space.export_markdown(space, page["id"]) == {:ok, markdown}
    end

    test "a moved block is apart by the usual blank line", %{space: space} do
      {:ok, page} = Space.import_markdown(space, "# Plan\n\nOne\n\n\n\nTwo\n")
      {:ok, %{blocks: [one, two]}} = Space.page(space, page["id"])
      assert two["gap"] == "\n\n\n\n"

      {:ok, _} = Space.move_block(space, two["id"], nil)
      {:ok, %{blocks: [moved, _]}} = Space.page(space, page["id"])
      refute Map.has_key?(moved, "gap")
      assert one["text"] == "One"
      assert Space.export_markdown(space, page["id"]) == {:ok, "# Plan\n\nTwo\n\nOne\n"}
    end

    test "a heading's level is 1 to 6", %{space: space} do
      page = page!(space, "Plan")
      spec = %{"kind" => "heading", "text" => "Deep", "level" => 7}
      assert {:error, :invalid, _} = Space.insert_block(space, page, spec)

      {:ok, block} = Space.insert_block(space, page, %{spec | "level" => 4})
      assert block["level"] == 4
      assert Space.export_markdown(space, page) == {:ok, "# Plan\n\n#### Deep\n"}
    end

    test "a list item is indented and outdented by its depth, and only a list item has one",
         %{space: space} do
      {:ok, page} = Space.import_markdown(space, "# Plan\n\n- a\n    - b\n- c\n\nd\n")
      {:ok, %{blocks: [_a, b, c, d]}} = Space.page(space, page["id"])
      assert b["indent"] == 4

      {:ok, c} = Space.edit_block(space, c["id"], %{"depth" => 1})
      assert c["depth"] == 1
      {:ok, b} = Space.edit_block(space, b["id"], %{"depth" => 0})
      refute Map.has_key?(b, "depth") or Map.has_key?(b, "indent")
      assert Space.export_markdown(space, page["id"]) == {:ok, "# Plan\n\n- a\n- b\n  - c\n\nd\n"}

      assert {:error, :invalid, "Only a list item has a depth."} =
               Space.edit_block(space, d["id"], %{"depth" => 1})

      assert {:error, :invalid, _} = Space.edit_block(space, c["id"], %{"depth" => -1})
    end

    test "a numbered list starts where its first item says", %{space: space} do
      page = page!(space, "Plan")
      {:ok, one} = Space.insert_block(space, page, %{"kind" => "numbered", "text" => "a"})
      {:ok, two} = Space.insert_block(space, page, %{"kind" => "numbered", "text" => "b"})
      {:ok, one} = Space.edit_block(space, one["id"], %{"start" => 4})
      assert Space.export_markdown(space, page) == {:ok, "# Plan\n\n4. a\n5. b\n"}

      {:ok, one} = Space.edit_block(space, one["id"], %{"start" => nil})
      refute Map.has_key?(one, "start")

      # An item that continues its list keeps a start for when it begins one.
      {:ok, _} = Space.edit_block(space, two["id"], %{"start" => 7})
      assert Space.export_markdown(space, page) == {:ok, "# Plan\n\n1. a\n2. b\n"}
      {:ok, _} = Space.delete_block(space, one["id"])
      assert Space.export_markdown(space, page) == {:ok, "# Plan\n\n7. b\n"}

      {:ok, bullet} =
        Space.insert_block(space, page, %{"kind" => "bullet", "text" => "c", "start" => 2})

      refute Map.has_key?(bullet, "start")

      assert {:error, :invalid, "Only a numbered item has a start."} =
               Space.edit_block(space, bullet["id"], %{"start" => 2})
    end

    test "a callout's alert is one of GitHub's, and only a callout has one", %{space: space} do
      page = page!(space, "Plan")

      {:ok, callout} =
        Space.insert_block(space, page, %{"kind" => "callout", "text" => "Mind", "alert" => "tip"})

      assert Space.export_markdown(space, page) == {:ok, "# Plan\n\n> [!TIP]\n> Mind\n"}
      {:ok, callout} = Space.edit_block(space, callout["id"], %{"alert" => nil})
      refute Map.has_key?(callout, "alert")

      assert {:error, :invalid, _} =
               Space.edit_block(space, callout["id"], %{"alert" => "danger"})

      {:ok, paragraph} =
        Space.insert_block(space, page, %{"kind" => "paragraph", "text" => "x", "alert" => "note"})

      refute Map.has_key?(paragraph, "alert")

      assert {:error, :invalid, "Only a callout has an alert."} =
               Space.edit_block(space, paragraph["id"], %{"alert" => "note"})
    end

    test "a divider has no text", %{space: space} do
      page = page!(space, "Plan")
      {:ok, divider} = Space.insert_block(space, page, %{"kind" => "divider"})
      assert divider["text"] == ""
      assert {:error, :invalid, _} = Space.edit_block(space, divider["id"], %{"text" => "x"})

      assert {:error, :invalid, _} =
               Space.insert_block(space, page, %{"kind" => "divider", "text" => "x"})

      assert Space.export_markdown(space, page) == {:ok, "# Plan\n\n---\n"}

      {:ok, _} = Space.insert_block(space, page, %{"kind" => "divider", "marker" => "* * *"})
      assert Space.export_markdown(space, page) == {:ok, "# Plan\n\n---\n\n* * *\n"}

      assert {:error, :invalid, _} =
               Space.insert_block(space, page, %{"kind" => "divider", "marker" => "**"})
    end

    test "a footnote has a label, and only a footnote has one", %{space: space} do
      page = page!(space, "Plan")
      spec = %{"kind" => "footnote", "text" => "A source.\nOn two lines."}
      assert {:error, :invalid, _} = Space.insert_block(space, page, spec)

      assert {:error, :invalid, _} =
               Space.insert_block(space, page, Map.put(spec, "label", "a b"))

      {:ok, note} = Space.insert_block(space, page, Map.put(spec, "label", "1"))
      {:ok, _} = Space.insert_block(space, page, %{"kind" => "footnote", "label" => "2"})

      assert Space.export_markdown(space, page) ==
               {:ok, "# Plan\n\n[^1]: A source.\n    On two lines.\n[^2]:\n"}

      {:ok, note} = Space.edit_block(space, note["id"], %{"label" => "source"})
      assert note["label"] == "source"
      assert {:error, :invalid, _} = Space.edit_block(space, note["id"], %{"label" => "[x]"})

      {:ok, paragraph} =
        Space.insert_block(space, page, %{"kind" => "paragraph", "text" => "x", "label" => "1"})

      refute Map.has_key?(paragraph, "label")

      assert {:error, :invalid, "Only a footnote has a label."} =
               Space.edit_block(space, paragraph["id"], %{"label" => "1"})
    end

    test "math keeps `$$` only while it is math", %{space: space} do
      {:ok, page} = Space.import_markdown(space, "# Plan\n\n$$\nx^2\n$$\n")
      {:ok, %{blocks: [math]}} = Space.page(space, page["id"])
      assert {math["language"], math["fence"]} == {"math", "$$"}

      assert {:error, :invalid, _} =
               Space.insert_block(space, page["id"], %{"kind" => "code", "fence" => "$$"})

      {:ok, code} = Space.edit_block(space, math["id"], %{"language" => "tex"})
      refute Map.has_key?(code, "fence")
      assert Space.export_markdown(space, page["id"]) == {:ok, "# Plan\n\n```tex\nx^2\n```\n"}
    end

    test "a collapsed section's summary is one line, and its end has no text", %{space: space} do
      page = page!(space, "Plan")

      # Found in review: a summary that closes the section would read back raw.
      for summary <- ["a\nb", "a</details>", "x</summary>", "<details><summary>y"] do
        assert {:error, :invalid, _} =
                 Space.insert_block(space, page, %{"kind" => "details", "text" => summary})
      end

      assert {:error, :invalid, _} =
               Space.insert_block(space, page, %{"kind" => "details", "marker" => "<div>"})

      {:ok, details} = Space.insert_block(space, page, %{"kind" => "details", "text" => "Logs"})
      {:ok, _} = Space.insert_block(space, page, %{"kind" => "paragraph", "text" => "Inside"})
      {:ok, ending} = Space.insert_block(space, page, %{"kind" => "details_end"})

      assert Space.export_markdown(space, page) ==
               {:ok, "# Plan\n\n<details>\n<summary>Logs</summary>\n\nInside\n\n</details>\n"}

      assert {:error, :invalid, _} = Space.edit_block(space, details["id"], %{"text" => "a\nb"})

      assert {:error, :invalid, _} =
               Space.edit_block(space, details["id"], %{"text" => "a</DETAILS>"})

      {:ok, %{"text" => "a <b>b</b>"}} =
        Space.edit_block(space, details["id"], %{"text" => "a <b>b</b>"})

      assert {:error, :invalid, _} = Space.edit_block(space, ending["id"], %{"text" => "x"})
      {:ok, details} = Space.edit_block(space, details["id"], %{"text" => "All logs"})
      assert details["text"] == "All logs"

      assert {:error, :invalid, _} =
               Space.insert_block(space, page, %{"kind" => "details_end", "text" => "x"})
    end

    test "an image by its address keeps it, and is never one of the Space's", %{space: space} do
      page = page!(space, "Plan")
      spec = %{"kind" => "image", "text" => "A cat", "url" => "https://x.test/cat.png"}
      {:ok, image} = Space.insert_block(space, page, spec)
      assert {image["url"], image["imageId"]} == {"https://x.test/cat.png", nil}

      assert {:error, :invalid, _} =
               Space.insert_block(space, page, Map.put(spec, "imageId", "img"))

      assert {:error, :invalid, _} = Space.insert_block(space, page, %{spec | "url" => "a b"})

      assert {:error, :invalid, _} =
               Space.insert_block(space, page, %{spec | "url" => "space-image:img"})

      {:ok, image} = Space.edit_block(space, image["id"], %{"url" => "./cat.png"})
      assert Space.export_markdown(space, page) == {:ok, "# Plan\n\n![A cat](./cat.png)\n"}
      assert {:error, :invalid, _} = Space.edit_block(space, image["id"], %{"url" => "a)b"})

      {:ok, imported} = Space.import_markdown(space, "# Web\n\n![A dog](https://x.test/d.png)\n")
      assert texts(space, imported["id"]) == ["A dog"]

      {:ok, paragraph} = Space.insert_block(space, page, %{"kind" => "paragraph", "text" => "x"})

      assert {:error, :invalid, "Only an image by its address has a url."} =
               Space.edit_block(space, paragraph["id"], %{"url" => "a.png"})
    end

    test "a link to a page the Space lacks is imported as a paragraph", %{space: space} do
      {:ok, page} = Space.import_markdown(space, "[Old](#gone)", "Copy")
      assert texts(space, page["id"]) == ["[Old](#gone)"]
    end
  end

  describe "images" do
    @png <<0x89, "PNG\r\n", 0x1A, "\n", 13::32, "IHDR", 3::32, 2::32, 8, 6, 0, 0, 0>>

    defp upload(bytes \\ @png) do
      id = "pending-#{HalC2.Environment.uuid4()}"
      File.mkdir_p!(HalC2.Attachments.dir())
      File.write!(Path.join(HalC2.Attachments.dir(), id <> ".png"), bytes)
      id
    end

    test "the size comes from the file, whatever was claimed", %{space: space} do
      assert {:ok, %{"width" => 3, "height" => 2, "mimeType" => "image/png"}} =
               Space.add_image(space, upload(), "cat.png")
    end

    test "a name loses its folders", %{space: space} do
      assert {:ok, %{"name" => "cat.png"}} =
               Space.add_image(space, upload(), "../../secret/cat.png")
    end

    test "only an upload can be taken, not any file by its id", %{space: space} do
      for id <- ["../../etc/passwd", "thread-1", "pending-../x", nil] do
        assert {:error, :invalid, _} = Space.add_image(space, id, "x.png")
      end
    end

    test "an upload still being written is not taken", %{space: space} do
      id = "pending-#{HalC2.Environment.uuid4()}"
      File.mkdir_p!(HalC2.Attachments.dir())
      part = Path.join(HalC2.Attachments.dir(), id <> ".part")
      File.write!(part, @png)
      assert {:error, :invalid, _} = Space.add_image(space, id, "x.png")
      assert File.exists?(part)
    end

    test "an upload to a Space that is not there stays where it was" do
      id = upload()
      assert {:error, _, _} = Space.add_image("nothing", id, "x.png")
      assert HalC2.Attachments.path(%{"id" => id})
    end

    test "a deleted image cannot be placed or restored", %{space: space} do
      {:ok, image} = Space.add_image(space, upload(), "cat.png")
      page = page!(space, "Roadmap")
      {:ok, _} = Space.trash_image(space, image["id"])
      {:ok, _} = Space.delete_image(space, image["id"])
      refute ImageFile.existing(image["id"])

      assert {:error, :not_found, _} =
               Space.insert_block(space, page, %{
                 "kind" => "image",
                 "imageId" => image["id"]
               })

      assert {:error, :not_found, _} = Space.restore_image(space, image["id"])
    end

    test "an image block needs an image", %{space: space} do
      page = page!(space, "Roadmap")
      assert {:error, _, _} = Space.insert_block(space, page, %{"kind" => "image"})
    end

    test "other blocks gain no imageId", %{space: space} do
      page = page!(space, "Roadmap")

      {:ok, block} =
        Space.insert_block(space, page, %{"kind" => "paragraph", "imageId" => "x"})

      refute Map.has_key?(block, "imageId")
    end

    test "a generated image's name is the start of its prompt, on one line" do
      name = Images.name_from("a red\n fox / " <> String.duplicate("x", 100))
      assert String.length(name) <= 60
      refute name =~ "\n"
      refute name =~ "/"
    end

    test "each kind of file reads its own size" do
      assert {:ok, "image/gif", 2, 3} =
               ImageFile.sniff(<<"GIF87a", 2::little-16, 3::little-16, 0>>)

      assert {:ok, "image/jpeg", 5, 4} =
               ImageFile.sniff(
                 <<0xFF, 0xD8, 0xFF, 0xFF, 0xE0, 4::16, 0, 0, 0xFF, 0xC2, 17::16, 8, 4::16,
                   5::16>>
               )

      assert {:ok, "image/webp", 2, 3} =
               ImageFile.sniff(
                 <<"RIFF", 0::32, "WEBP", "VP8X", 0::32, 0::32, 1::little-24, 2::little-24>>
               )

      bits = Bitwise.bor(6, Bitwise.bsl(7, 14))

      assert {:ok, "image/webp", 7, 8} =
               ImageFile.sniff(<<"RIFF", 0::32, "WEBP", "VP8L", 0::32, 0x2F, bits::little-32>>)
    end

    test "a file whose headers lie or end early is refused" do
      for bytes <- [
            "",
            <<0xFF, 0xD8>>,
            <<0xFF, 0xD8, 0xFF, 0xE0, 200::16, 0>>,
            <<0xFF, 0xD8, 0xFF, 0xE0, 0::16>>,
            <<0xFF, 0xD8, 0xFF, 0xDA, 0::16>>,
            <<"GIF89a", 0::little-16, 3::little-16>>,
            <<"RIFF", 0::32, "WEBPXXXX">>,
            ~s(<svg xmlns="http://www.w3.org/2000/svg"/>)
          ] do
        assert ImageFile.sniff(bytes) == :error
      end
    end
  end

  describe "a site's pictures" do
    @where %{"baseUrl" => "http://mc.test:1"}

    defp kept, do: Path.wildcard(Path.join(HalC2.Attachments.dir(), "space_site_*"))

    defp get_site(path) do
      :get |> Plug.Test.conn(path) |> HalC2.Web.Router.call(HalC2.Web.Router.init([]))
    end

    setup %{space: space} do
      {:ok, image} = Space.add_image(space, upload(), "cat.png")
      page = page!(space, "Roadmap")
      {:ok, _} = Space.insert_block(space, page, %{"kind" => "image", "imageId" => image["id"]})
      %{image: image["id"], page: page}
    end

    test "are its own: an image trashed and deleted later still shows", ctx do
      %{space: space, page: page, image: image} = ctx
      {:ok, site} = Space.publish_page(space, page, @where)
      assert [%{"id" => id, "imageId" => ^image, "width" => 3, "height" => 2}] = site["pictures"]

      {:ok, _} = Space.trash_image(space, image)
      assert %{"behind" => true} = Space.site(space, site["id"])
      {:ok, _} = Space.restore_image(space, image)
      assert %{"behind" => false} = Space.site(space, site["id"])
      {:ok, _} = Space.trash_image(space, image)
      {:ok, _} = Space.delete_image(space, image)

      shown = get_site("/sites/#{space}/#{site["id"]}")
      assert shown.resp_body =~ ~s(<img src="#{site["id"]}/#{id}" width="3" height="2")
      picture = get_site("/sites/#{space}/#{site["id"]}/#{id}")
      assert {picture.status, picture.resp_body} == {200, @png}
      assert Plug.Conn.get_resp_header(picture, "content-type") == ["image/png"]
      assert Plug.Conn.get_resp_header(picture, "x-content-type-options") == ["nosniff"]
      assert Plug.Conn.get_resp_header(picture, "access-control-allow-origin") == []

      # Published now, the image is its caption, and the picture is gone.
      {:ok, again} = Space.publish_page(space, page, @where)
      refute Map.has_key?(again, "pictures")
      assert kept() == []
      assert get_site("/sites/#{space}/#{site["id"]}/#{id}").status == 404
      refute get_site("/sites/#{space}/#{site["id"]}").resp_body =~ "<img"
    end

    defp aged(file) do
      File.touch!(file, System.os_time(:second) - 7200)
      file
    end

    test "that a stop left behind are removed, and nothing else is", ctx do
      %{space: space, page: page} = ctx
      {:ok, site} = Space.publish_page(space, page, @where)
      assert [%{"id" => id}] = site["pictures"]
      named = aged(ImageFile.kept(id))

      write = fn name ->
        file = Path.join(HalC2.Attachments.dir(), name)
        File.write!(file, @png)
        file
      end

      left = aged(write.("space_site_#{HalC2.Environment.uuid4()}.image"))
      fresh = write.("space_site_#{HalC2.Environment.uuid4()}.image")
      others = for name <- ["space_site_mine.image", "notes.image"], do: aged(write.(name))

      # A Space whose log lost a row may have named it.
      lost = fn seqs -> fn state -> put_in(state.stream.damaged, seqs) end end
      server = HalC2.Streams.ensure("space:" <> space)
      :sys.replace_state(server, lost.([1]))
      assert :ok = Sites.remove_leftovers()
      assert File.exists?(left)
      :sys.replace_state(server, lost.([]))

      assert :ok = Sites.remove_leftovers()
      refute File.exists?(left)
      assert Enum.all?([named, fresh | others], &File.exists?/1)
    end

    test "are copied and named in one turn, which a removal of leftovers waits for", ctx do
      %{space: space, page: page} = ctx
      start_supervised!(HalC2.WorkspaceLease)
      test = self()

      removal =
        Task.async(fn ->
          HalC2.WorkspaceLease.with_lease(:site_pictures, fn ->
            send(test, :held)
            receive do: (:go -> kept())
          end)
        end)

      assert_receive :held
      publish = Task.async(fn -> Space.publish_page(space, page, @where) end)
      await_waiter()
      send(removal.pid, :go)
      assert Task.await(removal) == []
      assert {:ok, %{"pictures" => [%{"id" => id}]}} = Task.await(publish)
      assert kept() == [ImageFile.kept(id)]
    end

    defp await_waiter do
      case :sys.get_state(HalC2.WorkspaceLease) do
        %{waiting: [_]} -> :ok
        _ -> await_waiter()
      end
    end

    test "are reached only by their own site's link", ctx do
      %{space: space, page: page, image: image} = ctx
      {:ok, site} = Space.publish_page(space, page, @where)
      {:ok, deck} = Space.create_deck(space, "Pitch")
      {:ok, _} = Space.insert_slide(space, deck["id"], %{"title" => "One", "imageId" => image})
      {:ok, other} = Space.publish_deck(space, deck["id"], @where)
      assert [%{"id" => mine}] = site["pictures"]
      assert [%{"id" => theirs}] = other["pictures"]
      assert mine != theirs

      for {token, id, status} <- [
            {site["id"], mine, 200},
            {other["id"], theirs, 200},
            {site["id"], theirs, 404},
            {other["id"], mine, 404},
            {site["id"], image, 404},
            {site["id"], "..%2Fspace_image_#{image}.image", 404},
            {"nothing", mine, 404}
          ],
          do: assert(get_site("/sites/#{space}/#{token}/#{id}").status == status, id)
    end

    test "keep their addresses when published again with nothing changed", ctx do
      %{space: space, page: page} = ctx
      {:ok, site} = Space.publish_page(space, page, @where)
      files = kept()
      stream = Space.stream_id(space)
      sequence = Streams.sequence(stream)

      assert {:ok, ^site} = Space.publish_page(space, page, @where)
      assert Streams.sequence(stream) == sequence
      assert kept() == files

      # Another picture on the page is one more copy, beside the one there was.
      {:ok, other} = Space.add_image(space, upload(), "dog.png")
      spec = %{"kind" => "image", "imageId" => other["id"]}
      {:ok, _} = Space.insert_block(space, page, spec)
      {:ok, more} = Space.publish_page(space, page, @where)
      assert [had, _] = more["pictures"]
      assert [had] == site["pictures"]
      assert length(kept()) == 2
    end

    test "are copied again when the site came down while it was published again", ctx do
      %{space: space, page: page} = ctx
      {:ok, site} = Space.publish_page(space, page, @where)
      [%{"id" => old}] = site["pictures"]
      stream = Space.stream_id(space)
      test = self()

      # Holds the Space's stream, so that what is asked meanwhile waits in the order it came.
      hold = fn ->
        Task.async(fn ->
          Streams.transact(stream, :space, fn _ ->
            send(test, {:held, self()})
            receive do: (:go -> {[], :ok})
          end)
        end)
      end

      asked = fn %Task{pid: pid} ->
        assert_receive {:trace, _, :receive, {:"$gen_call", {^pid, _}, _}}, 5_000
      end

      first = hold.()
      assert_receive {:held, server}, 5_000
      :erlang.trace(server, true, [:receive])
      publish = Task.async(fn -> Space.publish_page(space, page, @where) end)
      asked.(publish)
      second = hold.()
      asked.(second)
      send(server, :go)

      # The publish has its go-ahead and asks for the state it copies the pictures from.
      # The site comes down right after that, before what was copied can be published.
      assert_receive {:held, ^server}, 5_000
      asked.(publish)

      unpublish =
        Task.async(fn ->
          Streams.transact(stream, :space, &Sites.unpublish(&1, {:page, page}))
        end)

      asked.(unpublish)
      send(server, :go)
      assert {:ok, new} = Task.await(publish)
      :erlang.trace(server, false, [:receive])
      Task.await_many([first, second, unpublish])

      HalC2.Space.Sites.remove_pictures([old])
      assert new["id"] != site["id"]
      assert [%{"id" => id}] = new["pictures"]
      assert kept() == [ImageFile.kept(id)]
      assert {:ok, _, "image/png"} = Space.site_picture(space, new["id"], id)
    end

    test "copied for a site that is not published after all go, and no others", ctx do
      %{space: space, page: page} = ctx
      {:ok, _} = Space.publish_page(space, page, @where)
      files = kept()
      {:ok, other} = Space.add_image(space, upload(), "dog.png")
      spec = %{"kind" => "image", "imageId" => other["id"]}
      {:ok, _} = Space.insert_block(space, page, spec)

      {:ok, state} = Space.state(space)
      {:ok, taken} = HalC2.Space.Sites.take(state, {:page, page})
      assert length(kept()) == 2
      HalC2.Space.Sites.drop(taken)
      assert kept() == files
    end

    test "go with the site, however it comes down", ctx do
      %{space: space, page: page, image: image} = ctx
      {:ok, _} = Space.publish_page(space, page, @where)
      {:ok, _} = Space.publish_page(space, page, @where)
      assert [_] = kept()
      {:ok, _} = Space.unpublish_page(space, page)
      assert kept() == []

      {:ok, _} = Space.publish_page(space, page, @where)
      {:ok, _} = Space.trash_page(space, page)
      assert kept() == []
      assert {:error, :trashed, _} = Space.publish_page(space, page, @where)
      assert kept() == []

      {:ok, deck} = Space.create_deck(space, "Pitch")
      {:ok, _} = Space.insert_slide(space, deck["id"], %{"imageId" => image})
      {:ok, _} = Space.publish_deck(space, deck["id"], @where)
      assert [_] = kept()
      {:ok, _} = Space.trash_deck(space, deck["id"])
      assert kept() == []
      assert File.exists?(ImageFile.existing(image))
    end

    test "an image by an outside address stays its caption", %{space: space} do
      page = page!(space, "Links")
      spec = %{"kind" => "image", "text" => "Far", "url" => "https://example.test/a.png"}
      {:ok, _} = Space.insert_block(space, page, spec)
      {:ok, site} = Space.publish_page(space, page, @where)
      assert site["snapshot"]["blocks"] == [%{"kind" => "image", "text" => "Far"}]
      refute Map.has_key?(site, "pictures")
    end
  end

  describe "a slide's image" do
    test "is a live one of the Space, and can be taken off", %{space: space} do
      {:ok, image} = Space.add_image(space, upload(), "cat.png")
      {:ok, deck} = Space.create_deck(space, "Pitch")
      {:ok, slide} = Space.insert_slide(space, deck["id"], %{"title" => "One", "imageId" => nil})
      refute Map.has_key?(slide, "imageId")
      show = &Space.update_slide(space, slide["id"], %{"imageId" => &1})

      assert {:error, :not_found, _} = show.("nothing")
      assert {:ok, %{"imageId" => id, "title" => "One"}} = show.(image["id"])
      assert id == image["id"]
      assert {:ok, %{"imageId" => nil}} = show.(nil)
      {:ok, _} = Space.trash_image(space, image["id"])
      assert {:error, :trashed, _} = show.(image["id"])
    end
  end

  describe "a page copied into another Space" do
    setup do
      {:ok, other} = Space.create("Shared")
      %{other: other["id"]}
    end

    defp shapes(space, page) do
      {:ok, %{blocks: blocks}} = Space.page(space, page)
      Enum.map(blocks, &Map.drop(&1, ~w(id pageId order revision createdAt updatedAt)))
    end

    test "says what the page says, and has none of its comments", %{space: space, other: other} do
      markdown = "# Plan\nRight under\n\n\n| a |\n|---|\n\n- [x] done\n\n```elixir\ncode\n```\n"
      {:ok, page} = Space.import_markdown(space, markdown)
      {:ok, %{blocks: [block | _]}} = Space.page(space, page["id"])
      {:ok, _} = Space.add_comment(space, page["id"], block["id"], "Why?")

      assert {:ok, copy} = Space.copy_page(space, page["id"], other)
      assert copy["title"] == page["title"]
      refute copy["id"] == page["id"]
      assert Space.export_markdown(other, copy["id"]) == {:ok, markdown}
      assert shapes(other, copy["id"]) == shapes(space, page["id"])

      assert {:ok, %{comments: []}} = Space.page(other, copy["id"])
      assert {:ok, %{comments: [%{"body" => "Why?"}]}} = Space.page(space, page["id"])
    end

    test "neither page follows the other afterwards", %{space: space, other: other} do
      page = page!(space, "Roadmap")
      block!(space, page, "Goals")
      {:ok, copy} = Space.copy_page(space, page, other)
      {:ok, %{blocks: [block]}} = Space.page(other, copy["id"])
      {:ok, _} = Space.update_block(other, block["id"], "Theirs")
      block!(space, page, "Mine")
      assert texts(other, copy["id"]) == ["Theirs"]
      assert texts(space, page) == ["Goals", "Mine"]
    end

    test "a link to a page left behind reads as its name", %{space: space, other: other} do
      page = page!(space, "Roadmap")
      sub = page!(space, "Q3", page)

      {:ok, _} =
        Space.insert_block(space, page, %{"kind" => "subpage_link", "linkedPageId" => sub})

      {:ok, copy} = Space.copy_page(space, page, other)
      assert [%{"kind" => "paragraph", "text" => text}] = shapes(other, copy["id"])
      assert text == "[Q3](##{sub})"

      {:ok, here} = Space.copy_page(space, page, space)
      assert [%{"kind" => "subpage_link", "linkedPageId" => ^sub}] = shapes(space, here["id"])
    end

    test "its images are files of their own; one in the trash is left behind", ctx do
      %{space: space, other: other} = ctx
      page = page!(space, "Roadmap")

      [cat, dog] =
        for name <- ["cat.png", "dog.png"] do
          {:ok, image} = Space.add_image(space, upload(), name)
          spec = %{"kind" => "image", "imageId" => image["id"]}
          {:ok, _} = Space.insert_block(space, page, spec)
          image["id"]
        end

      {:ok, _} = Space.trash_image(space, dog)
      {:ok, copy} = Space.copy_page(space, page, other)

      assert [%{"kind" => "image", "imageId" => own, "text" => "cat.png"}, left] =
               shapes(other, copy["id"])

      assert %{"kind" => "paragraph", "text" => "![dog.png](space-image:" <> _} = left

      {:ok, _} = Space.trash_image(space, cat)
      {:ok, _} = Space.delete_image(space, cat)
      assert File.read!(ImageFile.existing(own)) == @png
      {:ok, state} = Space.state(other)
      assert %{"name" => "cat.png", "width" => 3} = Images.get(state, own)
    end

    test "a chart and what a run wrote are copied as the Markdown they read as", ctx do
      %{space: space, other: other} = ctx
      page = page!(space, "Roadmap")

      chart = %{
        "type" => "bar",
        "title" => "Turns",
        "request" => "turns",
        "source" => "Numbers from this page",
        "labels" => ["a"],
        "series" => [%{"name" => "s", "values" => [1]}]
      }

      {:ok, _} = Space.put_chart(space, page, chart, nil)
      {:ok, markdown} = Space.export_markdown(space, page)
      {:ok, copy} = Space.copy_page(space, page, other)
      assert Space.export_markdown(other, copy["id"]) == {:ok, markdown}
      refute Enum.any?(shapes(other, copy["id"]), &(&1["kind"] == "chart"))
    end

    test "is refused for a page or a Space that is not there, and leaves no image", ctx do
      %{space: space, other: other} = ctx
      page = page!(space, "Roadmap")
      {:ok, image} = Space.add_image(space, upload(), "cat.png")

      {:ok, _} =
        Space.insert_block(space, page, %{"kind" => "image", "imageId" => image["id"]})

      files = fn -> Enum.sort(File.ls!(HalC2.Attachments.dir())) end
      before = files.()
      assert {:error, _, _} = Space.copy_page(space, page, "nowhere")
      assert {:error, :not_found, _} = Space.copy_page(space, "nothing", other)
      {:ok, _} = Space.trash_page(space, page)
      assert {:error, :trashed, _} = Space.copy_page(space, page, other)
      assert files.() == before
    end
  end

  describe "order keys" do
    test "keys between neighbours sort between them, at either end and in the middle" do
      first = Order.between(nil, nil)

      keys =
        Enum.reduce(1..40, [first], fn _, [low | _] = acc -> [Order.between(low, nil) | acc] end)

      assert Enum.reverse(keys) == Enum.sort(keys)

      squeezed =
        Enum.reduce(1..40, {first, Order.between(first, nil)}, fn _, {low, high} ->
          mid = Order.between(low, high)
          assert low < mid and mid < high
          {low, mid}
        end)

      assert {_, _} = squeezed
      assert Order.between(nil, first) < first
    end
  end
end
