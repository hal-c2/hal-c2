defmodule HalC2.Pi.ExtensionStatus do
  @moduledoc """
  The status texts a thread's Pi extensions show (`ctx.ui.setStatus`, upstream #23901),
  one a key, on the thread's provider session: `extensionStatuses`, a list of
  `%{"key", "text"}` in the order the keys first came, absent when there is none.

  They are the live session's, not a turn's: a failed turn keeps them, and whatever ends
  the session drops them (`dropped/1`, `ended/1`). Their changes are quiet
  (`HalC2.Patch`): a status is no activity of the thread.
  """

  alias HalC2.{Patch, StreamState}

  @field "extensionStatuses"
  # As the contract bounds them (`OrchestrationV2ProviderSession`), in UTF-16 code units.
  @most 32
  @key_units 256
  @text_units 4096

  # What a terminal would act on: CSI, then OSC, DCS and their like, then the short ones.
  @sequences [
    ~r/(?:\e\[|\x{9b})[0-?]*[ -\/]*[@-~]/u,
    ~r/\e[\]PX^_][^\a\e]*(?:\a|\e\\)/u,
    ~r/\e[ -\/]*[0-~]/u
  ]

  @doc """
  What Pi's `setStatus` request `event` asks for: `{key, text}`, `nil` for the text when it
  clears the key, or `:ignore` for one with no usable key or text.
  """
  @spec read(map) :: {String.t(), String.t() | nil} | :ignore
  def read(%{"statusKey" => key} = event) when is_binary(key) do
    text = event["statusText"]

    if String.trim(key) == "" or units(key) > @key_units or not (is_nil(text) or is_binary(text)),
      do: :ignore,
      else: {key, shown(text)}
  end

  def read(_event), do: :ignore

  @doc "`statuses` with each of `changes` (`read/1`'s) made in turn."
  @spec put([map], [{String.t(), String.t() | nil}]) :: [map]
  def put(statuses, changes), do: Enum.reduce(changes, statuses, &change/2)

  defp change({key, nil}, statuses), do: Enum.reject(statuses, &(&1["key"] == key))

  defp change({key, text}, statuses) do
    status = %{"key" => key, "text" => text}

    cond do
      at = Enum.find_index(statuses, &(&1["key"] == key)) -> List.replace_at(statuses, at, status)
      length(statuses) >= @most -> statuses
      true -> statuses ++ [status]
    end
  end

  @doc "Makes `changes` to the statuses of the live session thread `thread_id` has on `instance`."
  def record(_thread_id, _instance, []), do: :ok

  def record(thread_id, instance, changes) do
    HalC2.Streams.transact(thread_id, :thread, fn stream ->
      {edits(stream, fn session ->
         if session["providerInstanceId"] == instance and session["status"] != "stopped",
           do: with_statuses(session, put(session[@field] || [], changes)),
           else: session
       end), :ok}
    end)
  end

  @doc "Drops the statuses of thread `thread_id`: the Pi that showed them is gone."
  def clear(thread_id),
    do: HalC2.Streams.transact(thread_id, :thread, &{ended(&1), :ok})

  @doc "The changes that drop every status in `stream`, none when it shows none."
  def ended(stream), do: edits(stream, &dropped/1)

  @doc "`session` without its statuses."
  def dropped(session), do: Map.delete(session, @field)

  @doc "Whether a session in `stream` shows a status."
  def any?(stream),
    do: Enum.any?(StreamState.list(stream, "provider-session"), &Map.has_key?(&1, @field))

  defp edits(stream, fun) do
    for {id, session} <- StreamState.get(stream, "provider-session"),
        %{} = patch <- [Patch.diff(session, fun.(session))],
        do: {"provider-session", id, Map.put(patch, "q", true)}
  end

  defp with_statuses(session, []), do: dropped(session)
  defp with_statuses(session, statuses), do: Map.put(session, @field, statuses)

  # One line of plain text, or nil when nothing is left of it.
  defp shown(nil), do: nil

  defp shown(text) do
    # Cut first, with room for what is stripped: a text has no bound of its own.
    text = String.slice(text, 0, @text_units * 4)

    @sequences
    |> Enum.reduce(text, &String.replace(&2, &1, ""))
    |> String.replace(~r/\p{Cc}/u, " ")
    |> String.trim()
    |> cut()
    |> case do
      "" -> nil
      text -> text
    end
  end

  # Never half a character, which `String.slice/3` by units could leave.
  defp cut(text) do
    if units(text) <= @text_units do
      text
    else
      text
      |> String.graphemes()
      |> Enum.reduce_while({[], 0}, fn grapheme, {kept, used} ->
        used = used + units(grapheme)
        if used <= @text_units, do: {:cont, {[kept, grapheme], used}}, else: {:halt, {kept, used}}
      end)
      |> elem(0)
      |> IO.iodata_to_binary()
      |> String.trim()
    end
  end

  defp units(text), do: div(byte_size(:unicode.characters_to_binary(text, :utf8, :utf16)), 2)
end
