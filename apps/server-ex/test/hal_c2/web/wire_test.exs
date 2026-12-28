defmodule HalC2.Web.WireTest do
  use ExUnit.Case, async: true

  alias HalC2.Patch
  alias HalC2.Web.Wire

  @limit 32_768

  defp item(progress), do: %{"id" => "i", "type" => "subagent", "progress" => progress}

  # What a client holds after folding the wire patches of `suffixes` onto `start`. The
  # socket coalesces the events of one flush (`HalC2.Web.Protocol.coalesce/1`), so the
  # wire patches composed into one must leave the client holding the same.
  defp folded(start, suffixes) do
    {sent, _server} =
      Enum.map_reduce(suffixes, start, fn suffix, server ->
        patch = %{"a" => %{"progress" => suffix}}
        {Wire.patch("turn-item", patch, "subagent", server), Patch.apply(server, patch)}
      end)

    sent = Enum.reject(sent, &is_nil/1)
    client = Enum.reduce(sent, Wire.entity("turn-item", start), &Patch.apply(&2, &1))

    if sent != [] do
      composed = Enum.reduce(sent, &Patch.compose(&2, &1))
      assert Patch.apply(Wire.entity("turn-item", start), composed) == client
    end

    client
  end

  test "cut text fits the limit with its marker, and cutting it again changes nothing" do
    long = item(String.duplicate("あ", 20_000))
    cut = Wire.entity("turn-item", long)["progress"]
    assert String.valid?(cut)
    assert byte_size(cut) <= @limit
    assert String.ends_with?(cut, "… output truncated for transport")
    assert Wire.entity("turn-item", item(cut))["progress"] == cut
  end

  test "progress that grows past the limit by appends is the cut a snapshot shows" do
    chunk = String.duplicate("é", 5_000)
    suffixes = List.duplicate(chunk, 6)
    server = Enum.reduce(suffixes, item(""), &Patch.apply(&2, %{"a" => %{"progress" => &1}}))

    assert byte_size(server["progress"]) > @limit
    assert folded(item(""), suffixes) == Wire.entity("turn-item", server)
  end

  test "an append to text already past the limit sends nothing" do
    start = item(String.duplicate("x", @limit + 1))
    assert Wire.patch("turn-item", %{"a" => %{"progress" => "more"}}, "subagent", start) == nil
  end

  # Text exactly at the limit is not cut, so the client holds all of it: the first
  # append past it is sent as the cut text, and only later ones send nothing.
  test "an append to text exactly at the limit is sent as the cut text, once" do
    at = String.duplicate("x", @limit)
    assert folded(item(at), ["y", "z"]) == Wire.entity("turn-item", item(at <> "yz"))

    assert %{"s" => %{"progress" => _}} =
             Wire.patch("turn-item", %{"a" => %{"progress" => "y"}}, "subagent", item(at))

    assert Wire.patch("turn-item", %{"a" => %{"progress" => "z"}}, "subagent", item(at <> "y")) ==
             nil

    # At the limit is not past it: a replay still sends the append as a patch.
    assert Wire.replay_patch("turn-item", %{"a" => %{"progress" => "y"}}, item(at)) ==
             {:patch, %{"a" => %{"progress" => "y"}}}
  end

  test "an append that stays under the limit goes through as it is" do
    patch = %{"a" => %{"progress" => "bc"}}
    assert Wire.patch("turn-item", patch, "subagent", item("a")) == patch
  end

  # A patch that resets the text and then appends to it, applied raw and sent over
  # the wire to a client holding the snapshot of `start`, leaves the client with the
  # snapshot of the result.
  defp sent_matches_snapshot(start, patch) do
    server = Patch.apply(start, patch)
    sent = Wire.patch("turn-item", patch, "subagent", start)
    client = Wire.entity("turn-item", start)

    assert if(sent, do: Patch.apply(client, sent), else: client) ==
             Wire.entity("turn-item", server)
  end

  test "an append after an unset grows the emptied text, not the old one" do
    long = item(String.duplicate("x", @limit + 1))
    sent_matches_snapshot(long, %{"u" => ["progress"], "a" => %{"progress" => "new"}})
  end

  test "an append after a delete grows the replacement, not the old text" do
    long = item(String.duplicate("x", @limit + 1))
    sent_matches_snapshot(long, %{"d" => true, "s" => item("a"), "a" => %{"progress" => "new"}})

    sent_matches_snapshot(long, %{
      "d" => true,
      "s" => %{"id" => "i", "type" => "subagent"},
      "a" => %{"progress" => "new"}
    })
  end

  test "an unset followed by an append past the limit is sent as the cut text" do
    start = item("short")
    over = String.duplicate("é", @limit)
    sent_matches_snapshot(start, %{"u" => ["progress", "result"], "a" => %{"progress" => over}})
    sent_matches_snapshot(start, %{"u" => ["progress"], "a" => %{"progress" => over}})
  end

  test "a set and an append to one text are cut as the text they make" do
    long = item(String.duplicate("x", @limit + 1))

    for start <- [item("short"), long] do
      sent_matches_snapshot(start, %{
        "s" => %{"progress" => String.duplicate("x", @limit - 8)},
        "a" => %{"progress" => String.duplicate("y", 20)}
      })

      sent_matches_snapshot(start, %{
        "s" => %{"progress" => String.duplicate("é", @limit)},
        "a" => %{"progress" => "y"}
      })
    end
  end

  test "a patch's cut basis grows an item's basis as the patch grows the item" do
    for start <- [item("short"), item(String.duplicate("é", @limit))],
        patch <- [
          %{"a" => %{"progress" => String.duplicate("y", 3 * @limit)}},
          %{"s" => %{"result" => String.duplicate("r", 2 * @limit)}, "a" => %{"result" => "r"}},
          %{"u" => ["progress"], "a" => %{"progress" => String.duplicate("é", @limit)}}
        ] do
      assert Wire.cut_basis(Patch.apply(Wire.cut_basis(start), Wire.cut_basis_patch(patch))) ==
               Wire.cut_basis(Patch.apply(start, patch))
    end
  end

  test "a patch appending to two texts cuts each from what it holds" do
    start = Map.put(item("short"), "result", String.duplicate("r", @limit - 1))
    over = String.duplicate("é", @limit)
    sent_matches_snapshot(start, %{"a" => %{"progress" => " more", "result" => over}})
    sent_matches_snapshot(start, %{"a" => %{"progress" => over, "result" => "r"}})
  end

  test "a subagent's cut basis is cut as the item is, however long its text" do
    long = item(String.duplicate("é", @limit))
    basis = Wire.cut_basis(long)
    assert byte_size(basis["progress"]) == @limit + 1

    for suffix <- ["", "x", String.duplicate("é", 10)] do
      patch = %{"a" => %{"progress" => suffix}}

      assert Wire.patch("turn-item", patch, "subagent", basis) ==
               Wire.patch("turn-item", patch, "subagent", long)
    end

    reset = %{"s" => %{"progress" => "a"}, "a" => %{"progress" => "b"}}
    assert Wire.patch("turn-item", reset, "subagent", basis) == reset
  end

  # The replay decision pairing the past-limit check with the empty base lives in
  # the wire: past the limit it is a replacement, never a patch trimmed blind.
  test "a replay decides replacement, trimmed patch or nothing in the wire" do
    append = %{"a" => %{"progress" => "x"}}

    assert Wire.replay_patch("turn-item", append, item(String.duplicate("x", @limit + 1))) ==
             :replacement

    assert Wire.replay_patch("turn-item", append, item("x")) == {:patch, append}

    # A patch that resets the text it appends to is trimmed from the patch itself,
    # whatever the text was at the offset.
    reset = %{"s" => %{"progress" => "a"}, "a" => %{"progress" => "b"}}
    assert Wire.replay_patch("turn-item", reset, item("ab")) == {:patch, reset}

    command = %{"id" => "i", "type" => "command_execution"}
    assert Wire.replay_patch("turn-item", %{"s" => %{"output" => "x"}}, command) == nil
  end

  describe "a file change" do
    @diff "diff --git a/a b/a\n--- a/a\n+++ b/a\n@@ -1 +1 @@\n-a\n+b\n"
    defp change(fields),
      do: Map.merge(%{"id" => "f", "type" => "file_change", "fileName" => "a"}, fields)

    test "says it has a diff, and leaves out the diff and the tool's words" do
      assert Wire.entity("turn-item", change(%{"diffStr" => @diff, "output" => "Updated."})) ==
               change(%{"hasDiff" => true})

      assert Wire.entity("turn-item", change(%{"failure" => "No such file"})) ==
               change(%{"failure" => "No such file"})
    end

    # A Codex change is stored whole, however long.
    test "with a diff longer than one that is kept has none" do
      room = 256 * 1024 - byte_size(@diff)
      kept = @diff <> String.duplicate(" ", room)

      assert Wire.entity("turn-item", change(%{"diffStr" => kept})) ==
               change(%{"hasDiff" => true})

      assert Wire.entity("turn-item", change(%{"diffStr" => kept <> " "})) == change(%{})
    end

    # Regression: threads recorded before hold the tool's own words where the diff goes.
    test "with only a tool's words where its diff goes has none" do
      for text <- ["The file a has been updated.", "--- before\na\n+++ after\nb", ""],
          do: assert(Wire.entity("turn-item", change(%{"diffStr" => text})) == change(%{}))
    end

    test "is the same from patches as from a snapshot" do
      patches = [
        %{"s" => change(%{"diffStr" => "", "status" => "running"})},
        %{"a" => %{"diffStr" => @diff}},
        %{"a" => %{"diffStr" => @diff}},
        %{"s" => %{"status" => "completed", "output" => "Updated."}},
        %{"s" => %{"diffStr" => "Updated."}},
        %{"s" => %{"diffStr" => @diff}, "a" => %{"diffStr" => "more"}},
        %{"u" => ["diffStr"]},
        # Regression: cleared and written anew in one.
        %{"u" => ["diffStr"], "a" => %{"diffStr" => @diff}},
        %{"u" => ["diffStr"], "a" => %{"diffStr" => "Updated."}},
        %{"d" => true, "s" => change(%{"diffStr" => @diff})},
        %{"d" => true, "s" => change(%{"diffStr" => "Updated."})}
      ]

      Enum.reduce(patches, {%{}, %{}}, fn patch, {server, client} ->
        server = Patch.apply(server, patch)
        # A replay sends the patch without what the client held before it.
        sent = Wire.patch("turn-item", patch, "file_change", nil)
        client = if sent, do: Patch.apply(client, sent), else: client
        assert client == Wire.entity("turn-item", server)
        {server, client}
      end)
    end
  end

  describe "an MCP app's tool result" do
    @big String.duplicate("x", 20_000)
    defp app_item(result),
      do: %{
        "id" => "i",
        "type" => "dynamic_tool",
        "mcpApp" => %{"attachmentId" => "a", "toolResult" => result}
      }

    test "is bounded as an output is, in a snapshot and in a patch" do
      assert %{"mcpApp" => %{"toolResult" => %{"truncated" => true}, "attachmentId" => "a"}} =
               Wire.entity("turn-item", app_item(%{"content" => @big}))

      patch =
        Wire.patch(
          "turn-item",
          %{"s" => %{"mcpApp" => app_item(@big)["mcpApp"]}},
          "dynamic_tool",
          nil
        )

      assert %{"truncated" => true} = patch["s"]["mcpApp"]["toolResult"]
    end

    test "a result within the limit goes through whole" do
      item = app_item(%{"content" => "Sunny"})
      assert Wire.entity("turn-item", item) == item
    end
  end

  describe "a provider-defined tool's output" do
    defp tool(output), do: %{"id" => "t", "type" => "dynamic_tool", "output" => output}

    test "goes as the ids its result named and whether it failed" do
      text = JSON.encode!(%{"threadId" => "th-1", "messageId" => "m-1", "body" => "long"})

      assert Wire.entity("turn-item", tool([%{"type" => "text", "text" => text}]))["output"] ==
               %{"threadId" => "th-1", "messageId" => "m-1"}

      assert Wire.entity("turn-item", tool(%{"isError" => true, "content" => "boom"}))["output"] ==
               %{"isError" => true}

      created = %{"threads" => [%{"threadId" => "a"}, %{"status" => "rolled_back", "x" => 1}]}

      assert Wire.entity("turn-item", tool(%{"structuredContent" => created}))["output"] ==
               %{"threads" => [%{"threadId" => "a"}, %{"status" => "rolled_back"}]}
    end

    test "a result that names nothing is left off" do
      refute Map.has_key?(Wire.entity("turn-item", tool("plain text")), "output")
      refute Map.has_key?(Wire.entity("turn-item", tool(String.duplicate("x", 20_000))), "output")
    end

    test "a partial list of created threads drops the count it would get wrong" do
      threads = %{"threadId" => "top", "threads" => [%{"threadId" => "a"}, "junk"]}
      refute Map.has_key?(Wire.entity("turn-item", tool(threads)), "output")
    end

    test "a patch sets the compact form, or unsets it when the result names nothing" do
      set =
        Wire.patch("turn-item", %{"s" => %{"output" => %{"taskId" => "k"}}}, "dynamic_tool", nil)

      assert set == %{"s" => %{"output" => %{"taskId" => "k"}}}

      assert Wire.patch("turn-item", %{"s" => %{"output" => "ok"}}, "dynamic_tool", nil) ==
               %{"u" => ["output"]}
    end

    test "an append is read with the text it grows" do
      was = tool(~s({"threadId":))

      assert Wire.patch("turn-item", %{"a" => %{"output" => ~s("th-2"})}}, "dynamic_tool", was) ==
               %{"s" => %{"output" => %{"threadId" => "th-2"}}}

      # An output grown past what is read names nothing, and is not built to find out.
      long = tool(String.duplicate("x", 16_384))

      assert Wire.patch("turn-item", %{"a" => %{"output" => "y"}}, "dynamic_tool", long) ==
               %{"u" => ["output"]}

      assert Wire.tool_basis(long) == %{"output" => String.duplicate("x", 16_384)}
      longer = tool(String.duplicate("x", 40_000))
      assert byte_size(Wire.tool_basis(longer)["output"]) == 16_385

      # A replay does not know the text at the client's offset: the item goes whole.
      grown = tool(~s({"threadId":"th-2"}))
      assert Wire.replay_patch("turn-item", %{"a" => %{"output" => "x"}}, grown) == :replacement
    end
  end

  # Regression: a Codex call stored before calls had `attachments` kept its images in its
  # output, or beside a structured one, neither of which reaches a client.
  describe "the images of a tool call stored before calls had attachments" do
    @saved %{"type" => "image", "id" => "att-1", "mimeType" => "image/png"}

    defp stored(fields), do: Map.merge(%{"id" => "t", "type" => "dynamic_tool"}, fields)

    test "go as its attachments, from its output and from beside a structured one" do
      text = %{"type" => "text", "text" => "The page."}

      for fields <- [
            %{"output" => [text, @saved]},
            %{"output" => %{"hits" => 1}, "images" => [@saved]},
            %{"output" => [text, @saved], "attachments" => []}
          ] do
        item = stored(fields)
        assert Wire.entity("turn-item", item)["attachments"] == [@saved]
        # As a patch and as a replay of it, the client folds the same.
        sent = Wire.patch("turn-item", %{"s" => item}, "dynamic_tool", nil)
        assert sent["s"]["attachments"] == [@saved]
        assert Wire.replay_patch("turn-item", %{"s" => item}, item) == {:patch, sent}
      end
    end

    test "are not mixed with the attachments a call has" do
      new = %{@saved | "id" => "att-2"}
      item = stored(%{"output" => [@saved], "attachments" => [new]})
      assert Wire.entity("turn-item", item)["attachments"] == [new]
    end

    test "leave out an image no attachment was saved for" do
      drawn = %{"type" => "image", "path" => "/codex/drawing.png"}

      for output <- [[drawn], [%{"type" => "image", "error" => "too large"}], "done", nil],
          do:
            refute(
              is_map_key(Wire.entity("turn-item", stored(%{"output" => output})), "attachments")
            )
    end
  end

  describe "the files a turn changed" do
    defp files(count) do
      for n <- 1..count//1,
          do: %{"path" => "f#{n}", "kind" => "modified", "additions" => n, "deletions" => 2}
    end

    defp checkpoint(files), do: %{"id" => "c", "type" => "checkpoint", "files" => files}

    # The checkpoint and the timeline's item for it both carry the list.
    for kind <- ["checkpoint", "turn-item"] do
      test "go as the first 200 with the totals of all, in a #{kind}" do
        all = files(15_000)
        sent = Wire.entity(unquote(kind), checkpoint(all))

        assert sent["files"] == Enum.take(all, 200)

        assert sent["filesTotal"] ==
                 %{"count" => 15_000, "additions" => 112_507_500, "deletions" => 30_000}

        assert Wire.entity(unquote(kind), sent) == sent
      end

      test "go whole and without totals up to 200, in a #{kind}" do
        for count <- [0, 1, 200] do
          whole = checkpoint(files(count))
          assert Wire.entity(unquote(kind), whole) == whole
        end
      end

      test "are the same from patches as from a snapshot, in a #{kind}" do
        patches = [
          %{"s" => %{"files" => files(201)}},
          %{"s" => %{"status" => "ready"}},
          %{"s" => %{"files" => files(200)}},
          %{"s" => %{"files" => files(300)}},
          %{"u" => ["files"]},
          %{"s" => %{"files" => files(250)}},
          %{"d" => true, "s" => checkpoint(files(3))},
          %{"d" => true, "s" => checkpoint(files(203))}
        ]

        Enum.reduce(patches, {checkpoint([]), checkpoint([])}, fn patch, {server, client} ->
          server = Patch.apply(server, patch)

          # A replay sends the patch without what the client held before it.
          sent = Wire.patch(unquote(kind), patch, "checkpoint", nil)
          assert Wire.replay_patch(unquote(kind), patch, server) == {:patch, sent}

          client = Patch.apply(client, sent)
          assert client == Wire.entity(unquote(kind), server)
          {server, client}
        end)
      end
    end
  end
end
