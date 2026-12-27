defmodule HalC2.AntigravityEditDiffTest do
  # Where the diff of an edit Antigravity makes itself is placed (upstream #28629).
  use ExUnit.Case, async: true

  alias HalC2.Acp.Antigravity.EditDiff

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    ws = Path.join(tmp, "ws")
    File.mkdir_p!(Path.join(ws, "src"))
    %{ws: ws, cart: Path.join(ws, "src/cart.ts")}
  end

  defp diff(old, new, path \\ "src/cart.ts"),
    do: %{"content" => [%{"type" => "diff", "path" => path, "oldText" => old, "newText" => new}]}

  defp chunk(old, new, more \\ %{}),
    do: Map.merge(%{"TargetContent" => old, "ReplacementContent" => new}, more)

  defp input(input, more \\ %{}), do: Map.merge(diff("x", "y"), Map.put(more, "rawInput", input))

  # The diff without its three header lines.
  defp body(%{"diffStr" => diff}),
    do: diff |> String.split("\n", parts: 4) |> List.last()

  test "one changed line shows with the lines around it", %{ws: ws, cart: file} do
    File.write!(file, Enum.map_join(1..9, &"line #{&1}\n"))

    assert EditDiff.fields(diff("line 5\n", "line five\n"), ws) == %{
             "additions" => 1,
             "deletions" => 1,
             "diffStr" => """
             diff --git a/src/cart.ts b/src/cart.ts
             --- a/src/cart.ts
             +++ b/src/cart.ts
             @@ -2,7 +2,7 @@
              line 2
              line 3
              line 4
             -line 5
             +line five
              line 6
              line 7
              line 8
             """
           }
  end

  test "part of a line shows as that line changed", %{ws: ws, cart: file} do
    File.write!(file, "const total = 0;\nreturn total;\n")

    assert body(EditDiff.fields(diff("= 0", "= 1"), ws)) ==
             "@@ -1,2 +1,2 @@\n-const total = 0;\n+const total = 1;\n return total;\n"
  end

  test "edits far apart are hunks of their own", %{ws: ws, cart: file} do
    File.write!(file, Enum.map_join(1..20, &"line #{&1}\n"))

    call =
      input(%{
        "ReplacementChunks" => [chunk("line 19\n", ""), chunk("line 1\n", "one\nand a half\n")]
      })

    assert %{"additions" => 2, "deletions" => 2} = fields = EditDiff.fields(call, ws)

    assert body(fields) == """
           @@ -1,4 +1,5 @@
           -line 1
           +one
           +and a half
            line 2
            line 3
            line 4
           @@ -16,5 +17,4 @@
            line 16
            line 17
            line 18
           -line 19
            line 20
           """
  end

  test "text the file holds more than once is placed by the lines it names", ctx do
    File.write!(ctx.cart, "a\nb\na\nb\na\n")

    assert EditDiff.fields(input(chunk("a", "x")), ctx.ws) == nil
    assert EditDiff.fields(input(chunk("a", "x", %{"StartLine" => 2})), ctx.ws) == nil

    third = "@@ -1,5 +1,5 @@\n a\n b\n-a\n+x\n b\n a\n"
    ranged = chunk("a", "x", %{"StartLine" => 2, "EndLine" => 4})
    assert body(EditDiff.fields(input(ranged), ctx.ws)) == third

    # The other spelling of each name, and a list of one.
    other = %{
      "target_content" => "a",
      "replacement_content" => "x",
      "start_line" => 3,
      "end_line" => 3
    }

    assert body(EditDiff.fields(input(other), ctx.ws)) == third
    assert body(EditDiff.fields(input(%{"replacement_chunks" => [other]}), ctx.ws)) == third

    # The line the call itself is announced at.
    at = &%{"locations" => [%{"path" => "src/cart.ts", "line" => &1}]}
    last = "@@ -2,4 +2,4 @@\n b\n a\n b\n-a\n+x\n"
    assert body(EditDiff.fields(input(chunk("a", "x"), at.(4)), ctx.ws)) == last
    assert EditDiff.fields(input(chunk("a", "x"), at.(0)), ctx.ws) == nil
    assert EditDiff.fields(input(chunk("a", "x"), at.(9)), ctx.ws) == nil
  end

  test "a new file is all added", %{ws: ws} do
    assert %{"additions" => 2, "deletions" => 0, "diffStr" => diff} =
             EditDiff.fields(diff(nil, "one\ntwo", "src/new.ts"), ws)

    assert diff == """
           diff --git a/src/new.ts b/src/new.ts
           --- /dev/null
           +++ b/src/new.ts
           @@ -0,0 +1,2 @@
           +one
           +two
           \\ No newline at end of file
           """
  end

  test "a path is quoted in the headers where git quotes it", %{ws: ws} do
    name = "a\tb\n+++ c.ts"
    File.write!(Path.join(ws, name), "one\n")
    quoted = ~S(a\tb\n+++ c.ts")

    assert %{"diffStr" => diff} = EditDiff.fields(diff("one\n", "1\n", name), ws)

    assert ~s(diff --git "a/#{quoted} "b/#{quoted}\n--- "a/#{quoted}\n+++ "b/#{quoted}\n) <>
             body(%{"diffStr" => diff}) == diff
  end

  test "line ends are not a change", %{ws: ws, cart: file} do
    File.write!(file, "one\r\ntwo\r\n")

    assert body(EditDiff.fields(diff("one\ntwo\n", "one\n2\n"), ws)) ==
             "@@ -1,2 +1,2 @@\n one\n-two\n+2\n"

    assert EditDiff.fields(diff("one\r\n", "one\n"), ws) == nil
  end

  test "an edit that is not placed has no diff", %{ws: ws, cart: file, tmp_dir: tmp} do
    File.write!(file, "one\ntwo\n")
    File.write!(Path.join(tmp, "outside.ts"), "one\n")
    File.write!(Path.join(ws, "logo.png"), <<0x89, "PNG", 0, "one\n">>)
    File.ln_s!(Path.join(tmp, "outside.ts"), Path.join(ws, "link.ts"))

    for call <- [
          diff("three\n", "3\n"),
          # Nothing says where text goes in a file that holds some already.
          diff("", "zero\n"),
          diff("one\n", "one\n"),
          diff("one\n", nil),
          diff("[Earlier output truncated]\n\none\n", "1\n"),
          diff("one\n", String.duplicate("x", 300 * 1024)),
          diff("one\n", String.duplicate("x", 70_000)),
          diff("one\n", "1\n", "link.ts"),
          diff("one\n", "1\n", "../outside.ts"),
          diff("one\n", "1\n", "logo.png"),
          diff("one\n", "1\n", "missing.ts"),
          # Both take the same line.
          input(%{"ReplacementChunks" => [chunk("one\ntwo", "1"), chunk("two", "2")]}),
          input(%{"ReplacementChunks" => [chunk("one", "1"), "two"]}),
          %{"content" => diff("one", "1")["content"] ++ diff("a", "b", "b.ts")["content"]},
          %{"content" => []},
          %{"title" => "Edit"}
        ],
        do: assert(EditDiff.fields(call, ws) == nil, inspect(call, printable_limit: 80))
  end

  test "a file past 1 MiB is not searched", %{ws: ws, cart: file} do
    File.write!(file, ["one\n", String.duplicate("x", 1024 * 1024)])
    assert EditDiff.fields(diff("one\n", "1\n"), ws) == nil
  end
end
