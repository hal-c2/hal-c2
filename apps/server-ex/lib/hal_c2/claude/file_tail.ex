defmodule HalC2.Claude.FileTail do
  @moduledoc """
  Follows a text file another program writes: each `read/1` gives what was added since the
  last one, always whole characters.

  A file that got shorter, or was replaced, is read again from its start. A reader more
  than `most/0` bytes behind skips to the last of them, on a line of its own. Each read
  is bounded by that too, so a file that grows without end costs no more than one that
  does not. A file emptied and written up to or past the size last read between two reads looks
  like one that grew: nothing on disk tells them apart.

  `lines/1` follows a file whose every line counts, such as a transcript: it skips nothing
  to catch up. A reader keeps to one of the two.
  """

  @most 256 * 1024
  # Upstream's bound on one read of a transcript.
  @longest 512 * 1024

  @type t :: %{
          path: Path.t(),
          at: non_neg_integer,
          inode: term,
          held: binary,
          skipping: boolean
        }

  @doc "The most bytes one read takes."
  def most, do: @most

  @doc "A reader at the start of the file at `path`."
  @spec new(Path.t()) :: t
  def new(path), do: %{path: path, at: 0, inode: nil, held: "", skipping: false}

  @doc "The longest line `lines/1` gives, its end included."
  def longest, do: @longest

  @doc """
  The next whole lines of the file, in order and without their ends, and the reader after
  them. One call reads `longest/0` bytes at most: the reader is at the end of what there is
  once a call gives no line and leaves it as it was. A last line still being written waits
  for its end; one longer than `longest/0` is passed over.
  """
  @spec lines(t) :: {[binary], t}
  def lines(tail) do
    with {size, tail} when size > tail.at <- found(tail),
         {:ok, bytes} <- bytes(tail.path, tail.at, min(size - tail.at, @longest)) do
      whole_lines(bytes, tail)
    else
      {_size, tail} -> {[], tail}
      _ -> {[], tail}
    end
  end

  defp whole_lines(bytes, tail) do
    case bytes |> :binary.split("\n", [:global]) |> Enum.split(-1) do
      {[], _} when tail.skipping or byte_size(bytes) == @longest ->
        {[], %{tail | at: tail.at + byte_size(bytes), skipping: true}}

      {[], _} ->
        {[], tail}

      {lines, [rest]} ->
        lines = if tail.skipping, do: tl(lines), else: lines
        {lines, %{tail | at: tail.at + byte_size(bytes) - byte_size(rest), skipping: false}}
    end
  end

  @doc """
  What the file gained since the last read, as valid text, and the reader after it. A file
  that cannot be read has gained nothing.
  """
  @spec read(t) :: {String.t(), t}
  def read(tail) do
    case found(tail) do
      {size, tail} -> added(tail, size)
      nil -> {"", tail}
    end
  end

  # The size of the file, and the reader where it goes on: at the start of a new one.
  defp found(tail) do
    # Never through a link, and never a pipe, which would hold the reader up.
    case File.lstat(tail.path) do
      {:ok, %{type: :regular, size: size, inode: inode}} ->
        same? = tail.inode in [nil, inode] and size >= tail.at
        tail = if same?, do: tail, else: Map.merge(tail, %{at: 0, held: "", skipping: false})
        {size, %{tail | inode: inode}}

      _ ->
        nil
    end
  end

  defp added(%{at: at} = tail, size) when size == at, do: {"", tail}

  defp added(%{at: at} = tail, size) do
    from = max(at, size - @most)

    case bytes(tail.path, from, size - from) do
      {:ok, bytes} ->
        at_end = from + byte_size(bytes)

        # What was skipped must not join two unrelated lines.
        {before, bytes} =
          if from > at,
            do: {if(at > 0, do: "\n", else: ""), from_character(bytes)},
            else: {"", tail.held <> bytes}

        {whole, held} = whole(bytes)
        {before <> String.replace_invalid(whole), %{tail | at: at_end, held: held}}

      :error ->
        {"", tail}
    end
  end

  # Up to `count` bytes at `from`, of a regular file its caller just found.
  defp bytes(path, from, count) do
    with {:ok, file} <- :file.open(path, [:read, :raw, :binary]) do
      read = :file.pread(file, from, count)
      :file.close(file)
      with {:ok, <<_, _::binary>> = bytes} <- read, do: {:ok, bytes}, else: (_ -> :error)
    else
      _ -> :error
    end
  end

  defp from_character(<<byte, rest::binary>>) when byte in 0x80..0xBF, do: from_character(rest)
  defp from_character(bytes), do: bytes

  # `bytes` without a last character still being written, and that character's bytes.
  defp whole(bytes) do
    size = byte_size(bytes)

    held =
      Enum.find(1..min(3, size)//1, 0, fn back ->
        last = binary_part(bytes, size - back, back)
        match?({:incomplete, "", _}, :unicode.characters_to_binary(last))
      end)

    {binary_part(bytes, 0, size - held), binary_part(bytes, size - held, held)}
  end
end
