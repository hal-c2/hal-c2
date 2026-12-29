defmodule HalC2.SpacePropTest do
  @moduledoc """
  A state machine over the pages, blocks and comments of one Space (`HalC2.Space`):
  pages made, moved, trashed, restored and deleted for good; blocks inserted, moved,
  ticked, edited (a heading's level, a list item's depth, a callout's alert, a footnote's
  label and a table's cells too) and deleted; comments added, answered, resolved and reopened; versions of a page
  remembered and restored; decks made blank or from a page, trashed, restored and deleted;
  slides added, edited, moved and deleted; images added, placed, put on slides, trashed, restored and
  deleted for good; and the Space's streams restarting, which reads everything back from
  the event log.

  After each command the test reads the Space's stream back and checks it against
  the model:

  - each command is refused exactly when the model says, with the model's reason;
  - a page is never moved under itself or a page below it (`cycle`);
  - a page in the trash hides its subpages, nothing on a hidden page changes, and a
    restored page whose parent is hidden goes to the top of the Space;
  - deleting a page for good takes its subpages, their blocks and comments with it;
  - a page's blocks are in the order inserted and moved, with strictly ordered keys;
  - an edit of a block's text, tick, heading level, list depth, alert and footnote label
    together is refused whole, or changes them all; a divider and the end of a collapsed
    section have no text; a table's text is its Markdown, written again when a cell changes;
  - a chart is drawn in a new block or in place of a chart, and only there: its text
    cannot be edited, and asking again keeps its place and its comments;
  - each command writes one event per entity it changes, and a refusal, a tick to
    the same value, or resolving a resolved comment (reopening an open one) writes none;
  - a restore makes a live page look as it did, keeps every comment, moves no page, and
    writes nothing when the page already looks like it;
  - a page's update is not content: each run writes the page's one generated part,
    removing the update leaves it as the ordinary block it reads as, and a restore keeps
    the update and never writes a generated part: it leaves the page's as it is, takes
    none of a version's while the page updates itself, and brings a version's back as
    the ordinary block it reads as to a page that no longer does;
  - reading a page's history writes nothing, its versions go strictly back in time, and
    the newest of them reads as the page does now;
  - deleting a page for good is its deleter's edit of a page that linked to it, whoever
    wrote the link;
  - a deck made from a page has a slide per section of the page as it was, and no later
    change of the page reaches it; a deck in the trash takes no edits, and its slides go
    with it when it is deleted for good;
  - a published page's or deck's site comes down when the page or deck is deleted or
    hidden in the trash and stays down when it is restored; its snapshot changes only on
    publishing, and it is behind exactly when publishing again would change it;
  - a site keeps a picture of each live image it showed when published, whatever becomes of
    the image, and no picture outlives its site or the next publish that does not show it;
    while the site shows it, it has the same address; one a stop left with no site goes at
    the next start;
  - a site's link opens while it stands and never again after, and publishing again
    keeps a standing site's link;
  - an image has its file exactly as long as its entity exists, whatever shows it: a page
    or block going takes no image with it, and an image going leaves its blocks in place;
    a trashed image cannot be placed, and only a trashed image can be deleted;
  - a block's revision is 1 when made and one more for each command that changes it; a
    text edit made from an older revision (or with other words as its base) merges onto
    the words there (`HalC2.Space.Merge`), and one that cannot merge writes nothing of
    the block's but its writer's words as the block's one conflict, or is refused without
    being kept while a conflict is waiting; words the block's kind cannot take are refused
    before any merge; a person's text edit that lands and a restore that writes the block
    settle its conflict, an agent's text edit that lands leaves it waiting as it was, an
    edit of a table's cells made from any revision but its own writes nothing, and
    only a block with a conflict can be settled.
  - a page's links, the Space's dead links and a search are read from the pages as they
    stand through every edit, move, trash, restore and delete: a wikilink finds the page
    of its title, ignoring case and never in code, and is dead while that page is missing
    or hidden in the trash; only live pages' links count, a page's backlinks are the live
    links into it from other pages, and a search finds the live pages holding every word.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Space, StreamState, Streams}
  alias HalC2.Space.{Blocks, Chart, Decks, ImageFile, Merge, Schedule}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @pages ~w(p1 p2 p3 p4)
  @blocks ~w(b1 b2 b3 b4 b5 b6 b7 b8)
  @comments ~w(c1 c2 c3 c4)
  @saves ~w(s1 s2)
  @decks ~w(d1 d2 d3)
  @user %{"type" => "user"}
  @slides ~w(s1 s2 s3 s4)
  @images ~w(i1 i2 i3 i4 i5)
  # The kinds of block whose text an edit may write.
  @worded ~w(paragraph checklist bullet numbered heading callout code footnote image)
  # Texts with wikilinks, each to `{folded title, label}`; the one in code is no link.
  @wikilinks %{
    "[[Page p2]]" => [{"page p2", "Page p2"}],
    "[[page P3|three]] `[[Page p1]]`" => [{"page p3", "three"}],
    "see [[Page p1]], [[Page p9]]" => [{"page p1", "Page p1"}, {"page p9", "Page p9"}]
  }
  @queries ["x", "p2", "page b1", "three", ""]
  # The kinds whose text can hold a link.
  @linking ~w(paragraph heading bullet numbered checklist callout footnote generated)

  property "a Space's pages, blocks and comments follow the model",
    numtests: HalC2.Prop.numtests(100),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      follows(cmds)
    end
  end

  # #2579 (main check): the generated part, moved last once the restore left it as it
  # was, takes the key of a page with nothing else on it, which is a revision on.
  test "a restore that takes away the block above a page's generated part leaves the part" do
    Process.flag(:trap_exit, true)
    home = HalC2.Prop.scratch_home("space")

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams
    ])

    {:ok, space} = Space.create("Prop")
    Process.put(:space, space["id"])
    File.mkdir_p!(HalC2.Attachments.dir())
    Process.put(:names, %{})
    Process.put(:saves, %{})

    steps = [
      add_image: ["i2"],
      create_page: ["p4", nil],
      save_version: ["s1", "p4"],
      set_update: ["p4", true],
      place_image: ["b8", "p4", "i2"],
      run_update: [{"g1", "p4"}, "H"],
      restore_version: ["s1"]
    ]

    cmds =
      for {{name, args}, i} <- Enum.with_index(steps, 1),
          do: {:set, {:var, i}, {:call, __MODULE__, name, args}}

    {history, state, result} = run_commands(__MODULE__, cmds)
    HalC2.Prop.stop_services()
    assert result == :ok, HalC2.Prop.report(cmds, history, state, result)
  end

  # The same model, its commands those that change what links to what.
  property "a Space's links and search follow its pages",
    numtests: HalC2.Prop.numtests(500),
    max_size: 60 do
    forall cmds <- commands(__MODULE__, Map.put(initial_state(), :focus, :links)) do
      follows(cmds)
    end
  end

  # And those of comments: a thread resolved with its answers in it is rare among them all.
  property "a page's comments and their answers follow the model",
    numtests: HalC2.Prop.numtests(100),
    max_size: 40 do
    forall cmds <- commands(__MODULE__, Map.put(initial_state(), :focus, :comments)) do
      follows(cmds)
    end
  end

  # And those of sites: one published again with a picture it had is rare among them all.
  property "a published page or deck and its pictures follow the model",
    numtests: HalC2.Prop.numtests(100),
    max_size: 40 do
    forall cmds <- commands(__MODULE__, Map.put(initial_state(), :focus, :sites)) do
      follows(cmds)
    end
  end

  # Runs `cmds` on a Space of their own, against the model.
  defp follows(cmds) do
    trap_exit do
      HalC2.Prop.explain(
        fn ->
          home = HalC2.Prop.scratch_home("space")

          HalC2.Prop.start_services([
            {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
            HalC2.Streams
          ])

          {:ok, space} = Space.create("Prop")
          Process.put(:space, space["id"])
          File.mkdir_p!(HalC2.Attachments.dir())
          Process.put(:names, %{})
          Process.put(:saves, %{})
          Process.delete(:links)
          Process.delete(:tokens)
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

  property "a link's removal is the deleter's edit, whoever wrote the link",
    numtests: HalC2.Prop.numtests(20) do
    forall {writer, deleter} <- {author(), author()} do
      home = HalC2.Prop.scratch_home("space")

      HalC2.Prop.start_services([
        {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
        HalC2.Streams
      ])

      {:ok, space} = Space.create("Prop")
      {:ok, %{"id" => holder}} = Space.create_page(space["id"], "Holder", nil)
      {:ok, %{"id" => linked}} = Space.create_page(space["id"], "Linked", nil)
      spec = %{"kind" => "subpage_link", "linkedPageId" => linked}
      {:ok, _} = Space.insert_block(space["id"], holder, spec, :last, writer)
      {:ok, _} = Space.trash_page(space["id"], linked)
      {:ok, _} = Space.delete_page(space["id"], linked, deleter)
      {:ok, %{versions: [newest | _]}} = Space.page_versions(space["id"], holder)
      HalC2.Prop.stop_services()
      newest.author == deleter
    end
  end

  defp author, do: oneof([Space.user(), Space.agent("thread-1"), Space.agent("thread-2")])

  # --- model ----------------------------------------------------------------------

  # pages: name => %{parent, trashed, update}, `update` whether it updates itself; order: page => its block names in order;
  # blocks: name => %{page, kind, checked, text, chart} and a heading's `level`, a list
  # item's `depth`, a callout's `alert` and a footnote's `label` once one is set; a table is one cell, the block's name until it is edited; comments: name => %{page, block, resolved, first}, first the comment it answers;
  # used: every image and block name so far, since a restore brings a deleted block back under its
  # own; saves: name => %{page, order, blocks}, the page as it stood when remembered;
  # decks: name => %{title, trashed, by}, by who changed it last; deck_order: deck => its slide names in order;
  # slides: name => %{deck, title, body, made_by, by}, by a list as a move
  # to where it is may or may not change it (`fit/2`). A slide a deck is made with is "<deck>.<n>".
  # sites: page or deck => %{shown, behind}, `shown` being what `view/2` said when it published.
  # images: name => %{trashed}. ran: the blocks a page's update has written, which a
  # delete may first stamp as its deleter's (the model does not hold who wrote last).
  # Every block also has its `rev` as `{least, most}`, since a move to where it is and a
  # restore may or may not write it again for an order key the model does not hold, its
  # `conflict` (nil or `{writer, words}`) and the `origin` of its last text edit.
  def initial_state do
    %{
      pages: %{},
      order: %{},
      blocks: %{},
      comments: %{},
      used: [],
      saves: %{},
      decks: %{},
      deck_order: %{},
      slides: %{},
      sites: %{},
      images: %{},
      ran: []
    }
  end

  def command(%{focus: :links} = s) do
    pages = Map.keys(s.pages)
    blocks = Map.keys(s.blocks)

    frequency(
      [
        {3, {:call, __MODULE__, :create_page, [elements(@pages), parent(pages)]}},
        {1, {:call, __MODULE__, :restart, []}},
        {1, {:call, __MODULE__, :start_after_stop, []}}
      ] ++
        if(pages == [],
          do: [],
          else: [
            {2, {:call, __MODULE__, :move_page, [elements(pages), parent(pages)]}},
            {3, {:call, __MODULE__, :trash_page, [elements(pages)]}},
            {3, {:call, __MODULE__, :restore_page, [in_trash(s, pages)]}},
            {2, {:call, __MODULE__, :delete_page, [in_trash(s, pages)]}},
            {4,
             {:call, __MODULE__, :insert_block,
              [
                elements(@blocks),
                elements(pages),
                elements(~w(paragraph bullet code)),
                boolean(),
                after_block(blocks)
              ]}},
            {5, {:call, __MODULE__, :read_links, [elements(pages), elements(@queries)]}}
          ]
        ) ++
        if(blocks == [],
          do: [],
          else: [
            {5,
             {:call, __MODULE__, :edit_block,
              [elements(blocks), elements(Map.keys(@wikilinks)), nil, nil, nil, :keep, nil]}},
            {1, {:call, __MODULE__, :delete_block, [elements(blocks)]}}
          ]
        )
    )
  end

  def command(%{focus: :comments} = s) do
    pages = Map.keys(s.pages)
    blocks = Map.keys(s.blocks)
    comments = Map.keys(s.comments)

    frequency(
      [{1, {:call, __MODULE__, :create_page, [elements(@pages), nil]}}] ++
        if(pages == [],
          do: [],
          else: [
            {1, {:call, __MODULE__, :trash_page, [elements(pages)]}},
            {2, {:call, __MODULE__, :restore_page, [in_trash(s, pages)]}},
            {1, {:call, __MODULE__, :delete_page, [in_trash(s, pages)]}},
            {2,
             {:call, __MODULE__, :insert_block,
              [elements(@blocks), elements(pages), "paragraph", false, :last]}}
          ]
        ) ++
        if(blocks == [],
          do: [],
          else: [
            {1, {:call, __MODULE__, :delete_block, [elements(blocks)]}},
            {4, {:call, __MODULE__, :add_comment, [elements(@comments), elements(blocks)]}}
          ]
        ) ++
        if(comments == [],
          do: [],
          else: [
            {6, {:call, __MODULE__, :reply, [elements(@comments), elements(comments)]}},
            {4, {:call, __MODULE__, :resolve_comment, [elements(comments)]}},
            {3, {:call, __MODULE__, :reopen_comment, [elements(comments)]}}
          ]
        )
    )
  end

  def command(%{focus: :sites} = s) do
    pages = Map.keys(s.pages)
    decks = Map.keys(s.decks)
    images = Map.keys(s.images)
    slides = Map.keys(s.slides)

    frequency(
      [
        {1, {:call, __MODULE__, :create_page, [elements(~w(p1 p2)), nil]}},
        {1, {:call, __MODULE__, :create_deck, [elements(~w(d1 d2))]}},
        {2, {:call, __MODULE__, :add_image, [elements(@images)]}}
      ] ++
        if(pages == [],
          do: [],
          else: [
            {5, {:call, __MODULE__, :publish_page, [elements(pages)]}},
            {1, {:call, __MODULE__, :unpublish_page, [elements(pages)]}},
            {1, {:call, __MODULE__, :trash_page, [elements(pages)]}},
            {2, {:call, __MODULE__, :restore_page, [in_trash(s, pages)]}},
            {1,
             {:call, __MODULE__, :insert_block,
              [elements(@blocks), elements(pages), "paragraph", false, :last]}}
          ]
        ) ++
        if(decks == [],
          do: [],
          else: [
            {5, {:call, __MODULE__, :publish_deck, [elements(decks)]}},
            {1, {:call, __MODULE__, :unpublish_deck, [elements(decks)]}},
            {1, {:call, __MODULE__, :trash_deck, [elements(decks)]}},
            {2, {:call, __MODULE__, :restore_deck, [elements(decks)]}},
            {2,
             {:call, __MODULE__, :insert_slide,
              [elements(@slides), elements(decks), after_slide(slides), author()]}}
          ]
        ) ++
        if(images == [],
          do: [],
          else:
            [
              {1, {:call, __MODULE__, :trash_image, [elements(images)]}},
              {2, {:call, __MODULE__, :restore_image, [elements(images)]}}
            ] ++
              if(pages == [],
                do: [],
                else: [
                  {4,
                   {:call, __MODULE__, :place_image,
                    [elements(@blocks), elements(pages), elements(images)]}}
                ]
              ) ++
              if(slides == [],
                do: [],
                else: [
                  {4,
                   {:call, __MODULE__, :picture_slide,
                    [elements(slides), oneof([nil, elements(images)]), author()]}}
                ]
              )
        )
    )
  end

  def command(s) do
    pages = Map.keys(s.pages)
    blocks = Map.keys(s.blocks)
    comments = Map.keys(s.comments)
    decks = Map.keys(s.decks)
    slides = Map.keys(s.slides)
    images = Map.keys(s.images)

    frequency(
      [{3, {:call, __MODULE__, :create_page, [elements(@pages), parent(pages)]}}] ++
        if(pages == [],
          do: [],
          else: [{2, {:call, __MODULE__, :set_update, [elements(pages), boolean()]}}]
        ) ++
        case runs(s) do
          [] -> []
          runs -> [{6, {:call, __MODULE__, :run_update, [elements(runs), elements(~w(G H))]}}]
        end ++
        if(pages == [],
          do: [],
          else: [
            {2, {:call, __MODULE__, :move_page, [elements(pages), parent(pages)]}},
            {2, {:call, __MODULE__, :trash_page, [elements(pages)]}},
            {3, {:call, __MODULE__, :restore_page, [in_trash(s, pages)]}},
            {1, {:call, __MODULE__, :delete_page, [in_trash(s, pages)]}},
            {3, {:call, __MODULE__, :publish_page, [elements(pages)]}},
            {1, {:call, __MODULE__, :unpublish_page, [elements(pages)]}},
            {4,
             {:call, __MODULE__, :insert_block,
              [elements(@blocks), elements(pages), kind(), boolean(), after_block(blocks)]}},
            {2, {:call, __MODULE__, :save_version, [elements(@saves), elements(pages)]}},
            {1, {:call, __MODULE__, :read_history, [elements(pages)]}},
            {1, {:call, __MODULE__, :read_links, [elements(pages), elements(@queries)]}},
            {2,
             {:call, __MODULE__, :insert_chart,
              [elements(@blocks), elements(pages), title(), after_block(blocks)]}}
          ]
        ) ++
        if(blocks == [],
          do: [],
          else: [
            {3, {:call, __MODULE__, :move_block, [elements(blocks), after_block(blocks)]}},
            {2, {:call, __MODULE__, :set_checked, [elements(blocks), boolean()]}},
            {2,
             {:call, __MODULE__, :edit_block,
              [
                elements(blocks),
                oneof([nil, "x", "y"]),
                oneof([nil, boolean()]),
                oneof([nil, 1, 3]),
                oneof([nil, 0, 1, 2]),
                oneof([:keep, nil, "note", "warning"]),
                oneof([nil, "1", "n"])
              ]}},
            # A link written into a block, alone.
            {1,
             {:call, __MODULE__, :edit_block,
              [elements(blocks), elements(Map.keys(@wikilinks)), nil, nil, nil, :keep, nil]}},
            {if(tables(s) == [], do: 1, else: 5),
             {:call, __MODULE__, :edit_table,
              [
                tabled(s, blocks),
                elements(~w(x y)),
                oneof([nil, :current, :stale, :ahead])
              ]}},
            {2,
             {:call, __MODULE__, :replace_chart, [elements(blocks), elements(pages), title()]}},
            # While a conflict waits, edits to its block are what may settle it or not.
            {if(conflicted?(s), do: 10, else: 6),
             {:call, __MODULE__, :coedit,
              [
                if(conflicted?(s),
                  do: frequency([{3, conflicted(s, blocks)}, {1, worded(s, blocks)}]),
                  else: worded(s, blocks)
                ),
                elements([:current, :stale, :ahead]),
                oneof([nil, :current, "x y"]),
                elements(["x y", "x z", "w y", "w z"]),
                elements(~w(user agent))
              ]}},
            {if(conflicted?(s), do: 10, else: 1),
             {:call, __MODULE__, :resolve_conflict,
              [conflicted(s, blocks), oneof([nil, "x y", "w z"])]}},
            {1, {:call, __MODULE__, :delete_block, [elements(blocks)]}},
            {2, {:call, __MODULE__, :add_comment, [elements(@comments), elements(blocks)]}}
          ]
        ) ++
        if(comments == [],
          do: [],
          else: [
            {2, {:call, __MODULE__, :reply, [elements(@comments), elements(comments)]}},
            {2, {:call, __MODULE__, :resolve_comment, [elements(comments)]}},
            {2, {:call, __MODULE__, :reopen_comment, [elements(comments)]}}
          ]
        ) ++
        if(s.saves == %{},
          do: [],
          else: [{3, {:call, __MODULE__, :restore_version, [elements(Map.keys(s.saves))]}}]
        ) ++
        [{2, {:call, __MODULE__, :create_deck, [elements(@decks)]}}] ++
        if(pages == [],
          do: [],
          else: [
            {2, {:call, __MODULE__, :create_deck_from_page, [elements(@decks), elements(pages)]}}
          ]
        ) ++
        if(decks == [],
          do: [],
          else: [
            {2, {:call, __MODULE__, :trash_deck, [elements(decks)]}},
            {2, {:call, __MODULE__, :restore_deck, [elements(decks)]}},
            {1, {:call, __MODULE__, :delete_deck, [elements(decks)]}},
            {3, {:call, __MODULE__, :publish_deck, [elements(decks)]}},
            {1, {:call, __MODULE__, :unpublish_deck, [elements(decks)]}},
            {3,
             {:call, __MODULE__, :insert_slide,
              [elements(@slides), elements(decks), after_slide(slides), author()]}}
          ]
        ) ++
        if(slides == [],
          do: [],
          else: [
            {3,
             {:call, __MODULE__, :move_slide, [elements(slides), after_slide(slides), author()]}},
            {2,
             {:call, __MODULE__, :update_slide,
              [elements(slides), oneof([nil, "x", ""]), oneof([nil, "y", ""]), author()]}},
            {1, {:call, __MODULE__, :delete_slide, [elements(slides), author()]}}
          ]
        ) ++
        [{2, {:call, __MODULE__, :add_image, [elements(@images)]}}] ++
        if(images == [],
          do: [],
          else:
            [
              {2, {:call, __MODULE__, :trash_image, [elements(images)]}},
              {2, {:call, __MODULE__, :restore_image, [elements(images)]}},
              {1, {:call, __MODULE__, :delete_image, [elements(images)]}}
            ] ++
              if(pages == [],
                do: [],
                else: [
                  {3,
                   {:call, __MODULE__, :place_image,
                    [elements(@blocks), elements(pages), elements(images)]}}
                ]
              ) ++
              if(slides == [],
                do: [],
                else: [
                  {3,
                   {:call, __MODULE__, :picture_slide,
                    [elements(slides), oneof([nil, elements(images)]), author()]}}
                ]
              )
        ) ++
        [
          {1, {:call, __MODULE__, :restart, []}},
          {1, {:call, __MODULE__, :start_after_stop, []}}
        ]
    )
  end

  # What a run of each page that updates itself writes: `{block, page}`, the block being
  # the page's generated part, or a name not used yet when it has none.
  defp runs(s) do
    fresh = Enum.find(Enum.map(1..(length(s.used) + 1), &"g#{&1}"), &(&1 not in s.used))
    for {page, %{update: true}} <- s.pages, do: {generated_of(s, page) || fresh, page}
  end

  defp generated_of(s, page),
    do: Enum.find(Map.get(s.order, page, []), &(s.blocks[&1].kind == "generated"))

  # Mostly a block with a conflict waiting, sometimes one without.
  defp conflicted(s, blocks) do
    case for {block, %{conflict: {_, _}}} <- s.blocks, do: block do
      [] -> elements(blocks)
      waiting -> frequency([{3, elements(waiting)}, {1, elements(blocks)}])
    end
  end

  defp conflicted?(s), do: Enum.any?(s.blocks, fn {_, block} -> block.conflict end)

  defp tables(s), do: for({block, %{kind: "table"}} <- s.blocks, do: block)

  # Mostly a table, sometimes any block.
  defp tabled(s, blocks) do
    case tables(s) do
      [] -> elements(blocks)
      tables -> frequency([{5, elements(tables)}, {1, elements(blocks)}])
    end
  end

  # Mostly a block that takes words, sometimes any.
  defp worded(s, blocks) do
    case for {block, %{kind: kind}} <- s.blocks, kind in @worded, do: block do
      [] -> elements(blocks)
      worded -> frequency([{4, elements(worded)}, {1, elements(blocks)}])
    end
  end

  defp parent([]), do: nil
  defp parent(pages), do: frequency([{1, nil}, {3, elements(pages)}])
  # Mostly a page in the trash itself, sometimes one that is not.
  defp in_trash(s, pages) do
    case for {page, %{trashed: true}} <- s.pages, do: page do
      [] -> elements(pages)
      trashed -> frequency([{3, elements(trashed)}, {1, elements(pages)}])
    end
  end

  defp kind,
    do:
      elements(
        ~w(paragraph checklist bullet numbered heading callout divider table code footnote details_end)
      )

  defp title, do: elements(~w(T1 T2))
  defp after_block([]), do: oneof([:last, nil])
  defp after_block(blocks), do: oneof([:last, nil, elements(blocks)])
  defp after_slide([]), do: oneof([:last, nil])
  defp after_slide(slides), do: oneof([:last, nil, elements(slides)])

  def precondition(s, {:call, _, :create_page, [name, parent]}),
    do: not Map.has_key?(s.pages, name) and (parent == nil or Map.has_key?(s.pages, parent))

  # `HalC2.Space.Schedule.remove/2` releases what an update wrote, and only on a live page.
  def precondition(s, {:call, _, :set_update, [page, on]}),
    do: is_map_key(s.pages, page) and (on or generated_of(s, page) == nil or live?(s, page))

  def precondition(s, {:call, _, :run_update, [{name, page}, _]}),
    do: is_map_key(s.pages, page) and s.pages[page].update and {name, page} in runs(s)

  def precondition(s, {:call, _, :move_page, [name, parent]}),
    do: Map.has_key?(s.pages, name) and (parent == nil or Map.has_key?(s.pages, parent))

  def precondition(s, {:call, _, :insert_block, [name, page, _, _, after_id]}),
    do:
      name not in s.used and Map.has_key?(s.pages, page) and
        (after_id in [:last, nil] or Map.has_key?(s.blocks, after_id))

  def precondition(s, {:call, _, :insert_chart, [name, page, _, after_id]}),
    do:
      name not in s.used and is_map_key(s.pages, page) and
        (not is_binary(after_id) or is_map_key(s.blocks, after_id))

  def precondition(s, {:call, _, :replace_chart, [name, page, _]}),
    do: is_map_key(s.blocks, name) and is_map_key(s.pages, page)

  def precondition(s, {:call, _, :move_block, [name, after_id]}),
    do:
      Map.has_key?(s.blocks, name) and
        (after_id in [:last, nil] or Map.has_key?(s.blocks, after_id))

  def precondition(s, {:call, _, :add_comment, [name, block]}),
    do: not Map.has_key?(s.comments, name) and Map.has_key?(s.blocks, block)

  def precondition(s, {:call, _, cmd, [name]})
      when cmd in [:trash_page, :restore_page, :delete_page, :publish_page, :unpublish_page],
      do: Map.has_key?(s.pages, name)

  def precondition(s, {:call, _, cmd, [name | _]})
      when cmd in [
             :set_checked,
             :edit_block,
             :edit_table,
             :delete_block,
             :coedit,
             :resolve_conflict
           ],
      do: Map.has_key?(s.blocks, name)

  def precondition(s, {:call, _, :reply, [name, to]}),
    do: not Map.has_key?(s.comments, name) and Map.has_key?(s.comments, to)

  def precondition(s, {:call, _, cmd, [name]}) when cmd in [:resolve_comment, :reopen_comment],
    do: Map.has_key?(s.comments, name)

  def precondition(s, {:call, _, cmd, [_, page]}) when cmd == :save_version,
    do: Map.has_key?(s.pages, page)

  def precondition(s, {:call, _, :read_history, [page]}), do: Map.has_key?(s.pages, page)
  def precondition(s, {:call, _, :read_links, [page, _]}), do: Map.has_key?(s.pages, page)
  def precondition(s, {:call, _, :restore_version, [save]}), do: Map.has_key?(s.saves, save)

  def precondition(s, {:call, _, :create_deck, [name]}), do: not Map.has_key?(s.decks, name)

  def precondition(s, {:call, _, :create_deck_from_page, [name, page]}),
    do: not Map.has_key?(s.decks, name) and Map.has_key?(s.pages, page)

  def precondition(s, {:call, _, cmd, [name]})
      when cmd in [:trash_deck, :restore_deck, :delete_deck, :publish_deck, :unpublish_deck],
      do: Map.has_key?(s.decks, name)

  def precondition(s, {:call, _, :insert_slide, [name, deck, after_id, _by]}),
    do:
      not Map.has_key?(s.slides, name) and Map.has_key?(s.decks, deck) and
        (after_id in [:last, nil] or Map.has_key?(s.slides, after_id))

  def precondition(s, {:call, _, :move_slide, [name, after_id, _by]}),
    do:
      Map.has_key?(s.slides, name) and
        (after_id in [:last, nil] or Map.has_key?(s.slides, after_id))

  def precondition(s, {:call, _, cmd, [name | _]}) when cmd in [:update_slide, :delete_slide],
    do: Map.has_key?(s.slides, name)

  def precondition(s, {:call, _, :picture_slide, [name, image, _by]}),
    do: Map.has_key?(s.slides, name) and (image == nil or Map.has_key?(s.images, image))

  # A deleted image's name is not used again: a block or slide may still show it as gone.
  def precondition(s, {:call, _, :add_image, [name]}), do: name not in s.used

  def precondition(s, {:call, _, cmd, [name]})
      when cmd in [:trash_image, :restore_image, :delete_image],
      do: Map.has_key?(s.images, name)

  def precondition(s, {:call, _, :place_image, [name, page, image]}),
    do:
      name not in s.used and Map.has_key?(s.pages, page) and
        Map.has_key?(s.images, image)

  def precondition(_s, {:call, _, :restart, []}), do: true
  def precondition(_s, {:call, _, :start_after_stop, []}), do: true

  def next_state(s, _result, {:call, _, cmd, args}), do: elem(with_sites(s, cmd, args), 1)

  def postcondition(s, {:call, _, cmd, args}, {reply, events, snapshot, ordered}) do
    {expected, next, writes} = with_sites(s, cmd, args)

    reply == expected and events in writes and snapshot == fit(snapshot(next), snapshot) and
      ordered
  end

  # The model with each block's revision, and each slide's last author, as the Space has
  # it, where that is one the model allows.
  defp fit(model, real) do
    blocks =
      Map.new(model.blocks, fn {name, %{rev: {least, most}} = block} ->
        case real.blocks[name] do
          %{rev: rev} when is_integer(rev) and rev >= least and rev <= most ->
            {name, %{block | rev: rev}}

          _ ->
            {name, block}
        end
      end)

    slides =
      Map.new(model.slides, fn {name, %{by: allowed} = slide} ->
        by = real.slides[name][:by]
        {name, %{slide | by: if(by in allowed, do: by, else: allowed)}}
      end)

    %{model | blocks: blocks, slides: slides}
  end

  # A command as `step/3` says, then its sites following what it did to their pages,
  # each change one more event.
  defp with_sites(s, cmd, args) do
    {reply, next, writes} = step(s, cmd, args)

    {next, followed} =
      Enum.reduce(next.sites, {next, 0}, fn {name, site}, {s, n} ->
        cond do
          not up?(s, name) ->
            {%{s | sites: Map.delete(s.sites, name)}, n + 1}

          view(s, name) != site.shown != site.behind ->
            {put_in(s.sites[name].behind, not site.behind), n + 1}

          true ->
            {s, n}
        end
      end)

    {reply, next, Enum.map(List.wrap(writes), &(&1 + followed))}
  end

  # Whether a page or deck is there and not in the trash.
  defp up?(s, name) when name in @decks,
    do: is_map_key(s.decks, name) and not s.decks[name].trashed

  defp up?(s, name), do: is_map_key(s.pages, name) and live?(s, name)

  # An image as a site shows it: only a live one.
  defp showing(s, image), do: if(image && s.images[image] == %{trashed: false}, do: image)

  # What a site of a deck shows of its slides, or one of a page of its blocks, a list item at
  # the depth it is written at.
  defp view(s, deck) when deck in @decks do
    for name <- s.deck_order[deck], slide = s.slides[name] do
      {slide.title, slide.body, showing(s, slide.image)}
    end
  end

  defp view(s, page) do
    blocks = Enum.map(Map.get(s.order, page, []), &s.blocks[&1])

    for {block, item} <- Enum.zip(blocks, items(blocks)) do
      kind = if block.kind == "generated", do: "paragraph", else: block.kind
      depth = if item && item.depth > 0, do: item.depth

      {kind, block.text, if(block.kind == "checklist", do: block.checked == true), depth,
       block[:alert], block[:label], showing(s, block[:image])}
    end
  end

  @lists ~w(bullet numbered checklist)

  # Each list item as it is written, under the items open above it (nil for any other
  # block): no deeper than one under the item above it, numbered on from the item before
  # it in its list, its text at its parent's.
  defp items(blocks) do
    blocks
    |> Enum.map_reduce([], fn
      %{kind: kind} = block, open when kind in @lists ->
        depth = min(block[:depth] || 0, length(open))
        {closed, parents} = Enum.split_while(open, &(&1.depth >= depth))
        sibling = List.last(closed)
        list = if kind == "numbered", do: :numbered, else: :bullet
        goes_on = sibling != nil and sibling.list == list
        number = if list == :numbered, do: if(goes_on, do: sibling.number + 1, else: 1)
        marker = if number, do: "#{number}.", else: "-"
        indent = if parents == [], do: 0, else: hd(parents).column
        mark = if kind == "checklist", do: if(block.checked, do: "[x] ", else: "[ ] "), else: ""
        line = String.duplicate(" ", indent) <> marker <> " " <> mark <> block.text

        item = %{
          depth: depth,
          list: list,
          number: number,
          column: indent + String.length(marker) + 1,
          line: line
        }

        {item, [item | parents]}

      _block, _open ->
        {nil, []}
    end)
    |> elem(0)
  end

  # What a command replies, the model after it, and how many events it writes (a list
  # when either is right).
  defp step(s, :create_page, [name, parent]) do
    if parent == nil or live?(s, parent) do
      page = %{parent: parent, trashed: false, update: false}
      {:ok, %{s | pages: Map.put(s.pages, name, page), order: Map.put(s.order, name, [])}, 1}
    else
      {:trashed, s, 0}
    end
  end

  defp step(s, :move_page, [name, parent]) do
    cond do
      not live?(s, name) -> {:trashed, s, 0}
      parent != nil and not live?(s, parent) -> {:trashed, s, 0}
      parent == name or parent in descendants(s, name) -> {:cycle, s, 0}
      s.pages[name].parent == parent -> {:ok, s, 0}
      true -> {:ok, put_in(s.pages[name].parent, parent), 1}
    end
  end

  defp step(s, :trash_page, [name]) do
    if live?(s, name),
      do: {:ok, put_in(s.pages[name].trashed, true), 1},
      else: {:trashed, s, 0}
  end

  defp step(s, :restore_page, [name]) do
    case s.pages[name] do
      %{trashed: true, parent: parent} ->
        parent = if parent != nil and live?(s, parent), do: parent

        {:ok,
         %{s | pages: %{s.pages | name => %{s.pages[name] | parent: parent, trashed: false}}}, 1}

      _ ->
        {:invalid, s, 0}
    end
  end

  defp step(s, :delete_page, [name]) do
    if s.pages[name].trashed do
      pages = [name | descendants(s, name)]
      blocks = for {block, %{page: page}} <- s.blocks, page in pages, do: block
      comments = for {comment, %{page: page}} <- s.comments, page in pages, do: comment
      saves = for {save, %{page: page}} <- s.saves, page in pages, do: save

      next = %{
        s
        | pages: Map.drop(s.pages, pages),
          order: Map.drop(s.order, pages),
          blocks: Map.drop(s.blocks, blocks),
          comments: Map.drop(s.comments, comments),
          saves: Map.drop(s.saves, saves)
      }

      {:ok, next, length(pages) + length(blocks) + length(comments)}
    else
      {:invalid, s, 0}
    end
  end

  defp step(s, :insert_block, [name, page, kind, checked, after_id]) do
    cond do
      not live?(s, page) ->
        {:trashed, s, 0}

      is_binary(after_id) and s.blocks[after_id].page != page ->
        {:not_found, s, 0}

      true ->
        block = %{
          page: page,
          kind: kind,
          checked: kind == "checklist" and checked,
          text:
            case kind do
              "table" -> table_text(name)
              kind when kind in ~w(divider details_end) -> ""
              _ -> name
            end,
          chart: nil
        }

        block = made(block)
        block = if kind == "footnote", do: Map.put(block, :label, "1"), else: block

        order = place(s.order[page], after_id, name)

        {:ok,
         %{
           s
           | blocks: Map.put(s.blocks, name, block),
             order: %{s.order | page => order},
             used: [name | s.used]
         }, 1}
    end
  end

  defp step(s, :insert_chart, [name, page, title, after_id]) do
    cond do
      not live?(s, page) ->
        {:trashed, s, 0}

      is_binary(after_id) and s.blocks[after_id].page != page ->
        {:not_found, s, 0}

      true ->
        block =
          made(%{page: page, kind: "chart", checked: false, text: summary(title), chart: title})

        order = place(s.order[page], after_id, name)

        {:ok,
         %{
           s
           | blocks: Map.put(s.blocks, name, block),
             order: %{s.order | page => order},
             used: [name | s.used]
         }, 1}
    end
  end

  defp step(s, :replace_chart, [name, page, title]) do
    block = s.blocks[name]

    cond do
      block.kind != "chart" or block.page != page ->
        {:not_found, s, 0}

      not live?(s, page) ->
        {:trashed, s, 0}

      block.chart == title ->
        {:ok, s, 0}

      true ->
        {:ok, put_in(s.blocks[name], bumped(%{block | chart: title, text: summary(title)})), 1}
    end
  end

  defp step(s, :move_block, [name, after_id]) do
    page = s.blocks[name].page

    cond do
      not live?(s, page) ->
        {:trashed, s, 0}

      after_id == name ->
        {:invalid, s, 0}

      is_binary(after_id) and s.blocks[after_id].page != page ->
        {:not_found, s, 0}

      true ->
        order = place(List.delete(s.order[page], name), after_id, name)
        # A block moved to where it is gets a new key between the same neighbours.
        {writes, rev} = if order == s.order[page], do: {[0, 1], &maybe/1}, else: {1, &bump/1}
        next = update_in(put_in(s.order[page], order).blocks[name].rev, rev)
        {:ok, next, writes}
    end
  end

  defp step(s, :set_checked, [name, checked]) do
    block = s.blocks[name]

    cond do
      not live?(s, block.page) -> {:trashed, s, 0}
      block.kind != "checklist" -> {:invalid, s, 0}
      block.checked == checked -> {:ok, s, 0}
      true -> {:ok, put_in(s.blocks[name], bumped(%{block | checked: checked})), 1}
    end
  end

  defp step(s, :edit_block, [name, text, checked, level, depth, alert, label]) do
    block = s.blocks[name]

    next =
      %{
        block
        | text: text || block.text,
          checked: if(checked == nil, do: block.checked, else: checked)
      }
      |> then(&if(level, do: Map.put(&1, :level, level), else: &1))
      |> then(&if(depth in [nil, 0], do: &1, else: Map.put(&1, :depth, depth)))
      |> then(&if(depth == 0, do: Map.delete(&1, :depth), else: &1))
      |> then(&if(alert == :keep, do: &1, else: Map.put(&1, :alert, alert)))
      |> then(&if(&1[:alert] == nil, do: Map.delete(&1, :alert), else: &1))
      |> then(&if(label, do: Map.put(&1, :label, label), else: &1))
      |> then(&if(text, do: %{&1 | conflict: nil, origin: "user"}, else: &1))

    cond do
      not live?(s, block.page) -> {:trashed, s, 0}
      text != nil and block.kind in ~w(chart generated) -> {:invalid, s, 0}
      # Neither "x" nor "y" is a table's Markdown.
      text != nil and block.kind == "table" -> {:invalid, s, 0}
      text != nil and block.kind in ~w(divider details_end) -> {:invalid, s, 0}
      label != nil and block.kind != "footnote" -> {:invalid, s, 0}
      depth != nil and block.kind not in @lists -> {:invalid, s, 0}
      alert != :keep and block.kind != "callout" -> {:invalid, s, 0}
      checked != nil and block.kind != "checklist" -> {:invalid, s, 0}
      level != nil and block.kind != "heading" -> {:invalid, s, 0}
      next == block -> {:ok, s, 0}
      true -> {:ok, put_in(s.blocks[name], bumped(next)), 1}
    end
  end

  # A text edit made from `base` (the block's revision, the one before it, or one it has
  # not reached) and `base_text` (none, the words there, or "x y") by `writer`. Only a
  # person's edit that lands settles a waiting conflict; an agent's leaves it.
  defp step(s, :coedit, [name, base, base_text, text, writer]) do
    block = s.blocks[name]
    base_text = if base_text == :current, do: block.text, else: base_text

    cond do
      not live?(s, block.page) ->
        {:trashed, s, 0}

      # None of the words is a table's Markdown, and the rest take no words.
      block.kind in ~w(chart generated table divider details_end) ->
        {:invalid, s, 0}

      true ->
        case words(block, base, base_text, text) do
          {:ok, words} ->
            conflict = if writer == "user", do: nil, else: block.conflict
            next = %{block | text: words, conflict: conflict, origin: writer}

            if next == block,
              do: {:ok, s, 0},
              else: {:ok, put_in(s.blocks[name], bumped(next)), 1}

          :conflict when block.conflict != nil ->
            {:conflict, s, 0}

          :conflict ->
            {:conflict, put_in(s.blocks[name].conflict, {writer, text}), 1}
        end
    end
  end

  defp step(s, :resolve_conflict, [name, text]) do
    block = s.blocks[name]

    cond do
      not live?(s, block.page) ->
        {:trashed, s, 0}

      block.conflict == nil ->
        {:invalid, s, 0}

      true ->
        next = %{block | text: text || block.text, conflict: nil, origin: "user"}
        {:ok, put_in(s.blocks[name], bumped(next)), 1}
    end
  end

  defp step(s, :edit_table, [name, cell, base]) do
    block = s.blocks[name]

    cond do
      not live?(s, block.page) -> {:trashed, s, 0}
      block.kind != "table" -> {:invalid, s, 0}
      base in [:stale, :ahead] -> {:conflict, s, 0}
      block.text == table_text(cell) -> {:ok, s, 0}
      true -> {:ok, put_in(s.blocks[name], bumped(%{block | text: table_text(cell)})), 1}
    end
  end

  defp step(s, :delete_block, [name]) do
    page = s.blocks[name].page

    if live?(s, page) do
      comments = for {comment, %{block: ^name}} <- s.comments, do: comment

      next = %{
        s
        | blocks: Map.delete(s.blocks, name),
          order: %{s.order | page => List.delete(s.order[page], name)},
          comments: Map.drop(s.comments, comments)
      }

      # Only a run or the agent's text edit leaves a block last written by someone else.
      writes = if name in s.ran or s.blocks[name].origin == "agent", do: [1, 2], else: [1]
      {:ok, next, Enum.map(writes, &(&1 + length(comments)))}
    else
      {:trashed, s, 0}
    end
  end

  defp step(s, :add_comment, [name, block]) do
    page = s.blocks[block].page

    if live?(s, page),
      do: {:ok, put_in(s.comments[name], comment(page, block, false, nil)), 1},
      else: {:trashed, s, 0}
  end

  defp step(s, cmd, [name]) when cmd in [:resolve_comment, :reopen_comment] do
    resolved = cmd == :resolve_comment

    changed =
      for {key, comment} <- s.comments,
          key == name or comment.first == name,
          comment.resolved != resolved,
          into: %{},
          do: {key, %{comment | resolved: resolved}}

    if live?(s, s.comments[name].page),
      do: {:ok, %{s | comments: Map.merge(s.comments, changed)}, map_size(changed)},
      else: {:trashed, s, 0}
  end

  # An answer to an answer is one to the comment that began the thread.
  defp step(s, :reply, [name, to]) do
    first = s.comments[to].first || to
    %{page: page, block: block, resolved: resolved} = s.comments[first]

    if live?(s, page),
      do: {:ok, put_in(s.comments[name], comment(page, block, resolved, first)), 1},
      else: {:trashed, s, 0}
  end

  defp step(s, :save_version, [save, page]) do
    blocks = Map.new(s.order[page], &{&1, s.blocks[&1]})
    {:ok, put_in(s.saves[save], %{page: page, order: s.order[page], blocks: blocks}), 0}
  end

  defp step(s, :read_history, [_page]), do: {:ok, s, 0}

  defp step(s, :read_links, [page, query]) do
    links = links(s)

    read = %{
      outgoing: for({^page, link} <- links, do: link),
      backlinks:
        for(
          {source, %{target: ^page, dead: false} = link} <- links,
          source != page,
          do: {source, link.block, link.label}
        ),
      dead: for({source, %{dead: true} = link} <- links, do: {source, link}),
      hits: hits(s, query)
    }

    {{:read, read}, s, 0}
  end

  # The events it takes are two or three on the page and one a block that changes, and
  # any block can differ by its order key alone, which the model does not hold. The
  # page's generated part stays as it is, and is then moved last (`restore_version/1`),
  # which may be one more.
  defp step(s, :restore_version, [save]) do
    %{page: page, order: order, blocks: blocks} = s.saves[save]
    kept = generated_of(s, page)

    {order, blocks} =
      if s.pages[page].update do
        order = Enum.reject(order, &(blocks[&1].kind == "generated"))
        {order, Map.take(blocks, order)}
      else
        {order, Map.new(blocks, &released/1)}
      end

    if live?(s, page) do
      now = s.order[page] -- List.wrap(kept)
      gone = now -- order

      # A block with a conflict is written whatever it says, which settles the conflict.
      changed =
        for name <- order,
            s.blocks[name] == nil or content(s.blocks[name]) != content(blocks[name]) or
              s.blocks[name].conflict != nil,
            do: name

      moved = if now -- gone == order -- (order -- now), do: 0, else: 1
      least = length(gone) + length(changed)
      most = length(Enum.uniq(now ++ order))

      # A block brought back is the version's, a revision on; a block there keeps its
      # origin, and is a revision on when written (maybe, for its order key alone).
      restored =
        Map.new(order, fn name ->
          saved = blocks[name]

          case s.blocks[name] do
            nil ->
              {name, bumped(%{saved | conflict: nil})}

            now ->
              block = %{saved | rev: now.rev, conflict: nil, origin: now.origin}

              {name, if(name in changed, do: bumped(block), else: update_in(block.rev, &maybe/1))}
          end
        end)

      # Moved last, the generated part is a revision on when that gives it another key.
      last =
        for name <- List.wrap(kept),
            into: %{},
            do: {name, %{s.blocks[name] | rev: maybe(s.blocks[name].rev)}}

      next = %{
        s
        | blocks: s.blocks |> Map.drop(gone) |> Map.merge(restored) |> Map.merge(last),
          order: %{s.order | page => order ++ List.wrap(kept)}
      }

      writes =
        if least + moved == 0,
          do: [0 | Enum.to_list(3..(3 + most))],
          else: Enum.to_list((2 + least + moved)..(3 + most))

      writes = if kept, do: Enum.uniq(Enum.flat_map(writes, &[&1, &1 + 1])), else: writes
      {:ok, next, writes}
    else
      {:trashed, s, 0}
    end
  end

  # Removing it releases the generated part in the same step: one more event.
  defp step(s, :set_update, [page, on]) do
    cond do
      s.pages[page].update == on ->
        {:ok, s, 0}

      on or generated_of(s, page) == nil ->
        {:ok, put_in(s.pages[page].update, on), 1}

      true ->
        {name, block} = released({generated_of(s, page), s.blocks[generated_of(s, page)]})
        block = bumped(block)
        {:ok, %{put_in(s.pages[page].update, false) | blocks: %{s.blocks | name => block}}, 2}
    end
  end

  # The page's `writtenAt`, and its generated part: a new one, or the one it has, which
  # a run with the same words leaves as it is. `writtenAt` stays within a millisecond.
  defp step(s, :run_update, [{name, page}, text]) do
    cond do
      not live?(s, page) ->
        {:trashed, s, 0}

      # The same words by the same writer write nothing; the model does not hold whether
      # someone moved it since.
      Map.has_key?(s.blocks, name) ->
        block = s.blocks[name]
        rev = if block.text == text, do: maybe(block.rev), else: bump(block.rev)
        next = put_in(s.blocks[name], %{block | text: text, rev: rev})
        {:ok, %{next | ran: [name | s.ran]}, [0, 1, 2]}

      true ->
        block = made(%{page: page, kind: "generated", checked: false, text: text, chart: nil})

        {:ok,
         %{
           s
           | blocks: Map.put(s.blocks, name, block),
             order: %{s.order | page => s.order[page] ++ [name]},
             used: [name | s.used],
             ran: [name | s.ran]
         }, [1, 2]}
    end
  end

  defp step(s, :create_deck, [name]), do: made(s, name, name, [{"", ""}])

  defp step(s, :create_deck_from_page, [name, page]) do
    if live?(s, page),
      do: made(s, name, "Page #{page}", sections(s, page)),
      else: {:trashed, s, 0}
  end

  defp step(s, :trash_deck, [name]) do
    if s.decks[name].trashed,
      do: {:trashed, s, 0},
      else: {:ok, put_in(s.decks[name].trashed, true), 1}
  end

  defp step(s, :restore_deck, [name]) do
    if s.decks[name].trashed,
      do: {:ok, put_in(s.decks[name].trashed, false), 1},
      else: {:invalid, s, 0}
  end

  defp step(s, :delete_deck, [name]) do
    if s.decks[name].trashed do
      slides = s.deck_order[name]

      next = %{
        s
        | decks: Map.delete(s.decks, name),
          deck_order: Map.delete(s.deck_order, name),
          slides: Map.drop(s.slides, slides)
      }

      {:ok, next, 1 + length(slides)}
    else
      {:invalid, s, 0}
    end
  end

  defp step(s, :insert_slide, [name, deck, after_id, by]) do
    cond do
      s.decks[deck].trashed ->
        {:trashed, s, 0}

      is_binary(after_id) and s.slides[after_id].deck != deck ->
        {:not_found, s, 0}

      true ->
        order = place(s.deck_order[deck], after_id, name)
        slide = %{deck: deck, title: name, body: "", image: nil, made_by: by, by: [by]}

        {:ok,
         %{
           s
           | slides: Map.put(s.slides, name, slide),
             deck_order: %{s.deck_order | deck => order}
         }, 1}
    end
  end

  defp step(s, :move_slide, [name, after_id, by]) do
    deck = s.slides[name].deck

    cond do
      s.decks[deck].trashed ->
        {:trashed, s, 0}

      after_id == name ->
        {:invalid, s, 0}

      is_binary(after_id) and s.slides[after_id].deck != deck ->
        {:not_found, s, 0}

      true ->
        order = place(List.delete(s.deck_order[deck], name), after_id, name)
        moved = put_in(s.deck_order[deck], order)

        # A slide moved to where it is gets a new key between the same neighbours.
        if order == s.deck_order[deck],
          do: {:ok, update_in(moved.slides[name].by, &Enum.uniq([by | &1])), [0, 1]},
          else: {:ok, put_in(moved.slides[name].by, [by]), 1}
    end
  end

  defp step(s, :update_slide, [name, title, body, by]) do
    slide = s.slides[name]
    next = %{slide | title: title || slide.title, body: body || slide.body}

    cond do
      s.decks[slide.deck].trashed -> {:trashed, s, 0}
      next == slide -> {:ok, s, 0}
      true -> {:ok, put_in(s.slides[name], %{next | by: [by]}), 1}
    end
  end

  defp step(s, :delete_slide, [name, by]) do
    deck = s.slides[name].deck

    if s.decks[deck].trashed do
      {:trashed, s, 0}
    else
      next = %{
        s
        | slides: Map.delete(s.slides, name),
          decks: Map.update!(s.decks, deck, &%{&1 | by: by}),
          deck_order: %{s.deck_order | deck => List.delete(s.deck_order[deck], name)}
      }

      # The deck names who took it, unless it does already.
      {:ok, next, if(s.decks[deck].by == by, do: 1, else: 2)}
    end
  end

  defp step(s, :picture_slide, [name, image, by]) do
    slide = s.slides[name]

    cond do
      s.decks[slide.deck].trashed -> {:trashed, s, 0}
      image && s.images[image].trashed -> {:trashed, s, 0}
      image == slide.image -> {:ok, s, 0}
      true -> {:ok, put_in(s.slides[name], %{slide | image: image, by: [by]}), 1}
    end
  end

  defp step(s, publish, [name]) when publish in [:publish_page, :publish_deck] do
    cond do
      not up?(s, name) ->
        {:trashed, s, 0}

      # With nothing changed, publishing again has nothing to write.
      Map.has_key?(s.sites, name) and view(s, name) == s.sites[name].shown ->
        {:ok, s, 0}

      true ->
        {:ok, put_in(s.sites[name], %{shown: view(s, name), behind: false}), 1}
    end
  end

  defp step(s, unpublish, [name]) when unpublish in [:unpublish_page, :unpublish_deck] do
    if Map.has_key?(s.sites, name),
      do: {:ok, %{s | sites: Map.delete(s.sites, name)}, 1},
      else: {:ok, s, 0}
  end

  defp step(s, :add_image, [name]),
    do: {:ok, put_in(%{s | used: [name | s.used]}.images[name], %{trashed: false}), 1}

  defp step(s, :trash_image, [name]) do
    if s.images[name].trashed,
      do: {:trashed, s, 0},
      else: {:ok, put_in(s.images[name].trashed, true), 1}
  end

  defp step(s, :restore_image, [name]) do
    if s.images[name].trashed,
      do: {:ok, put_in(s.images[name].trashed, false), 1},
      else: {:invalid, s, 0}
  end

  defp step(s, :delete_image, [name]) do
    if s.images[name].trashed,
      do: {:ok, %{s | images: Map.delete(s.images, name)}, 1},
      else: {:invalid, s, 0}
  end

  defp step(s, :place_image, [name, page, image]) do
    cond do
      not live?(s, page) ->
        {:trashed, s, 0}

      s.images[image].trashed ->
        {:trashed, s, 0}

      true ->
        block =
          %{page: page, kind: "image", checked: false, text: name, chart: nil, image: image}
          |> made()

        order = s.order[page] ++ [name]

        {:ok,
         %{
           s
           | blocks: Map.put(s.blocks, name, block),
             order: %{s.order | page => order},
             used: [name | s.used]
         }, 1}
    end
  end

  defp step(s, :restart, []), do: {:ok, s, 0}
  defp step(s, :start_after_stop, []), do: {:ok, s, 0}

  defp summary(title), do: Chart.summary(chart(title))

  # A new block: its first revision, no conflict, and no text edit yet.
  defp made(block), do: Map.merge(block, %{rev: {1, 1}, conflict: nil, origin: nil})

  defp bumped(block), do: update_in(block.rev, &bump/1)
  defp bump({least, most}), do: {least + 1, most + 1}
  defp maybe({least, most}), do: {least, most + 1}

  # What a block says, apart from its revision, conflict and who edited its text last.
  defp content(block), do: Map.drop(block, [:rev, :conflict, :origin])

  # The words a text edit from `base` leaves on the block, or `:conflict`.
  defp words(block, base, base_text, text) do
    cond do
      text == block.text -> {:ok, text}
      base == :current and base_text in [nil, block.text] -> {:ok, text}
      base == :ahead -> :conflict
      is_binary(base_text) -> Merge.merge(base_text, block.text, text)
      true -> :conflict
    end
  end

  # A run's words, one paragraph here, as the block they read as with no update.
  defp released({name, %{kind: "generated"} = block}),
    do: {name, %{block | kind: "paragraph", checked: false}}

  defp released(entry), do: entry

  defp comment(page, block, resolved, first),
    do: %{page: page, block: block, resolved: resolved, first: first}

  # A deck `name` with a slide for each `{title, body}`, named "<deck>.<n>".
  defp made(s, name, title, specs) do
    named = Enum.with_index(specs, fn spec, n -> {"#{name}.#{n}", spec} end)

    slides =
      Map.new(named, fn {slide, {title, body}} ->
        {slide, %{deck: name, title: title, body: body, image: nil, made_by: @user, by: [@user]}}
      end)

    next = %{
      s
      | decks: Map.put(s.decks, name, %{title: title, trashed: false, by: @user}),
        deck_order: Map.put(s.deck_order, name, Enum.map(named, &elem(&1, 0))),
        slides: Map.merge(s.slides, slides)
    }

    {:ok, next, 1 + length(specs)}
  end

  # The sections of a page: a slide per heading, what is before the first under its title.
  defp sections(s, page) do
    blocks = Enum.map(s.order[page], &s.blocks[&1])
    {lead, rest} = Enum.split_while(blocks, &(&1.kind != "heading"))
    title = "Page #{page}"
    start = if lead != [] or rest == [], do: [{title, lines(lead)}], else: []

    start ++
      (rest
       |> Enum.reduce([], fn
         %{kind: "heading", text: text}, acc -> [{text, []} | acc]
         block, [{text, under} | acc] -> [{text, under ++ [block]} | acc]
       end)
       |> Enum.reverse()
       |> Enum.map(fn {text, under} -> {text, lines(under)} end))
  end

  defp lines(blocks) do
    blocks
    |> Enum.zip(items(blocks))
    |> Enum.map_join("\n", fn
      {block, nil} -> line(block)
      {_block, item} -> item.line
    end)
  end

  defp line(%{kind: "callout", alert: alert, text: text}),
    do: "> [!#{String.upcase(alert)}]\n> " <> text

  defp line(%{kind: "callout", text: text}), do: "> " <> text
  defp line(%{kind: "divider"}), do: "---"
  defp line(%{kind: "image", text: text}), do: "[image: " <> text <> "]"
  defp line(%{kind: "code", text: text}), do: "```\n" <> text <> "\n```"
  defp line(%{kind: "footnote", label: label, text: text}), do: "[^#{label}]: " <> text
  defp line(%{kind: "details_end"}), do: "</details>"
  defp line(%{text: text}), do: text

  # Every link on a live page, `{page, link}`, by the page's title then in block order.
  defp links(s) do
    titles = Map.new(s.pages, fn {name, _} -> {"page " <> name, name} end)

    for page <- s.pages |> Map.keys() |> Enum.filter(&live?(s, &1)) |> Enum.sort(),
        block <- s.order[page],
        s.blocks[block].kind in @linking,
        {title, label} <- Map.get(@wikilinks, s.blocks[block].text, []) do
      target = titles[title]
      dead = target == nil or not live?(s, target)
      reason = if dead, do: if(target, do: "trashed", else: "missing")
      {page, %{block: block, label: label, target: target, dead: dead, reason: reason}}
    end
  end

  # The live pages a search finds, `{page, matchedIn, block}`, title matches first.
  defp hits(s, query) do
    terms = query |> String.downcase() |> String.split()

    for page <- s.pages |> Map.keys() |> Enum.filter(&live?(s, &1)),
        title = "page " <> page,
        texts = for(b <- s.order[page], s.blocks[b].text not in [nil, ""], do: b),
        found = fn term ->
          String.contains?(title, term) or
            Enum.any?(texts, &String.contains?(text(s, &1), term))
        end,
        terms != [] and Enum.all?(terms, found) do
      block = Enum.find(texts, fn b -> Enum.any?(terms, &String.contains?(text(s, b), &1)) end)

      matched =
        case {Enum.any?(terms, &String.contains?(title, &1)), block != nil} do
          {true, true} -> "both"
          {true, false} -> "title"
          {false, true} -> "body"
        end

      {page, matched, block}
    end
    |> Enum.sort_by(fn {page, matched, _} -> {matched == "body", page} end)
  end

  defp text(s, block), do: String.downcase(s.blocks[block].text)

  defp live?(s, name) do
    page = s.pages[name]
    not page.trashed and (page.parent == nil or live?(s, page.parent))
  end

  defp descendants(s, name) do
    children = for {child, %{parent: ^name}} <- s.pages, do: child
    children ++ Enum.flat_map(children, &descendants(s, &1))
  end

  defp place(order, :last, name), do: order ++ [name]
  defp place(order, nil, name), do: [name | order]

  defp place(order, after_id, name) do
    {before, [^after_id | rest]} = Enum.split_while(order, &(&1 != after_id))
    before ++ [after_id, name | rest]
  end

  defp snapshot(s) do
    Map.take(s, [
      :pages,
      :order,
      :blocks,
      :comments,
      :decks,
      :deck_order,
      :slides,
      :sites,
      :images
    ])
  end

  # --- the system under test ------------------------------------------------------

  def create_page(name, parent),
    do: act(name, &Space.create_page(&1, "Page #{name}", id(parent)))

  def move_page(name, parent), do: act(&Space.move_page(&1, id(name), id(parent)))

  # The page's view of an update as the scheduler shows it; the scheduler itself is not
  # running, so ending one is what `HalC2.Space.Schedule.remove/2` writes to the page.
  def set_update(name, true) do
    view = %{
      "instruction" => "Summarise",
      "cadence" => %{"type" => "interval", "everyMs" => 3_600_000},
      "enabled" => true
    }

    act(fn space ->
      :ok = Schedule.show(%{"spaceId" => space, "pageId" => id(name)}, view)
      {:ok, nil}
    end)
  end

  def set_update(name, false) do
    page_id = id(name)

    act(fn space ->
      Space.transact(space, fn state ->
        page = Space.Pages.get(state, page_id)

        if page["schedule"] == nil do
          {[], {:ok, nil}}
        else
          specs =
            case generated(state, page_id) do
              nil -> []
              block -> Space.written(state, block["text"])
            end

          released = Blocks.release_generated(state, page_id, specs, %{"type" => "schedule"})

          {[{"page", page_id, %{"s" => %{"schedule" => nil, "writtenAt" => nil}}} | released],
           {:ok, nil}}
        end
      end)
    end)
  end

  def run_update({name, page}, text), do: act(name, &Schedule.write(&1, id(page), text))
  def trash_page(name), do: act(&Space.trash_page(&1, id(name)))
  def restore_page(name), do: act(&Space.restore_page(&1, id(name)))
  def delete_page(name), do: act(&Space.delete_page(&1, id(name)))

  def publish_page(name),
    do: act(&Space.publish_page(&1, id(name), %{"baseUrl" => "http://mc.test:1"}))

  def unpublish_page(name), do: act(&Space.unpublish_page(&1, id(name)))

  def publish_deck(name),
    do: act(&Space.publish_deck(&1, id(name), %{"baseUrl" => "http://mc.test:1"}))

  def unpublish_deck(name), do: act(&Space.unpublish_deck(&1, id(name)))

  def insert_block(name, page, kind, checked, after_id) do
    spec = %{"kind" => kind, "text" => name, "checked" => checked}
    spec = if kind in ~w(divider details_end), do: Map.delete(spec, "text"), else: spec
    spec = if kind == "footnote", do: Map.put(spec, "label", "1"), else: spec
    spec = if kind == "table", do: Map.put(spec, "table", %{"rows" => [[name]]}), else: spec
    act(name, &Space.insert_block(&1, id(page), spec, id(after_id)))
  end

  # The Markdown of a table of one cell, as made in a page: 3 wide, so a name or "x" fits.
  defp table_text(cell), do: "| #{String.pad_trailing(cell, 3)} |\n| --- |"

  def insert_chart(name, page, title, after_id),
    do: act(name, &Space.put_chart(&1, id(page), chart(title), nil, id(after_id)))

  def replace_chart(name, page, title),
    do: act(&Space.put_chart(&1, id(page), chart(title), id(name)))

  defp chart(title) do
    %{
      "type" => "bar",
      "title" => title,
      "request" => "turns",
      "source" => "Numbers from this page",
      "labels" => ["a"],
      "series" => [%{"name" => "s", "values" => [1]}]
    }
  end

  def move_block(name, after_id), do: act(&Space.move_block(&1, id(name), id(after_id)))
  def set_checked(name, checked), do: act(&Space.set_checked(&1, id(name), checked))

  def edit_block(name, text, checked, level, depth, alert, label) do
    changes = %{
      "text" => text,
      "checked" => checked,
      "level" => level,
      "depth" => depth,
      "label" => label
    }

    changes = if alert == :keep, do: changes, else: Map.put(changes, "alert", alert)
    act(&Space.edit_block(&1, id(name), changes))
  end

  # The base revision is read from the block as it is, the model holding only its range.
  def coedit(name, base, base_text, text, writer) do
    block = Streams.get(stream(), "block", id(name))
    base_text = if base_text == :current, do: block["text"], else: base_text

    changes = %{"text" => text, "baseRevision" => base(block, base)}
    changes = if base_text, do: Map.put(changes, "baseText", base_text), else: changes
    writer = if writer == "agent", do: Space.agent("thread-1"), else: Space.user()
    act(&Space.edit_block(&1, id(name), changes, writer))
  end

  defp base(_block, nil), do: nil
  defp base(block, :current), do: Blocks.revision(block)
  defp base(block, :stale), do: Blocks.revision(block) - 1
  defp base(block, :ahead), do: Blocks.revision(block) + 1

  def resolve_conflict(name, text) do
    resolution = if text, do: %{"text" => text}, else: %{}
    act(&Space.resolve_block_conflict(&1, id(name), resolution))
  end

  def edit_table(name, cell, base) do
    edit = %{"type" => "setCell", "row" => 0, "column" => 0, "text" => cell}
    base = base(Streams.get(stream(), "block", id(name)), base)
    act(&Space.edit_table(&1, id(name), edit, base))
  end

  def delete_block(name), do: act(&Space.delete_block(&1, id(name)))

  def add_comment(name, block) do
    page = Streams.get(stream(), "block", id(block))["pageId"]
    act(name, &Space.add_comment(&1, page, id(block), "Comment #{name}"))
  end

  def reply(name, to),
    do: act(name, &Space.reply_to_comment(&1, id(to), "Answer #{name}", Space.agent("t1")))

  def resolve_comment(name), do: act(&Space.resolve_comment(&1, id(name)))
  def reopen_comment(name), do: act(&Space.reopen_comment(&1, id(name)))

  # Any point in the log is a version, so this remembers the next one to be asked for.
  def save_version(save, page) do
    saved = %{version: Streams.sequence(stream()), page: id(page)}
    Process.put(:saves, Map.put(Process.get(:saves), save, saved))
    act(fn _ -> {:ok, nil} end)
  end

  # A restore that writes the page's generated part is a failure. The model holds no
  # order keys, so the part is then moved last for it to know where it is.
  def restore_version(save) do
    %{version: version, page: page} = Map.fetch!(Process.get(:saves), save)

    act(fn space ->
      kept = generated(Streams.state(stream()), page)
      reply = Space.restore_page_version(space, page, version)

      cond do
        kept == nil or elem(reply, 0) != :ok ->
          reply

        generated(Streams.state(stream()), page) != kept ->
          {:error, :generated_written, nil}

        true ->
          {:ok, _} = Space.move_block(space, kept["id"], :last)
          reply
      end
    end)
  end

  defp generated(state, page_id),
    do: Enum.find(Blocks.of_page(state, page_id), &(&1["kind"] == "generated"))

  # Replies :ok when the versions go back in time and the newest reads as the page does.
  def read_history(page) do
    act(fn space ->
      {:ok, %{versions: versions}} = Space.page_versions(space, id(page))
      seqs = Enum.map(versions, & &1.version)
      {:ok, newest} = Space.page_version(space, id(page), hd(seqs))
      state = Streams.state(stream())

      content =
        &Map.take(
          &1,
          ~w(id kind text checked linkedPageId imageId level table chart depth alert order)
        )

      cond do
        seqs != seqs |> Enum.uniq() |> Enum.sort(:desc) ->
          {:error, :versions_out_of_order, nil}

        Enum.map(newest.blocks, content) !=
            Enum.map(Blocks.of_page(state, id(page)), content) ->
          {:error, :newest_is_not_the_page, nil}

        true ->
          {:ok, nil}
      end
    end)
  end

  # The page's links, the Space's dead links and a search, in the model's names.
  def read_links(page, query) do
    act(fn space ->
      name = Map.new(Process.get(:names), fn {name, id} -> {id, name} end)
      name = &(&1 && Map.get(name, &1, &1))
      {:ok, links} = Space.page_links(space, id(page))
      {:ok, dead} = Space.dead_links(space)
      {:ok, hits} = Space.search(space, query)

      link = fn l ->
        %{
          block: name.(l["blockId"]),
          label: l["label"],
          target: name.(l["targetPageId"]),
          dead: l["dead"],
          reason: l["reason"]
        }
      end

      {:read,
       %{
         outgoing: Enum.map(links["outgoing"], link),
         backlinks:
           Enum.map(
             links["backlinks"],
             &{name.(&1["sourcePageId"]), name.(&1["blockId"]), &1["label"]}
           ),
         dead: Enum.map(dead, &{name.(&1["sourcePageId"]), %{link.(&1) | dead: true}}),
         hits: Enum.map(hits, &{name.(&1["pageId"]), &1["matchedIn"], name.(&1["blockId"])})
       }}
    end)
  end

  def create_deck(name), do: act_deck(name, &Space.create_deck(&1, name))

  def create_deck_from_page(name, page),
    do: act_deck(name, &Space.create_deck_from_page(&1, id(page)))

  def trash_deck(name), do: act(&Space.trash_deck(&1, id(name)))
  def restore_deck(name), do: act(&Space.restore_deck(&1, id(name)))
  def delete_deck(name), do: act(&Space.delete_deck(&1, id(name)))

  def insert_slide(name, deck, after_id, by) do
    act(
      name,
      &Space.insert_slide(&1, id(deck), %{"title" => name}, id(after_id), by)
    )
  end

  def move_slide(name, after_id, by),
    do: act(&Space.move_slide(&1, id(name), id(after_id), by))

  def update_slide(name, title, body, by) do
    fields = %{"title" => title, "body" => body} |> Map.reject(fn {_, text} -> text == nil end)
    act(&Space.update_slide(&1, id(name), fields, by))
  end

  def picture_slide(name, image, by),
    do: act(&Space.update_slide(&1, id(name), %{"imageId" => id(image)}, by))

  def delete_slide(name, by),
    do: act(&Space.delete_slide(&1, id(name), by))

  def add_image(name) do
    upload = "pending-#{HalC2.Environment.uuid4()}"
    file = Path.join(HalC2.Attachments.dir(), upload <> ".png")

    File.write!(
      file,
      <<0x89, "PNG\r\n", 0x1A, "\n", 13::32, "IHDR", 2::32, 2::32, 8, 6, 0, 0, 0>>
    )

    act(name, &Space.add_image(&1, upload, "Image #{name}"))
  end

  def trash_image(name), do: act(&Space.trash_image(&1, id(name)))
  def restore_image(name), do: act(&Space.restore_image(&1, id(name)))

  def delete_image(name) do
    act(fn space ->
      with {:ok, _} = deleted <- Space.delete_image(space, id(name)), do: deleted
    end)
  end

  def place_image(name, page, image) do
    spec = %{"kind" => "image", "text" => name, "imageId" => id(image)}
    act(name, &Space.insert_block(&1, id(page), spec))
  end

  def restart do
    act(fn _ ->
      HalC2.Prop.restart_service(HalC2.Streams)
      {:ok, nil}
    end)
  end

  # The MC stopped after a publish copied a picture and before the site named it; the next
  # start removes that one, however old the others are.
  def start_after_stop do
    act(fn _ ->
      File.write!(ImageFile.kept(HalC2.Environment.uuid4()), "left")

      for file <- Path.wildcard(Path.join(HalC2.Attachments.dir(), "space_site_*")),
          do: File.touch!(file, System.os_time(:second) - 7200)

      HalC2.Space.Sites.remove_leftovers()
      {:ok, nil}
    end)
  end

  # Names a new deck and the slides it was made with before reading the Space back.
  defp act_deck(name, fun) do
    act(fn space ->
      with {:ok, %{"id" => id}} = reply <- fun.(space) do
        slides = Decks.slides(Streams.state(stream()), id)

        made =
          slides |> Enum.with_index(fn slide, n -> {"#{name}.#{n}", slide["id"]} end) |> Map.new()

        Process.put(:names, Process.get(:names) |> Map.merge(made) |> Map.put(name, id))
        reply
      end
    end)
  end

  # Runs one command and reads the Space back: its reply, the events it wrote, the
  # Space in the model's names, and whether every page's order keys strictly ascend.
  # A command that makes something under `name` names its id.
  defp act(name \\ nil, fun) do
    before = Streams.sequence(stream())
    reply = fun.(Process.get(:space))

    with true <- name != nil,
         {:ok, %{"id" => id}} <- reply,
         do: Process.put(:names, Map.put(Process.get(:names), name, id))

    events =
      HalC2.Store.reduce_stream(HalC2.Store.path(), stream(), before, 0, fn _, n -> n + 1 end)

    {snapshot, ordered} = read_back()
    {elem(reply, 0) |> reason(reply), events, snapshot, ordered}
  end

  defp reason(:ok, _), do: :ok
  defp reason(:read, read), do: read
  defp reason(:error, {:error, reason, _}), do: reason

  defp read_back do
    state = Streams.state(stream())
    # Named things that are gone stay named: a restore can bring a block back.
    name = Map.new(Process.get(:names), fn {name, id} -> {id, name} end)
    name = &Map.get(name, &1, &1)
    pages = StreamState.list(state, "page")
    sites = StreamState.list(state, "site") ++ StreamState.list(state, "deckSite")

    order =
      Map.new(pages, fn page ->
        {name.(page["id"]), Blocks.of_page(state, page["id"])}
      end)

    decks = StreamState.list(state, "deck")
    deck_order = Map.new(decks, &{name.(&1["id"]), Decks.slides(state, &1["id"])})

    snapshot = %{
      pages:
        Map.new(pages, fn page ->
          {name.(page["id"]),
           %{
             parent: page["parentPageId"] && name.(page["parentPageId"]),
             trashed: page["trashedAt"] != nil,
             update: page["schedule"] != nil
           }}
        end),
      order: Map.new(order, fn {page, blocks} -> {page, Enum.map(blocks, &name.(&1["id"]))} end),
      blocks:
        Map.new(StreamState.list(state, "block"), fn block ->
          {name.(block["id"]),
           %{
             page: name.(block["pageId"]),
             kind: block["kind"],
             checked: block["checked"],
             text: block["text"],
             chart: block["chart"]["title"],
             rev: block["revision"],
             conflict:
               block["conflict"] && {block["conflict"]["by"]["type"], block["conflict"]["text"]},
             origin: block["editOrigin"]
           }
           |> then(&if(block["level"], do: Map.put(&1, :level, block["level"]), else: &1))
           |> then(&if(block["depth"], do: Map.put(&1, :depth, block["depth"]), else: &1))
           |> then(&if(block["alert"], do: Map.put(&1, :alert, block["alert"]), else: &1))
           |> then(&if(block["label"], do: Map.put(&1, :label, block["label"]), else: &1))
           |> then(
             &if(block["imageId"], do: Map.put(&1, :image, name.(block["imageId"])), else: &1)
           )}
        end),
      comments:
        Map.new(StreamState.list(state, "comment"), fn comment ->
          {name.(comment["id"]),
           %{
             page: name.(comment["pageId"]),
             block: name.(comment["blockId"]),
             resolved: comment["resolvedAt"] != nil,
             first: comment["replyTo"] && name.(comment["replyTo"])
           }}
        end),
      decks:
        Map.new(decks, fn deck ->
          {name.(deck["id"]),
           %{
             title: deck["title"],
             trashed: deck["trashedAt"] != nil,
             by: deck["updatedBy"]
           }}
        end),
      deck_order:
        Map.new(deck_order, fn {deck, slides} -> {deck, Enum.map(slides, &name.(&1["id"]))} end),
      slides:
        Map.new(StreamState.list(state, "slide"), fn slide ->
          {name.(slide["id"]),
           %{
             deck: name.(slide["deckId"]),
             title: slide["title"],
             body: slide["body"],
             image: slide["imageId"] && name.(slide["imageId"]),
             made_by: slide["createdBy"],
             by: slide["updatedBy"]
           }}
        end),
      sites:
        Map.new(sites, fn site ->
          image = &(&1["imageId"] && name.(&1["imageId"]))

          shown =
            for(
              slide <- site["snapshot"]["slides"] || [],
              do: {slide["title"], slide["body"], image.(slide)}
            ) ++
              for b <- site["snapshot"]["blocks"] || [] do
                {b["kind"], b["text"], b["checked"], b["depth"], b["alert"], b["label"],
                 image.(b)}
              end

          {name.(site["pageId"] || site["deckId"]), %{behind: site["behind"], shown: shown}}
        end),
      images:
        Map.new(StreamState.list(state, "image"), fn image ->
          {name.(image["id"]), %{trashed: image["trashedAt"] != nil}}
        end)
    }

    ordered =
      Enum.all?(Map.values(order) ++ Map.values(deck_order), fn entities ->
        keys = Enum.map(entities, & &1["order"])
        keys == Enum.uniq(Enum.sort(keys))
      end)

    # Every image has its file and no file outlives its image.
    files =
      Path.wildcard(Path.join(HalC2.Attachments.dir(), "space_image_*")) |> Enum.sort()

    kept =
      StreamState.get(state, "image") |> Map.keys() |> Enum.map(&ImageFile.path/1) |> Enum.sort()

    links = Map.new(sites, &{&1["pageId"] || &1["deckId"], &1["id"]})
    {snapshot, ordered and files == kept and pictured?(sites) and links_hold?(links)}
  end

  # Each site has one picture of every image it shows, and those are all the pictures kept.
  # An image a site showed before and shows now has the picture it had.
  defp pictured?(sites) do
    addresses =
      for site <- sites,
          p <- site["pictures"] || [],
          into: %{},
          do: {{site["id"], p["imageId"]}, p["id"]}

    earlier = Process.get(:pictures, %{})
    Process.put(:pictures, addresses)
    kept = Path.wildcard(Path.join(HalC2.Attachments.dir(), "space_site_*"))
    pictures = Enum.flat_map(sites, &(&1["pictures"] || []))

    Enum.all?(addresses, fn {shown, id} -> Map.get(earlier, shown, id) == id end) and
      Enum.sort(kept) == Enum.sort(Enum.map(pictures, &ImageFile.kept(&1["id"]))) and
      Enum.all?(sites, fn %{"snapshot" => snapshot} = site ->
        shown = for %{"imageId" => id} <- snapshot["blocks"] || snapshot["slides"], do: id

        Enum.sort(Enum.uniq(shown)) ==
          Enum.sort(for p <- site["pictures"] || [], do: p["imageId"])
      end)
  end

  # Every standing site opens at the link it has had since it was published, and a link
  # that came down stays down, whatever came after.
  defp links_hold?(links) do
    space = Process.get(:space)
    standing = Map.values(links)
    gone = MapSet.difference(Process.get(:tokens, MapSet.new()), MapSet.new(standing))
    earlier = Process.get(:links, %{})
    Process.put(:links, links)
    Process.put(:tokens, MapSet.union(gone, MapSet.new(standing)))

    Enum.all?(links, fn {page, token} -> Map.get(earlier, page, token) == token end) and
      Enum.all?(standing, &Space.site(space, &1)) and
      not Enum.any?(gone, &Space.site(space, &1))
  end

  defp id(name) when is_binary(name), do: Map.fetch!(Process.get(:names), name)
  defp id(other), do: other

  defp stream, do: Space.stream_id(Process.get(:space))
end
