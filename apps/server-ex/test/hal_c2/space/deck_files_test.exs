defmodule HalC2.Space.DeckFilesTest do
  # Decks and images that are a project's files (`HalC2.Space.Files`), on a real store,
  # streams and project folder. How a text reads as slides is `slides_test.exs`; orders of
  # edits on either side are `prop/hal_c2/space_deck_files_prop_test.exs`.
  use ExUnit.Case, async: false

  alias HalC2.Space
  alias HalC2.Space.{Files, ImageFile}

  @png <<0x89, "PNG\r\n", 0x1A, "\n", 13::32, "IHDR", 3::32, 2::32, 8, 6, 0, 0, 0>>
  @wide <<0x89, "PNG\r\n", 0x1A, "\n", 13::32, "IHDR", 9::32, 2::32, 8, 6, 0, 0, 0>>

  @text "# Launch\n\nWe ship.\n\n---\n\n##  Why ##\n\n\n* faster\n* smaller\n\n-----\n\nNo heading\n"

  @moduletag :tmp_dir
  setup %{tmp_dir: dir} do
    work = Path.join(dir, "work")
    for folder <- ~w(slides assets), do: File.mkdir_p!(Path.join(work, folder))
    git = [cd: work, env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}]]
    {_, 0} = System.cmd("git", ~w(init -q -b main), git)

    # Images are kept in the home's attachments: this test's own.
    home = Application.get_env(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, Path.join(dir, "home"))
    on_exit(fn -> Application.put_env(:hal_c2, :home, home) end)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Settings)
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(Files)

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "demo",
        "title" => "demo",
        "workspaceRoot" => work
      })

    HalC2.Streams.flush_shell("demo")
    :sys.get_state(HalC2.Shell)

    root = Path.expand(work)
    section!(root, [{"slides/*.md", "deck"}, {"assets/*", "image"}, {"**/*.md", "page"}])
    %{root: root}
  end

  defp section!(root, entries) do
    files = for {path, kind} <- entries, do: %{"path" => path, "kind" => kind}
    json = JSON.encode!(%{"spaces" => %{"files" => files}})
    File.write!(Path.join(root, "hal-c2.json"), json)
  end

  defp space, do: Space.project_space_id("demo")
  defp disk(root, path), do: File.read!(Path.join(root, path))

  defp write!(root, path, text) do
    seen = Files.generation(root)
    File.write!(Path.join(root, path), text)
    Files.changed(root)
    :ok = Files.await(root, seen)
  end

  defp deck!(root, path, text) do
    File.write!(Path.join(root, path), text)
    {:ok, %{"kind" => "deck", "deck" => deck}} = Space.open_file("demo", path)
    deck["id"]
  end

  defp deck(id) do
    {:ok, %{deck: deck}} = Space.deck(space(), id)
    deck
  end

  defp slides(id) do
    {:ok, %{slides: slides}} = Space.deck(space(), id)
    slides
  end

  defp said(id), do: Enum.map(slides(id), &{&1["title"], &1["body"]})

  defp edit!(id, title, fields) do
    slide = Enum.find(slides(id), &(&1["title"] == title))
    {:ok, _} = Space.update_slide(space(), slide["id"], fields)
  end

  defp image(id) do
    {:ok, state} = Space.state(space())
    Space.Images.get(state, id)
  end

  defp kept(id), do: File.read!(ImageFile.path(id))

  describe "a deck that is a file" do
    test "opening it leaves the file as it is, and opening it again is the same deck",
         %{root: root} do
      id = deck!(root, "slides/launch.md", @text)
      assert disk(root, "slides/launch.md") == @text

      assert said(id) == [
               {"Launch", "We ship."},
               {"Why", "* faster\n* smaller"},
               {"", "No heading"}
             ]

      assert %{"title" => "Launch", "file" => %{"path" => "slides/launch.md"}} = deck(id)
      ids = Enum.map(slides(id), & &1["id"])

      assert {:ok, %{"created" => false, "deck" => %{"id" => ^id}}} =
               Space.open_file("demo", "slides/launch.md")

      assert Enum.map(slides(id), & &1["id"]) == ids
      assert disk(root, "slides/launch.md") == @text
    end

    test "an edit of it writes its own part, the others byte for byte", %{root: root} do
      id = deck!(root, "slides/launch.md", @text)
      edit!(id, "Launch", %{"body" => "We ship today."})

      assert disk(root, "slides/launch.md") ==
               String.replace(@text, "We ship.", "We ship today.")

      {:ok, _} = Space.insert_slide(space(), id, %{"title" => "End"})

      assert disk(root, "slides/launch.md") ==
               String.replace(@text, "We ship.", "We ship today.")
               |> String.replace("No heading\n", "No heading\n\n---\n\n# End\n")

      [first | _] = slides(id)
      {:ok, _} = Space.delete_slide(space(), first["id"])
      assert "##  Why ##\n\n\n* faster" <> _ = disk(root, "slides/launch.md")
      assert deck(id)["title"] == "Why"
    end

    test "front matter and CRLF line ends stay", %{root: root} do
      text = "---\ntheme: dark\n---\n\n# Launch\n\n---\n\n# Why\n"
      id = deck!(root, "slides/launch.md", String.replace(text, "\n", "\r\n"))
      assert said(id) == [{"Launch", ""}, {"Why", ""}]
      edit!(id, "Why", %{"body" => "a\nb"})

      assert disk(root, "slides/launch.md") ==
               String.replace(text <> "\na\nb\n", "\n", "\r\n")
    end

    test "takes what an agent wrote in the file, the slides that read the same kept",
         %{root: root} do
      id = deck!(root, "slides/launch.md", @text)
      [_, why, last] = Enum.map(slides(id), & &1["id"])

      write!(
        root,
        "slides/launch.md",
        String.replace(@text, "We ship.\n", "We ship.\n\n---\n\n# How\n")
      )

      assert [_, _, ^why, ^last] = Enum.map(slides(id), & &1["id"])
      assert Enum.map(said(id), &elem(&1, 0)) == ["Launch", "How", "Why", ""]
      assert deck(id)["file"]["conflictAt"] == nil
    end

    test "an edit after the file changed elsewhere merges with it", %{root: root} do
      id = deck!(root, "slides/launch.md", @text)
      changed = String.replace(@text, "smaller", "much smaller")
      File.write!(Path.join(root, "slides/launch.md"), changed)
      edit!(id, "Launch", %{"body" => "We ship today."})

      assert disk(root, "slides/launch.md") ==
               String.replace(changed, "We ship.", "We ship today.")

      assert [{_, "We ship today."}, {_, "* faster\n* much smaller"}, _] = said(id)
      assert deck(id)["file"]["conflictAt"] == nil
    end

    test "the file wins over an edit of the same words, and the deck says so", %{root: root} do
      id = deck!(root, "slides/launch.md", @text)
      changed = String.replace(@text, "We ship.", "They ship.")
      File.write!(Path.join(root, "slides/launch.md"), changed)
      [launch | _] = slides(id)

      assert {:ok, %{"body" => "You ship."}, :file_won} =
               Space.update_slide(space(), launch["id"], %{"body" => "You ship."})

      assert disk(root, "slides/launch.md") == changed
      assert [{_, "They ship."} | _] = said(id)
      assert deck(id)["file"]["conflictAt"] != nil

      # The next edit it takes says it no more.
      edit!(id, "Launch", %{"body" => "You ship."})
      assert deck(id)["file"]["conflictAt"] == nil
      assert disk(root, "slides/launch.md") == @text |> String.replace("We ship", "You ship")
    end

    test "each edit the file won over says so, to a client and to an agent", %{root: root} do
      id = deck!(root, "slides/launch.md", "# A\n\none\n\n---\n\n# B\n\ntwo\n")
      ref = %{"spaceId" => space(), "deckId" => id}

      # The file is another since the deck last read it, and ends otherwise, which leaves
      # nothing to merge from.
      lose = fn n, method, input ->
        text = "# A\n\n#{n}\n\n---\n\n# B #{n}\n\n#{n}" <> String.duplicate("\n", n + 1)
        [_, b] = slides(id)
        File.write!(Path.join(root, "slides/launch.md"), text)
        reply = Space.Rpc.handle(method, ref |> Map.put("slideId", b["id"]) |> Map.merge(input))
        assert disk(root, "slides/launch.md") == text
        assert [_, _] = said(id)
        reply
      end

      assert {:ok, %{"fileWon" => true, "slide" => %{"body" => "mine"}}} =
               lose.(1, "slide.update", %{"body" => "mine"})

      assert {:ok, %{"fileWon" => true, "slide" => %{"title" => "C"}}} =
               lose.(2, "slide.insert", %{"title" => "C"})

      assert {:ok, %{"fileWon" => true, "slide" => _}} =
               lose.(3, "slide.move", %{"afterSlideId" => nil})

      assert {:ok, %{"fileWon" => true, "slideId" => _}} = lose.(4, "slide.delete", %{})

      assert {:ok, %{"fileWon" => true, "deck" => _}} =
               lose.(5, "deck.rename", %{"title" => "Mine"})

      [_, b] = slides(id)
      File.write!(Path.join(root, "slides/launch.md"), "# A\n\n6\n\n---\n\n# B 6\n\n6")
      args = %{"spaceId" => space(), "slideId" => b["id"], "body" => "mine"}
      caller = %{thread_id: "agent"}

      assert {:ok, %{"fileWon" => true, "note" => note}} =
               HalC2.Mcp.Tools.Pages.run("hal_c2_deck_slide_update", args, caller)

      assert note =~ "Read the deck again"
    end

    test "an edit that reached the file says nothing of it, merged or not", %{root: root} do
      id = deck!(root, "slides/launch.md", @text)
      [launch, why | _] = slides(id)

      update =
        &Space.Rpc.handle("slide.update", %{
          "spaceId" => space(),
          "slideId" => &1["id"],
          "body" => &2
        })

      assert {:ok, reply} = update.(launch, "We ship today.")
      assert Map.keys(reply) == ["slide"]

      File.write!(
        Path.join(root, "slides/launch.md"),
        String.replace(disk(root, "slides/launch.md"), "* faster", "* faster still")
      )

      assert {:ok, reply} = update.(launch, "We shipped.")
      assert Map.keys(reply) == ["slide"]

      assert said(id) |> Enum.take(2) == [
               {"Launch", "We shipped."},
               {"Why", "* faster still\n* smaller"}
             ]

      # A file that is back wins over the edit that finds it, as the reply says.
      File.rm!(Path.join(root, "slides/launch.md"))
      Files.changed(root)
      Files.drain()
      assert {:ok, reply} = update.(why, "kept on the deck")
      assert Map.keys(reply) == ["slide"]
      File.write!(Path.join(root, "slides/launch.md"), @text)
      assert {:ok, %{"fileWon" => true}} = update.(launch, "mine")
    end

    test "its name and its first heading are one", %{root: root} do
      id = deck!(root, "slides/launch.md", @text)
      {:ok, _} = Space.rename_deck(space(), id, "Lift-off")
      assert "# Lift-off\n\nWe ship." <> _ = disk(root, "slides/launch.md")
      edit!(id, "Lift-off", %{"title" => "Landing"})
      assert deck(id)["title"] == "Landing"

      # With no heading the file's name is the deck's until it is given one.
      other = deck!(root, "slides/plain.md", "just text\n")
      assert deck(other)["title"] == "plain"
      {:ok, _} = Space.rename_deck(space(), other, "Named")
      assert disk(root, "slides/plain.md") == "# Named\n\njust text\n"
    end

    test "a slide put above a tight --- does not become a heading", %{root: root} do
      id = deck!(root, "slides/tight.md", "# A\n---\n# B\n")
      edit!(id, "A", %{"body" => "text"})
      assert disk(root, "slides/tight.md") == "# A\n\ntext\n\n---\n# B\n"
      {:ok, _} = Space.sync_file(space(), {"deck", id})
      assert said(id) == [{"A", "text"}, {"B", ""}]
    end

    test "the slide after an empty one stays apart from what is above it now", %{root: root} do
      id = deck!(root, "slides/gaps.md", "# A\n\n---\n\n---\n\n# B\n")
      [_a, empty, b] = slides(id)
      {:ok, _} = Space.move_slide(space(), empty["id"], b["id"])
      assert disk(root, "slides/gaps.md") == "# A\n\n---\n\n# B\n\n---\n"
      assert said(id) == [{"A", ""}, {"B", ""}, {"", ""}]
    end

    test "a slide that was first takes the break its file has above it now", %{root: root} do
      id = deck!(root, "slides/first.md", "# A\n\n-----\n# B\n")
      [a, _b] = slides(id)
      {:ok, _} = Space.delete_slide(space(), a["id"])
      assert disk(root, "slides/first.md") == "# B\n"

      write!(root, "slides/first.md", "# C\n\n---\n\n# B\n")
      edit!(id, "C", %{"title" => "D"})
      assert disk(root, "slides/first.md") == "# D\n\n---\n\n# B\n"
    end

    test "a title that ends in a hash is read back with it", %{root: root} do
      id = deck!(root, "slides/hash.md", "# A\n")
      edit!(id, "A", %{"title" => "C #"})
      assert disk(root, "slides/hash.md") == "# C # #\n"
      write!(root, "slides/hash.md", "# C # #\n\nmore\n")
      assert said(id) == [{"C #", "more"}]
    end

    test "says its file is gone, keeps an edit made meanwhile until it is back", c do
      id = deck!(c.root, "slides/launch.md", @text)
      path = Path.join(c.root, "slides/launch.md")
      File.rm!(path)
      seen = Files.generation(c.root)
      Files.changed(c.root)
      :ok = Files.await(c.root, seen)
      assert %{"missing" => true, "unwritten" => false} = deck(id)["file"]

      edit!(id, "Launch", %{"body" => "Later."})
      assert %{"missing" => true, "unwritten" => true} = deck(id)["file"]
      refute File.exists?(path)
      assert [{_, "Later."} | _] = said(id)

      write!(c.root, "slides/launch.md", @text)
      assert [{_, "We ship."} | _] = said(id)

      assert %{"missing" => false, "unwritten" => false, "conflictAt" => at} = deck(id)["file"]
      assert at != nil
    end

    test "follows its file to where it moved, among the project's decks", %{root: root} do
      id = deck!(root, "slides/launch.md", @text)
      File.write!(Path.join(root, "launch.md"), @text)
      File.rename!(Path.join(root, "slides/launch.md"), Path.join(root, "slides/new.md"))
      write!(root, "other.md", "x\n")
      assert %{"path" => "slides/new.md", "missing" => false} = deck(id)["file"]
    end

    test "refuses an edit its file cannot take, in a sentence, and stays as it was", c do
      id = deck!(c.root, "slides/launch.md", @text)
      path = Path.join(c.root, "slides/launch.md")
      [slide | _] = slides(id)
      edit = fn -> Space.update_slide(space(), slide["id"], %{"body" => "x"}) end

      File.write!(path, <<0xFF, 0xFE>>)
      assert {:error, :unavailable, message} = edit.()

      assert message ==
               "slides/launch.md could not be read: it is not UTF-8 text. The deck is as it was."

      {_, 0} = System.cmd("truncate", ["-s", "5M", path])
      assert {:error, :unavailable, message} = edit.()
      assert message =~ "it is larger than 4 MB"
      assert [{_, "We ship."} | _] = said(id)
    end

    test "a file the project now says is a page opens as one, and the deck goes to the trash",
         %{root: root} do
      id = deck!(root, "slides/launch.md", @text)
      section!(root, [{"**/*.md", "page"}])

      assert {:ok, %{"kind" => "page", "page" => _}} =
               Space.open_file("demo", "slides/launch.md")

      assert deck(id)["trashedAt"] != nil
      assert disk(root, "slides/launch.md") == @text
    end
  end

  describe "an image that is a file" do
    setup %{root: root} do
      File.write!(Path.join(root, "assets/logo.png"), @png)
      {:ok, %{"kind" => "image", "image" => image}} = Space.open_file("demo", "assets/logo.png")
      %{id: image["id"], path: Path.join(root, "assets/logo.png")}
    end

    test "is the file's bytes, which are nowhere in the Space's log", %{id: id} do
      assert %{"name" => "logo.png", "width" => 3, "height" => 2} = entity = image(id)
      assert %{"missing" => false, "size" => size} = entity["file"]
      assert size == byte_size(@png)
      assert kept(id) == @png
      refute inspect(entity, binaries: :as_binaries) =~ inspect(@png, binaries: :as_binaries)
    end

    test "is the new file once it is replaced, and is not kept again while it is the same", c do
      write!(c.root, "assets/logo.png", @wide)
      assert %{"width" => 9} = image(c.id)
      assert kept(c.id) == @wide

      before = image(c.id)
      # What is kept is left alone while the file is as it was last read.
      File.touch!(ImageFile.path(c.id), 1_000_000)
      write!(c.root, "assets/logo.png", @wide)
      assert image(c.id) == before
      assert File.stat!(ImageFile.path(c.id), time: :posix).mtime == 1_000_000
    end

    test "says its file is gone and shows as it was, and is back with the file", c do
      File.rm!(c.path)
      write!(c.root, "other.md", "x\n")
      assert image(c.id)["file"]["missing"]
      assert kept(c.id) == @png

      write!(c.root, "assets/logo.png", @wide)
      refute image(c.id)["file"]["missing"]
      assert kept(c.id) == @wide
    end

    test "follows its file to where it moved", c do
      File.rename!(c.path, Path.join(c.root, "assets/mark.png"))
      write!(c.root, "other.md", "x\n")
      assert %{"name" => "mark.png", "file" => %{"path" => "assets/mark.png"}} = image(c.id)
    end

    test "stays as it was when its file is no image any more, and opening it says why", c do
      write!(c.root, "assets/logo.png", "<script>alert(1)</script>")
      assert image(c.id)["width"] == 3
      assert kept(c.id) == @png
      assert {:error, :invalid, message} = Space.open_file("demo", "assets/logo.png")

      assert message ==
               "assets/logo.png cannot be shown. That file is not a PNG, JPEG, GIF or WebP image."
    end

    test "comes back from the trash as its file is now", c do
      {:ok, _} = Space.trash_image(space(), c.id)
      write!(c.root, "assets/logo.png", @wide)
      assert kept(c.id) == @png

      seen = Files.generation(c.root)
      {:ok, _} = Space.restore_image(space(), c.id)
      :ok = Files.await(c.root, seen)
      assert kept(c.id) == @wide
    end

    test "is asked for again at the address it is shown at, as it can change", c do
      cached = fn space_id, id ->
        resource = %{"_tag" => "space-image", "spaceId" => space_id, "imageId" => id}
        {:ok, %{"relativeUrl" => url}} = HalC2.Attachments.create_url(%{"resource" => resource})
        [token, name] = url |> String.trim_leading("/api/assets/") |> String.split("/")
        {:ok, 200, headers, body} = HalC2.Attachments.serve(token, %{}, URI.decode(name))
        with {:stream, pid, _} <- body, do: Process.exit(pid, :kill)
        :proplists.get_value("cache-control", headers)
      end

      assert cached.(space(), c.id) == "private, no-cache"
    end
  end

  describe "what does not open" do
    test "says why, and makes nothing", %{root: root, tmp_dir: dir} do
      File.mkdir_p!(Path.join(root, "slides/folder.md"))
      File.write!(Path.join(root, "slides/bytes.md"), <<0xFF, 0xFE>>)

      File.write!(
        Path.join(root, "assets/drawn.svg"),
        "<svg xmlns='http://www.w3.org/2000/svg'/>"
      )

      File.write!(Path.join(root, "assets/big.png"), @png)
      {_, 0} = System.cmd("truncate", ["-s", "11M", Path.join(root, "assets/big.png")])
      {_, 0} = System.cmd("truncate", ["-s", "5M", Path.join(root, "slides/big.md")])
      File.write!(Path.join(dir, "secret.png"), @png)
      File.ln_s!(Path.join(dir, "secret.png"), Path.join(root, "assets/link.png"))

      for {path, reason, words} <- [
            {"slides/folder.md", :not_found, "There is no file slides/folder.md"},
            {"slides/bytes.md", :unavailable, "it is not UTF-8 text"},
            {"slides/big.md", :unavailable, "it is larger than 4 MB"},
            {"assets/drawn.svg", :invalid, "not a PNG, JPEG, GIF or WebP image"},
            {"assets/big.png", :invalid, "Images may be at most 10 MB."},
            {"assets/gone.png", :not_found, "There is no file assets/gone.png"},
            {"assets/link.png", :invalid, "is not in the project"},
            {"../secret.png", :invalid, "is not in the project"}
          ] do
        assert {^path, {:error, ^reason, message}} = {path, Space.open_file("demo", path)}
        assert message =~ words
      end

      assert space() == nil
    end

    test "a client that opens pages alone is told a deck is not one", %{root: root} do
      File.write!(Path.join(root, "slides/launch.md"), @text)
      refused = "slides/launch.md opens as a slide deck, not as a page."

      assert {:error, :not_space_file, ^refused} =
               Space.open_file("demo", "slides/launch.md", nil, "page")

      # Nor does an open queued before an upgrade, which waits for a page.
      for old <- [{:open, "demo", "slides/launch.md"}, {:open, "demo", "slides/launch.md", nil}],
          do: assert({:error, :not_space_file, ^refused} = GenServer.call(Files, old))
    end
  end

  describe "the project's files" do
    test "are listed apart by kind, with what each opened as", %{root: root} do
      File.write!(Path.join(root, "guide.md"), "# Guide\n")
      File.write!(Path.join(root, "slides/b.md"), "# B\n")
      File.write!(Path.join(root, "assets/logo.png"), @png)
      id = deck!(root, "slides/a.md", "# A\n")
      Space.open_file("demo", "assets/logo.png")
      File.rm!(Path.join(root, "slides/a.md"))

      {:ok, list} = Files.list("demo")
      assert [%{"relativePath" => "guide.md", "kind" => "page"}] = list["files"]
      assert list["missing"] == []

      assert [
               %{"relativePath" => "slides/a.md", "missing" => true, "deck" => opened},
               %{"relativePath" => "slides/b.md", "missing" => false, "deck" => nil}
             ] = list["decks"]

      assert opened == %{"spaceId" => space(), "deckId" => id, "title" => "A"}

      assert [%{"relativePath" => "assets/logo.png", "image" => %{"name" => "logo.png"}}] =
               list["images"]
    end

    test "a scan proposes pages alone, under the decks and images the project named",
         %{root: root} do
      for path <- ~w(guide.md slides/launch.md), do: File.write!(Path.join(root, path), "# A\n")
      section!(root, [{"slides/*.md", "deck"}, {"assets/*", "image"}])

      others = [
        %{"path" => "slides/*.md", "kind" => "deck"},
        %{"path" => "assets/*", "kind" => "image"}
      ]

      assert {:ok, %{"status" => "kept", "others" => ^others}} = Files.scan("demo")

      assert {:ok, %{"status" => "written", "others" => ^others, "entries" => pages}} =
               Files.scan("demo", true)

      assert pages != [] and Enum.all?(pages, &(&1["kind"] == "page"))
      assert {:ok, :project, entries} = HalC2.ProjectFile.spaces(root)
      assert entries == others ++ pages
      assert {:ok, %{"status" => "current"}} = Files.scan("demo")

      # Without a section nothing says the file of slides is a deck.
      File.rm!(Path.join(root, "hal-c2.json"))
      HalC2.Workspace.invalidate(root)
      assert {:ok, %{"entries" => pages} = scanned} = Files.scan("demo")
      assert Enum.all?(pages, &(&1["kind"] == "page"))
      refute Map.has_key?(scanned, "others")
    end

    test "a section with a kind of a newer MC is not written over", %{root: root} do
      File.write!(Path.join(root, "guide.md"), "# A\n")
      section!(root, [{"**/*.md", "page"}, {"*.canvas", "canvas"}])
      before = disk(root, "hal-c2.json")
      assert {:error, :invalid, message} = Files.scan("demo", true)
      assert message =~ ~s(does not know, "canvas")
      assert disk(root, "hal-c2.json") == before
    end
  end
end
