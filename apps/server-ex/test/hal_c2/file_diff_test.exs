defmodule HalC2.FileDiffTest do
  # The diffs `file_change` items keep, and what each agent reports they are made from.
  use ExUnit.Case, async: true

  alias HalC2.Acp
  alias HalC2.Claude
  alias HalC2.Orchestration.FileDiff

  defp diff({diff, _added, _removed}), do: diff

  describe "a text against a text" do
    test "a new file and a deleted one have no other side" do
      assert FileDiff.change("a.txt", nil, "one\ntwo") ==
               {"""
                diff --git a/a.txt b/a.txt
                --- /dev/null
                +++ b/a.txt
                @@ -0,0 +1,2 @@
                +one
                +two
                \\ No newline at end of file
                """, 2, 0}

      assert diff(FileDiff.change("a.txt", "one\n", nil)) =~
               "--- a/a.txt\n+++ /dev/null\n@@ -1,1 +0,0 @@\n-one\n"
    end

    test "what cannot be compared has no diff, and what is the same changes nothing" do
      assert FileDiff.change("a.txt", "one\n", "one\n") == {"", 0, 0}
      assert FileDiff.change("a.txt", <<0xFF>>, "one\n") == nil
      assert FileDiff.change("a.txt", %{}, "one\n") == nil
      assert FileDiff.change("a.txt", "", String.duplicate("a", 1024 * 1024 + 1)) == nil
    end

    test "pieces that both end within a line say nothing of the file's end" do
      assert diff(FileDiff.piece("a.txt", "a", "b")) =~ "@@ -1,1 +1,1 @@\n-a\n+b\n"
      refute diff(FileDiff.piece("a.txt", "a", "b")) =~ "No newline"
      assert diff(FileDiff.piece("a.txt", "a", "b\n")) =~ "No newline"
    end

    test "no path can start a header of its own" do
      path = "a\n+++ b/evil\ndiff --git a/x b/x"

      assert [_, _, _, "@@ -0,0 +1,1 @@", "+hi", ""] =
               path |> FileDiff.change(nil, "hi\n") |> diff() |> String.split("\n")
    end
  end

  describe "a patch in text" do
    @file_a %{path: "src/a.ts"}

    test "git's own stays as it is" do
      text = "diff --git a/a b/a\nindex 1..2 100644\n--- a/a\n+++ b/a\n@@ -1 +1 @@ f()\n-a\n+b\n"
      assert FileDiff.patch(text, nil) == {text, 1, 1}
      assert FileDiff.patch(String.trim_trailing(text), nil) == {text, 1, 1}
    end

    test "hunks alone take the file's header, whatever names stood over them" do
      patched =
        "diff --git a/src/a.ts b/src/a.ts\n--- a/src/a.ts\n+++ b/src/a.ts\n@@ -1 +1 @@\n-a\n+b\n"

      hunk = "@@ -1 +1 @@\n-a\n+b"
      assert FileDiff.patch(hunk, @file_a) == {patched, 1, 1}
      assert FileDiff.patch("--- src/a.ts\n+++ src/a.ts\n" <> hunk, @file_a) == {patched, 1, 1}

      svn = "Index: src/a.ts\n=========\n--- src/a.ts\told\n+++ src/a.ts\tnew\n"
      assert FileDiff.patch(svn <> hunk, @file_a) == {patched, 1, 1}
      assert FileDiff.patch(hunk, nil) == nil

      assert diff(FileDiff.patch(hunk, %{path: "b.ts", old: "a.ts"})) =~
               "diff --git a/a.ts b/b.ts\n--- a/a.ts\n+++ b/b.ts\n"
    end

    test "git's own words about a file are no lines of it" do
      renamed = "diff --git a/a b/b\nsimilarity index 100%\nrename from a\nrename to b\n"

      binary =
        "diff --git a/i.png b/i.png\nindex 1..2 100644\nBinary files a/i.png and b/i.png differ\n"

      mode = "diff --git a/x b/x\nold mode 100644\nnew mode 100755\n"

      edited =
        "diff --git a/c b/c\nindex 1..2 100644\n--- a/c\n+++ b/c\n@@ -1,2 +1,2 @@\n" <>
          "--- a\n+++ b\n same\n\\ No newline at end of file\n"

      for text <- [renamed, binary, mode], do: assert(FileDiff.patch(text, nil) == {text, 0, 0})

      for text <- [renamed <> edited <> mode, edited <> binary <> renamed],
          do: assert(FileDiff.patch(text, nil) == {text, 1, 1})
    end

    test "a changed line in no hunk makes a text no patch" do
      hunk = "@@ -1 +1 @@\n-a\n+b\n"
      git = "diff --git a/a b/a\n--- a/a\n+++ b/a\n"

      for text <- [
            hunk <> "+c\n",
            hunk <> "-c\n" <> hunk,
            git <> hunk <> "+c\n",
            git <> hunk <> "\n-c\n",
            git <> "+c\n" <> hunk,
            git <> hunk <> "--- a/b\n+++ b/b\n" <> hunk,
            "diff --git a/a b/a\n+++ b/a\n--- a/a\n" <> hunk,
            "diff --git a/a b/a\n--- a/a\n" <> hunk,
            "diff --git a/a b/a\n--- a/a\n"
          ],
          do: assert(FileDiff.patch(text, @file_a) == nil, inspect(text))
    end

    test "any other text is none" do
      for text <- [
            "The file src/a.ts has been updated.",
            "- total = 0\n+ total = 1",
            "@@ -1,3 +1,3 @@\n-a\n+b\n",
            "Here is the change:\n@@ -1 +1 @@\n-a\n+b\n",
            "@@ -1 +1 @@\n a\n",
            "",
            nil
          ],
          do: assert(FileDiff.patch(text, @file_a) == nil, inspect(text))
    end
  end

  describe "what an item keeps of a call" do
    test "the tool's words are its output, or the failure of one that failed" do
      assert FileDiff.ended("completed", "Updated.", nil, "a.ts") == %{"output" => "Updated."}
      assert FileDiff.ended("failed", "No such file", nil) == %{"failure" => "No such file"}
      assert FileDiff.ended("completed", " \n", nil, "a.ts") == %{}

      long = "é" <> String.duplicate("aé", 4_000)
      %{"failure" => failure} = FileDiff.ended("failed", long, nil)
      assert String.valid?(failure) and byte_size(failure) < 4_200
      assert String.ends_with?(failure, "…")
    end

    test "words that are a patch are its diff" do
      hunk = "@@ -1 +1 @@\n-a\n+b\n"

      assert %{"diffStr" => "diff --git " <> _, "additions" => 1, "deletions" => 1} =
               fields = FileDiff.ended("completed", hunk, nil, "a.ts")

      refute is_map_key(fields, "output")
      assert FileDiff.ended("failed", hunk, nil, "a.ts") == %{"failure" => hunk}
    end

    test "a change with a part that has no diff has none, nor does one past the limit" do
      part = FileDiff.change("a", "a\n", "b\n")
      assert %{"additions" => 2, "deletions" => 2} = FileDiff.fields([part, part])
      assert FileDiff.fields([part, nil]) == nil
      assert FileDiff.fields([]) == nil
      assert FileDiff.fields([{"", 0, 0}]) == nil
      large = FileDiff.change("a", nil, String.duplicate("a", 200 * 1024))
      assert FileDiff.fields([large])
      assert FileDiff.fields([large, large]) == nil
    end
  end

  # The results are the ones upstream's ClaudeAdapterV2.test.ts has (pingdotgg/t3code#26529).
  describe "Claude's structured results" do
    @edit %{
      "filePath" => "/workspace/src/math.ts",
      "oldString" => "  return a - b;",
      "newString" => "  return a + b;",
      "originalFile" =>
        "export function add(a: number, b: number) {\n  return a - b;\n}\n// far away\n",
      "structuredPatch" => [
        %{
          "oldStart" => 1,
          "oldLines" => 3,
          "newStart" => 1,
          "newLines" => 3,
          "lines" => [
            " export function add(a: number, b: number) {",
            "-  return a - b;",
            "+  return a + b;",
            " }"
          ]
        }
      ],
      "userModified" => false,
      "replaceAll" => false
    }

    @create %{
      "type" => "create",
      "filePath" => "/workspace/notes.md",
      "content" => "# Notes\n\nShip it.\n",
      "structuredPatch" => [],
      "originalFile" => nil
    }

    defp message(result, blocks \\ [%{"type" => "tool_result", "content" => "Updated."}]),
      do: %{"type" => "user", "message" => %{"content" => blocks}, "tool_use_result" => result}

    defp marked(result) do
      %{"message" => %{"content" => [block]}} = result |> message() |> Claude.FilePatch.mark()
      block["fileDiff"]
    end

    test "an edit keeps its hunks and never the file's text" do
      marked = @edit |> message() |> Claude.FilePatch.mark()
      refute inspect(marked, limit: :infinity) =~ "far away"

      assert marked(@edit) == %{
               "additions" => 1,
               "deletions" => 1,
               "diffStr" => """
               diff --git a//workspace/src/math.ts b//workspace/src/math.ts
               --- a//workspace/src/math.ts
               +++ b//workspace/src/math.ts
               @@ -1,3 +1,3 @@
                export function add(a: number, b: number) {
               -  return a - b;
               +  return a + b;
                }
               """
             }
    end

    test "a new file is all added, and an empty one has nothing to show" do
      assert %{"additions" => 3, "deletions" => 0, "diffStr" => diff} = marked(@create)
      assert diff =~ "--- /dev/null\n+++ b//workspace/notes.md\n@@ -0,0 +1,3 @@\n+# Notes\n+\n"
      assert marked(%{@create | "content" => ""}) == nil
    end

    test "a line of a transcript names the result its own way" do
      line = message(nil) |> Map.delete("tool_use_result") |> Map.put("toolUseResult", @edit)
      %{"message" => %{"content" => [block]}} = marked = Claude.FilePatch.mark(line)
      assert block["fileDiff"]["additions"] == 1
      refute is_map_key(marked, "toolUseResult")
    end

    test "hunks that are none, and a message about several calls, have no diff" do
      assert marked(%{@edit | "structuredPatch" => ["-a"]}) == nil

      for lines <- [["-a\n+++ b/x"], ["a"], [], nil] do
        hunk = %{"oldStart" => 1, "newStart" => 1, "lines" => lines}
        assert marked(%{@edit | "structuredPatch" => [hunk]}) == nil
      end

      several = message(@edit, List.duplicate(%{"type" => "tool_result"}, 2))
      assert Claude.FilePatch.mark(several) == several

      for other <- ["Error: no such file", nil, %{"stdout" => "x"}],
          do: assert(Claude.FilePatch.mark(message(other)) == message(other))
    end

    test "a failed edit keeps Claude's error, without its tags" do
      error = "<tool_use_error>String to replace not found in file.</tool_use_error>"

      assert Claude.FilePatch.ended("failed", error, %{"fileDiff" => marked(@edit)}) ==
               %{"failure" => "String to replace not found in file."}

      assert %{"diffStr" => _, "output" => "Updated."} =
               Claude.FilePatch.ended("completed", "Updated.", %{"fileDiff" => marked(@edit)})
    end
  end

  # The blocks are the ones upstream's AcpAdapterV2.test.ts has (pingdotgg/t3code#28631).
  describe "an ACP call's diff blocks" do
    defp git_patch(path, text, operation \\ "modify"),
      do: %{
        "type" => "diff",
        "changes" => [%{"operation" => operation, "path" => path}],
        "patch" => %{"format" => "git_patch", "text" => text}
      }

    test "every block is a file of its own, in order" do
      patch = "diff --git a/a.ts b/a.ts\n--- a/a.ts\n+++ b/a.ts\n@@ -1 +1 @@\n-a\n+A\n"

      content = [
        git_patch("/repo/a.ts", patch),
        %{"type" => "content", "content" => %{"type" => "text", "text" => "Done"}},
        git_patch("/repo/b.ts", "@@ -1 +1 @@\n-b\n+B\n"),
        %{"type" => "diff", "path" => "c.ts", "oldText" => "c", "newText" => "C"},
        %{"type" => "diff", "path" => "/repo/new.txt", "oldText" => nil, "newText" => "hello\n"}
      ]

      assert %{"additions" => 4, "deletions" => 3, "diffStr" => diff} =
               content |> Acp.FilePatch.blocks() |> Acp.FilePatch.fields()

      assert Regex.scan(~r/^diff --git .*$/m, diff) |> Enum.concat() == [
               "diff --git a/a.ts b/a.ts",
               "diff --git a//repo/b.ts b//repo/b.ts",
               "diff --git a/c.ts b/c.ts",
               "diff --git a//repo/new.txt b//repo/new.txt"
             ]

      assert diff =~ "--- /dev/null\n+++ b//repo/new.txt\n@@ -0,0 +1,1 @@\n+hello\n"
      assert [%{"type" => "content"}] = Acp.FilePatch.rest(content)
    end

    test "a patch of hunks says from its change whether the file is new, gone or renamed" do
      add = git_patch("a", "@@ -0,0 +1 @@\n+a\n", "add")
      delete = git_patch("a", "@@ -1 +0,0 @@\n-a\n", "delete")

      moved =
        put_in(git_patch("b", "@@ -1 +1 @@\n-a\n+b\n"), ["changes", Access.at(0), "oldPath"], "a")

      assert Acp.FilePatch.fields([add])["diffStr"] =~ "--- /dev/null\n+++ b/a\n"
      assert Acp.FilePatch.fields([delete])["diffStr"] =~ "--- a/a\n+++ /dev/null\n"
      assert Acp.FilePatch.fields([moved])["diffStr"] =~ "--- a/a\n+++ b/b\n"
    end

    test "a block that cannot be read leaves the call without a diff, not with a part of one" do
      block = %{"type" => "diff", "path" => "c.ts", "oldText" => "c", "newText" => "C"}
      assert Acp.FilePatch.fields([block])
      assert Acp.FilePatch.fields([block, %{"type" => "diff", "changes" => []}]) == nil
      assert Acp.FilePatch.fields([block, %{block | "newText" => nil, "path" => 1}]) == nil
      assert Acp.FilePatch.fields([block, git_patch("a", "not a patch")]) == nil
      assert Acp.FilePatch.fields([]) == nil
      assert Acp.FilePatch.blocks(nil) == []
    end
  end
end
