defmodule HalC2.YamlBlocksTest do
  # Skills whose description is a block scalar were listed as ">", or not at all.
  use ExUnit.Case, async: true

  alias HalC2.{Acp.Antigravity, Claude.Skills, YamlBlocks}

  defp read(yaml), do: yaml |> String.split("\n") |> YamlBlocks.collect()

  test "a folded text joins its lines, a literal one keeps them" do
    assert read("a: >\n  one\n  two\n\n  three\nb: x") ==
             [{0, "a", "one two\nthree\n"}, "b: x"]

    assert read("a: |\n  one\n    two\n\n  three\nb: x") ==
             [{0, "a", "one\n  two\n\nthree\n"}, "b: x"]
  end

  test "a line indented further keeps its line ends in a folded text" do
    assert read("a: >-\n  one\n    - two\n  three") == [{0, "a", "one\n  - two\nthree"}]
  end

  test "the spaces of an empty line past the indentation are text" do
    assert read("a: >-\n  one\n    \n  two") == [{0, "a", "one\n  \ntwo"}]
    assert read("a: |-\n  one\n    \n  two") == [{0, "a", "one\n  \ntwo"}]
    assert read("a: >\n  one\n\n    \n  two") == [{0, "a", "one\n\n  \ntwo\n"}]
    assert read("a: |\n  one\n    \n\nb: x") == [{0, "a", "one\n  \n"}, "b: x"]

    # Those up to it are not, nor any where nothing else says how deep the text is.
    assert read("a: >-\n  one\n \n  two") == [{0, "a", "one\ntwo"}]
    assert read("a: |\n   \nb: x") == [{0, "a", ""}, "b: x"]
  end

  test "the header says how the end is kept and how deep the text is" do
    assert [{0, "a", "one"}, "b: x"] = read("a: |-\n  one\n\nb: x")
    assert [{0, "a", "one\n\n"}, "b: x"] = read("a: |+\n  one\n\nb: x")
    assert [{0, "a", "  one\ntwo"}] = read("a: |2-\n    one\n  two")
    assert [{0, "a", "  one\ntwo"}] = read("a: |-2 # why\n    one\n  two")
    assert [{0, "a", ""}, "b: x"] = read("a: >\nb: x")
  end

  test "a key in the text is text, and a nested block says how far in it is" do
    assert read("a: |\n  b: >\n  c: d") == [{0, "a", "b: >\nc: d\n"}]
    assert read("m:\n  a: >-\n    one\n  b: x") == ["m:", {2, "a", "one"}, "  b: x"]
  end

  test "every other line stays as it is" do
    lines = ["", "# a: >", "a: > b", "a: '>'", "a:>", "  - x", "just words", "a: |x"]
    assert YamlBlocks.collect(lines) == lines
  end

  test "Windows line ends are no part of the text" do
    assert read("a: >-\r\n  one\r\n  two\r\nb: x") == [{0, "a", "one two"}, "b: x"]
  end

  for {form, shown} <- [
        {">", "Reviews a diff: bugs first."},
        {">-", "Reviews a diff: bugs first."},
        {"|", "Reviews a diff:\nbugs first."}
      ] do
    @skill "---\nname: review\ndescription: #{form}\n  Reviews a diff:\n  bugs first.\n" <>
             "metadata:\n  note: |\n    not a key\n---\nbody"

    test "a skill described with `#{form}` keeps its description in Claude's header" do
      assert {:ok, %{"name" => "review", "description" => description}} =
               Skills.frontmatter(@skill)

      assert String.trim(description) == unquote(shown)
    end

    @tag :tmp_dir
    test "a skill described with `#{form}` is listed for Antigravity", %{tmp_dir: dir} do
      path = Path.join([dir, ".agents", "skills", "review", "SKILL.md"])
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, @skill)

      assert {:ok, [%{"name" => "review", "description" => unquote(shown)}]} =
               Antigravity.skills(dir, dir)
    end
  end
end
