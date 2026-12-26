defmodule HalC2.ParagraphStreamingPropTest do
  @moduledoc """
  Paragraph streaming (`HalC2.Orchestration.TurnWriter.buffer/4` and `flush/2` in the
  "paragraph" `responseStreamingMode`) against what it promises: what the thread shows
  of a reply is always a start of what the agent wrote, in whole lines; while the turn
  runs, a section title (an ATX heading, or a bold-only line that does not continue a
  paragraph, outside a code fence) is never the last line it shows, and once the
  throttle allows it shows every finished paragraph and code block; and once the turn
  ends, however it ends, the thread shows all of it.

  The agent writes whole Markdown blocks, each in two deltas cut anywhere, with a
  timed flush after each; `tick` lets the 400 ms throttle pass before one.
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
  # last finished paragraph or code block ends; ended: the turn is over.
  def initial_state do
    %{
      written: "",
      titles: MapSet.new(),
      para: false,
      fence: false,
      settled: 0,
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
      {1, {:call, __MODULE__, :finish, [oneof(["completed", "failed", "interrupted"])]}}
    ])
  end

  def precondition(%{ended: true}, {:call, _, name, _}) when name != :tick, do: false
  def precondition(%{fence: true}, {:call, _, :write, [:fence_open, _]}), do: false
  def precondition(%{fence: false}, {:call, _, :write, [:fence_close, _]}), do: false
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
        settled: if(settles?, do: byte_size(written), else: state.settled)
    }
  end

  def next_state(state, _res, {:call, _, :finish, _}), do: %{state | ended: true}
  def next_state(state, _res, {:call, _, :tick, []}), do: state

  def postcondition(state, call, _result) do
    after_call = next_state(state, nil, call)
    shown = shown()

    String.starts_with?(after_call.written, shown) and
      if after_call.ended do
        shown == after_call.written
      else
        (shown == "" or String.ends_with?(shown, "\n")) and
          not MapSet.member?(after_call.titles, last_line_start(shown)) and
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
    if writer.flush_timer, do: Process.cancel_timer(writer.flush_timer)
    Process.put(:writer, %{writer | flush_timer: nil})
  end

  defp shown do
    StreamState.get(Streams.Server.state(Streams.ensure(@thread)), "turn-item")["item-a"][
      "text"
    ]
  end
end
