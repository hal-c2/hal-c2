defmodule HalC2.Orchestration.UnreadSteers do
  @moduledoc """
  The notice a stopped turn shows for steers its provider may never have read: it quotes
  each one and asks the user to send it again, since the next turn will not see it.
  """

  @max_quote 200

  @doc """
  The notice's `"title"` and `"message"` for `texts`, in the order they were sent.
  `titles` is `{for one, for several}`; `lead` starts the message, before the quotes
  ("The turn stopped before Pi read").
  """
  def notice([_ | _] = texts, {one, several}, lead) do
    quoted = Enum.map_join(texts, ", ", &"\"#{quoted(&1)}\"")

    {title, ask} =
      if match?([_], texts),
        do: {one, "Send it again if you still need it."},
        else: {several, "Send them again if you still need them."}

    %{"title" => title, "message" => "#{lead} #{quoted}. #{ask}"}
  end

  defp quoted(text) do
    case String.trim(text || "") do
      "" ->
        "(attachments only)"

      text ->
        if String.length(text) > @max_quote,
          do: String.slice(text, 0, @max_quote) <> "…",
          else: text
    end
  end
end
