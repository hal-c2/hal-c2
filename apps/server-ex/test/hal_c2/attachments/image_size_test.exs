defmodule HalC2.Attachments.ImageSizeTest do
  use ExUnit.Case, async: true

  alias HalC2.Attachments.ImageSize

  defp png(width, height),
    do: <<0x89, "PNG\r\n", 0x1A, "\n", 13::32, "IHDR", width::32, height::32, 8, 6, 0, 0, 0>>

  defp webp(chunk, data), do: <<"RIFF", 0::32, "WEBP", chunk::binary, 0::32, data::binary>>

  defp jpeg(segments, frame \\ 0xC0),
    do: <<0xFF, 0xD8, segments::binary, 0xFF, frame, 17::16, 8, 480::16, 640::16, 3>>

  defp exif(tiff), do: <<0xFF, 0xE1, byte_size(tiff) + 8::16, "Exif", 0, 0, tiff::binary>>

  defp turned(orientation),
    do: <<"MM", 42::16, 8::32, 1::16, 0x0112::16, 3::16, 1::32, orientation::16, 0::16>>

  test "reads the size each format writes" do
    assert ImageSize.parse(png(640, 480)) == {640, 480}

    for version <- ["GIF87a", "GIF89a"],
        do: assert(ImageSize.parse(version <> <<640::little-16, 480::little-16>>) == {640, 480})

    # The two high bits of a lossy WebP's sides are a scale, not part of the size.
    lossy = <<0::24, 0x9D, 0x01, 0x2A, 640 + 0x4000::little-16, 480::little-16>>
    assert ImageSize.parse(webp("VP8 ", lossy)) == {640, 480}

    lossless = <<0x2F, 639 + Bitwise.bsl(479, 14)::little-32>>
    assert ImageSize.parse(webp("VP8L", lossless)) == {640, 480}

    extended = <<0::32, 639::little-24, 479::little-24>>
    assert ImageSize.parse(webp("VP8X", extended)) == {640, 480}

    for frame <- [0xC0, 0xC1, 0xC2, 0xCF],
        do: assert(ImageSize.parse(jpeg("", frame)) == {640, 480})
  end

  test "walks past a JPEG's metadata, fill bytes and tables to its frame" do
    table = <<0xFF, 0xC4, 6::16, 1, 2, 3, 4>>
    fill = <<0xFF, 0xFF, 0xFF, 0xE0, 4::16, 0, 0>>
    assert ImageSize.parse(jpeg(table <> fill)) == {640, 480}
  end

  test "swaps a JPEG's sides when it is shown a quarter turn round" do
    for o <- 0..9 do
      size = if o in 5..8, do: {480, 640}, else: {640, 480}
      assert ImageSize.parse(jpeg(exif(turned(o)))) == size
    end

    little =
      <<"II", 42::little-16, 8::little-32, 1::little-16, 0x0112::little-16, 3::little-16,
        1::little-32, 6::little-16, 0::16>>

    assert ImageSize.parse(jpeg(exif(little))) == {480, 640}
  end

  test "Exif data that leads nowhere leaves the sides as they are stored" do
    past_the_end = <<"MM", 42::16, 0xFFFFFFFF::32, 1::16>>
    # The directory starts at the header itself, and says it has 19,789 entries.
    onto_itself = <<"MM", 42::16, 0::32, 1::16>>
    none = <<"MM", 42::16, 8::32, 0::16, 0x0112::16, 3::16, 1::32, 6::16, 0::16>>

    for tiff <- [past_the_end, onto_itself, none, "MM", ""],
        do: assert(ImageSize.parse(jpeg(exif(tiff))) == {640, 480})
  end

  test "a size no image has is none" do
    for {width, height} <- [{0, 480}, {640, 0}, {65_536, 1}, {0xFFFFFFFF, 0x80000000}],
        do: assert(ImageSize.parse(png(width, height)) == nil)

    assert ImageSize.parse(<<0xFF, 0xD8, 0xFF, 0xC0, 17::16, 8, 0::16, 640::16, 3>>) == nil
  end

  test "a damaged header gives no size" do
    frame = <<0xFF, 0xC0, 17::16, 8, 480::16, 640::16, 3>>

    for bytes <- [
          "",
          "words, and no picture",
          binary_part(png(640, 480), 0, 20),
          webp("VP9 ", <<0::128>>),
          # A length of 0 or 1 would point back at the segment itself.
          <<0xFF, 0xD8, 0xFF, 0xE0, 0::16, frame::binary>>,
          <<0xFF, 0xD8, 0xFF, 0xE0, 1::16, frame::binary>>,
          # Past the end.
          <<0xFF, 0xD8, 0xFF, 0xE0, 0xFFFF::16, frame::binary>>,
          # The picture starts, or ends, before any frame.
          <<0xFF, 0xD8, 0xFF, 0xDA, 4::16, 0, 0, frame::binary>>,
          <<0xFF, 0xD8, 0xFF, 0xD9, frame::binary>>,
          :binary.copy(<<0xFF>>, ImageSize.head_bytes())
        ],
        do: assert(ImageSize.parse(bytes) == nil)
  end
end
