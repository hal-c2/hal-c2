defmodule HalC2.ProviderUpdateProgressPropTest do
  @moduledoc """
  What a provider's installer is saying while it runs (`HalC2.ProviderUpdates.Progress`),
  over output coloured, redrawn in place, ended by any of the line endings a terminal
  takes, or left unfinished, read back in writes of any size and at any speed. The
  promise:

  - every line handed on is plain text: no escape sequence of the installer's reaches a
    client, nothing is longer than 200 characters, and no line is blank or padded;
  - a line goes at most once every interval, so an installer redrawing many times a
    second cannot flood its clients;
  - the last line handed on is the newest frame the installer drew, whatever its output
    was cut into, so the user is left looking at where the installer got to and never at
    its frames joined together.
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.ProviderUpdates.Progress

  @moduletag timeout: :infinity

  @max 200

  # Sequences an installer writes that a terminal reads and shows nothing of, and that
  # leave its text where it was: colours, a hidden cursor, a window title, a link. What
  # erases or moves about the screen instead belongs to the frame itself (`frame/0`),
  # since where it leaves the text is `HalC2.Orchestration.CommandScreen`'s promise.
  @escapes [
    "\e[0m",
    "\e[1;32m",
    "\e[?25l",
    "\e]0;upgrading\a",
    "\e]8;;https://example.invalid\e\\"
  ]
  # Text the installer draws that a terminal shows something of.
  @shown ["Upgrading", "Downloading 2.1.293...", "⠋", "é€", String.duplicate("x", 250)]
  @plains [
    "Upgrading",
    "Downloading 2.1.293...",
    " 66%",
    "⠋",
    "é€",
    "",
    " ",
    String.duplicate("x", 250)
  ]

  property "every line is plain and timely, and the last is the newest frame",
    numtests: HalC2.Prop.numtests(500) do
    forall %{frames: frames, sizes: sizes, gaps: gaps, interval: interval} <- written() do
      HalC2.Prop.explain(
        fn ->
          chunks = frames |> Enum.map_join("", &bytes/1) |> chunks(sizes)
          {sent, flushed} = play(chunks, gaps, interval)
          lines = Enum.map(sent, &elem(&1, 1)) ++ List.wrap(flushed)

          broken =
            for {promise, false} <- [
                  plain: Enum.all?(lines, &plain?/1),
                  timely: timely?(sent, interval),
                  newest: newest?(lines, frames)
                ],
                do: promise

          (broken == [])
          |> when_fail(IO.inspect({broken, chunks, sent, flushed, Enum.map(frames, &plain/1)}))
          |> collect(interval)
        end,
        fn -> %{frames: frames, sizes: sizes, gaps: gaps, interval: interval} end
      )
    end
  end

  # --- promises -------------------------------------------------------------------

  # Plain text a settings panel can show as it is.
  defp plain?(line) do
    line != "" and String.trim(line) == line and String.length(line) <= @max and
      not String.match?(line, ~r/[\x00-\x1f\x7f]/)
  end

  defp timely?(sent, interval) do
    sent
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.all?(fn [{before, _}, {at, _}] -> at - before >= interval end)
  end

  # The newest frame drawn is the last line handed on: each frame that redraws in place
  # clears its line first, so what it drew is all the screen is left showing. A frame
  # already handed on is not handed on again, which leaves that same line the last one.
  defp newest?(lines, frames) do
    case frames |> Enum.map(&plain/1) |> Enum.reject(&(&1 == "")) |> List.last() do
      nil -> lines == []
      frame -> List.last(lines) == frame
    end
  end

  # --- playing the installer's output ----------------------------------------------

  defp play(chunks, gaps, interval) do
    {sent, progress, now} =
      chunks
      |> Enum.zip(Stream.cycle(gaps))
      |> Enum.reduce({[], Progress.new(interval), 0}, fn {chunk, gap}, {sent, progress, now} ->
        now = now + gap
        {line, progress} = Progress.take(progress, chunk, now)
        {if(line, do: [{now, line} | sent], else: sent), progress, now}
      end)

    {line, _progress} = Progress.flush(progress, now)
    {Enum.reverse(sent), line}
  end

  defp bytes(%{pieces: pieces, ending: ending}),
    do: Enum.map_join(pieces, "", &elem(&1, 1)) <> ending

  # What a terminal would show of one frame: its own text, without what it colours and
  # moves with, trimmed and cut as a message is.
  defp plain(%{pieces: pieces}) do
    pieces
    |> Enum.flat_map(fn
      {:plain, text} -> [text]
      {:escape, _} -> []
    end)
    |> Enum.join()
    |> String.trim()
    |> String.slice(0, @max)
    |> String.trim()
  end

  # The same bytes read back in writes of the generated sizes, as a pipe hands them over.
  defp chunks(bytes, sizes),
    do:
      bytes
      |> split(sizes |> Stream.cycle() |> Enum.take(byte_size(bytes) + 1), [])
      |> Enum.reverse()

  defp split("", _sizes, read), do: read

  defp split(bytes, [size | sizes], read) do
    size = size |> max(1) |> min(byte_size(bytes))
    <<chunk::binary-size(^size), rest::binary>> = bytes
    split(rest, sizes, [chunk | read])
  end

  # --- output ----------------------------------------------------------------------

  defp written do
    let {frames, sizes, gaps, interval} <-
          {oneof([[], drawn()]), non_empty(list(integer(1, 40))),
           non_empty(list(integer(0, 2_000))), oneof([0, 1, 250, 1_000])} do
      %{frames: frames, sizes: sizes, gaps: gaps, interval: interval}
    end
  end

  # The frames an installer drew, the last of them leaving something on the screen. One
  # that clears its line and draws nothing leaves the message already sent as the newest
  # thing the user was told, which the update holds on to rather than blanking it, and
  # which is what a terminal shows too.
  defp drawn do
    let {ended, last, shown} <- {list(frame()), oneof([frame(), drawing()]), oneof(@shown)} do
      ended ++ [%{last | pieces: last.pieces ++ [{:plain, shown}]}]
    end
  end

  # A frame the installer ended, by any of the line endings a terminal takes: returning to
  # the start of the line to draw over it, or ending it outright. One that draws over the
  # line clears it first, as an installer does, so that what it drew is all that is left
  # of it and not the tail of a longer frame underneath.
  defp frame do
    let {pieces, ending} <- {list(piece()), oneof(["\r", "\n", "\r\n"])} do
      %{pieces: [{:escape, "\e[2K"} | pieces], ending: ending}
    end
  end

  # The frame the installer is drawing when its output ends, which it never finished.
  defp drawing do
    let pieces <- list(piece()), do: %{pieces: [{:escape, "\e[2K"} | pieces], ending: ""}
  end

  defp piece do
    oneof([
      let(text <- oneof(@plains), do: {:plain, text}),
      let(text <- oneof(@escapes), do: {:escape, text})
    ])
  end
end
