defmodule HalC2.ProviderUpdates.Progress do
  @moduledoc """
  What a provider's installer is saying right now, as one short plain line for the
  update's `updateState.message` (`HalC2.ProviderUpdates`).

  An installer writes for a terminal: it colours its output and redraws one line in
  place, returning to the line's start instead of ending it. Kept as text that reads as
  one very long line of frames drawn over each other (upstream #26823), so the output is
  drawn the way a terminal would draw it (`HalC2.Orchestration.CommandScreen`) and the
  newest line left on the screen is taken, without its colours and cut to 200 characters.

  Frames arrive many times a second, far faster than a user reads or clients should be
  told, so a line is handed on at most once every `interval` milliseconds (upstream
  #16958), and the output is drawn only that often. Whatever is held back when the
  installer's output ends is handed on then (`flush/2`), so the line the user is left
  looking at is the last one it drew.
  """

  alias HalC2.Orchestration.CommandScreen
  alias HalC2.Orchestration.CommandTail

  @max 200
  # Enough output to draw the newest line from, however the installer moves about in it:
  # one that never ends a line cannot grow the message without bound.
  @tail 16_000
  # The colours `CommandScreen` leaves in what it draws, and everything else a terminal
  # acts on rather than shows, tabs included.
  @colour ~r/\e\[[0-9;]*m/
  @controls ~r/[\x00-\x1f\x7f]+/

  defstruct interval: 1_000, output: "", sent: nil, sent_at: nil

  @type t :: %__MODULE__{
          interval: non_neg_integer,
          output: binary,
          sent: String.t() | nil,
          sent_at: integer | nil
        }

  @doc "Nothing read yet, handing a line on at most once every `interval` milliseconds."
  @spec new(non_neg_integer) :: t
  def new(interval \\ 1_000), do: %__MODULE__{interval: interval}

  @doc """
  Takes `chunk` of the installer's output, read at `now` (monotonic milliseconds).
  Answers the line to hand on, or nil while the newest line is the one already sent or
  the line before it went too recently.

  The line being drawn counts unfinished: an installer that redraws one line never ends
  it, so waiting for its end would show nothing at all.
  """
  @spec take(t, binary, integer) :: {String.t() | nil, t}
  def take(%__MODULE__{} = progress, chunk, now),
    do: hand_on(%{progress | output: cut(progress.output <> chunk)}, now, progress.interval)

  @doc "Hands on whatever was held back, however recently the line before it went."
  @spec flush(t, integer) :: {String.t() | nil, t}
  def flush(%__MODULE__{} = progress, now), do: hand_on(progress, now, 0)

  defp hand_on(progress, now, interval) do
    if due?(progress.sent_at, now, interval), do: newest(progress, now), else: {nil, progress}
  end

  defp due?(nil, _now, _interval), do: true
  defp due?(sent_at, now, interval), do: now - sent_at >= interval

  defp newest(progress, now) do
    line = line(progress.output)

    if line == nil or line == progress.sent,
      do: {nil, progress},
      else: {line, %{progress | sent: line, sent_at: now}}
  end

  # The newest line the output leaves on a terminal, or nil when it leaves none.
  defp line(output) do
    output
    |> drawn()
    |> CommandScreen.render()
    |> String.split("\n")
    |> Enum.map(&plain/1)
    |> Enum.reject(&(&1 == ""))
    |> List.last()
  end

  # What has been read in full: a chunk ends anywhere, and half an escape sequence or
  # half a character is drawn once the rest of it is read.
  defp drawn(output) do
    held = max(CommandScreen.unfinished(output), CommandTail.unfinished_character(output))
    binary_part(output, 0, byte_size(output) - held)
  end

  # One line of the screen as a settings panel can show it: no escape sequence, no other
  # character a terminal acts on, trimmed and cut to 200 characters.
  defp plain(line) do
    line
    |> String.replace_invalid()
    |> String.replace(@colour, "")
    |> String.replace(@controls, " ")
    |> String.trim()
    |> String.slice(0, @max)
    |> String.trim()
  end

  # Only as much output as the newest line can need. What is kept starts again after a
  # line break in what is dropped, so no half escape sequence is left at the front for
  # the screen to read as text.
  defp cut(output) when byte_size(output) > @tail do
    over = byte_size(output) - @tail

    from =
      case :binary.matches(binary_part(output, 0, over), ["\r\n", "\n", "\r"]) do
        [] -> over
        breaks -> breaks |> List.last() |> then(fn {at, size} -> at + size end)
      end

    binary_part(output, from, byte_size(output) - from)
  end

  defp cut(output), do: output
end
