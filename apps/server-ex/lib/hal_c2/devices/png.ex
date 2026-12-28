defmodule HalC2.Devices.Png do
  @moduledoc """
  The picture in what a device's screen capture printed. Android's `screencap` runs over
  adb, and both can print warnings around the PNG, or a PNG cut short, and still succeed.
  """

  @signature <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A>>
  # Far above an uncompressed tablet screen.
  @max_bytes 32 * 1024 * 1024

  @doc "How much a capture may print, its PNG and what surrounds it."
  def max_bytes, do: @max_bytes

  @doc """
  The PNG in `output`: `{:ok, png}`, from its signature to the end of its `IEND` chunk with
  every chunk's checksum right, or `{:error, reason}` in words. It reads `output` once.
  """
  def extract(output) when byte_size(output) > @max_bytes,
    do: {:error, "the picture is larger than #{div(@max_bytes, 1024 * 1024)} MB"}

  def extract(output) do
    with {start, length} <- :binary.match(output, @signature),
         <<_::binary-size(^start), rest::binary>> = output,
         <<_::binary-size(^length), chunks::binary>> = rest,
         {:ok, size} <- chunks(chunks, length, :header) do
      {:ok, binary_part(rest, 0, size)}
    else
      :nomatch -> {:error, "there was no picture in the output"}
      :error -> {:error, "the picture was incomplete"}
    end
  end

  # `next` is what must come: the header first, then a picture's data before its end.
  defp chunks(<<length::32, tagged::binary-size(length + 4), crc::32, rest::binary>>, size, next) do
    size = size + length + 12
    <<type::binary-size(4), _::binary>> = tagged

    cond do
      :erlang.crc32(tagged) != crc -> :error
      type == "IHDR" and next == :header and length == 13 -> chunks(rest, size, :data)
      next == :header -> :error
      type == "IEND" -> if next == :end and length == 0, do: {:ok, size}, else: :error
      type == "IDAT" -> chunks(rest, size, :end)
      true -> chunks(rest, size, next)
    end
  end

  defp chunks(_cut_short, _size, _next), do: :error
end
