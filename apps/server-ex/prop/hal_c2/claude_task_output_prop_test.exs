defmodule HalC2.ClaudeTaskOutputPropTest do
  @moduledoc """
  A command of Claude's whose output is followed while it runs
  (`HalC2.Claude.TaskOutput` over `HalC2.Claude.FileTail`): the command prints whole and
  half characters, in small pieces and in more than one read takes, its file is truncated
  or replaced, and it ends, with or without the runtime reading its last words, in any
  order with the reads.

  The promise: after each read the output is every whole character printed and read so
  far, in order, each once, less what a reader too far behind skips; a file written anew
  goes on after what the old one held, never joined to its half character; and once the
  command has ended nothing is added.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Claude.{FileTail, TaskOutput}
  alias HalC2.Orchestration.CommandTail
  alias HalC2.{Store, Streams, StreamState}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @thread "t-output"
  @item "i-output"

  property "a running command shows what it printed, whole characters in order",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start()
            {history, state, result} = run_commands(__MODULE__, cmds)
            if pid = Process.get(:follower), do: TaskOutput.stop(pid)
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  defp start do
    home = HalC2.Prop.scratch_home("claude-task-output")
    # Reads come when the property asks for one.
    HalC2.Prop.put_env(:claude_output_poll_ms, 3_600_000)
    root = Path.join(home, "claude-#{File.stat!(home).uid}")
    folder = Path.join([root, "-work", "session-1", "tasks"])
    File.mkdir_p!(folder)
    file = Path.join(folder, "task-1.output")
    File.write!(file, "")
    Process.put(:file, file)

    HalC2.Prop.start_services([{Store, path: Store.home_path()}, Streams, CommandTail])
    put_item("running")
    {:ok, pid} = TaskOutput.start(root, "session-1", "task-1", {@thread, @item})
    _ = :sys.get_state(pid)
    Process.put(:follower, pid)
  end

  # --- model ----------------------------------------------------------------------

  # file: the bytes in the file. seen: how many of them were read, and from: where what is
  # shown of them starts. before: what was shown before that. fresh: how the file was
  # written anew since the last read, if it was. status: the command's.
  def initial_state,
    do: %{file: "", seen: 0, from: 0, before: "", fresh: false, status: :running}

  def command(state) do
    frequency(
      [
        {8, {:call, __MODULE__, :print, [piece()]}},
        {2, {:call, __MODULE__, :truncate, [shorter(state)]}},
        {2, {:call, __MODULE__, :replace, [piece()]}},
        {8, {:call, __MODULE__, :read, []}}
      ] ++
        if(state.status == :running,
          do: [
            {1, {:call, __MODULE__, :stop, []}},
            {1, {:call, __MODULE__, :item_ends, []}}
          ],
          else: []
        )
    )
  end

  # Only a file shorter than what was read tells that it was written again in place.
  def precondition(state, {:call, _, :truncate, [bytes]}),
    do: state.fresh == false and byte_size(bytes) < state.seen

  def precondition(%{fresh: :truncated}, {:call, _, :print, _}), do: false

  # A file made by a second replacement could have the first one's inode.
  def precondition(state, {:call, _, :replace, _}), do: state.fresh != :replaced

  def precondition(state, {:call, _, fun, _}) when fun in [:stop, :item_ends],
    do: state.status == :running

  def precondition(_state, _call), do: true

  def next_state(state, _res, {:call, _, :print, [bytes]}),
    do: %{state | file: state.file <> bytes}

  def next_state(state, _res, {:call, _, :truncate, [bytes]}),
    do: anew(state, bytes, :truncated)

  def next_state(state, _res, {:call, _, :replace, [bytes]}), do: anew(state, bytes, :replaced)

  def next_state(%{status: :running} = state, _res, {:call, _, :read, []}), do: seen(state)
  def next_state(state, _res, {:call, _, :read, []}), do: state

  def next_state(state, _res, {:call, _, :stop, []}), do: %{seen(state) | status: :stopped}
  def next_state(state, _res, {:call, _, :item_ends, []}), do: %{state | status: :ended}

  defp anew(state, bytes, how),
    do: %{state | file: bytes, seen: 0, from: 0, before: shown(state), fresh: how}

  defp seen(state) do
    size = byte_size(state.file)
    skipped_to = size - FileTail.most()

    if skipped_to > state.seen do
      line = if state.seen > 0, do: "\n", else: ""

      %{
        state
        | before: shown(state) <> line,
          from: character_at(state.file, skipped_to),
          seen: size,
          fresh: false
      }
    else
      %{state | seen: size, fresh: false}
    end
  end

  # The first byte at or after `at` that starts a character.
  defp character_at(bytes, at) do
    if at < byte_size(bytes) and Bitwise.band(:binary.at(bytes, at), 0xC0) == 0x80,
      do: character_at(bytes, at + 1),
      else: at
  end

  defp shown(state),
    do: state.before <> text(binary_part(state.file, state.from, state.seen - state.from))

  # `bytes` as text, an unfinished last character left out.
  defp text(bytes) do
    case :unicode.characters_to_binary(bytes) do
      text when is_binary(text) -> text
      {:incomplete, text, _} -> text
      {:error, _, _} -> String.replace_invalid(whole(bytes))
    end
  end

  defp whole(bytes) do
    Enum.find_value(0..3, bytes, fn back ->
      size = byte_size(bytes) - back

      if size >= 0 do
        <<_::binary-size(^size), last::binary>> = bytes

        if last != "" and match?({:incomplete, "", _}, :unicode.characters_to_binary(last)),
          do: binary_part(bytes, 0, size)
      end
    end)
  end

  def postcondition(_state, {:call, _, fun, _}, _seen) when fun in [:print, :truncate, :replace],
    do: true

  # An item that ended has its output from Claude, its tail is gone and stays so.
  def postcondition(_state, {:call, _, :item_ends, []}, seen), do: match?({nil, _}, seen)
  def postcondition(%{status: :ended}, _call, seen), do: match?({nil, _}, seen)

  def postcondition(state, call, {tail, size}) do
    text = shown(next_state(state, nil, call))

    (tail || "") == last(text) and (size || 0) == byte_size(text) and
      String.valid?(tail || "")
  end

  # What the MC keeps of a running command's output: the last 64 KiB from a whole character.
  defp last(text) do
    from = max(byte_size(text) - CommandTail.limit(), 0)
    from = character_at(text, from)
    binary_part(text, from, byte_size(text) - from)
  end

  # --- generators -----------------------------------------------------------------

  # Pieces of text cut anywhere, a character's bytes in one or in several.
  defp piece do
    frequency([
      {5, oneof(["a\n", "héllo\n", "日本", "🚀", ""])},
      {3, let([char <- oneof(["é", "日", "🚀"]), n <- integer(1, 3)], do: head(char, n))},
      {2, oneof([<<0xA9>>, <<0x97, 0xA5>>, <<0xFF>>])},
      {1,
       let([n <- integer(100_000, 180_000), char <- oneof(["é", "日", "x"])],
         do: String.duplicate(char, n)
       )}
    ])
  end

  defp head(char, n), do: binary_part(char, 0, min(n, byte_size(char)))

  defp shorter(%{seen: seen}) when is_integer(seen) and seen > 0,
    do:
      let(bytes <- oneof(["", "R", "Re", "é"]), do: head(bytes, min(byte_size(bytes), seen - 1)))

  defp shorter(_state), do: ""

  # --- the real thing --------------------------------------------------------------

  def print(bytes), do: File.write!(file(), bytes, [:append])
  def truncate(bytes), do: File.write!(file(), bytes)

  def replace(bytes) do
    File.write!(file() <> ".new", bytes)
    File.rename!(file() <> ".new", file())
  end

  def read do
    pid = Process.get(:follower)

    if Process.alive?(pid) do
      ref = Process.monitor(pid)
      send(pid, :read)

      # It has read once it answers, or ended as the command had.
      try do
        :sys.get_state(pid)
      catch
        :exit, _ -> :ended
      end

      Process.demonitor(ref, [:flush])
    end

    output()
  end

  def stop do
    :ok = TaskOutput.stop(Process.get(:follower))
    output()
  end

  # As the runtime ends one, the output it keeps being Claude's.
  def item_ends do
    put_item("completed")
    CommandTail.delete(@thread, @item)
    output()
  end

  defp file, do: Process.get(:file)

  defp output do
    item = StreamState.get(Streams.state(@thread), "turn-item")[@item]
    {CommandTail.get(@thread, @item), item["outputSize"]}
  end

  defp put_item(status) do
    item = %{"id" => @item, "type" => "command_execution", "status" => status}
    {:ok, _} = Streams.commit(@thread, :thread, [{"turn-item", @item, %{"s" => item}}])
  end
end
