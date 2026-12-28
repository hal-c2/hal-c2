defmodule HalC2.Orchestration.CommandTail do
  @moduledoc """
  The last `limit/0` bytes a running command printed, kept in memory and nowhere
  else. Output deltas never reach the thread's log (a build can print megabytes): the
  command's item carries only `outputSize`, so a client that shows the output asks for it
  (`orchestration.getCommandOutput`) and refetches when the size moves. Whatever the
  provider reports as the command's whole output is written when the command ends
  (`HalC2.Orchestration.TurnWriter.finish_item/4`), cut to the last `kept/0` bytes.

  What is read of it starts and ends on a boundary a terminal can take. A cut that lands
  inside a character or an escape sequence drops the rest of it, and one whose end was not
  printed yet is held back until it is, so no part of a colour code shows as text.
  """

  use GenServer

  alias HalC2.Orchestration.CommandScreen

  @limit 64 * 1024
  @kept 256 * 1024
  @table __MODULE__
  # How far before a cut the escape sequence it lands in may start: no window title or link
  # is as long, and a picture sent as one sequence may be.
  @lookback 64 * 1024

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Bytes a running command's output keeps."
  def limit, do: @limit

  @doc "Bytes of a finished command's output the thread keeps."
  def kept, do: @kept

  @doc """
  Adds `text` to a command's output. Returns how many bytes it has printed in all, which is
  what a client watches.
  """
  def append(thread_id, item_id, text) do
    key = {thread_id, item_id}

    {tail, total} =
      case :ets.lookup(@table, key) do
        [{^key, tail, total}] -> {tail, total}
        [] -> {"", 0}
      end

    total = total + byte_size(text)
    text = tail <> text
    tail = with "" <- cut(text, @limit), do: reopened(text)
    :ets.insert(@table, {key, tail, total})
    total
  end

  @doc """
  Whether the store runs. A test that drives a provider runtime without the MC's services
  has none, and its command output goes to the item as it did before the store.
  """
  def running?, do: :ets.whereis(@table) != :undefined

  @doc """
  What a running command has printed, at most the last `limit/0` bytes, or nil. A character
  or an escape sequence it has printed only the start of is left out.
  """
  def get(thread_id, item_id) do
    with true <- running?(),
         [{_, tail, _}] <- :ets.lookup(@table, {thread_id, item_id}) do
      whole = binary_part(tail, 0, byte_size(tail) - CommandScreen.unfinished(tail))
      binary_part(whole, 0, byte_size(whole) - unfinished_character(whole))
    else
      _ -> nil
    end
  end

  @doc "Forgets a command's output: it ended and the thread has it."
  def delete(thread_id, item_id) do
    if running?(), do: :ets.delete(@table, {thread_id, item_id})
    :ok
  end

  @doc """
  Forgets the output of a thread's commands: its run ended, so none is running but those
  the agent left in the background, the items `kept`.
  """
  def drop_thread(thread_id, kept \\ []) do
    if running?() do
      for [item_id] <- :ets.match(@table, {{thread_id, :"$1"}, :_, :_}),
          item_id not in kept,
          do: :ets.delete(@table, {thread_id, item_id})
    end

    :ok
  end

  @doc """
  `text` cut to its last `limit` bytes, from a whole character and outside of any escape
  sequence.
  """
  def cut(text, limit) when byte_size(text) <= limit, do: text

  def cut(text, limit) do
    from = after_sequence(text, byte_size(text) - limit)
    text |> binary_part(from, byte_size(text) - from) |> drop_partial()
  end

  @doc "How many bytes at the end of `text` start a character whose other bytes are not there."
  @spec unfinished_character(binary) :: 0..3
  def unfinished_character(text) do
    Enum.find(1..min(3, byte_size(text))//1, 0, fn back ->
      rest = binary_part(text, byte_size(text) - back, back)
      match?({:incomplete, "", _}, :unicode.characters_to_binary(rest))
    end)
  end

  # Where the escape sequence that a cut at `at` lands in ends, or `at` in none.
  defp after_sequence(text, at) do
    case escape_before(text, at - 1, max(at - @lookback, 0)) do
      nil ->
        at

      escape ->
        output = binary_part(text, escape, byte_size(text) - escape)
        max(at, escape + CommandScreen.sequence_size(output))
    end
  end

  # The last escape before a cut, on its line: no sequence goes on over a line's end.
  defp escape_before(_text, at, first) when at < first, do: nil

  defp escape_before(text, at, first) do
    case :binary.at(text, at) do
      ?\e -> at
      ?\n -> nil
      _ -> escape_before(text, at - 1, first)
    end
  end

  # A cut leaves nothing of an escape sequence longer than the limit. While it goes on, how
  # it started is kept, so that what comes next is still read as its inside.
  defp reopened(text) do
    size = CommandScreen.unfinished(text)
    binary_part(text, byte_size(text) - size, min(size, 2))
  end

  # A cut can land inside a multi-byte character: its leftover bytes go.
  defp drop_partial(<<byte, rest::binary>>) when byte in 0x80..0xBF, do: drop_partial(rest)
  defp drop_partial(bin), do: bin

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, :set, write_concurrency: true])
    {:ok, nil}
  end
end
