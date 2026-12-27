defmodule HalC2.Acp.ClientTerminals.Output do
  @moduledoc """
  What a command of an ACP client terminal printed, its two streams in the order they
  were read: the newest `limit` bytes as whole characters, and how many there were in all.
  A character split over two reads of a stream is held back until the rest of it is read,
  so the other stream's bytes never land inside it.
  """

  alias HalC2.Orchestration.CommandTail

  # Small reads are joined up to this size, so a program that writes a byte at a time
  # costs no more memory than its output.
  @chunk 64 * 1024

  defstruct [:limit, total: 0, held: 0, full: :queue.new(), last: "", partial: %{}]

  @type t :: %__MODULE__{}

  @spec new(non_neg_integer) :: t
  def new(limit), do: %__MODULE__{limit: limit}

  @doc "Adds what was read from `stream`."
  @spec add(t, atom, binary) :: t
  def add(out, stream, data) do
    data = Map.get(out.partial, stream, "") <> data
    whole = byte_size(data) - unfinished(data)
    <<text::binary-size(^whole), partial::binary>> = data
    put(%{out | partial: Map.put(out.partial, stream, :binary.copy(partial))}, text)
  end

  @doc "No more is read: what is left of a character that never ended is shown as invalid."
  @spec close(t) :: t
  def close(out),
    do: Enum.reduce(out.partial, %{out | partial: %{}}, fn {_, bytes}, out -> put(out, bytes) end)

  @doc "The newest output, at most the limit."
  @spec text(t) :: String.t()
  def text(out), do: newest(out, out.limit)

  @doc "At most the last `bytes` of the output, from a whole character."
  @spec newest(t, non_neg_integer) :: String.t()
  def newest(out, bytes) do
    bytes = min(bytes, out.limit)
    out.last |> gather(byte_size(out.last), out.full, bytes) |> CommandTail.cut(bytes)
  end

  @doc "Whether output was dropped to stay within the limit."
  @spec truncated?(t) :: boolean
  def truncated?(out), do: out.total > out.limit

  defp gather(newer, size, full, bytes) when size < bytes do
    case :queue.out_r(full) do
      {{:value, chunk}, full} -> gather([chunk | newer], size + byte_size(chunk), full, bytes)
      {:empty, _} -> IO.iodata_to_binary(newer)
    end
  end

  defp gather(newer, _size, _full, _bytes), do: IO.iodata_to_binary(newer)

  defp put(out, ""), do: out

  defp put(out, bytes) do
    text = String.replace_invalid(bytes)
    out = %{out | last: out.last <> text, total: out.total + byte_size(text)}

    if byte_size(out.last) < @chunk,
      do: out,
      else:
        drop(%{
          out
          | full: :queue.in(out.last, out.full),
            held: out.held + byte_size(out.last),
            last: ""
        })
  end

  # The oldest chunk goes once the newer ones hold the limit by themselves.
  defp drop(out) do
    size = byte_size(:queue.get(out.full))

    if out.held - size >= out.limit and out.held > size,
      do: drop(%{out | full: :queue.drop(out.full), held: out.held - size}),
      else: out
  end

  # How many bytes at the end start a character whose other bytes were not read yet.
  defp unfinished(data) do
    Enum.find(1..min(3, byte_size(data))//1, 0, fn back ->
      rest = binary_part(data, byte_size(data) - back, back)
      match?({:incomplete, "", _}, :unicode.characters_to_binary(rest))
    end)
  end
end
