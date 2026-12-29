defmodule HalC2.SpaceCoeditingTest do
  # Concurrent edits to one block (#1972): a person and an agent who both
  # started from the same revision must both survive when their words do not
  # overlap, and an unmergeable edit must stay visible instead of overwriting.
  use ExUnit.Case

  alias HalC2.Space

  @moduletag :tmp_dir
  setup %{tmp_dir: dir} do
    home = Application.get_env(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, dir)
    on_exit(fn -> Application.put_env(:hal_c2, :home, home) end)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    {:ok, space} = Space.create("Research")
    {:ok, page} = Space.create_page(space["id"], "Notes")
    %{space: space["id"], page: page["id"]}
  end

  defp block!(space, page, text) do
    {:ok, block} = Space.insert_block(space, page, %{"kind" => "paragraph", "text" => text})
    block
  end

  defp read_block(space, page, id) do
    {:ok, %{blocks: blocks}} = Space.page(space, page)
    Enum.find(blocks, &(&1["id"] == id))
  end

  test "disjoint concurrent edits to one block both survive", %{space: s, page: p} do
    block = block!(s, p, "The quick brown fox jumps.")
    base = block["text"]
    rev = block["revision"]
    assert is_integer(rev)

    # The person changes one word, from the revision both started at.
    assert {:ok, person} =
             Space.edit_block(s, block["id"], %{
               "text" => "The quick red fox jumps.",
               "baseRevision" => rev,
               "baseText" => base
             })

    assert person["revision"] == rev + 1

    # The agent, still on the old revision, changes a different word.
    assert {:ok, merged} =
             Space.edit_block(
               s,
               block["id"],
               %{
                 "text" => "The quick brown fox leaps.",
                 "baseRevision" => rev,
                 "baseText" => base,
                 "summary" => "Tightened the verb",
                 "origin" => "agent"
               },
               Space.agent("thread-1")
             )

    assert merged["text"] == "The quick red fox leaps."
    assert merged["revision"] == rev + 2
    assert merged["editSummary"] == "Tightened the verb"
    assert merged["editOrigin"] == "agent"
    assert merged["updatedBy"] == %{"type" => "agent", "threadId" => "thread-1"}
    assert read_block(s, p, block["id"])["text"] == "The quick red fox leaps."
  end

  test "an unmergeable concurrent edit is kept visible and does not overwrite", %{
    space: s,
    page: p
  } do
    block = block!(s, p, "Ship it on Friday.")
    base = block["text"]
    rev = block["revision"]

    assert {:ok, _} =
             Space.edit_block(s, block["id"], %{
               "text" => "Ship it on Monday.",
               "baseRevision" => rev,
               "baseText" => base
             })

    assert {:error, :conflict, message} =
             Space.edit_block(
               s,
               block["id"],
               %{
                 "text" => "Ship it on Tuesday.",
                 "baseRevision" => rev,
                 "baseText" => base,
                 "summary" => "Moved the date"
               },
               Space.agent("thread-1")
             )

    assert message =~ "Do not retry"

    kept = read_block(s, p, block["id"])
    assert kept["text"] == "Ship it on Monday."
    assert kept["conflict"]["text"] == "Ship it on Tuesday."
    assert kept["conflict"]["currentText"] == "Ship it on Monday."
    assert kept["conflict"]["by"] == %{"type" => "agent", "threadId" => "thread-1"}
    assert kept["conflict"]["summary"] == "Moved the date"

    # Resolving with chosen words clears the conflict.
    assert {:ok, resolved} =
             Space.resolve_block_conflict(s, block["id"], %{"text" => "Ship it on Tuesday."})

    assert resolved["text"] == "Ship it on Tuesday."
    assert resolved["conflict"] in [nil, false]
    refute Map.has_key?(resolved, "conflict") and resolved["conflict"]
  end

  # Review of #1987: a second unmergeable edit replaced the first one's kept words.
  test "a second unmergeable edit keeps the first conflict and is not kept itself", %{
    space: s,
    page: p
  } do
    block = block!(s, p, "Ship it on Friday.")
    from = %{"baseRevision" => block["revision"], "baseText" => block["text"]}

    assert {:ok, _} =
             Space.edit_block(s, block["id"], Map.put(from, "text", "Ship it on Monday."))

    assert {:error, :conflict, _} =
             Space.edit_block(
               s,
               block["id"],
               Map.put(from, "text", "Ship it on Tuesday."),
               Space.agent("t1")
             )

    assert {:error, :conflict, message} =
             Space.edit_block(
               s,
               block["id"],
               Map.put(from, "text", "Ship it on Sunday."),
               Space.agent("t2")
             )

    assert message =~ "neither written nor kept"
    refute message =~ "Do not retry"
    kept = read_block(s, p, block["id"])
    assert kept["text"] == "Ship it on Monday."
    assert kept["conflict"]["text"] == "Ship it on Tuesday."
    assert kept["conflict"]["by"] == %{"type" => "agent", "threadId" => "t1"}
  end

  # Only a person settles a conflict: an agent's edit that lands, merged or on the
  # current revision, writes its words but leaves the first writer's words waiting.
  test "an agent's edit that lands keeps a waiting conflict; a person's settles it", %{
    space: s,
    page: p
  } do
    block = block!(s, p, "Ship it on Friday. Then rest.")
    from = %{"baseRevision" => block["revision"], "baseText" => block["text"]}

    assert {:ok, _} =
             Space.edit_block(
               s,
               block["id"],
               Map.put(from, "text", "Ship it on Monday. Then rest.")
             )

    assert {:error, :conflict, _} =
             Space.edit_block(
               s,
               block["id"],
               Map.put(from, "text", "Ship it on Tuesday. Then rest."),
               Space.agent("t1")
             )

    # A stale agent edit to other words merges and lands.
    assert {:ok, merged} =
             Space.edit_block(
               s,
               block["id"],
               Map.put(from, "text", "Ship it on Friday. Then sleep."),
               Space.agent("t2")
             )

    assert merged["text"] == "Ship it on Monday. Then sleep."
    assert merged["conflict"]["text"] == "Ship it on Tuesday. Then rest."
    assert merged["conflict"]["by"] == %{"type" => "agent", "threadId" => "t1"}
    # The words a person settling it compares against are the block's own now.
    assert merged["conflict"]["currentText"] == merged["text"]
    assert merged["conflict"]["currentRevision"] == merged["revision"]

    # An agent's edit on the current revision lands too, and still leaves it.
    current = read_block(s, p, block["id"])

    assert {:ok, _} =
             Space.edit_block(
               s,
               block["id"],
               %{
                 "text" => "Ship it on Monday. Then nap.",
                 "baseRevision" => current["revision"],
                 "baseText" => current["text"]
               },
               Space.agent("t2")
             )

    kept = read_block(s, p, block["id"])
    assert kept["text"] == "Ship it on Monday. Then nap."
    assert kept["conflict"]["text"] == "Ship it on Tuesday. Then rest."
    assert kept["conflict"]["by"] == %{"type" => "agent", "threadId" => "t1"}
    assert kept["conflict"]["currentText"] == kept["text"]
    assert kept["conflict"]["currentRevision"] == kept["revision"]

    # A person's edit that lands settles it: they saw the block.
    assert {:ok, settled} =
             Space.edit_block(s, block["id"], %{
               "text" => "Ship it on Tuesday. Then nap.",
               "baseRevision" => kept["revision"],
               "baseText" => kept["text"]
             })

    refute settled["conflict"]
    refute read_block(s, p, block["id"])["conflict"]
  end

  # Review of #1987: restoring a version whose words the block already has left its
  # pending conflict in place.
  test "restoring a version with the block's own words still settles its conflict", %{
    space: s,
    page: p
  } do
    block = block!(s, p, "Ship it on Friday.")
    from = %{"baseRevision" => block["revision"], "baseText" => block["text"]}

    assert {:ok, _} =
             Space.edit_block(s, block["id"], Map.put(from, "text", "Ship it on Monday."))

    {:ok, %{versions: [%{version: monday} | _]}} = Space.page_versions(s, p)

    assert {:error, :conflict, _} =
             Space.edit_block(
               s,
               block["id"],
               Map.put(from, "text", "Ship it on Tuesday."),
               Space.agent("t1")
             )

    before = read_block(s, p, block["id"])
    assert before["conflict"]

    assert {:ok, _} = Space.restore_page_version(s, p, monday)
    after_restore = read_block(s, p, block["id"])
    assert after_restore["text"] == "Ship it on Monday."
    refute after_restore["conflict"]
    assert after_restore["revision"] == before["revision"] + 1
  end

  # Found by the Space property: a stale edit of a block that takes no words (a chart,
  # a divider, a page's generated part) was kept as a conflict nothing could settle.
  test "a stale edit of words a block cannot take is refused, not kept as a conflict", %{
    space: s,
    page: p
  } do
    {:ok, divider} = Space.insert_block(s, p, %{"kind" => "divider"})

    assert {:error, :invalid, _} =
             Space.edit_block(
               s,
               divider["id"],
               %{"text" => "x z", "baseRevision" => divider["revision"] - 1},
               Space.agent("thread-1")
             )

    kept = read_block(s, p, divider["id"])
    refute kept["conflict"]
    assert kept["revision"] == divider["revision"]
  end

  test "a stale edit without its base text is a conflict, not an overwrite", %{
    space: s,
    page: p
  } do
    block = block!(s, p, "Original words.")
    rev = block["revision"]

    assert {:ok, _} =
             Space.edit_block(s, block["id"], %{
               "text" => "The person's words.",
               "baseRevision" => rev,
               "baseText" => block["text"]
             })

    assert {:error, :conflict, _} =
             Space.edit_block(
               s,
               block["id"],
               %{"text" => "The agent's words.", "baseRevision" => rev},
               Space.agent("thread-1")
             )

    assert read_block(s, p, block["id"])["text"] == "The person's words."
  end

  describe "a table's edit" do
    setup %{space: s, page: p} do
      spec = %{"kind" => "table", "table" => %{"rows" => [["Step"], ["MC"], ["QML"]]}}
      {:ok, table} = Space.insert_block(s, p, spec)
      above = %{"type" => "insertRow", "at" => 1}
      {:ok, _} = Space.edit_table(s, table["id"], above, table["revision"])
      %{table: table, edit: %{"type" => "setCell", "row" => 2, "column" => 0, "text" => "TUI"}}
    end

    defp rows(space, page, table), do: read_block(space, page, table["id"])["table"]["rows"]

    test "made before a row went in above is refused", context do
      %{space: s, page: p, table: table, edit: edit} = context
      before = read_block(s, p, table["id"])

      for base <- [table["revision"], before["revision"] + 1] do
        assert {:error, :conflict, message} = Space.edit_table(s, table["id"], edit, base)
        assert message =~ "changed since revision #{base}"
      end

      assert {:error, :invalid, _} = Space.edit_table(s, table["id"], edit, "1")
      assert read_block(s, p, table["id"]) == before
      assert {:ok, _} = Space.edit_table(s, table["id"], edit, before["revision"])
      assert rows(s, p, table) == [["Step"], [""], ["TUI"], ["QML"]]
    end

    test "with no base revision still writes, as older clients do", context do
      %{space: s, page: p, table: table, edit: edit} = context
      assert {:ok, _} = Space.edit_table(s, table["id"], edit)
      assert rows(s, p, table) == [["Step"], [""], ["TUI"], ["QML"]]
    end
  end

  test "an edit with no base revision still writes, as older clients do", %{space: s, page: p} do
    block = block!(s, p, "Before.")
    assert {:ok, edited} = Space.edit_block(s, block["id"], %{"text" => "After."})
    assert edited["text"] == "After."
    assert edited["revision"] == (block["revision"] || 0) + 1
  end
end
