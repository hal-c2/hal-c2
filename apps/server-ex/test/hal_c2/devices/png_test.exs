defmodule HalC2.Devices.PngTest do
  use ExUnit.Case, async: true

  alias HalC2.Devices.Png

  @signature <<0x89, "PNG\r\n", 0x1A, "\n">>
  @cut "the picture was incomplete"

  test "a picture comes out whole from the warnings around it" do
    assert Png.extract(png()) == {:ok, png()}
    assert Png.extract("[Warning] Multiple displays\n" <> png() <> "\nadb: bye") == {:ok, png()}
  end

  test "output without a picture says so" do
    assert Png.extract("") == {:error, "there was no picture in the output"}
    assert Png.extract("error: no device") == {:error, "there was no picture in the output"}
  end

  test "a picture cut anywhere is incomplete" do
    for size <- 8..(byte_size(png()) - 1),
        do: assert(Png.extract(binary_part(png(), 0, size)) == {:error, @cut})
  end

  test "a picture with a changed byte, no data or no header is incomplete" do
    <<head::binary-size(45), byte, tail::binary>> = png()
    assert Png.extract(<<head::binary, Bitwise.bxor(byte, 1), tail::binary>>) == {:error, @cut}

    assert Png.extract(@signature <> header() <> chunk("IEND", "")) == {:error, @cut}
    assert Png.extract(@signature <> chunk("IDAT", "x") <> chunk("IEND", "")) == {:error, @cut}
  end

  test "a picture over the limit is refused" do
    huge = png() <> :binary.copy("x", Png.max_bytes())
    assert Png.extract(huge) == {:error, "the picture is larger than 32 MB"}
  end

  defp png, do: @signature <> header() <> chunk("IDAT", "pixels") <> chunk("IEND", "")
  defp header, do: chunk("IHDR", <<1::32, 1::32, 1, 0, 0, 0, 0>>)

  defp chunk(type, data),
    do: <<byte_size(data)::32, type::binary, data::binary, :erlang.crc32(type <> data)::32>>
end
