defmodule HalC2.Attachments.PdfPages do
  @moduledoc """
  How many pages a PDF has, from its bytes, for a provider that limits them
  (`HalC2.Claude.ConversationLoad`).

  The count is of the distinct page objects the file holds, in the open or in its
  object streams. That is never fewer than a reader shows (an edited file may still
  hold pages it dropped), and it must cover the count the file's own page tree gives.
  Anything else is `:unknown`: a file that is no PDF or is cut short, an encrypted one,
  page objects this cannot see. No page is read, and object streams are expanded to at
  most 32 MiB in all, so an untrusted file costs no more than its size says.
  """

  @max_expanded 32 * 1024 * 1024
  # An object stream's list of the objects in it.
  @max_index 1024 * 1024

  @spec count(binary) :: {:ok, pos_integer} | :unknown
  def count(<<"%PDF-", _::binary>> = bytes) do
    tail = binary_part(bytes, byte_size(bytes), -min(byte_size(bytes), 1024))

    with true <- has?(tail, "startxref") and has?(tail, "%%EOF"),
         false <- has?(bytes, "/Encrypt"),
         %{catalog: true, count: count, pages: pages} <-
           objects(bytes, 0, %{catalog: false, count: 0, pages: MapSet.new(), expanded: 0}),
         true <- count in 1..MapSet.size(pages)//1 do
      {:ok, MapSet.size(pages)}
    else
      _ -> :unknown
    end
  catch
    :unknown -> :unknown
  end

  def count(_bytes), do: :unknown

  defp has?(bytes, word), do: :binary.match(bytes, word) != :nomatch

  # Every "<number> <generation> obj" from `at` on. The word on its own is passed over
  # before any end is looked for: a file full of them would be read again from each one.
  defp objects(bytes, at, seen) do
    case match(bytes, " obj", at) do
      nil ->
        seen

      {found, 4} ->
        case number(bytes, found) do
          nil -> objects(bytes, found + 4, seen)
          number -> object_from(bytes, found + 4, number, seen)
        end
    end
  end

  # The object whose content starts at `at`, then the rest. What a stream holds is stepped
  # over. One with no end may be a page: the count is not known.
  defp object_from(bytes, at, number, seen) do
    case match(bytes, ["endobj", "stream"], at) do
      nil ->
        throw(:unknown)

      {stop, length} ->
        dict = binary_part(bytes, at, stop - at)

        if binary_part(bytes, stop, length) == "endobj" do
          objects(bytes, stop + length, object(seen, number, dict))
        else
          {finish, 9} = match(bytes, "endstream", stop + length) || throw(:unknown)
          data = binary_part(bytes, stop + length, finish - stop - length)

          seen =
            if dict =~ ~r"/Type\s*/ObjStm\b", do: packed(seen, dict, data), else: seen

          objects(bytes, finish + 9, seen)
        end
    end
  end

  defp match(bytes, words, from) do
    case :binary.match(bytes, words, scope: {from, byte_size(bytes) - from}) do
      :nomatch -> nil
      found -> found
    end
  end

  # The object number before the " obj" at `at`.
  defp number(bytes, at) do
    before = binary_part(bytes, at, -min(at, 24))

    case Regex.run(~r/(\d{1,10})\s+\d{1,5}$/, before) do
      [_, number] -> String.to_integer(number)
      nil -> nil
    end
  end

  defp object(seen, number, dict) do
    cond do
      dict =~ ~r"/Type\s*/Page(?![^\s/<>\[\]()%])" ->
        %{seen | pages: MapSet.put(seen.pages, number)}

      dict =~ ~r"/Type\s*/Pages(?![^\s/<>\[\]()%])" ->
        # A count kept in an object of its own ("5 0 R") is not followed.
        case Regex.run(~r"/Count\s+(\d{1,9})(?!\d)(\s+\d+\s+R)?", dict) do
          [_, count] -> %{seen | count: max(seen.count, String.to_integer(count))}
          _ -> throw(:unknown)
        end

      dict =~ ~r"/Type\s*/Catalog(?![^\s/<>\[\]()%])" ->
        %{seen | catalog: true}

      true ->
        seen
    end
  end

  # The objects of an object stream: an index of number and offset pairs, then, from
  # `/First` on, the objects.
  defp packed(seen, dict, data) do
    first = value(dict, "First")
    data = expand(dict, data, @max_expanded - seen.expanded)
    if first > min(byte_size(data), @max_index), do: throw(:unknown)

    index =
      ~r/\d{1,10}/
      |> Regex.scan(binary_part(data, 0, first))
      |> Enum.map(fn [digits] -> String.to_integer(digits) end)
      |> Enum.chunk_every(2, 2, :discard)

    if length(index) != value(dict, "N"), do: throw(:unknown)
    stops = for([_, offset] <- Enum.drop(index, 1), do: offset) ++ [byte_size(data) - first]

    index
    |> Enum.zip(stops)
    |> Enum.reduce(%{seen | expanded: seen.expanded + byte_size(data)}, fn
      {[number, offset], stop}, seen when offset <= stop and first + stop <= byte_size(data) ->
        object(seen, number, binary_part(data, first + offset, stop - offset))

      _, _ ->
        throw(:unknown)
    end)
  end

  defp value(dict, key) do
    case Regex.run(~r"/#{key}\s+(\d{1,9})\b(?!\s+\d+\s+R)", dict) do
      [_, value] -> String.to_integer(value)
      nil -> throw(:unknown)
    end
  end

  defp expand(dict, data, room) do
    case {Regex.scan(~r"/\w+Decode\b", dict), dict =~ "/DecodeParms"} do
      {[], false} -> data
      {[["/FlateDecode"]], false} -> inflate(String.trim_leading(data), room)
      _ -> throw(:unknown)
    end
  end

  defp inflate(data, room) do
    z = :zlib.open()

    try do
      :ok = :zlib.inflateInit(z)
      z |> :zlib.safeInflate(data) |> inflated(z, [], room)
    rescue
      ErlangError -> throw(:unknown)
    after
      :zlib.close(z)
    end
  end

  defp inflated({state, out}, z, acc, room) do
    left = room - IO.iodata_length(out)

    cond do
      left < 0 -> throw(:unknown)
      state == :finished -> IO.iodata_to_binary([acc | out])
      true -> z |> :zlib.safeInflate([]) |> inflated(z, [acc | out], left)
    end
  end
end
