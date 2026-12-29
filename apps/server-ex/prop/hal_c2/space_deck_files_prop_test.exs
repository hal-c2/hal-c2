defmodule HalC2.SpaceDeckFilesPropTest do
  @moduledoc """
  A state machine over a slide deck and an image that are project files
  (`HalC2.Space.Files`, `HalC2.Space.DeckFile`): the deck's file written, deleted and made
  read-only, its slides edited, added, deleted, moved and the deck renamed, the image's
  file replaced, by something that is no image too, and deleted, each change on disk with
  or without the signal that the checkout changed; both opened, and the server that
  follows the files restarting. So an edit in a client and an edit of the file come in
  either order, noticed or not.

  Each command says what was on disk and in the Space before and after it, and what holds
  between the two is checked. How a file reads as slides is said here a second time, for
  the files made here (`parse/1`):

  - opening the deck, and the server following the files, never write the file, and leave
    the deck reading as its file does, saying whether the file is gone;
  - an edit of a deck whose file is as it was last read is in the file, which then reads
    as the deck, and what the file says of the other slides stays byte for byte, as do
    its line ends and front matter;
  - an edit of a deck whose file changed since merges with it when the two changed other
    slides; either both are there after it, or the file won, as it was, and the deck says so;
  - the answer to an edit says that the file won over it when it did, and never else;
  - an edit while the file is gone stays on the deck and makes no file; the file wins over
    it when it is back, and the deck says so;
  - a file that can't be written refuses the edit, and nothing changes;
  - the image is what its file is once that was looked at, or as it last was while the
    file is gone or is no image, and nothing here writes the image's file.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Space
  alias HalC2.Space.{Decks, Files, ImageFile, Images, Slides}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @deck "talk.md"
  @image "logo.png"

  # The parts files are made of. Only the first few can have a `---` right under them:
  # under text it would make that text a heading.
  @tight ["# One", "## Two ##", "```yaml\n---\na: 1\n---\n```"]
  @parts @tight ++
           [
             "",
             "# Three\n\nalpha",
             "#  Four\nbeta\ngamma",
             "Five\n---\n\n\n- a\n- b",
             "Six\n===",
             "alpha",
             "| a |\n| --- |\n| 1 |",
             "# Seven ##\n\n\n* a\n* b\n\n\n> x"
           ]
  @gaps ["\n\n---\n\n", "\n\n-----\n", "\n\n\n--- \n\n\n"]
  @fronts ["", "---\ntheme: dark\n---\n\n", "---\ntheme: dark\n\ntitle: x\n---\n", "\n"]
  @ends ["", "\n", "\n\n"]

  @titles ["New", "Other *one*", "C #", ""]
  @bodies ["delta", "- a\n- b", "one\n\ntwo", "```\n---\n```", ""]

  @png <<0x89, "PNG\r\n", 0x1A, "\n", 13::32, "IHDR", 3::32, 2::32, 8, 6, 0, 0, 0>>
  @wide <<0x89, "PNG\r\n", 0x1A, "\n", 13::32, "IHDR", 9::32, 2::32, 8, 6, 0, 0, 0>>
  @pictures %{png: @png, wide: @wide, text: "<svg/>"}

  property "what a file reads as writes back as that file", numtests: HalC2.Prop.numtests(1500) do
    forall text <- text() do
      {around, slides} = Slides.read(plain(text), fn _ -> false end)
      written = Slides.write(around, slides)

      (said(slides) == said(parse(text)) and
         String.trim_trailing(written, "\n") == String.trim_trailing(plain(text), "\n"))
      |> when_fail(IO.inspect({text, slides, written}, label: "text, slides, written"))
    end
  end

  property "a deck and an image that are files follow them, and an edit of the deck is in its file",
    numtests: HalC2.Prop.numtests(400),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("space-deck-files")
            work = Path.join(home, "work")
            File.mkdir_p!(work)

            files = [
              %{"path" => @deck, "kind" => "deck"},
              %{"path" => @image, "kind" => "image"}
            ]

            json = JSON.encode!(%{"spaces" => %{"files" => files}})
            File.write!(Path.join(work, "hal-c2.json"), json)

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

  # Whether each file is there, and whether the deck was opened: what commands need.
  def initial_state, do: %{file: false, deck: false, picture: false}

  def command(s) do
    frequency(
      [
        {4, {:call, __MODULE__, :write, [text(), boolean()]}},
        {2, {:call, __MODULE__, :open, []}},
        {2, {:call, __MODULE__, :paint, [oneof([:png, :wide, :text]), boolean()]}},
        {2, {:call, __MODULE__, :open_image, []}},
        {1, {:call, __MODULE__, :restart, []}}
      ] ++
        if(s.file,
          do: [
            {2, {:call, __MODULE__, :retouch, [nat(), oneof(@bodies), boolean()]}},
            {1, {:call, __MODULE__, :delete, [boolean()]}},
            {1, {:call, __MODULE__, :lock, []}}
          ],
          else: []
        ) ++
        if(s.picture, do: [{1, {:call, __MODULE__, :unpaint, [boolean()]}}], else: []) ++
        if(s.deck, do: [{10, {:call, __MODULE__, :edit, [edit()]}}], else: [])
    )
  end

  defp edit do
    oneof([
      {:title, nat(), oneof(@titles)},
      {:body, nat(), oneof(@bodies)},
      {:body, nat(), oneof(@bodies)},
      {:insert, nat(), oneof(@titles), oneof(@bodies)},
      {:delete, nat()},
      {:move, nat(), nat()},
      {:rename, oneof(["New", "Renamed"])}
    ])
  end

  # A file of the parts above, between lines of dashes.
  defp text do
    let {front, first, rest, last, crlf} <-
          {oneof(@fronts), oneof(@parts), more(), oneof(@ends),
           frequency([{4, false}, {1, true}])} do
      {body, _} =
        Enum.reduce(rest, {first, first}, fn {part, gap}, {text, above} ->
          gap = if gap == "\n---\n" and above not in @tight, do: "\n\n---\n\n", else: gap
          {text <> gap <> part, part}
        end)

      text = front <> body <> last
      if crlf, do: String.replace(text, "\n", "\r\n"), else: text
    end
  end

  defp more do
    let n <- range(0, 4), do: vector(n, {oneof(@parts), oneof(["\n---\n" | @gaps])})
  end

  def precondition(s, {:call, _, name, _}) when name in [:retouch, :delete, :lock], do: s.file
  def precondition(s, {:call, _, :unpaint, _}), do: s.picture
  def precondition(s, {:call, _, :edit, _}), do: s.deck
  def precondition(_s, _call), do: true

  def next_state(s, _res, {:call, _, :write, _}), do: %{s | file: true}
  def next_state(s, _res, {:call, _, :delete, _}), do: %{s | file: false}
  def next_state(s, _res, {:call, _, :paint, _}), do: %{s | picture: true}
  def next_state(s, _res, {:call, _, :unpaint, _}), do: %{s | picture: false}
  def next_state(s, _res, {:call, _, :open, _}), do: %{s | deck: s.deck or s.file}
  def next_state(s, _res, _call), do: s

  def postcondition(_s, {:call, _, :write, [text, noticed]}, {was, :ok, now}),
    do: now.text == text and now.picture == was.picture and followed(was, now, noticed)

  def postcondition(_s, {:call, _, :retouch, [_, _, noticed]}, {was, :ok, now}),
    do: now.picture == was.picture and followed(was, now, noticed)

  def postcondition(_s, {:call, _, :delete, [noticed]}, {was, :ok, now}),
    do: now.text == nil and now.picture == was.picture and followed(was, now, noticed)

  def postcondition(_s, {:call, _, :lock, []}, {was, :ok, now}),
    do: now.text == was.text and followed(was, now, false)

  def postcondition(_s, {:call, _, name, [_ | _] = args}, {was, :ok, now})
      when name in [:paint, :unpaint],
      do: now.text == was.text and followed(was, now, List.last(args))

  def postcondition(_s, {:call, _, :restart, []}, {was, :ok, now}),
    do: same_disk(was, now) and followed(was, now, true)

  def postcondition(_s, {:call, _, :open, []}, {was, result, now}) do
    opens? = was.text != nil or was.deck != nil

    same_disk(was, now) and now.image == was.image and
      result == if(opens?, do: :ok, else: :not_found) and
      if opens?, do: deck_follows(was, now), else: now.deck == nil
  end

  def postcondition(_s, {:call, _, :open_image, []}, {was, result, now}) do
    expected =
      cond do
        was.picture == nil and was.image == nil -> :not_found
        was.picture == @pictures.text -> :invalid
        true -> :ok
      end

    same_disk(was, now) and now.deck == was.deck and result == expected and
      if(result == :ok, do: image_follows(was, now), else: now.image == was.image)
  end

  def postcondition(_s, {:call, _, :edit, [edit]}, {was, result, now}) do
    wanted = wanted(was.deck.slides, edit)
    changes? = said(wanted) != said(was.deck.slides)
    unread? = was.text != nil and hash(was.text) != was.deck.hash

    now.picture == was.picture and now.image == was.image and
      cond do
        # Nobody's words change: at most a change of the file is taken.
        not changes? ->
          ((result == :ok or (result == :file_won and lost(now))) and now.text == was.text and
             (now.deck == was.deck or deck_follows(was, now))) or
            swapped?(was, result, now, edit)

        was.text == nil ->
          result == :ok and now.text == nil and said(now.deck.slides) == said(wanted) and
            now.deck.missing and now.deck.unwritten

        was.deck.missing ->
          result == :file_won and now.text == was.text and lost(now)

        result == :unavailable ->
          was.locked and now == was

        unread? ->
          result == told(now) and reads_as_file(now) and
            if(now.deck.conflict,
              do: now.text == was.text and not apart?(was, edit),
              else: not was.locked or now.text == was.text
            ) and (now.deck.conflict or shows?(now, edit))

        was.locked ->
          false

        true ->
          result == :ok and reads_as_file(now) and said(now.deck.slides) == said(wanted) and
            not now.deck.conflict and untouched(was, now, edit)
      end
  end

  # Two slides that say the same changed places, each with the blank lines it has: an edit
  # like any other, though nobody's words change.
  defp swapped?(was, result, now, {:move, _, _} = edit) do
    same? = said(now.deck.slides) == said(was.deck.slides)

    cond do
      result == :unavailable ->
        was.locked and now == was

      was.text == nil ->
        now.text == nil and same? and now.deck.missing and now.deck.unwritten

      was.deck.missing or hash(was.text) != was.deck.hash ->
        result == told(now) and reads_as_file(now) and
          (not (was.locked or now.deck.conflict) or now.text == was.text)

      true ->
        not was.locked and reads_as_file(now) and same? and not now.deck.conflict and
          untouched(was, now, edit)
    end
  end

  defp swapped?(_was, _result, _now, _edit), do: false

  # What the server following the files leaves: both as their files are, or as they were.
  defp followed(was, now, false), do: now.deck == was.deck and now.image == was.image

  defp followed(was, now, true),
    do:
      (was.deck == nil or deck_follows(was, now)) and
        (was.image == nil or image_follows(was, now))

  defp same_disk(was, now),
    do: now.text == was.text and now.picture == was.picture and now.locked == was.locked

  defp deck_follows(_was, %{text: nil, deck: %{missing: false}}), do: false

  defp deck_follows(was, %{text: nil} = now),
    do: now.deck == %{was.deck | missing: true}

  defp deck_follows(was, now) do
    before = was.deck || %{unwritten: false, conflict: false}

    reads_as_file(now) and now.deck.conflict == (before.unwritten or before.conflict)
  end

  defp reads_as_file(%{text: text, deck: deck}) do
    slides = parse(text)

    said(deck.slides) == said(slides) and deck.title == title(slides) and
      deck.hash == hash(text) and not deck.missing and not deck.unwritten
  end

  # What an edit made on a file that had changed is answered, by what became of it.
  defp told(now), do: if(now.deck.conflict, do: :file_won, else: :ok)

  # The file won over the edit, and the deck says so.
  defp lost(now), do: reads_as_file(now) and now.deck.conflict

  defp image_follows(was, %{picture: nil} = now),
    do: now.image == %{was.image | missing: true}

  defp image_follows(was, now) do
    if now.picture == @pictures.text,
      do: now.image == was.image,
      else: now.image == %{bytes: now.picture, missing: false, width: width(now.picture)}
  end

  defp width(<<_::binary-16, width::32, _::binary>>), do: width

  # The slides the edit asks for, and at which of them it is.
  defp wanted(slides, {:title, n, title}), do: put(slides, n, "title", title)
  defp wanted(slides, {:body, n, body}), do: put(slides, n, "body", body)

  defp wanted(slides, {:insert, n, title, body}),
    do: List.insert_at(slides, after_index(slides, n), %{"title" => title, "body" => body})

  defp wanted(slides, {:delete, n}), do: List.delete_at(slides, index(slides, n))
  defp wanted(slides, {:move, from, to}), do: move(slides, from, to)

  defp wanted(slides, {:rename, name}) do
    cond do
      title(slides) == name -> slides
      slides == [] -> [%{"title" => name, "body" => ""}]
      true -> List.update_at(slides, named(slides), &Map.put(&1, "title", name))
    end
  end

  # The slide a new name of the deck goes on: the one it is read from when that is a title.
  defp named(slides) do
    at = Enum.find_index(slides, &heading/1) || 0
    if match?(%{"title" => title} when title != "", Enum.at(slides, at)), do: at, else: 0
  end

  defp put([], _n, _key, _value), do: []

  defp put(slides, n, key, value),
    do: List.update_at(slides, index(slides, n), &Map.put(&1, key, value))

  defp move(slides, from, to) do
    from = index(slides, from)

    case Enum.at(slides, from) do
      nil ->
        slides

      slide ->
        rest = List.delete_at(slides, from)
        List.insert_at(rest, after_index(rest, to), slide)
    end
  end

  defp index([], _n), do: 0
  defp index(slides, n), do: rem(n, length(slides))
  # After which slide: before them all, or after one.
  defp after_index(slides, n), do: rem(n, length(slides) + 1)

  # The file but for the edited slide: what is above its words and below them for an edit
  # of one slide, and the words of every other slide as they are written for the others.
  defp untouched(was, now, edit) do
    # Empty slides a client added at the end are the deck's alone.
    raw = Enum.map(parse(was.text), & &1.raw)
    raw = raw ++ List.duplicate("", max(length(was.deck.slides) - length(raw), 0))
    now_raw = Enum.map(parse(now.text), & &1.raw)
    others = &(List.delete_at(&1, &2) |> Enum.reject(fn raw -> raw == "" end))

    written =
      case edit do
        {kind, n, _} when kind in [:title, :body] -> beside(was, now, index(raw, n))
        {:rename, _} when raw == [] -> true
        {:rename, _} -> beside(was, now, named(was.deck.slides))
        {:insert, n, _, _} -> others.(now_raw, after_index(raw, n)) == others.(raw, length(raw))
        {:delete, n} -> kept(now_raw) == others.(raw, index(raw, n))
        {:move, from, to} -> kept(now_raw) == kept(move(raw, from, to))
      end

    written and front(was.text) == front(now.text) and
      not (String.contains?(was.text, "\r\n") and lone_newline?(now.text))
  end

  defp kept(raw), do: Enum.reject(raw, &(&1 == ""))
  defp lone_newline?(text), do: text |> String.replace("\r\n", "") |> String.contains?("\n")

  # Every line above slide `at` and every line from the next one on.
  defp beside(was, now, at) do
    parts = parse(was.text)
    lines = was.text |> plain() |> String.split("\n")
    part = Enum.at(parts, at)

    # An empty slide a client added at the end is not in the file yet.
    if part == nil or part.raw == "" do
      List.delete_at(Enum.map(parse(now.text), & &1.raw), at) ==
        List.delete_at(Enum.map(parts, & &1.raw), at)
    else
      above = lines |> Enum.take(part.from) |> Enum.map_join(&(&1 <> "\n"))
      # The blank lines above a slide's words go with the last of them.
      emptied? = match?(%{raw: ""}, Enum.at(parse(now.text), at))
      above = if emptied?, do: String.trim_trailing(above, "\n"), else: above
      next = Enum.at(parts, at + 1)
      # A blank line may come in above a `---` right under the slide.
      tight? = Enum.at(lines, part.to, "") != "" or part.to >= length(lines)
      below = Enum.drop(lines, if(tight? and next, do: part.to + 1, else: part.to))
      below = Enum.map_join(below, &("\n" <> &1))

      # With no word left on any slide, the blank lines around them go too.
      silent? = Enum.all?(parse(now.text), &(&1.raw == ""))
      now_text = if silent?, do: String.trim(plain(now.text)), else: plain(now.text)

      {above, below} =
        if silent?, do: {String.trim(above), String.trim(below)}, else: {above, below}

      String.starts_with?(now_text, above) and
        (part.to >= length(lines) or String.ends_with?(now_text, below))
    end
  end

  # Whether the file changed one slide since it was last read and the edit is of another,
  # with nothing else in the file different: the two must merge.
  defp apart?(was, {kind, n, _}) when kind in [:title, :body] do
    base = Process.get({:read, was.deck.hash})
    before = parse(base)
    after_ = parse(was.text)
    raw = Enum.map(before, & &1.raw)

    changed =
      for {{a, b}, at} <- Enum.with_index(Enum.zip(before, after_)), a.raw != b.raw, do: at

    # Two slides alike, or an empty one, can be taken for one another. How a file ends is
    # not kept, so one that ends otherwise now has no known base, as with a page.
    ending(base) == ending(was.text) and length(before) == length(after_) and
      Enum.uniq(raw) == raw and "" not in raw and
      match?([_], changed) and hd(changed) != index(raw, n) and
      gaps(base) == gaps(was.text) and Enum.all?(gaps(base), &String.starts_with?(&1, "\n\n"))
  end

  defp apart?(_was, _edit), do: false

  defp ending(text), do: {String.contains?(text, "\r\n"), hd(Regex.run(~r/\n*\z/, plain(text)))}

  # What is between the slides of a file, and around them.
  defp gaps(text) do
    lines = text |> plain() |> String.split("\n")
    parts = parse(text)

    for {a, b} <- Enum.zip(parts, Enum.drop(parts, 1)),
        do: "\n" <> (lines |> Enum.slice(a.to, b.from - a.to) |> Enum.map_join(&(&1 <> "\n")))
  end

  # The words of the edit are there after a merge, a title maybe under a heading the file
  # has now.
  defp shows?(now, {kind, _, value}) when kind in [:title, :body],
    do: Enum.any?(now.deck.slides, &String.contains?(&1["title"] <> "\n" <> &1["body"], value))

  defp shows?(now, {:rename, name}), do: shows?(now, {:title, 0, name})
  defp shows?(_now, _edit), do: true

  # --- a file's slides --------------------------------------------------------------

  # The slides of a file made here, each with its `title`, `body`, how it is written
  # (`raw`) and its lines (`from` to `to`).
  defp parse(text) do
    lines = text |> plain() |> String.split("\n")
    front = length(front(text))
    numbered = lines |> Enum.with_index() |> Enum.drop(front)

    {breaks, _, _} =
      Enum.reduce(numbered, {[], false, ""}, fn {line, at}, {breaks, fence?, above} ->
        cond do
          String.starts_with?(line, "```") -> {breaks, not fence?, ""}
          fence? -> {breaks, true, ""}
          not dashes?(line) -> {breaks, false, if(words?(line), do: line, else: "")}
          above != "" -> {breaks, false, ""}
          true -> {[at | breaks], false, ""}
        end
      end)

    breaks = Enum.reverse(breaks)

    slides =
      for {from, to} <- Enum.zip([front - 1 | breaks], breaks ++ [length(lines)]),
          do: slide(lines, from + 1, to)

    if match?([%{raw: ""}], slides), do: [], else: slides
  end

  defp slide(lines, from, to) do
    blank? = &(String.trim(&1) == "")
    part = Enum.slice(lines, from, to - from)
    lead = part |> Enum.take_while(blank?) |> length()
    tail = part |> Enum.drop(lead) |> Enum.reverse() |> Enum.take_while(blank?) |> length()
    part = Enum.slice(part, lead, length(part) - lead - tail)

    {title, rest} =
      case part do
        ["#" <> _ = line | rest] ->
          [_, title | _] = Regex.run(~r/^#+\s+(.*?)(\s+#+)?\s*$/, line)
          {title, rest}

        [line, under | rest] ->
          if words?(line) and under =~ ~r/^(-{3,}|=+)\s*$/, do: {line, rest}, else: {"", part}

        _ ->
          {"", part}
      end

    body = rest |> Enum.drop_while(blank?) |> Enum.join("\n")

    %{
      "title" => title,
      "body" => body,
      raw: Enum.join(part, "\n"),
      from: from + lead,
      to: from + lead + length(part)
    }
  end

  # The lines of front matter: from a `---` on top with something right under it to the next.
  defp front(text) do
    case text |> plain() |> String.split("\n") do
      ["---", under | rest] = lines when under != "" ->
        case Enum.find_index(rest, &(&1 == "---")) do
          nil -> []
          at -> Enum.take(lines, at + 3)
        end

      _ ->
        []
    end
  end

  defp dashes?(line), do: line =~ ~r/^-{3,}\s*$/
  # A line of text, which a line of dashes right under it makes a heading.
  defp words?(line), do: line =~ ~r/^[^#\s>|*`-]/

  defp plain(text), do: String.replace(text, "\r\n", "\n")
  defp title(slides), do: Enum.find_value(slides, "talk", &heading/1)

  # A slide's title, or the first heading in its body: two parts can become one slide.
  defp heading(%{"title" => "", "body" => body}) do
    {_, found} =
      (String.split(body, "\n") ++ [""])
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.reduce({false, nil}, fn [line, under], {fence?, found} ->
        cond do
          String.starts_with?(line, "```") -> {not fence?, found}
          fence? or found != nil -> {fence?, found}
          line =~ ~r/^\#{1,6} / -> {false, Regex.replace(~r/^\#+ +| +\#+ *$/, line, "")}
          words?(line) and under =~ ~r/^(=+|-+)\s*$/ -> {false, line}
          true -> {false, nil}
        end
      end)

    found
  end

  defp heading(%{"title" => title}), do: title

  defp hash(text), do: :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)

  # What slides say. One empty slide alone is a file with nothing in it.
  defp said(slides) do
    case Enum.map(slides, &{&1["title"], &1["body"]}) do
      [{"", ""}] -> []
      said -> said
    end
  end

  # --- commands ---------------------------------------------------------------------

  def write(text, notify), do: observed(fn -> put_file(@deck, text, notify) end)

  # The file with other words under one slide, as an agent editing it would leave it.
  def retouch(n, body, notify) do
    observed(fn ->
      text = File.read!(path(@deck))
      crlf? = String.contains?(text, "\r\n")
      lines = text |> plain() |> String.split("\n")

      text =
        case parse(text) do
          [] ->
            text

          slides ->
            slide = Enum.at(slides, index(slides, n))
            head = if slide["title"] == "", do: [], else: ["# " <> slide["title"], ""]
            {above, rest} = Enum.split(lines, slide.from)
            below = Enum.drop(rest, slide.to - slide.from)
            # Right above a line of dashes the words would be a heading.
            below = if dashes?(List.first(below) || ""), do: ["" | below], else: below
            text = Enum.join(above ++ head ++ [body | below], "\n")
            if crlf?, do: String.replace(text, "\n", "\r\n"), else: text
        end

      put_file(@deck, text, notify)
    end)
  end

  def delete(notify), do: observed(fn -> remove(@deck, notify) end)
  def lock, do: observed(fn -> File.chmod!(path(@deck), 0o444) end)
  def paint(what, notify), do: observed(fn -> put_file(@image, @pictures[what], notify) end)
  def unpaint(notify), do: observed(fn -> remove(@image, notify) end)
  def open, do: observed(fn -> opened(:deck, @deck) end)
  def open_image, do: observed(fn -> opened(:image, @image) end)

  def restart do
    observed(fn ->
      HalC2.Prop.restart_service(Files)
      Files.drain()
    end)
  end

  # Anything the edit set the server following the files doing is done once it answers.
  def edit(edit) do
    observed(fn ->
      space = Space.project_space_id("demo")
      deck = Process.get(:deck)
      {:ok, %{slides: slides}} = Space.deck(space, deck)
      ids = Enum.map(slides, & &1["id"])
      result = done(edit(space, deck, ids, edit))
      :sys.get_state(Files)
      result
    end)
  end

  defp edit(space, deck, _ids, {:rename, name}), do: Space.rename_deck(space, deck, name)

  defp edit(space, deck, ids, {:insert, n, title, body}) do
    at = after_index(ids, n)
    after_id = if at > 0, do: Enum.at(ids, at - 1)
    Space.insert_slide(space, deck, %{"title" => title, "body" => body}, after_id)
  end

  defp edit(_space, _deck, [], _edit), do: {:ok, nil}

  defp edit(space, _deck, ids, {:delete, n}),
    do: Space.delete_slide(space, Enum.at(ids, index(ids, n)))

  defp edit(space, _deck, ids, {:move, from, to}) do
    id = Enum.at(ids, index(ids, from))
    rest = List.delete(ids, id)
    at = after_index(rest, to)
    Space.move_slide(space, id, if(at > 0, do: Enum.at(rest, at - 1)))
  end

  defp edit(space, _deck, ids, {kind, n, value}),
    do: Space.update_slide(space, Enum.at(ids, index(ids, n)), %{to_string(kind) => value})

  defp opened(kind, relative) do
    name = to_string(kind)

    with {:ok, %{"kind" => ^name} = opened} <- Space.open_file("demo", relative) do
      Process.put(kind, opened[name]["id"])
      :ok
    end
    |> done()
  end

  # Written as an editor that is told to would, over a read-only file too.
  defp put_file(relative, bytes, notify) do
    if File.exists?(path(relative)), do: File.chmod!(path(relative), 0o644)
    File.write!(path(relative), bytes)
    notify(notify)
  end

  defp remove(relative, notify) do
    File.rm!(path(relative))
    notify(notify)
  end

  defp path(relative), do: Path.join(Process.get(:root), relative)

  defp observed(run) do
    was = observe()
    result = run.()
    {was, result, observe()}
  end

  defp observe do
    space = Space.project_space_id("demo")

    {deck, image} =
      if space do
        {:ok, state} = Space.state(space)
        {deck(state, Process.get(:deck)), image(state, Process.get(:image))}
      else
        {nil, nil}
      end

    text = bytes(@deck)
    if text, do: Process.put({:read, hash(text)}, text)

    %{text: text, locked: locked?(), picture: bytes(@image), deck: deck, image: image}
  end

  defp deck(_state, nil), do: nil

  defp deck(state, id) do
    %{"file" => file} = deck = Decks.get(state, id)

    %{
      title: deck["title"],
      slides: state |> Decks.slides(id) |> Enum.map(&Map.take(&1, ~w(id title body))),
      hash: file["hash"],
      missing: file["missing"],
      unwritten: file["unwritten"],
      conflict: file["conflictAt"] != nil
    }
  end

  defp image(_state, nil), do: nil

  defp image(state, id) do
    image = Images.get(state, id)

    %{
      bytes: File.read!(ImageFile.path(id)),
      missing: image["file"]["missing"],
      width: image["width"]
    }
  end

  defp bytes(relative) do
    case File.read(path(relative)) do
      {:ok, bytes} -> bytes
      {:error, :enoent} -> nil
    end
  end

  defp locked? do
    case File.stat(path(@deck)) do
      {:ok, %{access: access}} -> access == :read
      _ -> false
    end
  end

  defp notify(false), do: :ok

  defp notify(true) do
    root = Process.get(:root)
    seen = Files.generation(root)
    Files.changed(root)
    Files.await(root, seen)
  end

  defp done(:ok), do: :ok
  defp done({:ok, _}), do: :ok
  defp done({:ok, _, :file_won}), do: :file_won
  defp done({:error, reason, _message}), do: reason
end
