defmodule HalC2.ParagraphStreamingPropTest do
  @moduledoc """
  Paragraph streaming (`HalC2.Orchestration.TurnWriter.buffer/4` and `flush/2` in the
  "paragraph" `responseStreamingMode`) against what it promises: what the thread shows
  of a reply is always a start of what the agent wrote, in whole lines until the agent
  pauses; while the turn
  runs and the agent writes, a section title (an ATX heading, or a bold-only line that does not continue a
  paragraph, outside a code fence) is never the last line it shows, and once the
  throttle allows it shows every finished paragraph and code block; once the agent has
  paused it shows all but a title or an open code block at the end, and no timer is left;
  and once the turn ends, however it ends, the thread shows all of it.

  The agent writes whole Markdown blocks, each in two deltas cut anywhere, with a
  timed flush after each; `tick` lets the 400 ms throttle pass before one, and `pause`
  the 800 ms after which a paragraph counts as finished. `pause` may come inside a line.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Orchestration.TurnWriter
  alias HalC2.{Store, Streams, StreamState}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @thread "t-prop"

  # kind => text. Only :heading and :bold can be titles; the fence blocks open and
  # close a code fence whose lines are code.
  @blocks %{
    para: "Some text.\n",
    item: "- one\n",
    blank: "\n",
    heading: "## Plan\n",
    bold: "**Risks**\n",
    inline: "```x()``` runs it.\n",
    fence_open: "```\n## inside\n",
    fence_close: "```\n"
  }

  property "a streamed reply is shown whole at the end and never ends on a title meanwhile",
    numtests: HalC2.Prop.numtests(100),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            HalC2.Prop.scratch_home("paragraph-streaming")
            HalC2.Prop.start_services([{Store, path: Store.home_path()}, Streams])
            start_turn()

            {history, state, result} = run_commands(__MODULE__, cmds)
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

  # --- model ------------------------------------------------------------------

  # written: all the agent wrote; titles: where each title line it wrote starts;
  # para: the last line is paragraph text (a bold line under one continues it, so the
  # next bold line does too); fence: inside an open code fence; settled: where the
  # last finished paragraph or code block ends; held: where the title or open code block
  # at the end starts, or nil; paused: the most a pause can have shown, which may stop
  # inside a line; ended: the turn is over.
  def initial_state do
    %{
      written: "",
      titles: MapSet.new(),
      para: false,
      fence: false,
      settled: 0,
      held: nil,
      paused: 0,
      ended: false
    }
  end

  def command(%{ended: true}), do: {:call, __MODULE__, :tick, []}

  def command(state) do
    kinds =
      Map.keys(@blocks) --
        if(state.fence, do: [:fence_open], else: [:fence_close])

    frequency([
      {8, {:call, __MODULE__, :write, [oneof(kinds), integer(0, 16)]}},
      {3, {:call, __MODULE__, :tick, []}},
      {2, {:call, __MODULE__, :pause, []}},
      {2, {:call, __MODULE__, :pause_in, [oneof(kinds), integer(0, 16)]}},
      {1, {:call, __MODULE__, :finish, [oneof(["completed", "failed", "interrupted"])]}}
    ])
  end

  def precondition(%{ended: true}, {:call, _, name, _}) when name != :tick, do: false

  def precondition(%{fence: open?}, {:call, _, name, [kind, _]}) when name in [:write, :pause_in],
    do: kind != if(open?, do: :fence_open, else: :fence_close)

  def precondition(_state, _call), do: true

  def next_state(state, _res, {:call, _, :write, [kind, _cut]}) do
    title? =
      not state.fence and (kind == :heading or (kind == :bold and not state.para))

    end_at = byte_size(state.written)
    written = state.written <> @blocks[kind]
    after_settled? = state.para or (end_at > 0 and state.settled == end_at)

    settles? =
      kind == :fence_close or (kind == :blank and not state.fence and after_settled?)

    %{
      state
      | written: written,
        titles: if(title?, do: MapSet.put(state.titles, end_at), else: state.titles),
        para:
          not state.fence and (kind in [:para, :item, :inline] or (kind == :bold and not title?)),
        fence:
          case kind do
            :fence_open -> true
            :fence_close -> false
            _ -> state.fence
          end,
        settled: if(settles?, do: byte_size(written), else: state.settled),
        held:
          cond do
            state.fence and kind != :fence_close -> state.held
            title? or kind == :fence_open -> state.held || end_at
            kind == :blank -> state.held
            true -> nil
          end
    }
  end

  def next_state(state, res, {:call, module, :pause_in, [kind, cut]}) do
    paused = byte_size(state.written) + min(cut, byte_size(@blocks[kind]))
    next_state(%{state | paused: paused}, res, {:call, module, :write, [kind, cut]})
  end

  def next_state(state, _res, {:call, _, :pause, []}),
    do: %{state | paused: byte_size(state.written)}

  def next_state(state, _res, {:call, _, :finish, _}), do: %{state | ended: true}
  def next_state(state, _res, {:call, _, :tick, []}), do: state

  def postcondition(state, {:call, _, :pause, []}, {shown, timer?}),
    do: not timer? and paused_at?(state, shown, state.held || byte_size(state.written))

  def postcondition(state, {:call, _, :pause_in, [kind, cut]} = call, {shown, timer?}) do
    part = binary_part(@blocks[kind], 0, min(cut, byte_size(@blocks[kind])))
    size = byte_size(state.written) + byte_size(part)

    not timer? and String.starts_with?(state.written <> part, shown) and
      cond do
        # All there is of the line reads as the end of the open block.
        state.fence and String.trim(part) == "```" ->
          byte_size(shown) == size

        part == "" or state.fence ->
          paused_at?(state, shown, state.held || byte_size(state.written))

        # Of the others a part can be a title or open a block.
        kind in [:para, :item] ->
          byte_size(shown) == size

        true ->
          true
      end and shows?(state, call)
  end

  def postcondition(state, call, _result), do: shows?(state, call)

  # A pause showed all up to `at`, or no more than an earlier pause inside a line did.
  defp paused_at?(state, shown, at) do
    String.starts_with?(state.written, shown) and byte_size(shown) >= at and
      (byte_size(shown) == at or byte_size(shown) <= state.paused)
  end

  defp shows?(state, call) do
    after_call = next_state(state, nil, call)
    shown = shown()

    String.starts_with?(after_call.written, shown) and
      if after_call.ended do
        shown == after_call.written
      else
        (byte_size(shown) <= after_call.paused or
           (String.ends_with?(shown, "\n") and
              not MapSet.member?(after_call.titles, last_line_start(shown)))) and
          (not ticked?(call) or byte_size(shown) >= after_call.settled)
      end
  end

  defp ticked?({:call, _, name, _}), do: name == :tick

  # Where the last line with text in `text` starts, or nil.
  defp last_line_start(text) do
    {last, _} =
      text
      |> String.split("\n")
      |> Enum.reduce({nil, 0}, fn line, {last, offset} ->
        {if(String.trim(line) == "", do: last, else: offset), offset + byte_size(line) + 1}
      end)

    last
  end

  # --- the real thing --------------------------------------------------------------

  def start_turn do
    {:ok, _} =
      Streams.commit(@thread, :thread, [
        {"turn-item", "item-a",
         %{"s" => %{"id" => "item-a", "status" => "running", "text" => ""}}},
        {"node", "node-a", %{"s" => %{"id" => "node-a", "status" => "running"}}}
      ])

    Process.put(:writer, %{
      thread_id: @thread,
      turn: %{streaming_mode: "paragraph"},
      items: %{"a" => %{id: "item-a", node: "node-a", message: nil, kind: :assistant}},
      buffer: %{},
      flush_timer: nil
    })
  end

  def write(kind, cut) do
    text = @blocks[kind]
    cut = min(cut, byte_size(text))

    for part <- [binary_part(text, 0, cut), binary_part(text, cut, byte_size(text) - cut)],
        part != "",
        do: update(&(&1 |> TurnWriter.buffer("a", "text", part) |> TurnWriter.flush(:timer)))

    :ok
  end

  # The 400 ms throttle passes, and the held text gets its timed look.
  def tick do
    update(&(&1 |> Map.delete(:text_at) |> TurnWriter.flush(:timer)))
    :ok
  end

  # The agent writes nothing for 800 ms, and the timer it left goes off. What the thread
  # shows then, and whether another timer runs.
  def pause do
    update(fn writer ->
      heard = Map.new(Map.get(writer, :heard_at, %{}), fn {key, at} -> {key, at - 800} end)
      writer |> Map.put(:heard_at, heard) |> TurnWriter.flush(:timer)
    end)

    {shown(), Process.get(:timer?)}
  end

  # `write/2` with the pause between its two deltas.
  def pause_in(kind, cut) do
    text = @blocks[kind]
    cut = min(cut, byte_size(text))
    part = binary_part(text, 0, cut)
    if part != "", do: update(&TurnWriter.buffer(&1, "a", "text", part))
    paused = pause()
    rest = binary_part(text, cut, byte_size(text) - cut)

    if rest != "",
      do: update(&(&1 |> TurnWriter.buffer("a", "text", rest) |> TurnWriter.flush(:timer)))

    paused
  end

  # How a turn's end goes in every runtime: what is buffered is written, then the open
  # items close with the turn's status.
  def finish(status) do
    update(fn writer ->
      writer = TurnWriter.flush(writer)
      _ = TurnWriter.close_open_items(writer, status)
      writer
    end)

    :ok
  end

  # The runtime's `:flush` timers never fire here: each call is the flush they would
  # have made, so a pending one is cancelled.
  defp update(fun) do
    writer = fun.(Process.get(:writer))
    Process.put(:timer?, writer.flush_timer != nil)
    if writer.flush_timer, do: Process.cancel_timer(writer.flush_timer)
    Process.put(:writer, %{writer | flush_timer: nil})
  end

  defp shown do
    StreamState.get(Streams.Server.state(Streams.ensure(@thread)), "turn-item")["item-a"][
      "text"
    ]
  end
end
