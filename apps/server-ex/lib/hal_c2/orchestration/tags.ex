defmodule HalC2.Orchestration.Tags do
  @moduledoc """
  A thread's tags (`thread.tag.set`, upstream #29053), and the ones a machine's settings
  hide (`hiddenThreadTags`).

  Tags are kept on the thread as the list `tags`, in the order they were added, and match
  by exact spelling and case once trimmed. The MC only keeps them: hiding tagged threads
  is the client's, by the settings of the thread's own machine. A tag is private to the
  user while threads are hidden by it, so no refusal here names one, or its thread.
  """

  alias HalC2.StreamState

  @max_length 64
  @max 32

  @doc "The tags of a thread or its row; none for one written before tags."
  @spec of(map | nil) :: [String.t()]
  def of(%{"tags" => tags}) when is_list(tags), do: Enum.filter(tags, &is_binary/1)
  def of(_thread), do: []

  @doc """
  What `thread.tag.set` changes on `thread`: nothing when the tag is there already, or was
  not there to remove. A tag no longer allowed can still be removed.
  """
  @spec set(map, map) :: map | {:error, String.t()}
  def set(thread, %{"tag" => tag, "tagged" => tagged})
      when is_binary(tag) and is_boolean(tagged) do
    held = of(thread)
    tag = String.trim(tag)

    cond do
      tagged == tag in held -> %{}
      not tagged -> %{"tags" => List.delete(held, tag)}
      message = invalid(tag) -> {:error, message}
      length(held) >= @max -> {:error, "A thread can have at most #{@max} tags."}
      true -> %{"tags" => held ++ [tag]}
    end
  end

  def set(_thread, _command),
    do: {:error, "thread.tag.set needs a tag and tagged, true or false."}

  defp invalid(""), do: "A tag cannot be empty."

  defp invalid(tag) do
    cond do
      not String.valid?(tag) or tag =~ ~r/[\p{Cc}\p{Zl}\p{Zp}]/u ->
        "A tag must be a single line of text."

      # As the clients count it (UTF-16).
      utf16_length(tag) > @max_length ->
        "A tag can have at most #{@max_length} characters."

      true ->
        nil
    end
  end

  defp utf16_length(tag),
    do: tag |> :unicode.characters_to_binary(:utf8, :utf16) |> byte_size() |> div(2)

  @doc """
  The tags a fork of `thread` starts with: the thread's own, and for a subagent or a side
  chat, which are hidden with the thread they work for, that thread's too, as the fork is
  listed by itself. `state` reads a thread's stream.
  """
  @spec forked(map, (String.t() -> StreamState.t())) :: [String.t()]
  def forked(thread, state), do: thread |> forked(state, []) |> Enum.uniq()

  defp forked(thread, state, seen) do
    parent = if beside?(thread), do: thread["lineage"]["parentThreadId"]

    above =
      if is_binary(parent) and parent not in seen do
        case StreamState.get(state.(parent), "thread")[parent] do
          %{} = found -> forked(found, state, [parent | seen])
          _ -> []
        end
      else
        []
      end

    of(thread) ++ above
  end

  defp beside?(%{"lineage" => %{"sideChat" => true}}), do: true
  defp beside?(%{"lineage" => %{"relationshipToParent" => "subagent"}}), do: true
  defp beside?(_thread), do: false

  @doc """
  The `hiddenThreadTags` of the settings as clients read them: a list of tags. An entry
  that is none, as a hand edit can leave, goes alone.
  """
  @spec hidden(term) :: [String.t()]
  def hidden(tags) when is_list(tags) do
    for tag <- tags, is_binary(tag), tag = String.trim(tag), tag != "", uniq: true, do: tag
  end

  def hidden(_tags), do: []
end
