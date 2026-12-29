defmodule HalC2.Space.Blocks do
  @moduledoc """
  The blocks and comments of a Space's pages, decided on its stream state like
  `HalC2.Space.Pages`. Only blocks and comments of a live page change.

  A block's place is its `order` key (`HalC2.Space.Order`): inserting or moving one
  writes that block alone. `afterBlockId` places it: after that block, first when
  nil, last when left out (`:last`).

  A `raw` block is Markdown a page does not model, kept as its source so a page
  imported from Markdown exports exactly as it was (`HalC2.Space.Markdown`). A heading
  has a `level`, 1 to 6, and a block from Markdown may keep the blank lines above it as
  its `gap`; moving a block gives it the usual ones.

  A `table` block has its `table` (`HalC2.Space.Table`), and its text is the table's
  Markdown, which the MC writes: setting the text reads it as a table again. A `code`
  block's text is the code, with its `language` and, from Markdown, the `fence` and the
  `info` after the language it was written with.

  A list item (a `bullet`, a `numbered` item or a `checklist` item) is nested under the
  items above it by its `depth`, 0 when it has none, and a numbered item that begins a
  list may `start` it at a number other than 1. An item that continues a list counts on
  from the one above it, and keeps a start it is given for when it begins one. From
  Markdown an item keeps the `marker` and `indent` it was written with
  (`HalC2.Space.Markdown`); changing its depth or moving it gives it the usual indent. A `callout` may be an `alert`: note, tip, important,
  warning or caution, and from Markdown keeps `> ` as its `marker` when its blank lines
  were written so. A `divider` has no text, and from Markdown keeps the rule it was
  written as when it is not `---`, as its `marker`.

  An `image` is a Space image by its `imageId`, or one by its address, `url`, which the
  MC never fetches. A `footnote` is the note of its `label`, `[^label]` in text. Math is
  a `code` block in `math`. A collapsed section is a `details` block, its text the
  summary, then the blocks inside it, then a `details_end` block, which has no text.

  A block of the kind `generated` is the marked part of a page that updates itself
  (`HalC2.Space.Schedule`): a page has at most one, its text is the Markdown of the last
  run, and only `write_generated/4` writes it. Anyone may move or delete it or comment on
  it, but its text cannot be edited and it cannot be inserted.

  Every block carries a `revision`, taken one on by each edit that changes it.
  A text edit made from an older revision merges onto the words now there
  (`HalC2.Space.Merge`, see `edit/4`): words only one side changed both
  survive, and words both sides changed stay on the block as its `conflict`,
  with the refused edit's origin and summary, for a person to settle: only a
  person's text edit, a settling or a restore clears it. The
  last edit's own origin and summary are the block's `editOrigin` and
  `editSummary`.
  """

  alias HalC2.Orchestration.Entities
  alias HalC2.{Patch, StreamState}
  alias HalC2.Space.{Chart, Images, Markdown, Merge, Order, Pages, Table}

  @kinds ~w(paragraph heading checklist bullet numbered callout divider subpage_link image raw
             table code footnote details details_end)

  @generated "generated"

  @lists ~w(bullet numbered checklist)
  @base_revision "baseRevision is a block's revision, 0 or more."
  @start "A numbered item's start is a number from 0 to 999999999, or null for 1."
  @alert "A callout's alert is note, tip, important, warning or caution, or null for none."
  @label "A footnote's label is a word with no spaces or brackets, such as 1 or note."
  @url "An image's address has no spaces, angle brackets, parentheses or backslashes, and is not a space-image: one."
  @summary "A collapsed section's summary is one line, with no <details>, </details> or <summary> tags."

  @doc """
  The kinds of block written directly. A `chart` is only made by `put_chart/6`, and a
  `generated` one by `write_generated/4`.
  """
  def kinds, do: @kinds

  @doc "A page's blocks in order."
  def of_page(state, page_id) do
    for(block <- StreamState.list(state, "block"), block["pageId"] == page_id, do: block)
    |> Enum.sort_by(&{&1["order"], &1["id"]})
  end

  @doc "The comments on a page, in the order they were made."
  def comments(state, page_id),
    do: for(c <- StreamState.list(state, "comment"), c["pageId"] == page_id, do: c)

  @doc """
  New blocks on a live page from `specs` (maps of `kind`, `text`, `checked`,
  `linkedPageId`, `imageId`, `url`, `level`, `table`, `language`, `fence`, `info`,
  `depth`, `start`, `marker`, `indent`, `alert`, `label`, `gap`), in order after `after`.
  Used by insert and by imports.
  An image block's text is its caption, the image's name unless given, so a client
  that does not know the kind still shows something true.
  """
  def insert_all(state, page_id, specs, after_id, author) do
    with {:ok, _page} <- Pages.fetch_live(state, page_id),
         {:ok, low, high} <- place(state, page_id, after_id, nil),
         {:ok, specs} <- valid_specs(state, specs) do
      at = Entities.now()

      {blocks, _} =
        Enum.map_reduce(specs, low, fn spec, low ->
          order = Order.between(low, high)
          block = new_block(page_id, Map.put(spec, "text", text(state, spec)), order, author, at)
          {with_extras(block, spec), order}
        end)

      {Enum.map(blocks, &{"block", &1["id"], Patch.diff(nil, &1)}), {:ok, blocks}}
    end
    |> Pages.refused()
  end

  defp new_block(page_id, spec, order, author, at) do
    %{
      "id" => HalC2.Environment.uuid4(),
      "pageId" => page_id,
      "kind" => spec["kind"],
      "text" => spec["text"] || "",
      "checked" => spec["kind"] == "checklist" and spec["checked"] == true,
      "linkedPageId" => if(spec["kind"] == "subpage_link", do: spec["linkedPageId"]),
      "order" => order,
      "revision" => 1,
      "createdBy" => author,
      "updatedBy" => author,
      "createdAt" => at,
      "updatedAt" => at
    }
    |> put_extra("editSummary", summary_of(spec))
    |> put_extra("editOrigin", origin_of(spec, author, false))
  end

  # An edit's short summary, trimmed: what a reader sees beside the words it
  # changed. Anything but a short string is no summary.
  defp summary_of(%{"summary" => summary}) when is_binary(summary) do
    case summary |> String.trim() |> String.slice(0, 200) do
      "" -> nil
      summary -> summary
    end
  end

  defp summary_of(_spec), do: nil

  # Where an edit came from, as its writer named it ("agent", a tool, a
  # client); a text edit with none named is its author's kind.
  defp origin_of(%{"origin" => origin}, _author, _text?) when is_binary(origin) do
    case origin |> String.trim() |> String.slice(0, 80) do
      "" -> nil
      origin -> origin
    end
  end

  defp origin_of(_spec, author, true), do: author["type"]
  defp origin_of(_spec, _author, _text?), do: nil

  @doc "The text a block made from `spec` has: an image with no caption reads as its name."
  def text(_state, %{"kind" => "image", "url" => url} = spec) when is_binary(url),
    do: spec["text"] || ""

  def text(state, %{"kind" => "image"} = spec) do
    case spec["text"] do
      text when text in [nil, ""] -> Images.get(state, spec["imageId"])["name"]
      text -> text
    end
  end

  def text(_state, %{"kind" => "table", "table" => table}), do: Table.markdown(table)
  def text(_state, spec), do: spec["text"] || ""

  # Only an image block has `imageId` or `url`, a heading `level`, a table its `table`,
  # code its `language`, `fence` and `info`, a list item its `depth` and `indent`, a
  # bullet, numbered item, divider, callout or collapsed section its `marker`, a numbered
  # item its `start`, a callout its `alert`, a footnote its `label`, and only a block from
  # Markdown a `gap`: every other block stays as it was written.
  defp with_extras(block, spec) do
    code = spec["kind"] == "code"
    item = spec["kind"] in @lists
    image = spec["kind"] == "image"

    block
    |> put_extra("url", image && spec["url"])
    |> put_extra("imageId", image && is_nil(spec["url"]) && spec["imageId"])
    |> put_extra("level", spec["kind"] == "heading" && spec["level"])
    |> put_extra("table", spec["kind"] == "table" && spec["table"])
    |> put_extra("language", code && spec["language"])
    |> put_extra("fence", code && spec["fence"])
    |> put_extra("info", code && spec["info"])
    |> put_extra("depth", item && spec["depth"] != 0 && spec["depth"])
    |> put_extra("indent", item && spec["indent"])
    |> put_extra(
      "marker",
      spec["kind"] in ~w(bullet numbered divider callout details) && spec["marker"]
    )
    |> put_extra("start", spec["kind"] == "numbered" && spec["start"] != 1 && spec["start"])
    |> put_extra("alert", spec["kind"] == "callout" && spec["alert"])
    |> put_extra("label", spec["kind"] == "footnote" && spec["label"])
    |> put_extra("gap", spec["gap"])
  end

  @extras ~w(imageId url level table language fence info depth indent marker start alert label
             gap)

  @doc "The fields a block has only by its kind, or from Markdown: how it is written beyond its text."
  def extras, do: @extras

  defp put_extra(block, _key, value) when value in [nil, false], do: block
  defp put_extra(block, key, value), do: Map.put(block, key, value)

  def insert(state, page_id, spec, after_id, author) do
    case insert_all(state, page_id, [spec], after_id, author) do
      {changes, {:ok, [block]}} -> {changes, {:ok, block}}
      refused -> refused
    end
  end

  @doc """
  Draws `chart` on a live page: a new block placed by `after_id`, or, with `block_id`,
  in place of the chart in that block. A chart with a description `Chart.validate/1`
  refuses is never written.
  """
  def put_chart(state, page_id, chart, nil, after_id, author) do
    with {:ok, page} <- Pages.fetch_live(state, page_id),
         :ok <- not_file(page),
         {:ok, low, high} <- place(state, page_id, after_id, nil),
         {:ok, chart} <- valid_chart(chart) do
      spec = %{"kind" => "chart", "text" => Chart.summary(chart)}
      order = Order.between(low, high)
      block = page_id |> new_block(spec, order, author, Entities.now()) |> Map.put("chart", chart)
      {[{"block", block["id"], Patch.diff(nil, block)}], {:ok, block}}
    end
    |> Pages.refused()
  end

  def put_chart(state, page_id, chart, block_id, _after_id, author) do
    with :ok <- chart_block(state, page_id, block_id),
         {:ok, chart} <- valid_chart(chart) do
      change(state, block_id, author, fn _ ->
        {:ok, %{"chart" => chart, "text" => Chart.summary(chart)}}
      end)
    else
      refused -> Pages.refused(refused)
    end
  end

  @doc "Whether a chart can be drawn on the page, and in `block_id` when there is one."
  def chart_place(state, page_id, block_id) do
    with {:ok, page} <- Pages.fetch_live(state, page_id),
         :ok <- not_file(page),
         :ok <- if(block_id, do: chart_block(state, page_id, block_id), else: :ok),
         do: {:ok, page}
  end

  # A chart is not Markdown a file can hold (`HalC2.Space.Files`).
  defp not_file(%{"file" => %{}}),
    do: {:error, :file_backed, "A chart is not drawn on a page that is a file."}

  defp not_file(_page), do: :ok

  defp chart_block(state, page_id, block_id) do
    case StreamState.get(state, "block")[block_id] do
      %{"pageId" => ^page_id, "kind" => "chart"} -> :ok
      _ -> {:error, :not_found, "There is no chart #{block_id} on this page."}
    end
  end

  defp valid_chart(chart) do
    with {:error, message} <- Chart.validate(chart), do: {:error, :invalid, message}
  end

  def update_text(state, id, text, author) when is_binary(text),
    do: edit(state, id, %{"text" => text}, author)

  def update_text(_state, _id, _text, _author),
    do: Pages.refused({:error, :invalid, "A block's text is a string."})

  def set_checked(state, id, checked, author) when is_boolean(checked),
    do: edit(state, id, %{"checked" => checked}, author)

  def set_checked(_state, _id, _checked, _author),
    do: Pages.refused({:error, :invalid, "checked is true or false."})

  @doc """
  Changes a block's `text`, tick (`checked`), heading `level`, code `language` (nil for
  none), list item `depth`, numbered item `start` (nil for 1), callout `alert` (nil for
  none), footnote `label` and the `url` of an image by its address in one step: a
  refused edit writes none of them (a conflict, below, writes only itself).
  What `changes` leaves out, or gives as a nil text, tick,
  level, depth, label or url, stays as it is.

  A text edit may carry the `baseRevision` and `baseText` it was made from, a
  short `summary` of itself and its `origin`. On the revision the block is
  at, it writes as it always did. On an older one, the words it proposes are
  merged onto the words now there (`HalC2.Space.Merge`): edits to different
  words both survive. Words both sides changed cannot merge: the edit is
  refused as a `:conflict`, the block keeps the words it has, and the refused
  words stay on it as its `conflict` for a person to settle
  (`resolve_conflict/4`, or a person's own text edit that lands). An agent's
  text edit that lands writes its words and leaves a waiting conflict as it
  was. An edit with no base revision writes as older
  clients always have, last write wins. Every edit that changes the block
  takes its `revision` one on and records its origin and summary.
  """
  def edit(state, id, changes, author) do
    with {:ok, block} <- fetch(state, id),
         {:ok, _} <- Pages.fetch_live(state, block["pageId"]),
         # Words the block cannot take are refused before any merge: kept as a
         # conflict, no settling could ever write them.
         {:ok, _} <- text_change(block, changes["text"]),
         {:ok, changes} <- merged(block, changes) do
      change(state, id, author, &fields(&1, changes, author))
    else
      {:conflict, block} -> conflict(block, changes, author)
      refused -> Pages.refused(refused)
    end
  end

  # The fields an edit writes, its origin and summary among them. A person's
  # text edit that lands settles any conflict the block was carrying: they saw
  # the block. Anyone else's, an agent's above all, leaves it waiting, since its
  # writer was told a person would see those words.
  defp fields(block, changes, author) do
    with {:ok, text} <- text_change(block, changes["text"]),
         {:ok, tick} <- tick_change(block, changes["checked"]),
         {:ok, level} <- level_change(block, changes["level"]),
         {:ok, language} <- language_change(block, changes),
         {:ok, depth} <- depth_change(block, changes["depth"]),
         {:ok, start} <- start_change(block, changes),
         {:ok, alert} <- alert_change(block, changes),
         {:ok, label} <- label_change(block, changes["label"]),
         {:ok, url} <- url_change(block, changes["url"]) do
      [tick, level, language, depth, start, alert, label, url, meta(changes, author)]
      |> Enum.reduce(text, &Map.merge(&2, &1))
      |> then(&{:ok, &1})
    end
  end

  defp meta(changes, author) do
    text? = is_binary(changes["text"])

    %{}
    |> put_meta("editOrigin", origin_of(changes, author, text?))
    |> put_meta("editSummary", summary_of(changes), text?)
    |> then(fn fields ->
      if text? and person?(author), do: Map.put(fields, "conflict", :unset), else: fields
    end)
  end

  defp person?(author), do: is_map(author) and author["type"] == "user"

  defp put_meta(fields, _key, nil), do: fields
  defp put_meta(fields, key, value), do: Map.put(fields, key, value)

  # A text edit with no summary of its own does not keep the last one's.
  defp put_meta(fields, "editSummary", nil, true), do: Map.put(fields, "editSummary", :unset)
  defp put_meta(fields, key, value, _text?), do: put_meta(fields, key, value)

  # What an edit's words become on the block as it stands: the edit itself on
  # its own revision (or with none named), a merge on an older one, or a
  # conflict when the merge cannot be made — no base text to merge from, a
  # revision from the future, or words both sides changed.
  defp merged(block, %{"text" => text, "baseRevision" => base} = changes)
       when is_binary(text) and is_integer(base) and base >= 0 do
    current = revision(block)
    base_text = changes["baseText"]

    cond do
      text == block["text"] ->
        {:ok, changes}

      base == current and (not is_binary(base_text) or base_text == block["text"]) ->
        {:ok, changes}

      base > current ->
        {:conflict, block}

      is_binary(base_text) ->
        case Merge.merge(base_text, block["text"], text) do
          {:ok, merged} -> {:ok, Map.put(changes, "text", merged)}
          :conflict -> {:conflict, block}
        end

      true ->
        {:conflict, block}
    end
  end

  defp merged(_block, %{"baseRevision" => base} = _changes)
       when not is_nil(base) and not (is_integer(base) and base >= 0),
       do: {:error, :invalid, @base_revision}

  defp merged(_block, changes), do: {:ok, changes}

  # A refused concurrent edit, kept on the block it could not change: both
  # versions stay where a reader sees them, and the writer is told once, in
  # words it must not retry over. The block's own words, author and revision
  # are as they were.
  defp conflict(%{"conflict" => %{}} = block, changes, _author) do
    # One conflict at a time: the one waiting stays as it was told it would, and
    # this edit is refused without being kept, so it can come again once settled.
    {[],
     {:error, :conflict,
      "This block changed since revision #{changes["baseRevision"]} (it is at " <>
        "#{revision(block)}) and already holds a conflict waiting for a person to " <>
        "settle, so your words were neither written nor kept. Re-read the page and " <>
        "make this edit again after the conflict is settled."}}
  end

  defp conflict(block, changes, author) do
    conflict = %{
      "text" => changes["text"],
      "baseText" => changes["baseText"],
      "currentText" => block["text"],
      "baseRevision" => changes["baseRevision"],
      "currentRevision" => revision(block),
      "by" => author,
      "summary" => summary_of(changes),
      "origin" => origin_of(changes, author, true),
      "at" => Entities.now()
    }

    next = Map.put(block, "conflict", conflict)

    writes =
      case Patch.diff(block, next) do
        :unchanged -> []
        patch -> [{"block", block["id"], patch}]
      end

    {writes,
     {:error, :conflict,
      "This block changed since revision #{changes["baseRevision"]} (it is at " <>
        "#{revision(block)}) and your words touch the same words, so they were not " <>
        "written. Your version is kept on the block as a conflict for a person to " <>
        "settle. Do not retry this edit; re-read the page instead."}}
  end

  @doc """
  Settles a block's conflict: with a `text`, those words are the block's;
  without one, the words it has stay. Either way the conflict is gone and
  the block is a new revision. A block carrying no conflict refuses.
  """
  def resolve_conflict(state, id, resolution, author) do
    change(state, id, author, fn block ->
      if block["conflict"] do
        text = if is_map_key(resolution, "text"), do: resolution["text"], else: block["text"]

        with {:ok, fields} <- text_change(block, text) do
          {:ok,
           fields
           |> Map.put("conflict", :unset)
           |> Map.merge(meta(Map.put(resolution, "text", text), author))}
        end
      else
        {:error, :invalid, "This block has no conflict to settle."}
      end
    end)
  end

  @doc """
  Edits the table of a table block as `HalC2.Space.Table.edit/2` does. An edit names its
  row and column by where they are, so one made from a `base` revision the block is no
  longer at is refused as a `:conflict`: another row may be there now. With no base it
  edits the table as it is.
  """
  def edit_table(state, id, edit, base, author) do
    change(state, id, author, fn
      %{"kind" => "table", "table" => table} = block ->
        with :ok <- at_revision(block, base),
             {:ok, table} <- Table.edit(table, edit) do
          {:ok, %{"table" => table, "text" => Table.markdown(table)}}
        else
          {:error, message} -> {:error, :invalid, message}
          refused -> refused
        end

      _ ->
        {:error, :invalid, "Only a table's cells can be edited."}
    end)
  end

  defp at_revision(_block, nil), do: :ok

  defp at_revision(block, base) when is_integer(base) and base >= 0 do
    if base == revision(block),
      do: :ok,
      else:
        {:error, :conflict,
         "This table changed since revision #{base} (it is at #{revision(block)}), so its " <>
           "rows and columns may be elsewhere and nothing was written. Read it again and " <>
           "make the edit where it belongs now."}
  end

  defp at_revision(_block, _base), do: {:error, :invalid, @base_revision}

  defp text_change(_block, nil), do: {:ok, %{}}

  # A table's text is its Markdown: what is written is read as the table, kept as it is
  # when it is in the table's own form and padded to its cells when it is not.
  defp text_change(%{"kind" => "table"}, text) when is_binary(text) do
    text = String.trim_trailing(text)

    case text |> String.split(~r/\r?\n/) |> Table.read() do
      nil ->
        {:error, :invalid,
         "A table's text is a table: a header row, a row of ---, and rows of as many cells."}

      table ->
        {:ok, table} =
          if Table.markdown(table) == text,
            do: {:ok, table},
            else: Table.cast(Map.take(table, ~w(rows align)))

        {:ok, %{"table" => table, "text" => Table.markdown(table)}}
    end
  end

  defp text_change(%{"kind" => @generated}, _text),
    do: {:error, :invalid, "What a page's update wrote cannot be edited by hand."}

  defp text_change(%{"kind" => "chart"}, _),
    do: {:error, :invalid, "A chart cannot be edited. Ask for it again."}

  defp text_change(%{"kind" => "divider"}, text) when text != "",
    do: {:error, :invalid, "A divider has no text."}

  defp text_change(%{"kind" => "details_end"}, text) when text != "",
    do: {:error, :invalid, "The end of a collapsed section has no text."}

  defp text_change(%{"kind" => "details"}, text) when is_binary(text) do
    if Markdown.summary?(text),
      do: {:ok, %{"text" => text}},
      else: {:error, :invalid, @summary}
  end

  defp text_change(_block, text) when is_binary(text), do: {:ok, %{"text" => text}}
  defp text_change(_block, _), do: {:error, :invalid, "A block's text is a string."}

  defp tick_change(_block, nil), do: {:ok, %{}}

  defp tick_change(%{"kind" => "checklist"}, checked) when is_boolean(checked),
    do: {:ok, %{"checked" => checked}}

  defp tick_change(_block, checked) when is_boolean(checked),
    do: {:error, :invalid, "Only a checklist item can be ticked."}

  defp tick_change(_block, _), do: {:error, :invalid, "checked is true or false."}

  defp level_change(_block, nil), do: {:ok, %{}}

  defp level_change(%{"kind" => "heading"}, level) when level in 1..6,
    do: {:ok, %{"level" => level}}

  defp level_change(%{"kind" => "heading"}, _),
    do: {:error, :invalid, "A heading's level is 1 to 6."}

  defp level_change(_block, _), do: {:error, :invalid, "Only a heading has a level."}

  defp language_change(_block, changes) when not is_map_key(changes, "language"),
    do: {:ok, %{}}

  defp language_change(%{"kind" => "code"} = block, %{"language" => language}) do
    # No language takes the rest of the fence's line with it, and only math keeps `$$`.
    next =
      if language, do: %{"language" => language}, else: %{"language" => :unset, "info" => :unset}

    next =
      if block["fence"] == "$$" and language != "math",
        do: Map.put(next, "fence", :unset),
        else: next

    if Markdown.code?(Map.merge(block, next) |> Map.reject(fn {_, v} -> v == :unset end)),
      do: {:ok, next},
      else: {:error, :invalid, "A code block's language is one word, or null for none."}
  end

  defp language_change(_block, _), do: {:error, :invalid, "Only a code block has a language."}

  defp depth_change(_block, nil), do: {:ok, %{}}

  defp depth_change(%{"kind" => kind} = block, depth) when kind in @lists do
    cond do
      not (is_integer(depth) and depth >= 0) ->
        {:error, :invalid, "A list item's depth is 0 or more."}

      depth == (block["depth"] || 0) ->
        {:ok, %{}}

      true ->
        {:ok, %{"depth" => if(depth == 0, do: :unset, else: depth), "indent" => :unset}}
    end
  end

  defp depth_change(_block, _), do: {:error, :invalid, "Only a list item has a depth."}

  defp start_change(_block, changes) when not is_map_key(changes, "start"), do: {:ok, %{}}

  defp start_change(%{"kind" => "numbered"}, %{"start" => start}) do
    case start do
      start when start in [nil, 1] -> {:ok, %{"start" => :unset}}
      start when start in 0..999_999_999 -> {:ok, %{"start" => start}}
      _ -> {:error, :invalid, @start}
    end
  end

  defp start_change(_block, _), do: {:error, :invalid, "Only a numbered item has a start."}

  defp alert_change(_block, changes) when not is_map_key(changes, "alert"), do: {:ok, %{}}

  defp alert_change(%{"kind" => "callout"}, %{"alert" => alert}) do
    cond do
      alert == nil -> {:ok, %{"alert" => :unset}}
      alert in Markdown.alerts() -> {:ok, %{"alert" => alert}}
      true -> {:error, :invalid, @alert}
    end
  end

  defp alert_change(_block, _), do: {:error, :invalid, "Only a callout has an alert."}

  defp label_change(_block, nil), do: {:ok, %{}}

  defp label_change(%{"kind" => "footnote"}, label) do
    if Markdown.label?(label), do: {:ok, %{"label" => label}}, else: {:error, :invalid, @label}
  end

  defp label_change(_block, _), do: {:error, :invalid, "Only a footnote has a label."}

  defp url_change(_block, nil), do: {:ok, %{}}

  defp url_change(%{"kind" => "image", "url" => _}, url) do
    if Markdown.url?(url), do: {:ok, %{"url" => url}}, else: {:error, :invalid, @url}
  end

  defp url_change(_block, _),
    do: {:error, :invalid, "Only an image by its address has a url."}

  def move(state, id, after_id, author) do
    change(state, id, author, fn block ->
      with {:ok, low, high} <- place(state, block["pageId"], after_id, id),
           do: {:ok, %{"order" => Order.between(low, high), "gap" => :unset, "indent" => :unset}}
    end)
  end

  @doc """
  Deletes a block and the comments on it. Replies with the block's id. The deleting
  author is written on the block first when it is not who last wrote it, which is how
  the log says who deleted it (`HalC2.Space.History`).
  """
  def delete(state, id, author) do
    with {:ok, block} <- fetch(state, id),
         {:ok, _} <- Pages.fetch_live(state, block["pageId"]) do
      comments =
        for c <- StreamState.list(state, "comment"),
            c["blockId"] == id,
            do: {"comment", c["id"], Patch.delete()}

      stamp =
        if block["updatedBy"] == author,
          do: [],
          else: [{"block", id, %{"s" => %{"updatedBy" => author}}}]

      {stamp ++ [{"block", id, Patch.delete()} | comments], {:ok, id}}
    end
    |> Pages.refused()
  end

  # --- the generated part -----------------------------------------------------------

  @doc """
  A run's Markdown as the generated part of a live page, and no other block: the
  page's generated block is rewritten, or made last on the page when it has none.
  Replies with the block.
  """
  def write_generated(state, page_id, markdown, author) do
    at = Entities.now()

    case generated(state, page_id) do
      nil ->
        spec = %{"kind" => @generated, "text" => markdown}
        order = Order.between(last_order(state, page_id), nil)
        block = new_block(page_id, spec, order, author, at)
        {[{"block", block["id"], Patch.diff(nil, block)}], {:ok, block}}

      # The same words from the same author are no edit, and leave the block as it is.
      %{"text" => ^markdown, "updatedBy" => ^author} = block ->
        {[], {:ok, block}}

      block ->
        next =
          Map.merge(block, %{
            "text" => markdown,
            "updatedBy" => author,
            "updatedAt" => at,
            "revision" => revision(block) + 1
          })

        {[{"block", block["id"], Patch.diff(block, next)}], {:ok, next}}
    end
  end

  @doc """
  The revision a block is at: 0 for a block written before revisions, else the
  count of edits that changed it, its creation counting as the first.
  """
  def revision(block), do: block["revision"] || 0

  @doc """
  Turns a page's generated part into ordinary blocks in the same place, from `specs`
  (as `insert_all/5` takes them). Its first block keeps the id, and so the comments.
  """
  def release_generated(state, page_id, specs, author) do
    case {generated(state, page_id), specs} do
      {nil, _} ->
        []

      {block, []} ->
        {changes, _} = delete(state, block["id"], author)
        changes

      {block, [first | rest]} ->
        next =
          block
          |> Map.merge(%{
            "kind" => first["kind"],
            "text" => text(state, first),
            "checked" => first["kind"] == "checklist" and first["checked"] == true,
            "linkedPageId" => first["linkedPageId"],
            "updatedBy" => author,
            "updatedAt" => Entities.now(),
            "revision" => revision(block) + 1
          })
          |> Map.drop(@extras)
          |> with_extras(first)

        {inserted, _} = insert_all(state, page_id, rest, block["id"], author)
        [{"block", block["id"], Patch.diff(block, next)} | inserted]
    end
  end

  defp generated(state, page_id),
    do: Enum.find(of_page(state, page_id), &(&1["kind"] == @generated))

  defp last_order(state, page_id) do
    case List.last(of_page(state, page_id)) do
      nil -> nil
      block -> block["order"]
    end
  end

  # --- comments ---------------------------------------------------------------------

  def comment(state, page_id, block_id, body, author) do
    with {:ok, _} <- Pages.fetch_live(state, page_id),
         :ok <- on_page(state, block_id, page_id),
         {:ok, body} <- body(body) do
      new_comment(page_id, block_id, body, author, %{})
    end
    |> Pages.refused()
  end

  @doc """
  Answers the comment `id`: a comment of its own, on the same block, whose `replyTo` names
  the comment that began the thread. It is as resolved as that one is.
  """
  def reply(state, id, body, author) do
    with {:ok, comment} <- fetch_comment(state, id),
         {:ok, first} <- fetch_comment(state, comment["replyTo"] || id),
         {:ok, _} <- Pages.fetch_live(state, first["pageId"]),
         {:ok, body} <- body(body) do
      fields = %{"replyTo" => first["id"], "resolvedAt" => first["resolvedAt"]}
      new_comment(first["pageId"], first["blockId"], body, author, fields)
    end
    |> Pages.refused()
  end

  defp new_comment(page_id, block_id, body, author, fields) do
    at = Entities.now()

    comment =
      %{
        "id" => HalC2.Environment.uuid4(),
        "pageId" => page_id,
        "blockId" => block_id,
        "author" => author,
        "body" => body,
        "resolvedAt" => nil,
        "createdAt" => at,
        "updatedAt" => at
      }
      |> Map.merge(fields)

    {[{"comment", comment["id"], Patch.diff(nil, comment)}], {:ok, comment}}
  end

  def resolve(state, id), do: set_resolved(state, id, Entities.now())
  def reopen(state, id), do: set_resolved(state, id, nil)

  # Resolving a resolved comment (or reopening an open one) changes nothing. The comment
  # that began a thread takes its answers with it.
  defp set_resolved(state, id, at) do
    with {:ok, comment} <- fetch_comment(state, id),
         {:ok, _} <- Pages.fetch_live(state, comment["pageId"]) do
      now = Entities.now()
      answers = for c <- StreamState.list(state, "comment"), c["replyTo"] == id, do: c

      changes =
        for c <- [comment | answers],
            c["resolvedAt"] == nil != (at == nil),
            next = %{c | "resolvedAt" => at, "updatedAt" => now},
            do: {{"comment", c["id"], Patch.diff(c, next)}, next}

      reply = Enum.find_value(changes, comment, fn {_, next} -> next["id"] == id && next end)
      {Enum.map(changes, &elem(&1, 0)), {:ok, reply}}
    end
    |> Pages.refused()
  end

  defp fetch_comment(state, id) do
    case StreamState.get(state, "comment")[id] do
      nil -> not_found("comment", id)
      comment -> {:ok, comment}
    end
  end

  # --- helpers ----------------------------------------------------------------------

  defp fetch(state, id) do
    case StreamState.get(state, "block")[id] do
      nil -> not_found("block", id)
      block -> {:ok, block}
    end
  end

  defp not_found(what, id), do: {:error, :not_found, "There is no #{what} #{id} in this Space."}

  # Changes a block of a live page with the fields `fun` decides; `:unset` removes one.
  defp change(state, id, author, fun) do
    with {:ok, block} <- fetch(state, id),
         {:ok, _} <- Pages.fetch_live(state, block["pageId"]),
         {:ok, fields} <- fun.(block) do
      next = block |> Map.merge(fields) |> Map.reject(fn {_, value} -> value == :unset end)

      case Patch.diff(block, next) do
        :unchanged ->
          {[], {:ok, block}}

        _ ->
          next =
            Map.merge(next, %{
              "updatedBy" => author,
              "updatedAt" => Entities.now(),
              "revision" => revision(block) + 1
            })
            |> keep_current()

          {[{"block", id, Patch.diff(block, next)}], {:ok, next}}
      end
    end
    |> Pages.refused()
  end

  # A conflict still waiting after an edit landed (an agent's leaves it) shows
  # the words the block keeps now, so whoever settles it compares against them.
  defp keep_current(%{"conflict" => %{} = conflict} = block) do
    Map.put(block, "conflict", %{
      conflict
      | "currentText" => block["text"],
        "currentRevision" => block["revision"]
    })
  end

  defp keep_current(block), do: block

  # The order keys a block placed `after_id` sits between, leaving out `moving`.
  defp place(state, page_id, after_id, moving) do
    keys = for b <- of_page(state, page_id), b["id"] != moving, do: {b["id"], b["order"]}

    case after_id do
      :last ->
        {:ok, keys |> List.last({nil, nil}) |> elem(1), nil}

      nil ->
        {:ok, nil, keys |> List.first({nil, nil}) |> elem(1)}

      id ->
        case Enum.split_while(keys, &(elem(&1, 0) != id)) do
          {_, [{_, low} | rest]} -> {:ok, low, rest |> List.first({nil, nil}) |> elem(1)}
          _ when id == moving -> {:error, :invalid, "A block cannot go after itself."}
          _ -> {:error, :not_found, "There is no block #{id} on this page."}
        end
    end
  end

  defp valid_specs(state, specs) do
    Enum.reduce_while(specs, {:ok, []}, fn spec, {:ok, acc} ->
      with :ok <- valid_spec(state, spec), {:ok, spec} <- with_table(spec) do
        {:cont, {:ok, [spec | acc]}}
      else
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, specs} -> {:ok, Enum.reverse(specs)}
      error -> error
    end
  end

  defp valid_spec(state, spec) do
    cond do
      spec["kind"] not in @kinds ->
        {:error, :invalid, "A block is one of #{Enum.join(@kinds, ", ")}."}

      not is_binary(spec["text"] || "") ->
        {:error, :invalid, "A block's text is a string."}

      spec["kind"] == "subpage_link" ->
        case Pages.get(state, spec["linkedPageId"] || "") do
          nil -> {:error, :invalid, "A subpage link needs a page of this Space."}
          _ -> :ok
        end

      spec["kind"] == "image" and spec["url"] != nil ->
        cond do
          spec["imageId"] != nil ->
            {:error, :invalid, "An image has an imageId or a url, not both."}

          Markdown.url?(spec["url"]) ->
            :ok

          true ->
            {:error, :invalid, @url}
        end

      spec["kind"] == "image" ->
        with {:ok, _} <- Images.fetch_live(state, spec["imageId"]), do: :ok

      spec["kind"] == "heading" and spec["level"] not in [nil | Enum.to_list(1..6)] ->
        {:error, :invalid, "A heading's level is 1 to 6."}

      spec["kind"] == "code" and not Markdown.code?(spec) ->
        {:error, :invalid, "A code block's language is one word, or null for none."}

      spec["kind"] in @lists and not item?(spec) ->
        {:error, :invalid,
         "A list item's depth and indent are 0 or more, and its marker one of - * + or . )."}

      spec["kind"] == "numbered" and not (spec["start"] == nil or spec["start"] in 0..999_999_999) ->
        {:error, :invalid, @start}

      spec["kind"] == "callout" and spec["alert"] not in [nil | Markdown.alerts()] ->
        {:error, :invalid, @alert}

      spec["kind"] == "callout" and spec["marker"] not in [nil, "> "] ->
        {:error, :invalid, "A callout's marker is \"> \", for blank lines written so, or null."}

      spec["kind"] in ~w(divider details_end) and spec["text"] not in [nil, ""] ->
        {:error, :invalid, "A divider, or the end of a collapsed section, has no text."}

      spec["kind"] == "footnote" and not Markdown.label?(spec["label"]) ->
        {:error, :invalid, @label}

      spec["kind"] == "details" and not Markdown.summary?(spec["text"] || "") ->
        {:error, :invalid, @summary}

      spec["kind"] == "details" and not Markdown.details?(spec["marker"]) ->
        {:error, :invalid,
         "A collapsed section's marker is how its <details> opening was written."}

      spec["kind"] == "divider" and
          not (spec["marker"] == nil or Markdown.divider?(spec["marker"])) ->
        {:error, :invalid, "A divider's marker is a rule such as *** or ___."}

      not is_nil(spec["gap"]) and not (is_binary(spec["gap"]) and gap?(spec["gap"])) ->
        {:error, :invalid, "A block's gap is blank lines."}

      true ->
        :ok
    end
  end

  # A table's widths, when the spec has none, are its cells'.
  defp with_table(%{"kind" => "table"} = spec) do
    case Table.cast(spec["table"]) do
      {:ok, table} -> {:ok, Map.put(spec, "table", table)}
      {:error, message} -> {:error, :invalid, message}
    end
  end

  defp with_table(spec), do: {:ok, spec}

  defp item?(spec) do
    count? = &(&1 == nil or (is_integer(&1) and &1 >= 0))
    markers = %{"bullet" => [nil, "-", "*", "+"], "numbered" => [nil, ".", ")"]}

    count?.(spec["depth"]) and count?.(spec["indent"]) and
      spec["marker"] in Map.get(markers, spec["kind"], [nil])
  end

  defp gap?("\n" <> rest), do: String.trim(rest) == ""
  defp gap?(_), do: false

  defp on_page(_state, nil, _page_id), do: :ok

  defp on_page(state, block_id, page_id) do
    case StreamState.get(state, "block")[block_id] do
      %{"pageId" => ^page_id} -> :ok
      _ -> {:error, :not_found, "There is no block #{block_id} on this page."}
    end
  end

  defp body(body) when is_binary(body) do
    case String.trim(body) do
      "" -> {:error, :invalid, "A comment needs a body."}
      body -> {:ok, body}
    end
  end

  defp body(_), do: {:error, :invalid, "A comment needs a body."}
end
