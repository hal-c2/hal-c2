defmodule HalC2.ComposerContextPropTest do
  @moduledoc """
  The check of a context a client hands in (`HalC2.ComposerContext.check/1`), around every
  limit of the contract (`packages/contracts/src/composerContext.ts`): a text one under its
  limit, at it or one over, written in letters of one and of two UTF-16 units and in
  characters JSON escapes, and records whose size as a whole is that near its limit.

  The promise: a context is refused exactly when something in it is over its limit, and the
  refusal names what is and the limit; one over its limit is refused whatever else rides
  along, wherever it stands among the records.

  And what a provider reads for a message that carries attachments
  (`HalC2.ComposerContext.for_provider/3`).
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.ComposerContext

  @max_context 16_000_000

  # {the kind, what a refusal calls it, the field, its limit, whether it is trimmed first}
  @limits [
    {"image", "An image", "attachmentId", 128, true},
    {"image", "An image", "name", 255, true},
    {"file", "A file", "mimeType", 100, true},
    {"terminal", "A terminal excerpt", "terminalId", 255, true},
    {"terminal", "A terminal excerpt", "terminalLabel", 255, true},
    {"terminal", "A terminal excerpt", "text", 64_000, false},
    {"terminal", "A terminal excerpt", "contextId", 128, true},
    {"terminal", "A terminal excerpt", "label", 200, false},
    {"element", "A picked element", "tagName", 255, true},
    {"element", "A picked element", "selector", 2_048, false},
    {"element", "A picked element", "htmlPreview", 8_000, false},
    {"element", "A picked element", "styles", 8_000, false},
    {"preview-annotation", "A preview annotation", "comment", 8_000, false},
    {"preview-annotation", "A preview annotation", "screenshotContextId", 128, true},
    {"review-comment", "A review comment", "sectionId", 255, true},
    {"review-comment", "A review comment", "filePath", 2_048, true},
    {"review-comment", "A review comment", "text", 16_000, false},
    {"review-comment", "A review comment", "diff", 32_000, false},
    {"review-comment", "A review comment", "fenceLanguage", 64, false},
    {"mention", "A mention", "path", 2_048, true},
    {"skill", "A skill", "name", 255, true},
    {"thread", "A thread", "title", 200, false},
    {"later-kind", "A context record", "label", 200, false}
  ]

  property "a field is refused exactly when it is over its limit, in words naming both",
    numtests: HalC2.Prop.numtests(400) do
    forall {limit, off, letters, pad, before, later} <-
             {oneof(@limits), integer(-1, 1), letters(), oneof(["", " ", "\n\t "]), others(),
              others()} do
      {kind, name, field, max, trimmed} = limit
      text = text(max + off, letters)
      text = if trimmed, do: pad <> text <> pad, else: text
      record = Map.put(%{"contextId" => "c1", "kind" => kind}, field, text)
      checked = check(before ++ [record] ++ later)

      expected =
        if off > 0,
          do: {:error, "#{name}'s #{field} can be at most #{thousands(max)} characters."},
          else: :ok

      when_fail(
        checked == expected,
        IO.inspect({limit, off, letters, checked}, label: "limit, off, letters, check/1")
      )
    end
  end

  # Excerpts of quotes, each written as two characters, with four of plain text after them
  # that take the whole one under its limit, to it or one over.
  property "a whole context is refused exactly when it is over its limit as JSON",
    numtests: HalC2.Prop.numtests(30) do
    # A list, as PropCheck prints a failing pair as a parallel run.
    forall [off, letters] <- [integer(-1, 1), non_empty(list(wide()))] do
      full = excerpt(String.duplicate("\"", 60_000))
      each = json_units(full) + 1
      count = div(@max_context, each) - 1
      # `[` and the last record's missing comma cancel `]`, so a record costs itself and one.
      left = @max_context + off - 1 - count * each - 4 * (json_units(excerpt("")) + 1)

      tail =
        for n <- 0..3,
            do: excerpt(text(div(left, 4) + if(n < rem(left, 4), do: 1, else: 0), letters))

      records = List.duplicate(full, count) ++ tail
      # Added up, with the full record measured once: to write all sixteen million characters
      # out for every case took the property past its minute.
      size = 1 + count * each + Enum.sum_by(tail, &(json_units(&1) + 1))
      checked = check(records)

      expected =
        if off > 0,
          do: {:error, "A message's context can be at most 16,000,000 characters."},
          else: :ok

      when_fail(
        size == @max_context + off and checked == expected,
        IO.inspect({off, letters, size, checked}, label: "off, letters, size, check/1")
      )
    end
  end

  # What a message says, in pieces: nothing, a link to one of its images, or something.
  property "a provider is asked to respond to what is attached exactly when nothing is said",
    numtests: HalC2.Prop.numtests(300) do
    forall {prefix, pieces, attached} <-
             {oneof(["", "Ultrathink:", "\n Ultrathink: "]), resize(4, list(piece())), boolean()} do
      attachments = if attached, do: [%{"id" => "a1", "type" => "image"}], else: []
      text = prefix <> Enum.map_join(pieces, "\n", &elem(&1, 1))
      silent = attached and Enum.all?(pieces, &(elem(&1, 0) == :nothing))
      read = ComposerContext.for_provider(text, nil, attachments)
      # As a thread imported from T3 Code has it: what was asked is the message's text.
      kept = ComposerContext.as_sent(read, attachments)

      when_fail(
        ComposerContext.wordless?(read) == silent and
          if(silent,
            do: String.trim(kept) == String.trim(prefix),
            else: read == ComposerContext.for_provider(text, nil) and kept == read
          ),
        IO.inspect({text, attached, read, kept},
          label: "text, attached, for_provider/3, as_sent/2"
        )
      )
    end
  end

  defp piece do
    oneof([
      {:nothing, oneof(["", "  ", "\n"])},
      {:nothing, "![shot.png](hal-c2-context://v1/image/ctx_i)"},
      {:words, oneof(["what is this?", "ultrathink", "[a.ts](hal-c2-context://v1/mention/m1)"])}
    ])
  end

  defp check(records), do: ComposerContext.check(%{"version" => 1, "records" => records})

  defp excerpt(text), do: %{"contextId" => "c1", "kind" => "terminal", "text" => text}

  # How long JavaScript's `JSON.stringify(value).length` is.
  defp json_units(value), do: value |> JSON.encode!() |> units()

  defp units(text), do: div(byte_size(:unicode.characters_to_binary(text, :utf8, :utf16)), 2)

  # `letters` over and over, `units` long in all.
  defp text(units, letters) do
    letters = Enum.join(letters)
    times = div(units, units(letters))
    String.duplicate(letters, times) <> String.duplicate("a", units - times * units(letters))
  end

  defp thousands(number) when number < 1_000, do: "#{number}"

  defp thousands(number),
    do: "#{div(number, 1_000)}," <> String.pad_leading("#{rem(number, 1_000)}", 3, "0")

  # One UTF-16 unit in two and in three bytes, and two units in four.
  defp wide, do: oneof(["a", "é", "€", "😀"])

  # Those, and what JSON writes as two characters and as six.
  defp letters, do: resize(8, non_empty(list(oneof([wide(), "\"", "\\", "\u0001"]))))

  # Records within every limit.
  defp others do
    resize(
      3,
      list(
        oneof([
          %{"contextId" => "o1", "kind" => "mention", "path" => "src/app.ts"},
          %{"contextId" => "o2", "kind" => "later-kind", "payload" => %{"a" => [1, nil, true]}},
          %{"contextId" => "o3", "kind" => "terminal", "text" => String.duplicate("😀", 32_000)}
        ])
      )
    )
  end
end
