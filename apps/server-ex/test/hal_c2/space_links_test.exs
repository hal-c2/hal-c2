defmodule HalC2.SpaceLinksTest do
  # `HalC2.Space.Search` and `HalC2.Space.Links` on a real store and streams. The
  # scenarios in `features/space/search-and-links.feature` cover the same ground through
  # the RPCs; these pin the edges: what counts as a link, which page a wikilink finds,
  # and that both read the Space as it is now through every edit, trash and rename.
  use ExUnit.Case

  alias HalC2.Mcp.Tools.Pages, as: McpPages
  alias HalC2.Space
  alias HalC2.Space.{Links, Rpc}

  @moduletag :tmp_dir
  setup %{tmp_dir: dir} do
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    {:ok, space} = Space.create("Knowledge")
    %{space: space["id"]}
  end

  defp page!(space, title, parent \\ nil) do
    {:ok, page} = Space.create_page(space, title, parent)
    page["id"]
  end

  defp block!(space, page, text, kind \\ "paragraph") do
    {:ok, block} = Space.insert_block(space, page, %{"kind" => kind, "text" => text})
    block["id"]
  end

  defp dead(space) do
    {:ok, dead} = Space.dead_links(space)
    Enum.map(dead, &{&1["raw"], &1["reason"]})
  end

  @missing "0b7e3f0e-4d2a-4c55-9a3e-6f1d2c3b4a59"

  describe "Links.extract_inline/1" do
    test "finds wikilinks, labelled wikilinks and page links in order" do
      text = "See [[Architecture]], [Overview](#p-1), and [[Design Doc|the spec]]."

      assert [
               %{kind: "wikilink", title: "Architecture", label: "Architecture"},
               %{kind: "page_link", page: "p-1", label: "Overview", raw: "[Overview](#p-1)"},
               %{kind: "wikilink", title: "Design Doc", label: "the spec"}
             ] = Links.extract_inline(text)
    end

    test "an empty label falls back to the title" do
      assert [%{label: "Plan"}] = Links.extract_inline("[[Plan|  ]]")
    end

    test "leaves out code spans, fenced code and images" do
      text = """
      Inline `[[NotALink]]` and ``[AlsoNot](#p-1)`` and real [[RealPage]].

      ```markdown
      [[InsideFence]]
      [FenceLink](#p-2)
      ```

      After the fence [After](#p-3) and ![diagram](#img-1).
      """

      assert [%{title: "RealPage"}, %{page: "p-3"}] = Links.extract_inline(text)
    end

    test "a line that starts with inline triple-backtick code opens no fence" do
      assert [%{title: "Real"}] = Links.extract_inline("```[[Code]]``` is code\n[[Real]]")
    end

    test "a code span opens and closes on whole runs of backticks" do
      # Neither a run's tail nor its head is a span's edge: these are no code.
      assert [%{title: "A"}] = Links.extract_inline("``[[A]]`")
      assert [%{title: "B"}] = Links.extract_inline("`[[B]]``")
      # A span runs over a longer run of backticks inside it.
      assert [] = Links.extract_inline("`a``[[C]]`")
      assert [] = Links.extract_inline("``a`[[D]]``")
    end

    test "an escaped bracket opens no link" do
      assert [] = Links.extract_inline("\\[Label](#p-1) and \\[[Wiki]]")
      assert [] = Links.extract_inline("\\\\\\[Label](#p-1)")
      # An escaped backslash escapes nothing after it.
      assert [%{page: "p-1"}, %{title: "Wiki"}] =
               Links.extract_inline("\\\\[Label](#p-1) and \\\\[[Wiki]]")
    end
  end

  describe "search" do
    test "title matches come first, a body match names its block", %{space: space} do
      body_page = page!(space, "Daily Notes")
      _ = block!(space, body_page, "First unrelated block")
      match = block!(space, body_page, "We reviewed the telemetry pipeline today.")
      title_page = page!(space, "Telemetry Overview")
      _ = block!(space, title_page, "Metrics and traces for the cluster.")

      assert {:ok, [first, second]} = Space.search(space, "telemetry")
      assert %{"pageId" => ^title_page, "matchedIn" => "title", "blockId" => nil} = first
      assert first["snippet"] == "Metrics and traces for the cluster."
      assert %{"pageId" => ^body_page, "matchedIn" => "body", "blockId" => ^match} = second
      assert second["snippet"] =~ "telemetry"
    end

    test "every word must be somewhere on the page; punctuation is text", %{space: space} do
      p = page!(space, "Event Sourcing")
      _ = block!(space, p, "Notes on C++ and \"quoted\" terms.")

      assert {:ok, [%{"pageId" => ^p, "matchedIn" => "both"}]} =
               Space.search(space, "event quoted")

      assert {:ok, [%{"pageId" => ^p}]} = Space.search(space, "sour (\"QUOTED\")")
      other = page!(space, "Caches")
      _ = block!(space, other, "A cluster of c caches, e and g.")
      assert {:ok, [%{"pageId" => ^p}]} = Space.search(space, "C++")
      assert {:ok, [%{"pageId" => ^p}]} = Space.search(space, "notes (c++).")
      assert {:ok, []} = Space.search(space, "C#")
      assert {:ok, []} = Space.search(space, "e.g.")
      assert {:ok, [_, _]} = Space.search(space, "(\"c\")")
      assert {:ok, []} = Space.search(space, "event missing")
      assert {:ok, []} = Space.search(space, "->")
      assert {:ok, []} = Space.search(space, "   ")
      assert {:error, :invalid, _} = Space.search(space, nil)
    end

    test "a long block is cut around the match", %{space: space} do
      p = page!(space, "Long")

      _ =
        block!(
          space,
          p,
          String.duplicate("filler ", 40) <> "needle " <> String.duplicate("x", 300)
        )

      assert {:ok, [%{"snippet" => "…" <> rest}]} = Space.search(space, "needle")
      assert rest =~ "needle"
      assert String.length(rest) <= 160
    end

    test "follows edits, trash, restore and other Spaces", %{space: space} do
      {:ok, other} = Space.create("Other")
      _ = block!(other["id"], page!(other["id"], "Quantum"), "Entanglement")

      p = page!(space, "Draft")
      b = block!(space, p, "Initial obsidian draft")
      assert {:ok, [%{"pageId" => ^p}]} = Space.search(space, "obsidian")
      assert {:ok, []} = Space.search(space, "quantum")

      {:ok, _} = Space.update_block(space, b, "Updated granite text")
      assert {:ok, []} = Space.search(space, "obsidian")
      assert {:ok, [_]} = Space.search(space, "granite")

      {:ok, _} = Space.trash_page(space, p)
      assert {:ok, []} = Space.search(space, "granite")
      {:ok, _} = Space.restore_page(space, p)
      assert {:ok, [_]} = Space.search(space, "granite")
    end

    test "a page under a trashed page is not found", %{space: space} do
      parent = page!(space, "Parent")
      child = page!(space, "Child", parent)
      _ = block!(space, child, "Hidden aurora detail")

      {:ok, _} = Space.trash_page(space, parent)
      assert {:ok, []} = Space.search(space, "aurora")
      {:ok, _} = Space.restore_page(space, parent)
      assert {:ok, [%{"pageId" => ^child}]} = Space.search(space, "aurora")
    end

    test "the limit caps the results", %{space: space} do
      for n <- 1..3, do: page!(space, "Note #{n}")
      assert {:ok, [_, _]} = Space.search(space, "note", 2)
    end
  end

  describe "links" do
    test "subpage blocks, wikilinks and page links, each way", %{space: space} do
      arch = page!(space, "Architecture")
      spec = page!(space, "Spec")
      sub = page!(space, "Subpage", arch)

      {:ok, _} =
        Space.insert_block(space, arch, %{"kind" => "subpage_link", "linkedPageId" => sub})

      _ = block!(space, spec, "See [[architecture|the arch]] and [Sub](##{sub}).")
      _ = block!(space, spec, "In code: `[[Architecture]]` is not a link.")
      _ = block!(space, spec, "[[Architecture]]", "code")

      {:ok, links} = Space.page_links(space, spec)

      assert [
               %{
                 "kind" => "wikilink",
                 "targetPageId" => ^arch,
                 "label" => "the arch",
                 "dead" => false
               },
               %{"kind" => "page_link", "targetPageId" => ^sub, "targetTitle" => "Subpage"}
             ] = links["outgoing"]

      {:ok, links} = Space.page_links(space, arch)
      assert [%{"sourcePageId" => ^spec, "kind" => "wikilink"}] = links["backlinks"]
      assert [%{"kind" => "subpage_link", "targetPageId" => ^sub}] = links["outgoing"]

      {:ok, links} = Space.page_links(space, sub)

      assert Enum.map(links["backlinks"], &{&1["sourcePageId"], &1["kind"]}) == [
               {arch, "subpage_link"},
               {spec, "page_link"}
             ]

      assert dead(space) == []
    end

    test "a heading anchor is not a page link", %{space: space} do
      p = page!(space, "Guide")
      _ = block!(space, p, "Jump to [setup](#setup) or [the plan](##{@missing}).")
      assert dead(space) == [{"[the plan](##{@missing})", "missing"}]
    end

    test "dead links follow create, trash, restore and rename", %{space: space} do
      hub = page!(space, "Hub")
      roadmap = page!(space, "Roadmap")
      child = page!(space, "Child", hub)

      {:ok, _} =
        Space.insert_block(space, hub, %{"kind" => "subpage_link", "linkedPageId" => child})

      _ = block!(space, hub, "Check [[Future Page]] and [[Roadmap]].")

      assert dead(space) == [{"[[Future Page]]", "missing"}]

      future = page!(space, "Future Page")
      assert dead(space) == []

      assert {:ok, %{"backlinks" => [%{"sourcePageId" => ^hub}]}} =
               Space.page_links(space, future)

      {:ok, _} = Space.trash_page(space, roadmap)
      {:ok, _} = Space.trash_page(space, child)
      assert Enum.sort(dead(space)) == Enum.sort([{child, "trashed"}, {"[[Roadmap]]", "trashed"}])

      {:ok, _} = Space.restore_page(space, roadmap)
      {:ok, _} = Space.restore_page(space, child)
      assert dead(space) == []

      _ = block!(space, hub, "By id: [Plan](##{roadmap})")
      {:ok, _} = Space.rename_page(space, roadmap, "2026 Roadmap")
      assert dead(space) == [{"[[Roadmap]]", "missing"}]

      assert {:ok, %{"backlinks" => [%{"kind" => "page_link"}]}} =
               Space.page_links(space, roadmap)
    end

    test "a wikilink finds a live page before a trashed one of the same title", %{space: space} do
      old = page!(space, "Plan")
      {:ok, _} = Space.trash_page(space, old)
      new = page!(space, "plan")
      _ = block!(space, page!(space, "Hub"), "[[Plan]]")

      assert {:ok, %{"backlinks" => [_]}} = Space.page_links(space, new)
      assert dead(space) == []
    end

    test "a trashed page's links are not counted", %{space: space} do
      target = page!(space, "Target")
      source = page!(space, "Source")
      _ = block!(space, source, "[[Target]] and [[Nowhere]]")
      {:ok, _} = Space.trash_page(space, source)

      assert {:ok, %{"backlinks" => []}} = Space.page_links(space, target)
      assert dead(space) == []
    end

    test "a page linking itself has no backlink from itself", %{space: space} do
      p = page!(space, "SelfRef")
      _ = block!(space, p, "Links back to [[SelfRef]].")

      assert {:ok, %{"outgoing" => [%{"targetPageId" => ^p}], "backlinks" => []}} =
               Space.page_links(space, p)
    end

    test "an unknown page is not found", %{space: space} do
      assert {:error, :not_found, _} = Space.page_links(space, @missing)
    end
  end

  test "the RPCs and MCP tools answer the same", %{space: space} do
    a = page!(space, "Alpha")
    b = page!(space, "Beta")
    _ = block!(space, a, "Discusses [[Beta]] and [[Ghost]].")

    assert {:ok, %{"results" => [%{"pageId" => ^a}]}} =
             Rpc.handle("search", %{"spaceId" => space, "query" => "Discusses"})

    assert {:ok, %{"pageId" => ^b, "backlinks" => [%{"sourcePageId" => ^a}]}} =
             Rpc.handle("page.links", %{"spaceId" => space, "pageId" => b})

    assert {:ok, %{"deadLinks" => [%{"raw" => "[[Ghost]]", "reason" => "missing"}]}} =
             Rpc.handle("links.dead", %{"spaceId" => space})

    caller = %{thread_id: "thread-1"}

    assert {:ok, %{"results" => [%{"pageId" => ^a}]}} =
             McpPages.run("hal_c2_page_search", %{"spaceId" => space, "query" => "Ghost"}, caller)

    assert {:ok, %{"backlinks" => [%{"sourcePageId" => ^a}]}} =
             McpPages.run("hal_c2_page_links", %{"spaceId" => space, "pageId" => b}, caller)

    assert {:ok, %{"deadLinks" => [%{"raw" => "[[Ghost]]"}]}} =
             McpPages.run("hal_c2_space_dead_links", %{"spaceId" => space}, caller)
  end
end
