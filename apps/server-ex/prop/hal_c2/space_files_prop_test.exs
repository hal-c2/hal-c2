defmodule HalC2.SpaceFilesPropTest do
  @moduledoc """
  A state machine over Space pages that are project files (`HalC2.Space.Files`): files
  written, deleted, renamed and made read-only in the project's folder, and links made
  to them and deleted, each with or without the signal that the checkout changed; files
  opened as pages of the project's Space and opened again; pages edited and read again
  from their file; pages an earlier MC made of files in a Space of the user's, which the
  next start makes ordinary pages there, copies made there, and both edited; every Space of the user's
  deleted; and the server that follows the files restarting, which reads every file again.

  Every file reads `# Doc`, a blank line and a word: a paragraph, a table, a code block,
  a quote or alert, a list or a rule, so a page is that word's blocks. The page edits a
  word as its kind is edited (a table's text, a code block's text and language, a quote's
  text and alert), so a word stays a word of its kind; a list or rule written as a page
  cannot write it (a marker, a depth, a rule other than `---`) only ever changes in the
  file. After each command the test reads the folder and the Space back and checks them
  against the model:

  - the folder holds exactly what the model says: only a linked page with its file in
    place, read as it was last read, writes it, and an unlinked page never does;
  - an edit to a page whose file changed since it was last read merges with the file
    from what was last read (`HalC2.Space.Merge`), the merge written to the file unless
    it is the file already, and a read-only file refuses that write; where the two
    changed the same words the edit loses to the file, and the page says so;
  - an edit naming only the revision of a block read earlier (an agent's, say) lands
    when nothing happened since, and is refused as a conflict once the block's words
    changed since, the file taking them among them: it never writes over them; a block
    the file made one that takes no words (a divider, a table) refuses them outright;
  - an edit to a page whose file is read-only is refused, and neither changes;
  - an edit to a page whose file is gone stays on the page, and a file that comes back
    wins over it, and the page says so; an edit that reaches the file clears that;
  - an edit that leaves a page's words as they were writes nothing, but a person's still
    changes the page when the file wrote those words last (the page says who did) or a
    refused edit waits on the block (it settles that), so the page reads its file as any
    change to it does;
  - a refused edit is kept on its block, one at a time: the next is refused with nothing
    changed, until an edit of a person's lands;
  - a page writing its file, by an edit or a merge, does not set the server following the folder, but another
    page that is the same file through a link takes what it wrote, once the server has
    seen a page go through a link (at an open or a follow) or the write went through one;
    a link stays a link;
  - a linked page writes as the Markdown it last read or wrote, records that text's
    hash, and says whether its file is gone;
  - a file that vanished is followed to the one file no page has that reads the same,
    and to none when there are more, pages claiming such files in the order of their
    paths;
  - one file is behind at most one page, and opening a file again goes to its page,
    whoever opens it: an agent's open is the same as a person's;
  - the pages of files are in the project's Space, which no list of the user's Spaces
    has: deleting them all leaves Personal alone, and the project's pages as they were;
  - the project's list has the files that can be opened, each with its page, and apart
    from them the pages whose file is gone, noticed yet or not: never one path in both.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Space, StreamState}
  alias HalC2.Space.{Blocks, Files, Markdown, Merge}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @paths ~w(a.md b.md d/c.md l.md)
  # Links are made at the top of the folder, to a file there, never to another link.
  @tops ~w(a.md b.md l.md)
  # The words an agent's stale edit writes and reads: one paragraph's word each.
  @plain ~w(alpha beta gamma)
  @words ~w(alpha beta gamma) ++
           [
             "| a |\n| --- |\n| 1 |",
             "| a |\n| --- |\n| 2 |",
             "```js\nx\n```",
             "```ts\nx\n```",
             "```js\ny\n```",
             "> x",
             "> [!NOTE]\n> x",
             "> [!TIP]\n> x",
             "> a\n>\n> b",
             "* a",
             "- a\n- b",
             "- a\n  - b",
             "***",
             "___"
           ]

  property "pages that are files follow them, and they follow the pages",
    numtests: HalC2.Prop.numtests(600),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("space-files")
            work = Path.join(home, "work")
            File.mkdir_p!(work)
            {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)

            HalC2.Prop.start_services([
              {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
              HalC2.Settings,
              HalC2.Streams,
              HalC2.Shell,
              Files
            ])

            {:ok, _} =
              HalC2.Projects.mutate(%{
                "type" => "project.create",
                "projectId" => "demo",
                "title" => "demo",
                "workspaceRoot" => work
              })

            HalC2.Streams.flush_shell("demo")
            :sys.get_state(HalC2.Shell)

            {:ok, space} = Space.create("Prop")
            Process.put(:space, space["id"])
            Process.put(:root, Path.expand(work))
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model ----------------------------------------------------------------------

  # disk: path => text of the files in the folder; sym: path => path, its links;
  # locked: the files that are read-only. seen: whether a page's path went through a
  # link when the server last looked (opening it, or following the folder). links:
  # path => %{id, word, base, missing, unwritten, conflict, typed, held, look}, the page
  # of that file, the word it shows, the text it last read or wrote, whether its file is gone,
  # whether it was edited since, whether it says the file won over an edit, whether a
  # person wrote its block's words last (not the file), whether a refused edit waits on
  # the block, and what an agent last read of its block
  # (%{rev, word, fresh}: the revision, the word, and whether nothing happened since).
  # unlinked: pages made ordinary, %{id, word}: the pages of files an earlier MC put in
  # the user's Space, and copies made there of the pages of files.
  defp stale_call(s, p, w) do
    %{id: id, look: look} = s.links[p]
    {:call, __MODULE__, :stale_edit, [p, id, look.rev, look.word, w]}
  end

  def initial_state,
    do: %{disk: %{}, sym: %{}, locked: MapSet.new(), seen: false, links: %{}, unlinked: []}

  def command(s) do
    linked = Map.keys(s.links)
    looked = for {p, %{look: %{}}} <- s.links, do: p

    stale =
      if looked == [],
        do: [],
        else: [{3, let([p <- oneof(looked), w <- oneof(@plain)], do: stale_call(s, p, w))}]

    frequency(
      [
        {4, {:call, __MODULE__, :write, [path(), word(), boolean()]}},
        {3, {:call, __MODULE__, :open, [path(), oneof([nil, "thread-agent"])]}},
        {2, {:call, __MODULE__, :symlink, [oneof(@tops), oneof(@tops), boolean()]}},
        {1, {:call, __MODULE__, :restart, []}},
        {2, {:call, __MODULE__, :list, []}},
        {1, {:call, __MODULE__, :legacy, [path()]}}
      ] ++
        if(s.disk == %{},
          do: [],
          else: [
            {2,
             {:call, __MODULE__, :delete, [oneof(Map.keys(s.disk) ++ Map.keys(s.sym)), boolean()]}},
            {2, {:call, __MODULE__, :rename, [oneof(Map.keys(s.disk)), path(), boolean()]}},
            {1, {:call, __MODULE__, :lock, [oneof(Map.keys(s.disk))]}}
          ]
        ) ++
        if(linked == [],
          do: [],
          else: [
            {4,
             let(p <- oneof(linked), do: {:call, __MODULE__, :edit, [p, s.links[p].id, word()]})},
            {1, let(p <- oneof(linked), do: {:call, __MODULE__, :sync, [p, s.links[p].id]})},
            {1, let(p <- oneof(linked), do: {:call, __MODULE__, :copy, [p, s.links[p].id]})},
            {2, let(p <- oneof(linked), do: {:call, __MODULE__, :look, [p, s.links[p].id]})}
          ]
        ) ++
        stale ++
        if(s.unlinked == [],
          do: [{1, {:call, __MODULE__, :delete_user_spaces, []}}],
          else: [
            {1,
             let(u <- oneof(s.unlinked), do: {:call, __MODULE__, :edit_unlinked, [u.id, word()]})}
          ]
        )
    )
  end

  defp path, do: oneof(@paths)
  defp word, do: oneof(@words)

  def precondition(s, {:call, _, :delete, [path, _]}),
    do: Map.has_key?(s.disk, path) or Map.has_key?(s.sym, path)

  def precondition(s, {:call, _, :lock, [path]}), do: Map.has_key?(s.disk, path)

  def precondition(s, {:call, _, :rename, [from, to, _]}),
    do: Map.has_key?(s.disk, from) and free?(s, to)

  def precondition(s, {:call, _, :symlink, [from, to, _]}),
    do:
      from != to and free?(s, from) and from not in Map.values(s.sym) and
        not Map.has_key?(s.sym, to)

  def precondition(s, {:call, _, :edit, [path, id, word]}),
    do: match?(%{id: ^id}, s.links[path]) and editable?(word, s.links[path].word)

  def precondition(s, {:call, _, :sync, [path, id]}), do: match?(%{id: ^id}, s.links[path])

  def precondition(s, {:call, _, :copy, [path, id]}), do: match?(%{id: ^id}, s.links[path])

  def precondition(s, {:call, _, :look, [path, id]}),
    do: match?(%{id: ^id}, s.links[path]) and s.links[path].word in @plain

  # Only where the model knows the block's revision: nothing happened since the look,
  # or the block's words changed since. A page whose word is more than one block is not
  # edited a block at a time.
  def precondition(s, {:call, _, :stale_edit, [path, id, rev, looked, word]}) do
    case s.links[path] do
      %{id: ^id, look: %{rev: ^rev, word: ^looked} = look, word: now} ->
        word != looked and (look.fresh or (now != looked and now != word)) and
          now not in ["- a\n- b", "- a\n  - b"]

      _ ->
        false
    end
  end

  def precondition(s, {:call, _, :legacy, [path]}), do: text(s, path) != nil
  def precondition(s, {:call, _, :delete_user_spaces, []}), do: s.unlinked == []

  def precondition(s, {:call, _, :edit_unlinked, [id, word]}),
    do: Enum.any?(s.unlinked, &(&1.id == id and editable?(word, &1.word)))

  def precondition(_s, _call), do: true

  defp opens?(s, path), do: Map.has_key?(s.links, path) or text(s, path) != nil

  defp free?(s, path), do: not Map.has_key?(s.disk, path) and not Map.has_key?(s.sym, path)

  # The file `path` is: the one it links to, or itself.
  defp resolve(s, path), do: Map.get(s.sym, path, path)
  defp text(s, path), do: s.disk[resolve(s, path)]

  # What reading each path in the folder gives, links followed.
  defp view(s), do: for(path <- @paths, text = text(s, path), into: %{}, do: {path, text})

  # A look stays fresh only until the next command.
  def next_state(s, res, {:call, _, :look, [path, _id]} = call) do
    s = step(s, res, call)
    link = s.links[path]
    put_in(s, [:links, path], %{link | look: %{rev: res, word: link.word, fresh: true}})
  end

  def next_state(s, res, call) do
    s = step(s, res, call)

    links =
      Map.new(s.links, fn
        {path, %{look: %{} = look} = link} -> {path, %{link | look: %{look | fresh: false}}}
        other -> other
      end)

    %{s | links: links}
  end

  def step(s, _res, {:call, _, :write, [path, word, notify]}) do
    path = resolve(s, path)

    %{s | locked: MapSet.delete(s.locked, path)}
    |> put_in([:disk, path], doc(word))
    |> notified(notify)
  end

  def step(s, _res, {:call, _, :delete, [path, notify]}),
    do:
      %{
        s
        | disk: Map.delete(s.disk, path),
          sym: Map.delete(s.sym, path),
          locked: MapSet.delete(s.locked, path)
      }
      |> notified(notify)

  def step(s, _res, {:call, _, :symlink, [from, to, notify]}),
    do: notified(put_in(s, [:sym, from], to), notify)

  def step(s, _res, {:call, _, :rename, [from, to, notify]}) do
    {text, disk} = Map.pop(s.disk, from)
    locked = MapSet.delete(MapSet.delete(s.locked, from), to)
    locked = if MapSet.member?(s.locked, from), do: MapSet.put(locked, to), else: locked
    notified(%{s | disk: Map.put(disk, to, text), locked: locked}, notify)
  end

  def step(s, _res, {:call, _, :lock, [path]}),
    do: %{s | locked: MapSet.put(s.locked, path)}

  def step(s, res, {:call, _, :open, [path, _opener]}) do
    s = %{s | seen: s.seen or (opens?(s, path) and Map.has_key?(s.sym, path))}

    cond do
      link = s.links[path] ->
        put_in(s, [:links, path], read(link, text(s, path)))

      text = text(s, path) ->
        link = %{id: res, word: word_of(text), base: text, missing: false}
        link = Map.merge(link, %{unwritten: false, conflict: false, typed: false})
        link = Map.merge(link, %{held: false, look: nil})
        put_in(s, [:links, path], link)

      true ->
        s
    end
  end

  def step(s, _res, {:call, _, :sync, [path, _id]}),
    do: put_in(s, [:links, path], read(s.links[path], text(s, path)))

  def step(s, _res, {:call, _, :look, _}), do: s
  def step(s, _res, {:call, _, :list, []}), do: s

  # Nothing happened since the look: the edit lands as any does. The block's words
  # changed since: refused as a conflict, which the block keeps, so the page, changed,
  # reads its file again, unless one waits there already: then nothing changes. A block
  # that became one taking no words (a divider, a table) refuses them before any merge,
  # and nothing changes.
  def step(s, res, {:call, _, :stale_edit, [path, id, _rev, looked, word]} = call) do
    link = s.links[path]

    cond do
      link.word == looked -> step(s, res, {:call, __MODULE__, :edit, [path, id, word]})
      invalid?(s, call) or link.held -> s
      true -> put_in(s, [:links, path], read(%{link | held: true}, text(s, path)))
    end
  end

  def step(s, _res, {:call, _, :edit, [path, _id, word]}) do
    link = s.links[path]
    text = text(s, path)
    file = resolve(s, path)
    # The page once the edit is on its block (`HalC2.Space.Blocks`): the person wrote its
    # words last, and no refused edit waits there.
    edited = %{link | word: word, typed: true, held: false}

    cond do
      edited == link ->
        s

      # The page changing reads its file, though nothing was edited to write.
      word == link.word ->
        put_in(s, [:links, path], read(edited, text))

      # The file came back: it wins over the edit.
      text != nil and link.missing ->
        put_in(s, [:links, path], read(%{edited | conflict: true}, text))

      # The file changed since it was read: the edit merges with it, from what was last
      # read. The merge is written unless it is the file already, refused when the file
      # is read-only. Where both changed the same words, the file wins over the edit.
      text != nil and text != link.base ->
        case Merge.merge_document(link.base, doc(word), text) do
          {:ok, ^text} ->
            put_in(s, [:links, path], %{read(edited, text) | conflict: false})

          {:ok, merged} ->
            if MapSet.member?(s.locked, file),
              do: s,
              else: written(s, path, file, edited, merged)

          :conflict ->
            put_in(s, [:links, path], read(%{edited | conflict: true}, text))
        end

      # The file is gone: the edit stays on the page.
      text == nil ->
        put_in(s, [:links, path], %{edited | missing: true, unwritten: true})

      # Read-only: refused.
      MapSet.member?(s.locked, file) ->
        s

      true ->
        written(s, path, file, edited, doc(word))
    end
  end

  # Planted as it was, then the start after the update makes it an ordinary page.
  def step(s, res, {:call, _, :legacy, [path]}) do
    s = follow(s)
    %{s | unlinked: [%{id: res, word: word_of(text(s, path))} | s.unlinked]}
  end

  # An ordinary page in the user's Space, as the page was: the file is none of its.
  def step(s, res, {:call, _, :copy, [path, _id]}),
    do: %{s | unlinked: [%{id: res, word: s.links[path].word} | s.unlinked]}

  def step(s, _res, {:call, _, :delete_user_spaces, []}), do: s

  def step(s, _res, {:call, _, :edit_unlinked, [id, word]}),
    do: %{s | unlinked: Enum.map(s.unlinked, &if(&1.id == id, do: %{&1 | word: word}, else: &1))}

  def step(s, _res, {:call, _, :restart, []}), do: follow(s)

  # `text` written by the page of `path`, `edited`, to the file `file`; nothing else is
  # read but the pages that are the same file by a link.
  defp written(s, path, file, edited, text) do
    s = put_in(s.disk[file], text)
    twins? = Map.has_key?(s.sym, path) or s.seen

    links =
      Map.new(s.links, fn
        {^path, _link} ->
          {path, %{take(edited, text) | conflict: false}}

        {other, link} ->
          {other, if(twins? and resolve(s, other) == file, do: read(link, text), else: link)}
      end)

    %{s | links: links}
  end

  defp notified(s, true), do: follow(s)
  defp notified(s, false), do: s

  # The server looking at every file: a page takes its file when it changed, follows a
  # vanished file to an unclaimed one that reads as it last read, or says it is gone.
  defp follow(s) do
    taken = MapSet.new(Map.keys(s.links))

    {links, taken} =
      s.links
      |> Enum.sort_by(fn {path, _} -> path end)
      |> Enum.reduce({%{}, taken}, fn {path, link}, {links, taken} ->
        text = text(s, path)

        cond do
          text != nil ->
            {Map.put(links, path, read(link, text)), taken}

          link.missing ->
            {Map.put(links, path, link), taken}

          to = moved(view(s), link.base, taken) ->
            {Map.put(links, to, read(link, text(s, to))), MapSet.put(taken, to)}

          true ->
            {Map.put(links, path, %{link | missing: true}), taken}
        end
      end)

    %{s | links: links, seen: Enum.any?(taken, &Map.has_key?(s.sym, &1))}
  end

  defp moved(disk, base, taken) do
    case Enum.filter(disk, fn {path, text} -> text == base and not MapSet.member?(taken, path) end) do
      [{path, _}] -> path
      _ -> nil
    end
  end

  # A page reading its file again: gone, the same, or taken, over what was edited while
  # the file was gone.
  defp read(link, nil), do: %{link | missing: true}
  defp read(%{missing: false, base: text} = link, text), do: link

  defp read(link, text) do
    link = %{link | conflict: link.conflict or link.unwritten}
    %{take(link, text) | missing: false, unwritten: false}
  end

  # The page's words as `text` has them: the file wrote those it changes.
  defp take(link, text) do
    word = word_of(text)
    %{link | word: word, base: text, typed: link.typed and word == link.word}
  end

  # An edit the model refuses: to the page of a read-only file it would write, as it was
  # read or merged with what it is now.
  defp refused?(s, {:call, _, :edit, [path, _id, word]}) do
    link = s.links[path]
    text = text(s, path)

    word != link.word and text != nil and not link.missing and
      MapSet.member?(s.locked, resolve(s, path)) and
      (text == link.base or
         match?(
           {:ok, merged} when merged != text,
           Merge.merge_document(link.base, doc(word), text)
         ))
  end

  defp refused?(s, {:call, _, :stale_edit, [path, id, _rev, looked, word]}),
    do: s.links[path].word == looked and refused?(s, {:call, __MODULE__, :edit, [path, id, word]})

  defp refused?(_s, _call), do: false

  # A stale edit made once the block's words changed since its look.
  defp stale?(s, {:call, _, :stale_edit, [path, _id, _rev, looked, _word]}),
    do: s.links[path].word != looked

  defp stale?(_s, _call), do: false

  # A stale edit's plain words to a block that became one they cannot be: the block
  # refuses them before it looks at the revision (`HalC2.Space.Blocks.edit/4`).
  defp invalid?(s, {:call, _, :stale_edit, [path | _]} = call),
    do: stale?(s, call) and not takes_words?(s.links[path].word)

  defp invalid?(_s, _call), do: false

  defp takes_words?(word), do: kind(word) != :table and word not in ["***", "___"]

  def postcondition(s, {:call, _, :open, [path, _opener]} = call, res) do
    expected =
      cond do
        link = s.links[path] -> res == link.id
        text(s, path) -> is_binary(res)
        true -> res == {:error, :not_found}
      end

    expected and agrees(next_state(s, res, call))
  end

  def postcondition(s, {:call, _, name, _} = call, res) when name in [:legacy, :copy],
    do: is_binary(res) and agrees(next_state(s, res, call))

  # Personal is made again, whatever the project's Space holds.
  def postcondition(s, {:call, _, :delete_user_spaces, []} = call, res),
    do: res == ["Personal"] and agrees(next_state(s, res, call))

  def postcondition(s, {:call, _, :look, _} = call, res),
    do: is_integer(res) and agrees(next_state(s, res, call))

  def postcondition(s, {:call, _, :list, []} = call, {files, missing}) do
    pages = Map.new(s.links, fn {path, link} -> {path, link.id} end)
    {there, gone} = Map.split_with(pages, fn {path, _} -> text(s, path) != nil end)

    # A link that leads nowhere is still a name in the folder; with a page it is a gone file.
    nowhere = for {path, _} <- s.sym, text(s, path) == nil, do: path
    listed = Map.drop(files, nowhere -- Map.keys(gone))

    missing == gone and listed == Map.merge(Map.new(view(s), fn {p, _} -> {p, nil} end), there) and
      agrees(next_state(s, {files, missing}, call))
  end

  def postcondition(s, call, res) do
    expected =
      cond do
        invalid?(s, call) -> {:error, :invalid}
        stale?(s, call) -> {:error, :conflict}
        refused?(s, call) -> {:error, :unavailable}
        true -> :ok
      end

    res == expected and agrees(next_state(s, res, call))
  end

  # The folder and the Space are what the model says.
  defp agrees(s) do
    root = Process.get(:root)
    {:ok, spaces} = Space.list()
    project = Space.project_space_id("demo")
    {state, pages} = pages(project)
    {user, user_pages} = pages(Process.get(:space))

    disk =
      for path <- @paths,
          {:ok, text} <- [File.read(Path.join(root, path))],
          into: %{},
          do: {path, text}

    files = for %{"file" => %{"path" => path}} <- pages, do: path

    linked =
      Enum.all?(s.links, fn {path, link} ->
        page = Enum.find(pages, &(&1["id"] == link.id))

        page["file"]["path"] == path and page["file"]["missing"] == link.missing and
          page["file"]["unwritten"] == link.unwritten and
          page["file"]["conflictAt"] != nil == link.conflict and
          page["file"]["hash"] == hash(link.base) and words(state, page) == [link.word] and
          Enum.any?(Blocks.of_page(state, link.id), & &1["conflict"]) == link.held
      end)

    unlinked =
      Enum.all?(s.unlinked, fn u ->
        page = Enum.find(user_pages, &(&1["id"] == u.id))
        page["file"] == nil and words(user, page) == [u.word]
      end)

    # The user's Spaces: never the project's, and only ordinary pages in them; the
    # project's has the pages of its files and nothing else.
    listed =
      Enum.all?(spaces, &(&1["id"] != project and not Map.has_key?(&1, "projectId"))) and
        Enum.all?(user_pages, &(&1["file"] == nil)) and length(pages) == map_size(s.links)

    syms =
      Enum.all?(s.sym, fn {path, to} -> File.read_link(Path.join(root, path)) == {:ok, to} end)

    disk == view(s) and syms and linked and unlinked and listed and
      length(files) == length(Enum.uniq(files))
  end

  # A Space's state and live pages; none for the project's before a file was opened.
  defp pages(nil), do: {nil, []}

  defp pages(space) do
    {:ok, state} = Space.state(space)
    {state, StreamState.list(state, "page")}
  end

  defp words(state, page) do
    blocks = Blocks.of_page(state, page["id"])
    [blocks |> Markdown.document(fn _ -> nil end) |> String.trim_trailing("\n")]
  end

  # What a page's block is: an edit keeps it the same kind.
  defp kind("|" <> _), do: :table
  defp kind("```" <> _), do: :code
  defp kind(">" <> _), do: :callout
  defp kind(word) when word in ["* a", "- a\n- b", "- a\n  - b", "***", "___"], do: {:as, word}
  defp kind(_), do: :paragraph

  defp doc(word), do: "# Doc\n\n#{word}\n"
  defp word_of("# Doc\n\n" <> rest), do: String.trim_trailing(rest, "\n")
  defp hash(text), do: :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)

  # --- commands ---------------------------------------------------------------------

  # Written as an editor that is told to would: over a read-only file too, which then
  # is not read-only any more.
  def write(path, word, notify) do
    file = Path.join(Process.get(:root), path)
    File.mkdir_p!(Path.dirname(file))
    if File.exists?(file), do: File.chmod!(file, 0o644)
    File.write!(file, doc(word))
    notify(notify)
  end

  def lock(path), do: File.chmod!(Path.join(Process.get(:root), path), 0o444)

  def symlink(from, to, notify) do
    File.ln_s!(to, Path.join(Process.get(:root), from))
    notify(notify)
  end

  def delete(path, notify) do
    File.rm!(Path.join(Process.get(:root), path))
    notify(notify)
  end

  def rename(from, to, notify) do
    root = Process.get(:root)
    File.mkdir_p!(Path.dirname(Path.join(root, to)))
    :ok = File.rename(Path.join(root, from), Path.join(root, to))
    notify(notify)
  end

  # Opened by a person, or by an agent (`hal_c2_page_open_file`), which is who the page
  # triggers hear made or updated the page and nothing more: the page still reads its file.
  def open(path, opener) do
    author = if opener, do: Space.agent(opener, "run-1")

    case Space.open_file("demo", path, author) do
      {:ok, %{"page" => page}} -> page["id"]
      {:error, reason, _message} -> {:error, reason}
    end
  end

  def sync(_path, id), do: done(Space.sync_file(Space.project_space_id("demo"), id))

  # Anything the edit set the server following the files doing is done once it answers,
  # so a follow the edit should not have caused shows.
  def edit(_path, id, word) do
    result = edit_in(Space.project_space_id("demo"), id, word)
    :sys.get_state(Files)
    result
  end

  def edit_unlinked(id, word), do: edit_in(Process.get(:space), id, word)

  # What the list says: path => the id of its page, of the files and of the missing ones.
  def list do
    {:ok, list} = Files.list("demo")
    ids = fn rows -> Map.new(rows, &{&1["relativePath"], &1["page"]["pageId"]}) end
    {ids.(list["files"]), ids.(list["missing"])}
  end

  # The revision of the page's block, as an agent reading it gets it.
  def look(_path, id) do
    {:ok, state} = Space.state(Space.project_space_id("demo"))
    [block] = Blocks.of_page(state, id)
    Blocks.revision(block)
  end

  # An edit of the page's block naming only the revision it was read at, as an agent's
  # made from an earlier read.
  def stale_edit(_path, id, rev, _looked, word) do
    space = Space.project_space_id("demo")
    {:ok, state} = Space.state(space)
    [block] = Blocks.of_page(state, id)
    result = done(Space.edit_block(space, block["id"], %{"text" => word, "baseRevision" => rev}))
    :sys.get_state(Files)
    result
  end

  # A page of the file as an MC before the update made it, in a Space of the user's,
  # and the start after the update.
  def legacy(path) do
    text = File.read!(Path.join(Process.get(:root), path))

    file = %{
      "projectId" => "demo",
      "path" => path,
      "hash" => hash(text),
      "size" => byte_size(text),
      "missing" => false,
      "unwritten" => false,
      "conflictAt" => nil
    }

    {:ok, page} = Space.import_markdown(Process.get(:space), text, nil, nil, %{"file" => file})
    restart()
    page["id"]
  end

  # The page of a file made an ordinary page of the user's Space, with nobody's comment.
  def copy(_path, id) do
    project = Space.project_space_id("demo")
    {:ok, page} = Space.copy_page(project, id, Process.get(:space))
    page["id"]
  end

  # Every Space the user has, deleted; the names of those a first look then finds.
  def delete_user_spaces do
    {:ok, spaces} = Space.list()
    for space <- spaces, do: {:ok, _} = Space.delete(space["id"])
    {:ok, spaces} = Space.list()
    Process.put(:space, hd(spaces)["id"])
    Enum.map(spaces, & &1["name"])
  end

  defp edit_in(space, id, word) do
    {:ok, state} = Space.state(space)
    [block] = Blocks.of_page(state, id)
    done(Space.edit_block(space, block["id"], changes(kind(word), word)))
  end

  defp changes(:code, word) do
    ["```" <> language, text, "```"] = String.split(word, "\n")
    %{"text" => text, "language" => language}
  end

  defp changes(:callout, word) do
    case String.split(word, "\n", parts: 2) do
      ["> [!" <> alert, text] ->
        %{
          "alert" => alert |> String.trim_trailing("]") |> String.downcase(),
          "text" => unquote_lines(text)
        }

      _ ->
        %{"alert" => nil, "text" => unquote_lines(word)}
    end
  end

  defp changes(_kind, word), do: %{"text" => word}

  defp unquote_lines(text),
    do:
      text
      |> String.split("\n")
      |> Enum.map_join("\n", &(&1 |> String.trim_leading(">") |> String.trim_leading(" ")))

  # A page's edit gives the block a word of its kind, and one written only as a file
  # writes it (a marker, a depth, a rule) is not one a page's edit can give.
  defp editable?(word, from), do: kind(word) == kind(from) and not match?({:as, _}, kind(word))

  def restart do
    HalC2.Prop.restart_service(Files)
    Files.drain()
  end

  defp notify(false), do: :ok

  defp notify(true) do
    root = Process.get(:root)
    seen = Files.generation(root)
    Files.changed(root)
    Files.await(root, seen)
  end

  defp done({:ok, _}), do: :ok
  defp done({:error, reason, _message}), do: {:error, reason}
  defp done(other), do: other
end
