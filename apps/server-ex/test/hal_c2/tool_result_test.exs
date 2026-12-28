defmodule HalC2.ToolResultTest do
  use ExUnit.Case, async: true

  alias HalC2.Orchestration.ToolResult

  defp long(char, bytes), do: String.duplicate(char, div(bytes, byte_size(char)))

  test "a structured result that fits is its JSON, whole" do
    result = %{"hits" => [%{"name" => "a", "rank" => 1}], "next" => nil}
    assert JSON.decode!(ToolResult.text(result)) == result

    # Exactly at the limit too.
    result = %{"body" => String.duplicate("x", ToolResult.limit() - 11)}
    assert byte_size(ToolResult.text(result)) == ToolResult.limit()
    assert JSON.decode!(ToolResult.text(result)) == result
  end

  # Regression: the JSON of a result past the limit was cut to its last 256 KiB, a
  # fragment nothing can read.
  test "a structured list past the limit is JSON that says how many it left out" do
    rows = for n <- 1..20_000, do: %{"n" => n, "name" => "row #{n}"}
    text = ToolResult.text(%{"rows" => rows})

    assert byte_size(text) <= ToolResult.limit()
    # Most of the room is used.
    assert byte_size(text) > ToolResult.limit() * 0.9
    assert %{"rows" => kept} = JSON.decode!(text)
    assert {kept, [note]} = Enum.split(kept, -1)
    # The last row there was any room for may itself be cut.
    assert Enum.drop(kept, -1) == Enum.take(rows, length(kept) - 1)
    assert note == "… (#{20_000 - length(kept)} more)"
  end

  test "a structured result with one long text keeps its start and says how much is gone" do
    # Two bytes a character in the text, and six in JSON.
    for char <- ["x", "é", <<1>>, "\""] do
      body = long(char, 600_000)
      text = ToolResult.text(%{"body" => body})
      assert byte_size(text) <= ToolResult.limit()
      assert %{"body" => cut} = JSON.decode!(text)
      assert [start, more] = String.split(cut, "… (")
      assert start != "" and String.starts_with?(body, start)
      assert more == "#{byte_size(body) - byte_size(start)} more bytes)"
    end
  end

  test "any shape past the limit stays JSON within it" do
    deep = Enum.reduce(1..2_000, long("x", 300_000), fn _, inner -> %{"in" => [inner]} end)
    wide = Map.new(1..40_000, &{"key #{&1}", &1})

    for result <- [
          deep,
          wide,
          %{long("k", 300_000) => 1},
          [[long("é", 200_000)], long("z", 200_000), 1],
          List.duplicate([], 200_000),
          List.duplicate(1.5, 100_000)
        ] do
      text = ToolResult.text(result)
      assert byte_size(text) <= ToolResult.limit()
      assert text =~ "more"
      assert {:ok, _} = JSON.decode(text)
    end
  end

  test "text past the limit keeps its end, as a command's output does" do
    assert ToolResult.text(nil) == ""
    printed = long("x", 300_000) <> "the end"
    assert ToolResult.text(printed) == binary_part(printed, 300_007, -ToolResult.limit())

    blocks = [%{"type" => "text", "text" => printed}, %{"type" => "image", "id" => "a"}]
    assert ToolResult.text(blocks) == ToolResult.text(printed)
  end
end
