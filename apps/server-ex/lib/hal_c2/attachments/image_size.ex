defmodule HalC2.Attachments.ImageSize do
  @moduledoc """
  The size an image is shown at, from the start of its file: PNG, GIF, WebP and JPEG,
  told by their bytes. A JPEG a quarter turn round by its Exif orientation has its sides
  swapped. Bytes that give no size, or one no image has, answer `nil`: the size is a help
  for laying a page out, and never a reason to refuse an image.
  """

  import Bitwise

  # What is read of a file. A JPEG's metadata comes before its size, and a camera's
  # thumbnail and colour profile fit in this.
  @head_bytes 256 * 1024
  # The most a JPEG or GIF can say. A PNG or WebP that says more is taken as damaged.
  @max_side 65_535

  # The frames a JPEG can hold; the three left out are tables, not frames.
  @jpeg_frames Enum.to_list(0xC0..0xCF) -- [0xC4, 0xC8, 0xCC]
  @jpeg_bare [0x01 | Enum.to_list(0xD0..0xD7)]
  # Nothing past these can be a frame's header: a stuffed byte, a second start, the
  # end, and the picture itself.
  @jpeg_ends [0x00, 0xD8, 0xD9, 0xDA]
  @orientation 0x0112

  @doc "How much of a file `parse/1` wants."
  def head_bytes, do: @head_bytes

  @doc "`{width, height}` of the image whose first bytes are `head`, or `nil`."
  def parse(<<0x89, "PNG\r\n", 0x1A, "\n", _::32, "IHDR", width::32, height::32, _::binary>>),
    do: size(width, height)

  def parse(<<"GIF8", v, "a", width::little-16, height::little-16, _::binary>>) when v in ~c"79",
    do: size(width, height)

  def parse(<<"RIFF", _::32, "WEBP", chunk::binary-4, _::32, data::binary>>),
    do: webp(chunk, data)

  def parse(<<0xFF, 0xD8, rest::binary>>), do: jpeg(rest, false)
  def parse(_head), do: nil

  # The two highest bits of a side ask for scaling, which no viewer does.
  defp webp("VP8 ", <<_::24, 0x9D, 0x01, 0x2A, width::little-16, height::little-16, _::binary>>),
    do: size(width &&& 0x3FFF, height &&& 0x3FFF)

  defp webp("VP8L", <<0x2F, bits::little-32, _::binary>>),
    do: size((bits &&& 0x3FFF) + 1, (bits >>> 14 &&& 0x3FFF) + 1)

  defp webp("VP8X", <<_::32, width::little-24, height::little-24, _::binary>>),
    do: size(width + 1, height + 1)

  defp webp(_chunk, _data), do: nil

  # Every step takes bytes off the front, so a length that is wrong ends the walk.
  defp jpeg(<<0xFF, rest::binary>>, turned?), do: marker(rest, turned?)
  defp jpeg(_rest, _turned?), do: nil

  defp marker(<<0xFF, rest::binary>>, turned?), do: marker(rest, turned?)
  defp marker(<<m, rest::binary>>, turned?) when m in @jpeg_bare, do: jpeg(rest, turned?)
  defp marker(<<m, _::binary>>, _turned?) when m in @jpeg_ends, do: nil

  defp marker(<<m, length::16, _precision, height::16, width::16, _::binary>>, turned?)
       when m in @jpeg_frames and length >= 8,
       do: if(turned?, do: size(height, width), else: size(width, height))

  defp marker(<<m, length::16, rest::binary>>, turned?) when m not in @jpeg_frames do
    body = length - 2

    case rest do
      <<segment::binary-size(^body), rest::binary>> ->
        jpeg(rest, turned? or (m == 0xE1 and quarter_turn?(segment)))

      _ ->
        nil
    end
  end

  defp marker(_rest, _turned?), do: nil

  # Whether an Exif segment says the picture is shown on its side (orientations 5 to 8).
  defp quarter_turn?(<<"Exif", 0, _, tiff::binary>>) do
    case tiff do
      <<"II", 42::little-16, at::little-32, _::binary>> -> quarter_turn?(tiff, at, :little)
      <<"MM", 42::16, at::32, _::binary>> -> quarter_turn?(tiff, at, :big)
      _ -> false
    end
  end

  defp quarter_turn?(_segment), do: false

  defp quarter_turn?(tiff, at, endian) do
    number = &:binary.decode_unsigned(&1, endian)

    case tiff do
      <<_::binary-size(^at), count::binary-2, entries::binary>> ->
        for(<<tag::binary-2, _::binary-6, value::binary-2, _::16 <- entries>>, do: {tag, value})
        |> Enum.take(number.(count))
        |> Enum.any?(fn {tag, value} ->
          number.(tag) == @orientation and number.(value) in 5..8
        end)

      _ ->
        false
    end
  end

  defp size(width, height) when width in 1..@max_side and height in 1..@max_side,
    do: {width, height}

  defp size(_width, _height), do: nil
end
