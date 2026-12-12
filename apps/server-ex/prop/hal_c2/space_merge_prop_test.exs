defmodule HalC2.SpaceMergePropTest do
  @moduledoc """
  The laws of `HalC2.Space.Merge`: an edit against unchanged words is the
  edit, no edit keeps the words, the same edit twice is the edit once, edits
  to different words both survive, and a merge that lands keeps every word
  neither side touched. A whole document (`merge_document/3`) keeps the same
  laws over its blocks, and within one block is the word merge. The module
  holds no state, so these are plain `forall`s.
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.Space.Merge

  # Short texts over a small word pool, so generated edits collide.
  defp word, do: elements(~w(the quick brown fox jumps over lazy dog ship it on friday))
  defp text, do: let(words <- resize(6, list(word())), do: Enum.join(words, " "))

  property "merging onto unchanged words is the proposed edit",
    numtests: HalC2.Prop.numtests(100),
    max_size: 20 do
    forall {base, proposed} <- {text(), text()} do
      Merge.merge(base, base, proposed) == {:ok, proposed}
    end
  end

  property "proposing no edit keeps the current words",
    numtests: HalC2.Prop.numtests(100),
    max_size: 20 do
    forall {base, current} <- {text(), text()} do
      Merge.merge(base, current, base) == {:ok, current}
    end
  end

  property "the same edit on both sides is that edit",
    numtests: HalC2.Prop.numtests(100),
    max_size: 20 do
    forall {base, edited} <- {text(), text()} do
      Merge.merge(base, edited, edited) == {:ok, edited}
    end
  end

  property "edits to different words both survive",
    numtests: HalC2.Prop.numtests(100),
    max_size: 20 do
    forall {first, second, a, b} <- {word(), word(), word(), word()} do
      base = "#{first} mid #{second}"
      current = "#{a} mid #{second}"
      proposed = "#{first} mid #{b}"

      Merge.merge(base, current, proposed) == {:ok, "#{a} mid #{b}"}
    end
  end

  # Whether a merge can land does not depend on which side is called
  # current. (What it lands on can: two insertions at one place both
  # survive, the current side's first, so the orders differ by design.)
  property "a merge conflicts from either side or neither",
    numtests: HalC2.Prop.numtests(100),
    max_size: 20 do
    forall {base, one, two} <- {text(), text(), text()} do
      Merge.merge(base, one, two) == :conflict == (Merge.merge(base, two, one) == :conflict)
    end
  end

  property "words both sides insert at one place both survive",
    numtests: HalC2.Prop.numtests(100),
    max_size: 20 do
    forall {a, b} <- {word(), word()} do
      # The same word from both sides is one edit, and lands once. (The tail
      # is no generated word, so no insertion is mistaken for it.)
      expected = if a == b, do: "#{a} tail", else: "#{a} #{b} tail"
      Merge.merge("tail", "#{a} tail", "#{b} tail") == {:ok, expected}
    end
  end

  property "words neither side touched survive a landed merge in order",
    numtests: HalC2.Prop.numtests(100),
    max_size: 20 do
    forall {base, one, two} <- {text(), text(), text()} do
      case Merge.merge(base, one, two) do
        :conflict ->
          true

        {:ok, merged} ->
          untouched = words(base) -- (changed(base, one) ++ changed(base, two))
          subsequence?(untouched, words(merged))
      end
    end
  end

  # Documents of a few such blocks, so generated edits collide in blocks too.
  defp doc, do: let(blocks <- resize(4, non_empty(list(text()))), do: Enum.join(blocks, "\n\n"))

  property "a document merge keeps the laws of an edit against no edit",
    numtests: HalC2.Prop.numtests(100),
    max_size: 20 do
    forall {base, edited} <- {doc(), doc()} do
      Merge.merge_document(base, base, edited) == {:ok, edited} and
        Merge.merge_document(base, edited, base) == {:ok, edited} and
        Merge.merge_document(base, edited, edited) == {:ok, edited}
    end
  end

  property "a document merge conflicts from either side or neither",
    numtests: HalC2.Prop.numtests(100),
    max_size: 20 do
    forall {base, one, two} <- {doc(), doc(), doc()} do
      Merge.merge_document(base, one, two) == :conflict ==
        (Merge.merge_document(base, two, one) == :conflict)
    end
  end

  property "a document of one block merges as its words do",
    numtests: HalC2.Prop.numtests(100),
    max_size: 20 do
    forall {base, one, two} <- {text(), text(), text()} do
      Merge.merge_document(base, one, two) == Merge.merge(base, one, two)
    end
  end

  property "edits to different blocks both survive",
    numtests: HalC2.Prop.numtests(100),
    max_size: 20 do
    forall {first, second, a, b} <- {text(), text(), text(), text()} do
      base = "#{first}\n\nmid\n\n#{second}"

      Merge.merge_document(base, "#{a}\n\nmid\n\n#{second}", "#{first}\n\nmid\n\n#{b}") ==
        {:ok, "#{a}\n\nmid\n\n#{b}"}
    end
  end

  property "words neither side touched survive a landed document merge in order",
    numtests: HalC2.Prop.numtests(100),
    max_size: 20 do
    forall {base, one, two} <- {doc(), doc(), doc()} do
      case Merge.merge_document(base, one, two) do
        :conflict ->
          true

        {:ok, merged} ->
          untouched = words(base) -- (changed(base, one) ++ changed(base, two))
          subsequence?(untouched, words(merged))
      end
    end
  end

  defp words(text), do: String.split(text)

  # The word tokens of `base` this side deleted or replaced (as a bag).
  defp changed(base, edited) do
    base
    |> Merge.tokens()
    |> List.myers_difference(Merge.tokens(edited))
    |> Enum.flat_map(fn
      {:del, tokens} -> Enum.reject(tokens, &(String.trim(&1) == ""))
      _ -> []
    end)
  end

  defp subsequence?([], _), do: true
  defp subsequence?(_, []), do: false
  defp subsequence?([h | t], [h | rest]), do: subsequence?(t, rest)
  defp subsequence?(want, [_ | rest]), do: subsequence?(want, rest)
end
