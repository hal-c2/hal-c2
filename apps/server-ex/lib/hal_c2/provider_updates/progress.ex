defmodule HalC2.ProviderUpdates.Progress do
  @moduledoc """
  What a provider's installer is saying right now, as one short plain line for the
  update's `updateState.message` (`HalC2.ProviderUpdates`).

  An installer writes for a terminal: it colours its output and redraws one line in
  place, returning to the line's start instead of ending it. Kept as text, that reads
  as one very long line of overwritten frames (upstream #26823), so only the newest
  frame is taken, without its escape codes and cut to 200 characters.

  Frames arrive many times a second, far faster than a user reads or clients should be
  told, so one is handed on at most once every `interval` milliseconds (upstream
  #16958). Whatever is held back when the installer's output ends is handed on then
  (`flush/2`), so the line the user is left looking at is the last one it wrote.
  """

  @max 200
  # Enough of an unfinished line to hold the frame being drawn: an installer that never
  # ends a line cannot grow it without bound.
  @tail 4_000

  # Escape sequences a terminal reads and a settings panel must not show: an operating
  # system command (a window title) first, since its payload may hold a `[`, then a
  # control sequence, then whatever single escape is left.
  @osc ~r/\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)?/
  @csi ~r/\x1b\[[0-9;?]*[\x20-\x2f]*[\x40-\x7e]?/
  @escape ~r/\x1b[\x20-\x7e]?/
  # Everything else a terminal acts on rather than shows, tabs included.
  @controls ~r/[\x00-\x09\x0b\x0c\x0e-\x1f\x7f]+/

  defstruct interval: 1_000, tail: "", frame: nil, sent: nil, sent_at: nil

  @type t :: %__MODULE__{
          interval: non_neg_integer,
          tail: binary,
          frame: String.t() | nil,
          sent: String.t() | nil,
          sent_at: integer | nil
        }

  @doc "Nothing read yet, handing a line on at most once every `interval` milliseconds."
  @spec new(non_neg_integer) :: t
  def new(interval \\ 1_000), do: %__MODULE__{interval: interval}

  @doc """
  Takes `chunk` of the installer's output, read at `now` (monotonic milliseconds).
  Answers the line to hand on, or nil while the line before it is still the newest or
  went too recently.

  The frame being drawn counts: an installer that redraws one line never ends it, so
  waiting for its end would show nothing at all.
  """
  @spec take(t, binary, integer) :: {String.t() | nil, t}
  def take(%__MODULE__{} = progress, chunk, now) do
    frames = String.split(progress.tail <> chunk, ["\r\n", "\n", "\r"])
    {ended, [drawing]} = Enum.split(frames, -1)

    # What a terminal would be showing: whatever has been drawn since the last return
    # to the start of the line, and the frame before it while nothing has.
    frame = newest([drawing]) || newest(ended) || progress.frame

    hand_on(%{progress | tail: cut(drawing), frame: frame}, now, progress.interval)
  end

  defp newest(frames), do: frames |> Enum.map(&line/1) |> Enum.reject(&(&1 == "")) |> List.last()

  @doc "Hands on whatever was held back, however recently the line before it went."
  @spec flush(t, integer) :: {String.t() | nil, t}
  def flush(%__MODULE__{} = progress, now), do: hand_on(progress, now, 0)

  defp hand_on(%{frame: frame, sent: sent, sent_at: sent_at} = progress, now, interval)
       when is_binary(frame) and frame != sent do
    if sent_at == nil or now - sent_at >= interval,
      do: {frame, %{progress | sent: frame, sent_at: now}},
      else: {nil, progress}
  end

  defp hand_on(progress, _now, _interval), do: {nil, progress}

  # Only as much of an unfinished line as a frame can need. The cut may land inside a
  # character; `line/1` replaces what is then not valid UTF-8.
  defp cut(tail) when byte_size(tail) > @tail,
    do: binary_part(tail, byte_size(tail) - @tail, @tail)

  defp cut(tail), do: tail

  # One frame as plain text: no escape sequences, no other control characters, trimmed
  # and cut to 200 characters.
  defp line(frame) do
    frame
    |> String.replace_invalid()
    |> String.replace(@osc, "")
    |> String.replace(@csi, "")
    |> String.replace(@escape, "")
    |> String.replace(@controls, " ")
    |> String.trim()
    |> String.slice(0, @max)
    |> String.trim()
  end
end
