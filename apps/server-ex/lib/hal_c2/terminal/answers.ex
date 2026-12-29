defmodule HalC2.Terminal.Answers do
  @moduledoc """
  One answer to each question a terminal's program asks.

  A program asks the terminal where its cursor is, what it is or which colours it has, and
  every client showing it may answer. Whoever answers first holds that kind of question for
  `hold_ms/0` from its latest answer, and the same kind from anyone else is left out of
  what the program is sent. A client that leaves or falls silent holds nothing, so another
  answers in its place. Typed text always goes through, as does everything from a writer
  that is not a client.
  """

  # Cursor position, device attributes, status and modes, the kitty keyboard, the window's
  # size; colours and the clipboard; versions, settings and graphics.
  @reply ~r/\e\[(?:\??[0-9]+;[0-9]+(?:;[0-9]+)?R|[?>=][0-9;]*+c|\??[0-9;]++n|\??[0-9;]++\$y|\?[0-9]++u|[1-9](?:;[0-9]++)*+t)|\e\][0-9]++;[^\a\e]*+(?:\a|\e\\)|\e[P_][^\a\e]*+\e\\/

  # A cursor in the first row, or F3 pressed with a modifier.
  @maybe_key ~r/^\e\[1;(?:[2-9]|1[0-6])R$/

  @hold_ms 2_000

  @type t :: %{optional(term) => {pid, integer, binary}}

  @doc "How long after its latest answer a client still answers for everyone."
  def hold_ms, do: @hold_ms

  @doc """
  What the program is sent of `data`, written by `client` at `now` (milliseconds), and who
  answers from here on. Without a client, all of it.
  """
  @spec take(t, binary, pid | nil, integer) :: {t, binary}
  def take(held, data, client, now) do
    if is_pid(client) and String.contains?(data, "\e") do
      # Text and replies in turn, the text first.
      {parts, {held, _}} =
        @reply
        |> Regex.split(data, include_captures: true)
        |> Enum.map_reduce({held, :text}, fn
          text, {held, :text} -> {text, {held, :reply}}
          reply, {held, :reply} -> held |> answer(reply, client, now) |> then_text()
        end)

      {held, IO.iodata_to_binary(parts)}
    else
      {held, data}
    end
  end

  @doc "`client` left: the next to answer does so for everyone."
  @spec leave(t, pid) :: t
  def leave(held, client), do: Map.reject(held, fn {_, {pid, _, _}} -> pid == client end)

  defp then_text({held, sent}), do: {sent, {held, :text}}

  defp answer(held, reply, client, now) do
    kind = kind(reply)

    case held do
      %{^kind => {other, at, said}} when other != client and now - at < @hold_ms ->
        # What may be a key is left out only as the same answer given again.
        if reply == said or not (reply =~ @maybe_key), do: {held, ""}, else: {held, reply}

      _ ->
        {Map.put(held, kind, {client, now, reply}), reply}
    end
  end

  # A program that asks for both colours compares them, so one client answers both.
  defp kind("\e]10;" <> _), do: :colours
  defp kind("\e]11;" <> _), do: :colours
  defp kind("\e]" <> rest), do: {:osc, rest |> String.split(";", parts: 2) |> hd()}
  defp kind("\e_" <> _), do: :graphics
  # `>|` a version, `$r` a setting, `+r` a capability, whatever numbers come before.
  defp kind("\eP" <> rest), do: {:dcs, dcs(rest)}

  defp kind("\e[" <> rest) do
    if String.last(rest) in ["n", "t"],
      do: {:csi, rest |> String.split(";", parts: 2) |> hd(), String.last(rest)},
      else: {:csi, String.replace(rest, ~r/[0-9;]+/, "")}
  end

  defp dcs(rest), do: ~r/^[0-9;]*(.{0,2})/s |> Regex.run(rest) |> List.last()
end
