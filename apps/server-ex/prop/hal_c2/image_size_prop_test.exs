defmodule HalC2.ImageSizePropTest do
  @moduledoc """
  Damaged and hostile image headers (`HalC2.Attachments.ImageSize`). An image of each
  format is written with a known size and then harmed: cut short, bytes of it written
  over, bytes put in or taken out, its lengths and offsets set to the values that lead a
  reader astray, or no image at all.

  The promise: an unharmed image gives its size; any other bytes give a size an image can
  have or none, never a crash; and reading ends after a bounded amount of work, however
  the header's lengths and offsets are made to run on or point back.
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.Attachments.ImageSize

  @moduletag timeout: :infinity

  # What reading a whole head may cost, in reductions. A head of nothing but the smallest
  # segments, or Exif entries, takes the most.
  @most_work 1_000_000

  property "an image gives its size, and a turned photo its sides swapped",
    numtests: HalC2.Prop.numtests(300) do
    forall {format, width, height, segments, orientation} <-
             {format(), side(), side(), list(segment()), integer(0, 9)} do
      size =
        if format == :jpeg and orientation in 5..8, do: {height, width}, else: {width, height}

      ImageSize.parse(image(format, width, height, segments, orientation)) == size
    end
  end

  property "harmed bytes give a possible size or none, in bounded work",
    numtests: HalC2.Prop.numtests(2_000) do
    forall {format, width, height, segments, orientation, harms} <-
             {format(), side(), side(), list(segment()), integer(0, 9), list(harm())} do
      bytes = Enum.reduce(harms, image(format, width, height, segments, orientation), &harm/2)
      bounded?(bytes)
    end
  end

  property "bytes made of a JPEG's own parts end too, up to all that is read",
    numtests: HalC2.Prop.numtests(100) do
    forall {part, exif?} <- {non_empty(list(part())), boolean()} do
      part = IO.iodata_to_binary(part)
      front = if exif?, do: <<0xFF, 0xD8, 0xFF, 0xE1, 0xFFFF::16, "Exif", 0, 0>>, else: "\xFF\xD8"
      copies = div(ImageSize.head_bytes(), byte_size(part))
      bounded?(front <> :binary.copy(part, copies))
    end
  end

  defp bounded?(bytes) do
    {:reductions, before} = Process.info(self(), :reductions)
    size = ImageSize.parse(bytes)
    {:reductions, later} = Process.info(self(), :reductions)

    possible? =
      case size do
        nil -> true
        {width, height} -> width in 1..65_535 and height in 1..65_535
      end

    (possible? and later - before < @most_work)
    |> when_fail(IO.inspect({size, later - before}, label: "size and work"))
  end

  defp format, do: oneof([:png, :gif, :lossy, :lossless, :extended, :jpeg, :jpeg])
  # A lossy WebP has the fewest bits for a side.
  defp side, do: integer(1, 16_383)
  defp segment, do: {oneof([0xE0, 0xE2, 0xED, 0xFE, 0xDB, 0xC4]), resize(20, binary())}

  defp part do
    oneof([
      <<0xFF>>,
      <<0xFF, 0xD0>>,
      <<0xFF, 0xE0, 2::16>>,
      <<0xFF, 0xE1, 8::16, "Exif", 0, 0>>,
      <<"MM", 42::16, 8::32, 0xFFFF::16>>,
      <<0x0113::16, 3::16, 1::32, 6::16, 0::16>>,
      <<0::96>>,
      non_empty(resize(4, binary()))
    ])
  end

  defp harm do
    # Places near the front, where the lengths and offsets are.
    at = integer(0, 80)

    oneof([
      {:cut, at},
      {:write, at, non_empty(resize(4, binary()))},
      {:write, at, oneof([<<0::16>>, <<1::16>>, <<0xFFFF::16>>, <<0::32>>, <<0xFFFFFFFF::32>>])},
      {:write, at, <<0x80000000::32>>},
      {:put_in, at, non_empty(resize(8, binary()))},
      {:take_out, at, integer(1, 8)}
    ])
  end

  defp harm({:cut, at}, bytes), do: binary_part(bytes, 0, min(at, byte_size(bytes)))
  defp harm({:write, at, new}, bytes), do: splice(bytes, at, byte_size(new), new)
  defp harm({:put_in, at, new}, bytes), do: splice(bytes, at, 0, new)
  defp harm({:take_out, at, count}, bytes), do: splice(bytes, at, count, "")

  defp splice(bytes, at, drop, new) do
    at = min(at, byte_size(bytes))
    rest = min(at + drop, byte_size(bytes))
    binary_part(bytes, 0, at) <> new <> binary_part(bytes, rest, byte_size(bytes) - rest)
  end

  defp image(:png, w, h, _, _),
    do: <<0x89, "PNG\r\n", 0x1A, "\n", 13::32, "IHDR", w::32, h::32, 8>>

  defp image(:gif, w, h, _, _), do: <<"GIF89a", w::little-16, h::little-16, 0>>

  defp image(:lossy, w, h, _, _),
    do: webp("VP8 ", <<0::24, 0x9D, 0x01, 0x2A, w::little-16, h::little-16>>)

  defp image(:lossless, w, h, _, _),
    do: webp("VP8L", <<0x2F, w - 1 + (h - 1) * 16_384::little-32>>)

  defp image(:extended, w, h, _, _),
    do: webp("VP8X", <<0::32, w - 1::little-24, h - 1::little-24>>)

  defp image(:jpeg, w, h, segments, orientation) do
    tiff = <<"MM", 42::16, 8::32, 1::16, 0x0112::16, 3::16, 1::32, orientation::16, 0::16>>

    segments =
      for {marker, body} <- [{0xE1, "Exif" <> <<0, 0>> <> tiff} | segments],
          into: "",
          do: <<0xFF, marker, byte_size(body) + 2::16, body::binary>>

    <<0xFF, 0xD8, segments::binary, 0xFF, 0xC0, 17::16, 8, h::16, w::16, 3>>
  end

  defp webp(chunk, data), do: <<"RIFF", 0::32, "WEBP", chunk::binary, 0::32, data::binary>>
end
