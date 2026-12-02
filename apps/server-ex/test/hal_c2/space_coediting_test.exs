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

  test "an edit with no base revision still writes, as older clients do", %{space: s, page: p} do
    block = block!(s, p, "Before.")
    assert {:ok, edited} = Space.edit_block(s, block["id"], %{"text" => "After."})
    assert edited["text"] == "After."
    assert edited["revision"] == (block["revision"] || 0) + 1
  end
end
