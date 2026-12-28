defmodule HalC2.ProviderUpdateProgressTest do
  @moduledoc """
  What an installer draws, as the one short plain line a provider's update shows
  (`HalC2.ProviderUpdates.Progress`).
  """
  use ExUnit.Case, async: true

  alias HalC2.ProviderUpdates.Progress

  # Every line `chunks` hands on, read one millisecond apart from `now`, flushed at the
  # end. The interval is in milliseconds of that same clock.
  defp lines(chunks, interval \\ 0) do
    {lines, progress, now} =
      Enum.reduce(chunks, {[], Progress.new(interval), 0}, fn chunk, {lines, progress, now} ->
        {line, progress} = Progress.take(progress, chunk, now)
        {if(line, do: [line | lines], else: lines), progress, now + 1}
      end)

    {line, _progress} = Progress.flush(progress, now)
    Enum.reverse(if line, do: [line | lines], else: lines)
  end

  test "a line is handed on as it is drawn and once more when it ends" do
    assert lines(["Downloading 2.1.293... 6"]) == ["Downloading 2.1.293... 6"]

    assert lines(["Downloading ", "2.1.293... 66%\n"]) == [
             "Downloading",
             "Downloading 2.1.293... 66%"
           ]
  end

  test "only the newest frame of a line redrawn in place is handed on" do
    frames = for frame <- ~w(⠋ ⠙ ⠹ ⠸ ⠼), do: "\rUpgrading #{frame}"

    assert lines(frames) == [
             "Upgrading ⠋",
             "Upgrading ⠙",
             "Upgrading ⠹",
             "Upgrading ⠸",
             "Upgrading ⠼"
           ]

    # Never two frames joined into one line, however the writes are cut up.
    assert lines([Enum.join(frames)]) == ["Upgrading ⠼"]
    # A write cut in the middle of a frame leaves the frame being drawn over showing,
    # as a terminal would, and never the two of them joined.
    assert lines(["\rUpgrading ⠋\rUpgrad", "ing ⠙\r"]) == ["Upgrading ⠋", "Upgrading ⠙"]
    # The line an installer clears before redrawing holds only what it drew after.
    assert lines(["Downloading\r\e[2KDone"]) == ["Done"]
    # One that does not clear it leaves the rest of the longer frame, which is what the
    # user is looking at in their own terminal too.
    assert lines(["Downloading\r", "Done\r"]) == ["Downloading", "Doneloading"]
  end

  test "colour and other escape codes are left out" do
    bar = "\e[32m\e[1mDownloading\e[0m [====>   ] 66%\e[?25l"
    assert lines([bar]) == ["Downloading [====>   ] 66%"]

    # An operating system command holds a `[` of its own, and ends on a bell.
    assert lines(["\e]0;npm install\aInstalling"]) == ["Installing"]
    # A lone escape is not shown; a backspace and a tab move the cursor as they do on a
    # terminal.
    assert lines(["\e7a\bb\tc"]) == ["b c"]
  end

  test "a line is cut to 200 characters" do
    [line] = lines([String.duplicate("x", 500)])
    assert String.length(line) == 200
  end

  test "a blank frame keeps the line before it" do
    assert lines(["Installing\n", "\n", "   \n"]) == ["Installing"]
  end

  test "an installer that never ends its line cannot grow it without bound" do
    noise = String.duplicate("y", 20_000)
    [line] = lines([noise, noise])
    assert String.length(line) == 200
  end

  test "a line goes at most once an interval, and the last one always goes" do
    progress = Progress.new(1_000)

    # The first goes at once, the next two are held back, and the one after the
    # interval goes.
    {"10%", progress} = Progress.take(progress, "10%\r", 0)
    {nil, progress} = Progress.take(progress, "20%\r", 300)
    {nil, progress} = Progress.take(progress, "30%\r", 900)
    {"40%", progress} = Progress.take(progress, "40%\r", 1_000)

    # What was held back since goes when the installer's output ends.
    {nil, progress} = Progress.take(progress, "50%\r", 1_100)
    assert {"50%", progress} = Progress.flush(progress, 1_200)
    # And nothing is handed on twice.
    assert {nil, _progress} = Progress.flush(progress, 9_000)
  end

  test "a line that has not changed is not handed on again" do
    progress = Progress.new(0)
    {"same", progress} = Progress.take(progress, "same\n", 0)
    assert {nil, _progress} = Progress.take(progress, "same\n", 5_000)
  end
end
