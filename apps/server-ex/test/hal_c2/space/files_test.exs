defmodule HalC2.Space.FilesTest do
  # `HalC2.Space.Files` on a real store, streams and project folder. The scenarios in
  # `features/space/project-files.feature` cover what the user sees; this pins what is
  # not seen: a page writing its file does not set the server reading the folder again.
  use ExUnit.Case, async: false

  alias HalC2.Space
  alias HalC2.Space.{Blocks, Files}

  @moduletag :tmp_dir
  setup %{tmp_dir: dir} do
    work = Path.join(dir, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)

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

    %{root: Path.expand(work)}
  end

  defp open!(root, path, text) do
    File.write!(Path.join(root, path), text)
    {:ok, %{"page" => page}} = Space.open_file("demo", path)
    page["id"]
  end

  # The project's own Space, where its files' pages are.
  defp space, do: Space.project_space_id("demo")

  defp texts(space, page_id) do
    {:ok, state} = Space.state(space)
    Enum.map(Blocks.of_page(state, page_id), & &1["text"])
  end

  # Regression (PR #3026 review): an open queued in the old shape across an in-place
  # upgrade still opens the file, as the file's, and leaves the server up.
  test "a file that is the MC's own does not open as a page", %{root: root} do
    previous = Application.get_env(:hal_c2, :home)
    home = Path.join(root, "mc")
    Application.put_env(:hal_c2, :home, home)
    on_exit(fn -> Application.put_env(:hal_c2, :home, previous) end)

    File.mkdir_p!(home)
    File.write!(Path.join(home, "access-token"), "master-token\n")
    File.ln_s!(Path.join(home, "access-token"), Path.join(root, "token.md"))

    for path <- ["mc/access-token", "token.md"],
        do: assert({:error, :invalid, _} = Space.open_file("demo", path), path)

    assert File.read!(Path.join(home, "access-token")) == "master-token\n"
  end

  test "the list names a page whose file is gone, apart from the files", %{root: root} do
    a = open!(root, "a.md", "# A\n\nalpha\n")
    b = open!(root, "b.md", "# B\n\nbeta\n")
    c = open!(root, "c.md", "# C\n\ngamma\n")
    space = space()
    {:ok, _} = Space.trash_page(space, c)
    for path <- ~w(a.md c.md), do: File.rm!(Path.join(root, path))
    # A link that leads nowhere is no file to open either.
    File.ln_s!("nowhere.md", Path.join(root, "a.md"))

    page = %{"spaceId" => space, "pageId" => a, "title" => "A"}
    {:ok, list} = Files.list("demo")
    assert list["missing"] == [%{"relativePath" => "a.md", "kind" => "page", "page" => page}]
    assert [%{"relativePath" => "b.md", "page" => %{"pageId" => ^b}}] = list["files"]

    File.rm!(Path.join(root, "a.md"))
    File.write!(Path.join(root, "a.md"), "# A\n\nback\n")
    {:ok, list} = Files.list("demo")
    assert list["missing"] == []
    assert Enum.map(list["files"], & &1["relativePath"]) == ~w(a.md b.md)
  end

  test "an open sent in the shape before authors still opens the file", %{root: root} do
    File.write!(Path.join(root, "old.md"), "# Old\n\nqueued\n")
    files = Process.whereis(Files)

    assert {:ok, %{"page" => %{"id" => page_id}, "created" => true}} =
             GenServer.call(Files, {:open, "demo", "old.md"}, 30_000)

    assert "queued" in texts(space(), page_id)
    assert Process.whereis(Files) == files
  end

  test "an edit written to its file does not make the server follow the folder",
       %{root: root} do
    a = open!(root, "a.md", "# A\n\nalpha\n")
    space = space()
    b = open!(root, "b.md", "# B\n\nbeta\n")
    File.write!(Path.join(root, "b.md"), "# B\n\nchanged quietly\n")
    seen = Files.generation(root)

    {:ok, state} = Space.state(space)
    [block] = Blocks.of_page(state, a)
    {:ok, _} = Space.update_block(space, block["id"], "gamma")
    :ok = Files.drain()

    assert File.read!(Path.join(root, "a.md")) == "# A\n\ngamma\n"
    assert Files.generation(root) == seen
    assert texts(space, b) == ["beta"]
  end

  test "a page with no links is still followed after an edit skips looking for its twins",
       %{root: root} do
    a = open!(root, "a.md", "# A\n\nalpha\n")
    space = space()
    {:ok, state} = Space.state(space)
    [block] = Blocks.of_page(state, a)
    {:ok, _} = Space.update_block(space, block["id"], "gamma")
    :ok = Files.drain()

    File.write!(Path.join(root, "a.md"), "# A\n\ndelta\n")
    seen = Files.generation(root)
    Files.changed(root)
    :ok = Files.await(root, seen)

    assert texts(space, a) == ["delta"]
  end

  test "a write through a link the server has not seen yet still reaches the file's page",
       %{root: root} do
    a = open!(root, "a.md", "# A\n\nalpha\n")
    space = space()
    l = open!(root, "l.md", "# A\n\nalpha\n")

    # No page went through a link when the server looked; now l.md is one, unsignalled.
    File.rm!(Path.join(root, "l.md"))
    File.ln_s!("a.md", Path.join(root, "l.md"))

    {:ok, state} = Space.state(space)
    [block] = Blocks.of_page(state, l)
    {:ok, _} = Space.update_block(space, block["id"], "gamma")
    :ok = Files.drain()

    assert File.read!(Path.join(root, "a.md")) == "# A\n\ngamma\n"
    assert texts(space, a) == ["gamma"]
  end

  test "a link seen when the server follows the folder keeps its page taking the file's edits",
       %{root: root} do
    a = open!(root, "a.md", "# A\n\nalpha\n")
    space = space()
    File.ln_s!("a.md", Path.join(root, "l.md"))
    {:ok, %{"page" => %{"id" => l}}} = Space.open_file("demo", "l.md")

    seen = Files.generation(root)
    Files.changed(root)
    :ok = Files.await(root, seen)

    # The edit is on a.md itself; only the follow knew a page goes through a link.
    {:ok, state} = Space.state(space)
    [block] = Blocks.of_page(state, a)
    {:ok, _} = Space.update_block(space, block["id"], "gamma")
    :ok = Files.drain()

    assert texts(space, l) == ["gamma"]
  end

  test "a large file's change merges with an edit to another of its blocks",
       %{root: root} do
    filler = String.duplicate("word ", 60_000)
    a = open!(root, "a.md", "# A\n\nalpha\n\n#{filler}\n")
    space = space()
    File.write!(Path.join(root, "a.md"), "# A\n\nalpha\n\n#{filler}more\n")

    {:ok, state} = Space.state(space)
    [block | _] = Blocks.of_page(state, a)
    {:ok, _} = Space.update_block(space, block["id"], "gamma")
    :ok = Files.drain()

    assert File.read!(Path.join(root, "a.md")) == "# A\n\ngamma\n\n#{filler}more\n"
    assert hd(texts(space, a)) == "gamma"
  end

  test "a large CRLF file's change merges with an edit to another of its blocks",
       %{root: root} do
    filler = String.duplicate("word ", 60_000)
    a = open!(root, "a.md", "# A\r\n\r\nalpha\r\n\r\n#{filler}\r\n")
    space = space()
    File.write!(Path.join(root, "a.md"), "# A\r\n\r\nalpha\r\n\r\n#{filler}more\r\n")

    {:ok, state} = Space.state(space)
    [block | _] = Blocks.of_page(state, a)
    {:ok, _} = Space.update_block(space, block["id"], "gamma")
    :ok = Files.drain()

    assert File.read!(Path.join(root, "a.md")) ==
             "# A\r\n\r\ngamma\r\n\r\n#{filler}more\r\n"

    assert hd(texts(space, a)) == "gamma"
  end

  # Merged word by word, the lines the edit added in the quote landed inside the list: a
  # page of a bullet, a quote starting blank and another bullet, which neither side wrote.
  test "a block the file made another kind wins over lines an edit added to what it was",
       %{root: root} do
    a = open!(root, "a.md", "# A\n\n> x\n")
    space = space()
    File.write!(Path.join(root, "a.md"), "# A\n\n- a\n- b\n")

    {:ok, state} = Space.state(space)
    [block] = Blocks.of_page(state, a)
    {:ok, _} = Space.edit_block(space, block["id"], %{"alert" => nil, "text" => "a\n\nb"})
    :ok = Files.drain()

    assert File.read!(Path.join(root, "a.md")) == "# A\n\n- a\n- b\n"
    assert texts(space, a) == ["a", "b"]
    {:ok, state} = Space.state(space)
    page = state |> HalC2.StreamState.list("page") |> Enum.find(&(&1["id"] == a))
    assert page["file"]["conflictAt"] != nil
  end

  # A merge word by word over the whole file took minutes here, in the Space's stream.
  test "a file rewritten throughout wins over an edit made after it changed", %{root: root} do
    para = fn tag, i -> Enum.map_join(1..12, " ", &"#{tag}#{i}w#{&1}") end
    doc = fn tag -> "# A\n\n" <> Enum.map_join(1..2_000, "\n\n", &para.(tag, &1)) <> "\n" end
    a = open!(root, "a.md", doc.("a"))
    space = space()
    File.write!(Path.join(root, "a.md"), doc.("b"))

    {:ok, state} = Space.state(space)
    [block | _] = Blocks.of_page(state, a)
    {:ok, _} = Space.update_block(space, block["id"], "x " <> block["text"])
    :ok = Files.drain()

    assert File.read!(Path.join(root, "a.md")) == doc.("b")
    assert hd(texts(space, a)) == para.("b", 1)
  end
end
