defmodule HalC2.SubprocessMaxLinePropTest do
  @moduledoc """
  A reader with a line limit (`HalC2.Subprocess`'s `:max_line`).

  `Subprocess.take_lines/3`, fed a stream in any chunks, yields the stream's lines in
  order until the first line (finished or not) longer than the limit, and then
  `:too_long`; with no such line, what it keeps is the unfinished last line.

  A `HalC2.JsonRpc.Connection` with that limit answers every call until a message
  over it arrives; that call and every later one fail with the same error, and the
  connection stops with it.
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.JsonRpc.Connection
  alias HalC2.Subprocess

  @peer Path.expand("../../test/support/echo_rpc.py", __DIR__)

  property "lines come out the same however the stream is chunked, up to the first too long",
    numtests: HalC2.Prop.numtests(300) do
    forall {lines, tail, cuts, max} <- stream() do
      data = Enum.map_join(lines, &(&1 <> "\n")) <> tail
      {seen, rest} = feed(chunks(data, cuts), max)
      all = lines ++ [tail]
      {fit, over} = Enum.split_while(all, &(byte_size(&1) <= max))

      expected =
        if over == [],
          do: {Enum.reject(lines, &(&1 == "")), tail},
          else: {Enum.reject(Enum.take(fit, length(lines)), &(&1 == "")), :too_long}

      ({seen, rest} == expected)
      |> when_fail(IO.inspect({seen, rest, expected}, label: "got, expected"))
    end
  end

  property "a connection fails every call from the first message over its limit",
    numtests: HalC2.Prop.numtests(30),
    max_size: 8 do
    forall sizes <- list(oneof([integer(0, 40), integer(400, 900)])) do
      Process.flag(:trap_exit, true)

      {:ok, conn} =
        Connection.start_link(
          cmd: ["python3", "-u", @peer],
          handler: self(),
          program: "Peer",
          max_line: 300
        )

      results = Enum.map(sizes, &call(conn, &1))
      Connection.stop(conn)

      error = %{
        "message" => "Peer sent a message too large to read (over 300 bytes).",
        "ended" => true
      }

      {small, rest} = Enum.split_while(sizes, &(&1 <= 40))

      expected =
        Enum.map(small, &{:ok, %{"method" => "echo", "params" => %{"pad" => pad(&1)}}}) ++
          Enum.map(rest, fn _ -> {:error, error} end)

      (results == expected)
      |> when_fail(IO.inspect({sizes, results}, label: "sizes, results"))
    end
  end

  # Lines of a few letters, some empty or long, an unfinished last one, where to cut
  # the stream into reads, and the limit.
  defp stream do
    line = let(n <- oneof([integer(0, 6), integer(7, 14)]), do: String.duplicate("a", n))
    {resize(6, list(line)), line, resize(6, list(integer(0, 80))), integer(1, 10)}
  end

  defp chunks(data, cuts) do
    cuts = cuts |> Enum.map(&min(&1, byte_size(data))) |> Enum.sort() |> Enum.uniq()

    {chunks, last} =
      Enum.map_reduce(cuts, 0, fn cut, from -> {binary_part(data, from, cut - from), cut} end)

    chunks ++ [binary_part(data, last, byte_size(data) - last)]
  end

  defp feed(chunks, max) do
    Enum.reduce_while(chunks, {[], ""}, fn chunk, {seen, partial} ->
      case Subprocess.take_lines(partial, chunk, max) do
        {lines, :too_long} -> {:halt, {seen ++ lines, :too_long}}
        {lines, rest} -> {:cont, {seen ++ lines, rest}}
      end
    end)
    |> then(fn {seen, rest} -> {seen, joined(rest)} end)
  end

  defp joined({:parts, chunks, _bytes}), do: chunks |> Enum.reverse() |> IO.iodata_to_binary()
  defp joined(rest), do: rest

  defp pad(n), do: String.duplicate("x", n)

  defp call(conn, n) do
    Connection.call(conn, "echo", %{"pad" => pad(n)}, 5_000)
  catch
    :exit, reason -> Connection.gone(conn, reason)
  end
end
