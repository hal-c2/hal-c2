defmodule HalC2.Space.SlidesTest do
  # `HalC2.Space.Slides` reads a Markdown file as a deck and writes it back as it was. The
  # newlines a text ends with are its caller's (`HalC2.Space.Files`), so they are not
  # compared here.
  use ExUnit.Case, async: true

  alias HalC2.Space.Slides

  defp none(_id), do: false

  defp slides(text, image? \\ &none/1), do: text |> Slides.read(image?) |> elem(1)
  defp titles(text), do: text |> slides() |> Enum.map(& &1["title"])

  defp back(text, image? \\ &none/1) do
    {around, slides} = Slides.read(text, image?)
    Slides.write(around, slides)
  end

  test "slides are the parts between the --- lines, titled by their first heading" do
    text = "# Launch\n\nWe ship.\n\n---\n\n## Why\n\n- faster\n- smaller\n\n---\n\nNo heading"

    assert [
             %{"title" => "Launch", "body" => "We ship."},
             %{"title" => "Why", "body" => "- faster\n- smaller", "form" => %{"open" => "## "}},
             %{"title" => "", "body" => "No heading"}
           ] = slides(text)

    assert back(text) == text
  end

  test "a line of dashes in code, a comment or a collapsed section breaks nothing" do
    for text <- [
          "# A\n\n```yaml\na: 1\n---\nb: 2\n```",
          "# A\n\n<!--\n\n---\n\n-->",
          "# A\n\n<details>\n<summary>More</summary>\n\nx\n\n---\n\ny\n\n</details>"
        ] do
      assert ["A"] = titles(text)
      assert back(text) == text
    end
  end

  test "a line of dashes under text is that heading's underline" do
    text = "Launch\n---\n\nWe ship.\n\n---\n\nWhy\n===\n\nIt is time."
    assert ["Launch", "Why"] = titles(text)
    assert ["We ship.", "It is time."] = text |> slides() |> Enum.map(& &1["body"])
    assert back(text) == text
  end

  test "front matter on top is kept above the slides" do
    text = "---\ntheme: dark\n---\n\n# Launch\n\n---\n\n# Why"
    assert {%{"head" => "---\ntheme: dark\n---\n\n"}, [_, _]} = Slides.read(text, &none/1)
    assert ["Launch", "Why"] = titles(text)
    assert back(text) == text
  end

  test "a --- on top with a blank line under it starts a second slide" do
    text = "---\n\n# Launch\n\n---\n\n# Why"
    assert ["", "Launch", "Why"] = titles(text)
    assert back(text) == text
    assert ["", "Launch"] = titles("---\n# Launch")
  end

  test "other rules break no slide, dashes in any length do" do
    assert ["A"] = titles("# A\n\n***\n\nb\n\n- - -\n\nc")
    assert ["A", "B"] = titles("# A\n\n------\n\n# B")
  end

  test "what the file writes its own way comes back" do
    for text <- [
          "# A\n---\n# B",
          "# A\n\n\n-----  \n\n\n\n# B ##\n\n\n\nbody  ",
          "\n\n# A\n\n---\n\n---\n\n# B",
          "# A\n\n---",
          "#   A   \nright under\n\n---\n   # B",
          "a\n\n---\n\n---\n\n---\n\nb",
          "# \n\nbody",
          "\ttab\n\n---\n\n    code",
          "# A\n  \n---\n \t\n# B\n  "
        ] do
      assert String.trim_trailing(back(text), "\n") == text
    end
  end

  test "a slide's last line names its image when the Space has it" do
    text = "# A\n\nbody\n\n![A cat](space-image:i1)\n\n---\n\n![](space-image:i1)"

    assert [
             %{"body" => "body", "imageId" => "i1", "form" => %{"alt" => "A cat"}},
             %{"body" => "", "imageId" => "i1"}
           ] = slides(text, &(&1 == "i1"))

    assert back(text, &(&1 == "i1")) == text
    assert [%{"body" => "body\n\n![A cat](space-image:i1)"} = slide, _] = slides(text)
    refute slide["imageId"]
    assert back(text) == text
  end

  test "an empty file has no slides, and no slides are an empty file" do
    assert {_, []} = Slides.read("", &none/1)
    assert {_, []} = Slides.read("\n \n", &none/1)
    assert Slides.write(%{}, []) == ""
  end

  test "a new slide is written the usual way" do
    slides = [%{"title" => "A", "body" => ""}, %{"title" => "", "body" => "b\r\nc"}]
    assert Slides.write(%{}, slides) == "# A\n\n---\n\nb\nc"

    assert Slides.write(%{}, [%{"title" => "two\nlines", "body" => "x", "imageId" => "i"}]) ==
             "# two lines\n\nx\n\n![](space-image:i)"
  end

  test "a deck is called by its first heading" do
    assert Slides.title(slides("intro\n\n---\n\ntext\n\n## Why ##\n\n---\n\n# Last")) == "Why"
    assert Slides.title(slides("intro\n\n---\n\nmore")) == nil
  end

  test "apart keeps a blank line above the ---" do
    [_, tight] = slides("# A\n---\n# B")
    assert tight["form"]["gap"] == "\n---\n"
    assert Slides.apart(tight) == %{"gap" => "\n\n---\n"}
    assert Slides.apart(%{"title" => "B"}) == nil
  end
end
