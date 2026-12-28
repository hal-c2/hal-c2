defmodule HalC2.StreamsPropTest do
  @moduledoc """
  `HalC2.Streams` against a model of what its subscribers are promised: every
  subscriber sees, in order and without gaps or duplicates, the acknowledged changes
  after its offset (or a snapshot, then the tail), and what it folds from them is the
  stream as a fresh subscription would hand it over. A client that understands a run
  held in part may have a window that starts inside one: it holds what the view says of
  that run and is never sent a patch to a row it lacks, over every update of an old
  item, page, rollback, move to the queue and resume; what it is told it lacks is what
  it lacks, and no user's message or running work is among it.

  The model is each stream's acknowledged events and their fold with
  `HalC2.StreamState`, plus what each subscription asked for. Subscribers are
  `HalC2.Prop.StreamsCollector` processes named `p1`..`p3` that fold what they are
  sent as a client does, and resume from what they hold. Commands commit and
  transact, subscribe plainly, as clients (kinds and windows) and as watchers, resume,
  unsubscribe, page a window back, change rows a client was not sent of a long turn, crash
  subscribers, stop streams idle, crash them, restart the stream supervisor and the
  store, and append enough at once to push a subscriber past what a replay carries.
  Some turn items are subagents whose prompt, progress and result grow by long appends, past
  the limit `HalC2.Web.Wire` cuts them at, or are emptied and grown again in one
  patch, so a client that folds the appends must hold the cut text a snapshot shows,
  for each of the wire's cut keys and for an item growing both in one commit. Others are
  provider-defined tools, whose output the wire sends only as the ids it names and
  whether it failed; it grows by appends, several in one commit too, that may make it
  parse only once whole, and a client folding what it is sent holds the same summary
  a snapshot shows. Others are the files a turn changed, which the wire sends the first
  200 of with the totals of all: the list is set, set again longer or shorter, and
  unset, on either side of 200, and a client that resumes or folds holds the list and
  the totals a snapshot shows. Others are file changes, whose diff the wire keeps back and
  only says is there: it is set, grown, unset or replaced by words that are no diff, and a
  client holds what a snapshot says of it.

  Memory holds a single run's turn items, so settled runs go cold and are read back from
  disk (`HalC2.StreamState`, "Hot and cold"), except the work of them that still runs in
  the background, which every state read holds in memory: nothing a subscriber is sent,
  and nothing a read of the stream returns, may tell. A read (`HalC2.Streams.read/2`)
  may walk the cold rows long after it took the state, while commits bring cold entities
  back to memory and write snapshots: it still sees the stream as it took it. A stream
  can also be stopped and left as an older MC left it, one whole snapshot as of some
  recent event, which the next start migrates in the background while it serves: nobody
  may tell that either.

  A writer may append to the store behind a stream, as an import does, and then stop
  it (`HalC2.Streams.stop/1`): whatever the stream held, and whatever it wrote on the
  way out, the next start holds what was written too.

  A client's subscription may carry a tag, a new one each time it follows, as a
  socket mints them. Its messages come under that tag, and the subscription it
  replaced is told so once under the old one, and is sent nothing else. Its own tag
  pages and ends it; a tag it replaced, or one no subscription ever had, does neither.

  A stream with a thread has a sidebar row, which it puts to the shell (here
  `HalC2.Prop.ShellRecorder`, standing in for `HalC2.Shell`) a moment after each
  commit. A reply streaming into the transcript (text appended to an entry already
  there) changes nothing the row shows: until something else changes, every row the
  stream puts is the one it put before, so the shell has nothing to send
  (hal-c2/hal-c2#2453), whether the stream stayed up, restarted or went cold since.
  Asked to make its row again, as a boot after a crash does, it puts and stores the row
  of its log once, whether or not a write was due (hal-c2/hal-c2#3888).
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Prop.ShellRecorder
  alias HalC2.Prop.StreamsCollector, as: Collector
  alias HalC2.{Projection, Store, Streams, StreamState}
  alias HalC2.Streams.View

  @moduletag timeout: :infinity

  @streams ["s-a", "s-b"]
  @names ["p1", "p2", "p3"]
  @readers ["q1", "q2"]
  @runs ["r1", "r2", "r3"]
  @items ["i1", "i2", "i3", "i4", "i5", "i6"]
  @messages ["m1", "m2", "m3"]
  @nodes ["d1", "d2"]
  # Which run each item and message belongs to, and each message's role, for good:
  # a view's one way out is its run being rolled back (`HalC2.Streams.View`).
  @run_of %{
    "i1" => "r1",
    "i2" => "r1",
    "i3" => "r2",
    "i4" => "r3",
    "i5" => "r1",
    "i6" => "r1",
    "m1" => "r1",
    "m2" => "r2",
    "d1" => "r1",
    "d2" => "r3"
  }
  @role_of %{"m1" => "user", "m2" => "assistant", "m3" => "user"}
  @notes ["n1", "n2"]
  @kinds [
    nil,
    %{"turn-item" => %{}, "run" => %{}},
    %{"message" => %{"role" => "user"}, "note" => %{}}
  ]
  # Past this many events behind, a subscriber is not replayed the log (`Server`).
  @max_replay 2_000

  property "subscribers see exactly the acknowledged changes and converge",
    # A read taken over cold rows that a later commit brings back takes a few hundred
    # cases to come up.
    numtests: HalC2.Prop.numtests(300),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            {history, state, result} = run_case(cmds, &run_and_finish_reads/1)

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # The commands, then every read they left open walked once the streams stopped,
  # idle, writing the snapshots of whatever they brought back to memory since: one
  # taken early has seen the most change under it.
  defp run_and_finish_reads(cmds) do
    {history, state, result} = run_commands(__MODULE__, cmds)
    if state.reads != %{}, do: for(id <- @streams, do: :ok = idle_stop(id))

    unfinished =
      for {reader, _} = read <- state.reads,
          result == :ok,
          walked = finish_read(reader),
          not postcondition(state, {:call, __MODULE__, :finish_read, [reader]}, walked),
          do: {read, walked}

    result = if unfinished == [], do: result, else: {:unfinished_read, unfinished}
    {history, state, result}
  end

  defp run_case(cmds, run) do
    HalC2.Prop.scratch_home("streams")
    # So few turn items stay in memory that settled runs go cold (`HalC2.StreamState`,
    # "Hot and cold"), which no subscriber may notice.
    hot = Application.get_env(:hal_c2, :stream_hot_items)
    Application.put_env(:hal_c2, :stream_hot_items, 1)

    # Every older MC's snapshot is too long to read whole: it migrates in the background.
    max_legacy = Application.get_env(:hal_c2, :stream_max_legacy_bytes)
    Application.put_env(:hal_c2, :stream_max_legacy_bytes, 1)

    Process.put(:shell, ShellRecorder.start())

    HalC2.Prop.start_services([
      {Store, path: Store.home_path()},
      Streams.Migrations,
      Streams
    ])

    for name <- @names, do: Process.put({:collector, name}, Collector.start())

    try do
      run.(cmds)
    after
      for name <- @names, do: Process.exit(collector(name), :kill)

      for reader <- @readers,
          pid = Process.delete({:reader, reader}),
          do: Process.exit(pid, :kill)

      HalC2.Prop.stop_services()
      Process.exit(Process.delete(:shell), :kill)

      if hot,
        do: Application.put_env(:hal_c2, :stream_hot_items, hot),
        else: Application.delete_env(:hal_c2, :stream_hot_items)

      if max_legacy,
        do: Application.put_env(:hal_c2, :stream_max_legacy_bytes, max_legacy),
        else: Application.delete_env(:hal_c2, :stream_max_legacy_bytes)
    end
  end

  # --- model ------------------------------------------------------------------

  # streams: id => %{events: [event] oldest first, fold: StreamState, commits: [last seq]}
  # subs: {name, stream} => %{mode: :plain | :watch | :client, kinds,
  #   window: nil | `HalC2.Streams.View.window/0`, partial: whether a run may be held in part,
  #   active: boolean, live: the stream's seq when it subscribed, until: seq it stopped at,
  #   tag: nil | n, retired: the tags it had before, told: the retired tags it replaced while
  #   they were followed, oldest first}
  # tags: the last tag minted. A tag only goes up, so none is ever used twice.
  # reads: reader => %{id: stream, fold: the stream as the reader took it}
  # shell: stream => what `shell_row/1` last saw of its row, while nothing but streamed
  #   deltas (`delta?/1`) were committed to it since
  # flushed: the streams whose row was written with nothing committed to them since, so
  #   their debounce timers, when they fire, write nothing more
  def initial_state,
    do: %{seq: 0, streams: %{}, subs: %{}, tags: 0, reads: %{}, shell: %{}, flushed: MapSet.new()}

  def command(state) do
    base = [
      {8, changes_call(state, :commit)},
      {6, reply_call(state)},
      {4, long_turn_call(state)},
      {3, changes_call(state, :transact)},
      {2, changes_call(state, :write_behind)},
      {3, {:call, __MODULE__, :subscribe_plain, [name(), stream(), oneof([:fresh, :bogus])]}},
      {2, {:call, __MODULE__, :watch, [name(), stream()]}},
      {4,
       {:call, __MODULE__, :subscribe_client,
        [
          name(),
          stream(),
          integer(0, length(@kinds) - 1),
          oneof([nil, {:items, 1}, {:items, 3}, {:partial, 1}, {:partial, 2}]),
          new_tag(state)
        ]}},
      {3, {:call, __MODULE__, :unsubscribe, [name(), stream()]}},
      {2, {:call, __MODULE__, :unsubscribe_stale, [name(), stream(), :unknown]}},
      {1, {:call, __MODULE__, :crash_subscriber, [name()]}},
      {1, {:call, __MODULE__, :transact_raise, [stream()]}},
      {2, {:call, __MODULE__, :state, [stream()]}},
      {2, {:call, __MODULE__, :subscribers, [stream()]}},
      {1, {:call, __MODULE__, :idle_stop, [stream()]}},
      {1, {:call, __MODULE__, :crash_stream, [stream(), oneof([:kill, :boom])]}},
      {3, {:call, __MODULE__, :to_legacy, [stream(), integer(0, 3)]}},
      {1, {:call, __MODULE__, :locked_load, [stream(), oneof([:current, 0, 1, 2])]}},
      {1, {:call, __MODULE__, :locked_write, [stream()]}},
      {1, {:call, __MODULE__, :restart_streams, []}},
      {1, {:call, __MODULE__, :restart_store, []}},
      {2, {:call, __MODULE__, :bulk, [stream(), oneof([600, @max_replay + 1])]}},
      {6, {:call, __MODULE__, :open_read, [oneof(@readers), stream()]}},
      {3, {:call, __MODULE__, :shell_row, [stream()]}},
      {2, {:call, __MODULE__, :remake_shell, [stream()]}},
      {3, {:call, __MODULE__, :debounce, [stream()]}}
    ]

    # A client that opens a turn longer than it asks for, and then what changes in the
    # rows of it the client was not sent.
    long = for {id, %{fold: fold}} <- state.streams, long_turn?(fold), do: id
    lacking = for {key, sub} <- state.subs, lacks(sub, fold(state, elem(key, 1))) != [], do: key

    with_cuts =
      if long == [],
        do: [],
        else: [
          {6,
           {:call, __MODULE__, :subscribe_client,
            [name(), oneof(long), 0, {:partial, oneof([1, 2, 3])}, new_tag(state)]}}
        ]

    with_cuts =
      if lacking == [],
        do: with_cuts,
        else: [
          {12, old_rows_call(state, lacking)},
          {3,
           let {name, id} <- oneof(lacking) do
             {:call, __MODULE__, :unsubscribe, [name, id]}
           end}
          | with_cuts
        ]

    # A client whose cut run was rolled back asks for more: nothing of the run is left
    # to page, so it gets the runs before it.
    gone =
      for {{_, id} = key, %{active: true, window: %{cut: cut}}} <- state.subs,
          StreamState.get(fold(state, id), "run")[cut.run]["status"] == "rolled_back",
          do: key

    with_cuts =
      if gone == [],
        do: with_cuts,
        else: [
          {12,
           let key <- oneof(gone) do
             {:call, __MODULE__, :more, [key, oneof([1, 2]), state.subs[key].tag]}
           end}
          | with_cuts
        ]

    reads = Map.keys(state.reads)

    with_reads =
      if reads == [],
        do: [],
        else: [{2, {:call, __MODULE__, :finish_read, [oneof(reads)]}}]

    subs = Map.keys(state.subs)

    with_subs =
      if subs == [],
        do: [],
        else: [
          {6, {:call, __MODULE__, :check, [oneof(subs)]}},
          {2,
           let key <- oneof(subs) do
             {:call, __MODULE__, :rekind,
              [key, integer(0, length(@kinds) - 1), windowed(state.subs[key]), new_tag(state)]}
           end},
          {6,
           let key <- oneof(subs) do
             tag = if state.subs[key].mode == :client, do: new_tag(state)
             {:call, __MODULE__, :resume, [key, asked(state.subs[key]), tag]}
           end},
          {3,
           let key <- oneof(subs) do
             {:call, __MODULE__, :more, [key, oneof([1, 2]), state.subs[key].tag]}
           end},
          {3,
           let key <- oneof(subs) do
             {:call, __MODULE__, :more_stale, [key, oneof([1, 2]), stale_tag(state.subs[key])]}
           end},
          {2,
           let {name, id} = key <- oneof(subs) do
             {:call, __MODULE__, :unsubscribe_stale, [name, id, stale_tag(state.subs[key])]}
           end},
          {1,
           let {name, id} = key <- oneof(subs) do
             {:call, __MODULE__, :unsubscribe_tagged, [name, id, state.subs[key].tag]}
           end}
        ]

    frequency(base ++ with_cuts ++ with_subs ++ with_reads)
  end

  defp stream, do: oneof(@streams)
  defp name, do: oneof(@names)

  # What a new client subscription follows with: a tag not used before, or none.
  defp new_tag(state), do: oneof([nil, state.tags + 1])

  # A tag a subscription had before its current one, or one none ever had.
  defp stale_tag(sub), do: oneof([:unknown | sub.retired])

  # Changes that keep to what streams promise their clients: runs are created in
  # order with the next ordinal and never deleted, and a rolled-back run stays so
  # (`HalC2.Streams.View`); text is appended only to text.
  defp changes_call(state, call) do
    let [id <- stream(), intents <- resize(5, list(intent()))] do
      changes = intents |> resolve(fold(state, id)) |> Enum.map(&own_thread(&1, id))
      {:call, __MODULE__, call, [id, changes]}
    end
  end

  # A reply streaming in and nothing else: appends to the transcript's text, as the
  # turn writer flushes them (those to an entry without the text fall away).
  defp reply_call(state) do
    delta =
      oneof([
        {:append, oneof(@items), oneof(["a", "bc", "é"])},
        {:grow, oneof(@items), cut_key(), oneof(["x", "é"])},
        {:tool_grow, oneof(@items), tool_suffix()}
      ])

    let [id <- stream(), intents <- resize(4, non_empty(list(delta)))] do
      {:call, __MODULE__, :stream_reply, [id, resolve(intents, fold(state, id))]}
    end
  end

  # A turn of many rows, in any order and of every kind a client reads out of turn, after
  # another turn or as the first one.
  defp long_turn_call(state) do
    item = fn id ->
      frequency([
        {5, {:item, id, "t"}},
        {1, {:said, id}},
        {1, {:work, id, "command_execution", oneof(~w(running completed))}},
        {1, {:work, id, "subagent", "completed"}},
        {2, {:under, id, oneof(@items)}}
      ])
    end

    rows =
      for({id, "r1"} <- @run_of, id in @items, do: item.(id)) ++ [{:message, "m1"}, {:node, "d1"}]

    let [
      id <- stream(),
      before <- oneof([[], [{:run, "r2", "completed"}, {:item, "i3", "t"}]]),
      rows <- rows,
      order <- vector(length(rows), integer(0, 1_000)),
      status <- oneof(["running", "completed"])
    ] do
      rows = order |> Enum.zip(rows) |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1))
      intents = before ++ [{:run, "r1", "running"} | rows] ++ [{:run, "r1", status}]
      {:call, __MODULE__, :commit, [id, resolve(intents, fold(state, id))]}
    end
  end

  # Whether a run has more items than a client may ask to be sent of it.
  defp long_turn?(fold), do: Enum.any?(StreamState.item_counts(fold), &(elem(&1, 1) > 1))

  # Changes to rows a client was not sent of the run it holds in part, or the end of it.
  defp old_rows_call(state, lacking) do
    let {_, id} = key <- oneof(lacking) do
      fold = fold(state, id)
      sub = state.subs[key]

      change =
        oneof(
          for {kind, row, _} <- lacks(sub, fold) do
            case kind do
              "turn-item" ->
                frequency([
                  {4, {:append, row, oneof(["a", "bc"])}},
                  {2, {:item, row, "new"}},
                  {2, {:work, row, "command_execution", oneof(~w(running completed))}},
                  {1, {:said, row}},
                  {1, {:under, row, oneof(@items)}},
                  {1, {:delete, {kind, row}}}
                ])

              "message" ->
                {:message, row}

              "node" ->
                {:node, row}
            end
          end
        )

      let intents <-
            frequency([
              {8, resize(3, non_empty(list(change)))},
              {1, [{:run, sub.window.cut.run, oneof(["rolled_back", "queued"])}]}
            ]) do
        {:call, __MODULE__, :old_rows, [key, resolve(intents, fold)]}
      end
    end
  end

  # The rows of the run a client holds in part that it was not sent.
  defp lacks(%{window: %{cut: cut}} = sub, st) do
    view = %{kinds: nil, window: sub.window}

    for {kind, id, entity} = row <- StreamState.rows(st),
        kind in StreamState.windowed() and entity["runId"] == cut.run,
        not View.holds?(view, st, kind, id, entity),
        do: row
  end

  defp lacks(_sub, _st), do: []

  # The stream's own thread, which gives it a sidebar row.
  defp own_thread({"thread", :own, %{"s" => thread}}, id),
    do: {"thread", id, %{"s" => Map.put(thread, "id", id)}}

  defp own_thread(change, _id), do: change

  # What a resumed subscription asks for again: the one before it's.
  defp asked(sub), do: {sub.mode, sub.kinds, sub.window != nil, sub.partial}

  # Whether a subscription has a window, and one that may start inside a run.
  defp windowed(sub), do: {sub.window != nil, sub.partial}

  defp intent do
    text = oneof(["", "a", "bc", "héllo"])

    # Runs often, and often settled with their items, so they go cold.
    frequency([
      {3, {:run, oneof(@runs), oneof(["queued", "running", "completed"])}},
      {3, {:finished, oneof(@runs)}},
      {1, {:run, oneof(@runs), "rolled_back"}},
      {2, {:item, oneof(@items), text}},
      {1, {:append, oneof(@items), oneof(["a", "bc", "é"])}},
      {1, {:subagent, oneof(@items), cut_key(), progress()}},
      {1, {:grow, oneof(@items), cut_key(), progress()}},
      {1, {:reset, oneof(@items), cut_key(), progress(), oneof([:unset, :delete])}},
      {1, {:tool, oneof(@items), tool_output()}},
      {2,
       {:work, oneof(@items), oneof(~w(command_execution dynamic_tool subagent)),
        oneof(~w(running waiting completed))}},
      {1, {:said, oneof(@items)}},
      {1, {:under, oneof(@items), oneof(@items)}},
      {1, {:node, oneof(@nodes)}},
      {1, {:tool_grow, oneof(@items), tool_suffix()}},
      {2,
       {:tool_stream, oneof(@items), oneof([:held, ~s({"threadId":), ~s({"messageId":)]),
        resize(4, non_empty(list(tool_suffix())))}},
      {3, {:files, oneof(@items), file_counts()}},
      {5,
       {:file_changes, oneof(@items), file_diff(),
        resize(4, non_empty(list({oneof([:set, :append, :unset, :unset_append]), file_diff()})))}},
      {1, {:message, oneof(@messages)}},
      {2, {:thread, oneof(["T", "U"])}},
      {1,
       {:delete, oneof(Enum.map(@items, &{"turn-item", &1}) ++ Enum.map(@notes, &{"note", &1}))}},
      {1, {:delete, oneof(Enum.map(@messages, &{"message", &1}))}},
      {1, {:note, oneof(@notes), oneof([nil, true, 1, "x"]), boolean()}},
      {1, {:void, oneof(@items)}},
      # A fresh diff against what is already there: `Patch.diff/2`'s
      # `:unchanged`, which the server drops (hal-c2/hal-c2#1956).
      {1,
       {:unchanged,
        oneof(Enum.map(@notes, &{"note", &1}) ++ Enum.map(@items, &{"turn-item", &1}))}}
    ])
  end

  # The wire's cut keys a subagent's text grows under here: all three, `prompt`
  # included. The adapters set it once, but `HalC2.Patch.diff/2` turns any string
  # field that grows by a prefix into an append, so an adapter that ever re-emits
  # a longer prompt crosses by appends the same way.
  defp cut_key, do: oneof(~w(prompt progress result))

  # A subagent text, set or grown by: mostly short, sometimes sized to land the
  # text just under, on and over the limit (32 KiB), in the middle of a character too.
  defp progress do
    frequency([
      {6, oneof(["", "x", "bc", "é"])},
      {1, oneof([16_000, 16_383, 16_384, 16_385]) |> let_dup("é")},
      {1, oneof([20_000, 32_767, 32_768, 40_000]) |> let_dup("x")}
    ])
  end

  # A provider-defined tool's result, which the wire sends only as the ids it names
  # and whether it failed: as JSON text (sometimes cut off, to grow whole by appends),
  # as a result object, or as plain text, sometimes past the wire's limit.
  defp tool_output do
    oneof([
      ~s({"threadId":),
      ~s({"messageId":"m-1"),
      ~s({"isError":true,"content":[{"type":"text","text":"{\\"threadId\\":\\"t-2\\"}"}]}),
      "done",
      %{"isError" => false, "structuredContent" => %{"taskId" => "task-1", "log" => "x"}},
      %{"content" => [%{"type" => "text", "text" => "no ids"}]},
      # Images as a Codex call kept them before calls had `attachments`.
      [%{"type" => "text", "text" => "shot"}, %{"type" => "image", "id" => "att-1"}],
      let_dup(oneof([16_384, 20_000]), "x")
    ])
  end

  # How many files a turn changed, each time the list is set (or unset): around the 200
  # the wire sends of them, and mostly from one side of that to the other.
  defp file_counts do
    let [over <- oneof([201, 250]), under <- oneof([:unset, 0, 1, 199, 200])] do
      oneof([[over, under], [under, over], [over, under, over], [over], [under]])
    end
  end

  # What a file change holds as its diff: one, none yet, or a tool's words from before
  # changes were kept as patches.
  defp file_diff do
    frequency([
      {3, "diff --git a/f b/f\n"},
      {2, oneof(["", "+more\n", "The file was updated."])}
    ])
  end

  # What a provider streams onto a tool's text output: the piece that makes it parse
  # whole, a piece after it, or nothing at all.
  defp tool_suffix, do: oneof(["", "x", ~s("t-9"}), ~s("m-1"}), ~s(","isError":true}), "}"])

  defp let_dup(sizes, char), do: let(n <- sizes, do: String.duplicate(char, n))

  @doc false
  def resolve(intents, st) do
    {changes, _} =
      Enum.flat_map_reduce(intents, st, fn
        # Several appends to one tool's output in one commit, as a provider streams
        # it, onto the output it holds or one the commit sets first: each is sent
        # against the output the ones before it in the commit left.
        # A set one starts its run first when there is none yet.
        {:tool_stream, id, start, suffixes}, st ->
          run = @run_of[id]

          started =
            cond do
              start == :held -> []
              StreamState.get(st, "run")[run] -> [{:tool, id, start}]
              true -> [{:run, run, "running"}, {:tool, id, start}]
            end

          Enum.flat_map_reduce(started ++ Enum.map(suffixes, &{:tool_grow, id, &1}), st, &step/2)

        # A turn's changed files set, and set again or unset by the changes after it,
        # onto the checkpoint the item is or one the commit makes first.
        {:files, id, counts}, st ->
          run = @run_of[id]

          started =
            case StreamState.get(st, "turn-item")[id] do
              %{"type" => "checkpoint"} -> []
              _ -> [{:run, run, "running"}, {:checkpoint, id}]
            end

          Enum.flat_map_reduce(started ++ Enum.map(counts, &{:set_files, id, &1}), st, &step/2)

        {:file_changes, id, diff, changes}, st ->
          [{:run, @run_of[id], "running"}, {:file, id, diff}]
          |> Kernel.++(for {how, diff} <- changes, do: {:file_diff, id, how, diff})
          |> Enum.flat_map_reduce(st, &step/2)

        {:finished, run}, st ->
          # The run, each of its items, then the run completed: one change at a time.
          [{:run, run, "running"}]
          |> Kernel.++(for {item, ^run} <- @run_of, item in @items, do: {:item, item, "t"})
          |> Kernel.++([{:run, run, "completed"}])
          |> Enum.flat_map_reduce(st, &step/2)

        intent, st ->
          step(intent, st)
      end)

    changes
  end

  defp step(intent, st) do
    case change(intent, st) do
      nil ->
        {[], st}

      # Dropped by the server before it appends: the fold does not move.
      {_, _, :unchanged} = change ->
        {[change], st}

      {kind, id, patch} = change ->
        event = %{seq: st.seq, kind: kind, entity: id, patch: patch, at: 0}
        {[change], StreamState.apply_event(st, event)}
    end
  end

  defp change({:run, id, status}, st) do
    runs = StreamState.get(st, "run")

    case runs[id] do
      nil ->
        ordinal = runs |> Map.values() |> Enum.map(& &1["ordinal"]) |> Enum.max(fn -> 0 end)
        {"run", id, %{"s" => %{"id" => id, "ordinal" => ordinal + 1, "status" => status}}}

      %{"status" => "rolled_back"} ->
        nil

      _ ->
        {"run", id, %{"s" => %{"status" => status}}}
    end
  end

  defp change({:item, id, text}, st) do
    with %{} = item <- with_run(%{"id" => id, "text" => text}, st),
         do: {"turn-item", id, %{"d" => true, "s" => item}}
  end

  defp change({:append, id, suffix}, st) do
    case StreamState.get(st, "turn-item")[id] do
      %{"text" => text} when is_binary(text) -> {"turn-item", id, %{"a" => %{"text" => suffix}}}
      _ -> nil
    end
  end

  # A subagent with each of its cut texts there to grow, the intent's holding `text`.
  defp change({:subagent, id, key, text}, st) do
    item =
      %{
        "id" => id,
        "type" => "subagent",
        "text" => "",
        "prompt" => "",
        "progress" => "",
        "result" => ""
      }
      |> Map.put(key, text)

    with %{} = item <- with_run(item, st), do: {"turn-item", id, %{"d" => true, "s" => item}}
  end

  defp change({:grow, id, key, suffix}, st) do
    case StreamState.get(st, "turn-item")[id] do
      %{"type" => "subagent"} = item ->
        if is_binary(item[key]), do: {"turn-item", id, %{"a" => %{key => suffix}}}

      _ ->
        nil
    end
  end

  defp change({:tool, id, output}, st) do
    item = %{"id" => id, "type" => "dynamic_tool", "toolName" => "probe", "output" => output}
    with %{} = item <- with_run(item, st), do: {"turn-item", id, %{"d" => true, "s" => item}}
  end

  # Work that may outlive its run: while it goes on it stays in memory
  # (`HalC2.StreamState.stays_hot?/2`), whatever became of the run.
  defp change({:work, id, type, status}, st) do
    item = %{"id" => id, "type" => type, "status" => status}
    with %{} = item <- with_run(item, st), do: {"turn-item", id, %{"d" => true, "s" => item}}
  end

  # A user's message as the turn item it also is.
  defp change({:said, id}, st) do
    with %{} = item <- with_run(%{"id" => id, "type" => "user_message", "text" => "t"}, st),
         do: {"turn-item", id, %{"d" => true, "s" => item}}
  end

  # An item that points to its parent and its node, which a client holding it holds too.
  defp change({:under, id, parent}, st) do
    item = %{"id" => id, "text" => "t", "parentItemId" => parent, "nodeId" => "d1"}
    with %{} = item <- with_run(item, st), do: {"turn-item", id, %{"d" => true, "s" => item}}
  end

  defp change({:node, id}, st) do
    with %{} = node <- with_run(%{"id" => id, "status" => "running"}, st),
         do: {"node", id, %{"s" => node}}
  end

  # Its text output grown as a provider streams it: the result may only parse once whole.
  defp change({:tool_grow, id, suffix}, st) do
    case StreamState.get(st, "turn-item")[id] do
      %{"type" => "dynamic_tool", "output" => output} when is_binary(output) ->
        {"turn-item", id, %{"a" => %{"output" => suffix}}}

      _ ->
        nil
    end
  end

  defp change({:checkpoint, id}, st) do
    item = %{"id" => id, "type" => "checkpoint", "files" => []}
    with %{} = item <- with_run(item, st), do: {"turn-item", id, %{"d" => true, "s" => item}}
  end

  defp change({:set_files, id, count}, st) do
    case StreamState.get(st, "turn-item")[id] do
      %{"type" => "checkpoint"} when count == :unset -> {"turn-item", id, %{"u" => ["files"]}}
      %{"type" => "checkpoint"} -> {"turn-item", id, %{"s" => %{"files" => changed_files(count)}}}
      _ -> nil
    end
  end

  defp change({:file, id, diff}, st) do
    item = %{"id" => id, "type" => "file_change", "fileName" => "f", "diffStr" => diff}
    with %{} = item <- with_run(item, st), do: {"turn-item", id, %{"d" => true, "s" => item}}
  end

  # A diff only grows as one, or from nothing: `Patch.diff/2` appends to a text it starts
  # with, and no text that is no diff grows into one.
  defp change({:file_diff, id, how, diff}, st) do
    case {StreamState.get(st, "turn-item")[id], how} do
      {%{"type" => "file_change"}, :set} ->
        {"turn-item", id, %{"s" => %{"diffStr" => diff}}}

      {%{"type" => "file_change"}, :unset} ->
        {"turn-item", id, %{"u" => ["diffStr"]}}

      {%{"type" => "file_change"}, :unset_append} ->
        {"turn-item", id, %{"u" => ["diffStr"], "a" => %{"diffStr" => diff}}}

      {%{"type" => "file_change", "diffStr" => held}, :append}
      when held == "" or binary_part(held, 0, 4) == "diff" ->
        {"turn-item", id, %{"a" => %{"diffStr" => diff}}}

      _ ->
        nil
    end
  end

  # A subagent text emptied and grown again in one patch, by an unset or by a
  # delete that replaces the item.
  defp change({:reset, id, key, suffix, form}, st) do
    case StreamState.get(st, "turn-item")[id] do
      %{"type" => "subagent"} when form == :unset ->
        {"turn-item", id, %{"u" => [key], "a" => %{key => suffix}}}

      %{"type" => "subagent"} = item ->
        {"turn-item", id, %{"d" => true, "s" => Map.delete(item, key), "a" => %{key => suffix}}}

      _ ->
        nil
    end
  end

  defp change({:message, id}, st) do
    message = %{"id" => id, "role" => @role_of[id], "text" => "t"}
    with %{} = message <- with_run(message, st), do: {"message", id, %{"s" => message}}
  end

  # Its id is the stream's, which `changes_call/2` knows (`own_thread/2`).
  defp change({:thread, title}, _st), do: {"thread", :own, %{"s" => %{"title" => title}}}

  defp change({:delete, {kind, id}}, _st), do: {kind, id, %{"d" => true}}

  defp change({:note, id, value, quiet}, _st) do
    patch = %{"s" => %{"v" => value}}
    {"note", id, if(quiet, do: Map.put(patch, "q", true), else: patch)}
  end

  defp change({:void, id}, _st), do: {"turn-item", id, %{"s" => nil}}

  defp change({:unchanged, {kind, id}}, _st), do: {kind, id, :unchanged}

  defp changed_files(count),
    do: for(n <- 1..count//1, do: %{"path" => "f#{n}", "additions" => n, "deletions" => 1})

  # Items are made after their run, so one whose run does not exist yet waits.
  defp with_run(entity, st) do
    case @run_of[entity["id"]] do
      nil -> entity
      run -> if StreamState.get(st, "run")[run], do: Map.put(entity, "runId", run)
    end
  end

  def precondition(state, {:call, _, :idle_stop, [id]}),
    do: not Enum.any?(state.subs, fn {{_, s}, sub} -> s == id and sub.active end)

  def precondition(state, {:call, _, :subscribe_client, [_, _, _, _, tag]}),
    do: new_tag?(state, tag)

  def precondition(state, {:call, _, :more, [key, _, tag]}),
    do: match?(%{mode: :client, active: true, window: %{}, tag: ^tag}, state.subs[key])

  def precondition(state, {:call, _, :more_stale, [key, _, tag]}) do
    match?(%{mode: :client, active: true, window: %{}}, state.subs[key]) and
      stale_tag?(state.subs[key], tag)
  end

  # Without a subscription of that name and stream, only a tag none ever had.
  def precondition(state, {:call, _, :unsubscribe_stale, [name, id, tag]}) do
    case state.subs[{name, id}] do
      nil -> tag == :unknown
      sub -> stale_tag?(sub, tag)
    end
  end

  def precondition(state, {:call, _, :unsubscribe_tagged, [name, id, tag]}),
    do: tag != nil and match?(%{active: true, tag: ^tag}, state.subs[{name, id}])

  def precondition(state, {:call, _, :resume, [key, asked, tag]}) do
    Map.has_key?(state.subs, key) and asked(state.subs[key]) == asked and
      new_tag?(state, tag) and (tag == nil or state.subs[key].mode == :client)
  end

  def precondition(state, {:call, _, :rekind, [key, _, windowed, tag]}) do
    match?(%{mode: :client}, state.subs[key]) and windowed(state.subs[key]) == windowed and
      new_tag?(state, tag)
  end

  def precondition(state, {:call, _, call, [key | _]}) when call in [:check, :old_rows],
    do: Map.has_key?(state.subs, key)

  def precondition(state, {:call, _, :open_read, [reader, _]}),
    do: not Map.has_key?(state.reads, reader)

  def precondition(state, {:call, _, :finish_read, [reader]}),
    do: Map.has_key?(state.reads, reader)

  def precondition(_state, _call), do: true

  defp new_tag?(state, tag), do: tag == nil or tag > state.tags
  defp stale_tag?(sub, tag), do: tag == :unknown or tag in sub.retired

  def next_state(state, _result, {:call, _, call, [id, changes]})
      when call in [:commit, :transact],
      do: append(state, id, changes)

  def next_state(state, _result, {:call, _, :old_rows, [{_, id}, changes]}),
    do: append(state, id, changes)

  # Its subscribers were sent none of what was written behind it, and are ended.
  def next_state(state, _result, {:call, _, :write_behind, [id, changes]}),
    do: state |> stop_subs(fn {_, s} -> s == id end) |> append(id, changes)

  def next_state(state, _result, {:call, _, :bulk, [id, n]}),
    do: append(state, id, bulk_changes(n))

  def next_state(state, _result, {:call, _, :subscribe_plain, [name, id, _]}),
    do: subscribe(state, name, id, %{mode: :plain, kinds: nil, window: nil, partial: false})

  def next_state(state, _result, {:call, _, :watch, [name, id]}),
    do: subscribe(state, name, id, %{mode: :watch, kinds: nil, window: nil, partial: false})

  def next_state(state, _result, {:call, _, :subscribe_client, [name, id, kinds, window, tag]}) do
    partial? = match?({:partial, _}, window)

    window =
      case window do
        {asked, n} -> state |> fold(id) |> View.take(nil, n, asked == :partial) |> elem(1)
        nil -> nil
      end

    subscribe(state, name, id, %{
      mode: :client,
      kinds: Enum.at(@kinds, kinds),
      window: window,
      partial: partial?,
      tag: tag
    })
  end

  # A resumed subscription asks for what the one before it had.
  def next_state(state, _result, {:call, _, :resume, [{name, id}, _asked, tag]}) do
    sub = Map.take(state.subs[{name, id}], [:mode, :kinds, :window, :partial])
    subscribe(state, name, id, Map.put(sub, :tag, tag))
  end

  def next_state(state, _result, {:call, _, :rekind, [{name, id} = key, kinds, _, tag]}) do
    old = state.subs[key]
    kinds = Enum.at(@kinds, kinds)

    sub = %{
      mode: :client,
      kinds: kinds,
      # What it held is no copy of other kinds, so it is sent its floor's run whole.
      window:
        if(kinds == old.kinds, do: old.window, else: old.window && Map.take(old.window, [:floor])),
      partial: old.partial,
      tag: tag
    }

    subscribe(state, name, id, sub)
  end

  def next_state(state, _result, {:call, _, :unsubscribe, [name, id]}),
    do: stop_subs(state, &(&1 == {name, id}))

  def next_state(state, _result, {:call, _, :unsubscribe_tagged, [name, id, _tag]}),
    do: stop_subs(state, &(&1 == {name, id}))

  # Its process is gone, and with it everything it held.
  def next_state(state, _result, {:call, _, :crash_subscriber, [name]}),
    do: %{state | subs: Map.reject(state.subs, fn {{n, _}, _} -> n == name end)}

  def next_state(state, _result, {:call, _, :crash_stream, [id, _]}),
    do: stop_subs(state, fn {_, s} -> s == id end)

  def next_state(state, _result, {:call, _, :to_legacy, [id, _]}),
    do: state |> stop_subs(fn {_, s} -> s == id end) |> unflushed(id)

  def next_state(state, _result, {:call, _, :locked_load, [id, _]}),
    do: state |> stop_subs(fn {_, s} -> s == id end) |> unflushed(id)

  def next_state(state, _result, {:call, _, :locked_write, [id]}), do: unflushed(state, id)

  def next_state(state, _result, {:call, _, :restart_streams, []}),
    do: stop_subs(state, fn _ -> true end)

  def next_state(state, _result, {:call, _, :more, [key, items, _tag]}) do
    update_in(state.subs[key], fn
      %{window: %{floor: floor} = window} = sub when floor != nil ->
        {_runs, window} = View.take(fold(state, elem(key, 1)), window, items, sub.partial)
        %{sub | window: window}

      sub ->
        sub
    end)
  end

  def next_state(state, _result, {:call, _, :open_read, [reader, id]}),
    do: put_in(state.reads[reader], %{id: id, fold: fold(state, id)})

  def next_state(state, _result, {:call, _, :finish_read, [reader]}),
    do: %{state | reads: Map.delete(state.reads, reader)}

  def next_state(state, result, {:call, _, :shell_row, [id]}),
    do: state |> put_in([:shell, id], result) |> flushed(id)

  def next_state(state, _result, {:call, _, :remake_shell, [id]}), do: flushed(state, id)

  # Every timer has fired, the pending one writing the row.
  def next_state(state, _result, {:call, _, :debounce, [id]}), do: flushed(state, id)

  # Each delta is a commit of its own, as the turn writer flushes them, so a watcher
  # is told of each one.
  def next_state(state, result, {:call, _, :stream_reply, [id, changes]}) do
    changes
    |> Enum.reduce(state, &append(&2, id, [&1]))
    |> put_in([:shell, id], result)
    |> flushed(id)
  end

  def next_state(state, _result, _call), do: state

  defp append(state, _id, []), do: state

  defp append(state, id, changes) do
    # The server drops `:unchanged` patches before appending.
    changes = Enum.reject(changes, &match?({_, _, :unchanged}, &1))

    cond do
      changes == [] ->
        state

      Enum.all?(changes, &delta?/1) ->
        state |> append_changes(id, changes) |> unflushed(id)

      true ->
        state
        |> append_changes(id, changes)
        |> Map.update!(:shell, &Map.delete(&1, id))
        |> unflushed(id)
    end
  end

  defp flushed(state, id), do: %{state | flushed: MapSet.put(state.flushed, id)}
  defp unflushed(state, id), do: %{state | flushed: MapSet.delete(state.flushed, id)}

  # A reply streaming in: text appended to a transcript entry already there. The
  # generators append only to an entry that has the text.
  defp delta?({kind, _id, patch}),
    do: kind in StreamState.windowed() and Map.keys(patch) == ["a"]

  defp append_changes(state, id, changes) do
    stream = Map.get(state.streams, id, %{events: [], fold: StreamState.new(), commits: []})

    {events, seq} =
      Enum.map_reduce(changes, state.seq, fn {kind, entity, patch}, seq ->
        {%{seq: seq + 1, kind: kind, entity: entity, patch: patch, at: 0}, seq + 1}
      end)

    stream = %{
      events: stream.events ++ events,
      fold: Enum.reduce(events, stream.fold, &StreamState.apply_event(&2, &1)),
      commits: stream.commits ++ [seq]
    }

    %{state | seq: seq, streams: Map.put(state.streams, id, stream)}
  end

  defp subscribe(state, name, id, sub) do
    old = state.subs[{name, id}] || %{active: false, tag: nil, retired: [], told: []}
    retired = if old.tag, do: old.retired ++ [old.tag], else: old.retired
    told = if old.tag && old.active, do: old.told ++ [old.tag], else: old.told

    sub =
      %{tag: nil}
      |> Map.merge(sub)
      |> Map.merge(%{
        active: true,
        live: fold(state, id).seq,
        until: nil,
        retired: retired,
        told: told
      })

    %{
      state
      | subs: Map.put(state.subs, {name, id}, sub),
        tags: max(state.tags, sub.tag || 0)
    }
  end

  defp stop_subs(state, which) do
    subs =
      Map.new(state.subs, fn {{_, id} = key, sub} ->
        if sub.active and which.(key),
          do: {key, %{sub | active: false, until: fold(state, id).seq}},
          else: {key, sub}
      end)

    %{state | subs: subs}
  end

  defp fold(state, id) do
    case state.streams do
      %{^id => %{fold: fold}} -> fold
      _ -> StreamState.new()
    end
  end

  defp events(state, id), do: get_in(state.streams, [id, :events]) || []

  defp fold_until(state, id, seq) do
    state |> events(id) |> Enum.filter(&(&1.seq <= seq)) |> fold_events()
  end

  defp fold_events(events),
    do: Enum.reduce(events, StreamState.new(), &StreamState.apply_event(&2, &1))

  # --- postconditions -------------------------------------------------------------

  def postcondition(state, {:call, _, :commit, [id, changes]}, result) do
    kept = Enum.reject(changes, &match?({_, _, :unchanged}, &1))

    case kept do
      [] -> result == {:ok, fold(state, id).seq}
      _ -> result == {:ok, state.seq + length(kept)}
    end
  end

  # Whatever became of the rows a client lacks, it holds what the view says.
  def postcondition(state, {:call, _, :old_rows, [{_, id} = key, changes]} = c, got) do
    tagged(
      :old_rows,
      postcondition(state, {:call, __MODULE__, :commit, [id, changes]}, got.committed)
    ) and
      postcondition(next_state(state, got, c), {:call, __MODULE__, :check, [key]}, got.held)
  end

  # The function sees the stream as the model has it.
  def postcondition(state, {:call, _, :transact, [id, _]}, result),
    do: result == comparable(fold(state, id))

  def postcondition(state, {:call, _, :state, [id]}, result),
    do: result == comparable(fold(state, id))

  def postcondition(state, {:call, _, :open_read, [_, id]}, result),
    do: result == {:ok, fold(state, id).seq}

  # However the stream moved on, the read walks it as it took it.
  def postcondition(state, {:call, _, :finish_read, [reader]}, result),
    do: result == comparable(state.reads[reader].fold)

  def postcondition(state, {:call, _, :subscribers, [id]}, result) do
    expected =
      for {{name, ^id}, %{active: true}} <- state.subs, into: MapSet.new(), do: collector(name)

    result == expected
  end

  def postcondition(state, {:call, _, :check, [{_name, id} = key]}, got) do
    sub = state.subs[key]
    upto = sub.until || fold(state, id).seq

    tagged(:stale, got.stale == Enum.map(sub.told, &{&1, :resync})) and
      check(sub.mode, sub, got, state, id, upto)
  end

  # Its tag paged it, down to the floor the model moved it to.
  def postcondition(state, {:call, _, :more, [{_, id} = key, _, _]} = c, got) do
    after_page = next_state(state, got, c)

    tagged(:paged, got.pages > 0) and
      postcondition(after_page, {:call, __MODULE__, :check, [key]}, got.held) and
      tagged(:floor, got.held.floor == after_page.subs[key].window.floor) and
      told_what_it_lacks?(after_page.subs[key], got.held, fold(after_page, id))
  end

  # A tag that is not its own paged nothing, and moved no floor.
  def postcondition(state, {:call, _, :more_stale, [key, _, _]}, got) do
    tagged(:paged_stale, got.pages == 0) and
      postcondition(state, {:call, __MODULE__, :check, [key]}, got.held) and
      tagged(:floor_stale, got.held.floor == state.subs[key].window.floor)
  end

  def postcondition(
        state,
        {:call, _, :subscribe_client, [name, id, _kinds, {:partial, _}, _tag]} = c,
        got
      ) do
    after_open = next_state(state, got, c)
    key = {name, id}

    postcondition(after_open, {:call, __MODULE__, :check, [key]}, got) and
      told_what_it_lacks?(after_open.subs[key], got, fold(after_open, id))
  end

  def postcondition(state, {:call, _, call, [_ | _] = args} = c, got)
      when call in [:subscribe_plain, :watch, :subscribe_client, :resume, :rekind] do
    key =
      case args do
        [{_name, _id} = key | _] -> key
        [name, id | _] -> {name, id}
      end

    postcondition(next_state(state, got, c), {:call, __MODULE__, :check, [key]}, got)
  end

  # A cut a client was just sent, against the whole stream: the floor's run is cut, the
  # number of its turn items the client lacks is the one it is told, and none of them is a
  # user's message, running work, or what an item it holds points to.
  defp told_what_it_lacks?(%{window: %{cut: cut}} = sub, held, st) do
    lacks? = fn {kind, id, entity} ->
      entity["runId"] == cut.run and kind in StreamState.windowed() and
        not Map.has_key?(held.entities, {kind, id})
    end

    whole = Enum.to_list(StreamState.rows(st))
    lacks = if sub.kinds == nil, do: Enum.filter(whole, lacks?), else: []
    items = for {"turn-item", _, item} <- lacks, do: item

    pointed_to =
      for {_, entity} <- held.entities,
          key <- ~w(parentItemId nodeId messageId),
          to = entity[key],
          into: MapSet.new(),
          do: to

    # A shrunk case can have lost the change that gave the run its ordinal.
    run = StreamState.get(st, "run")[cut.run]
    ordinal = run["ordinal"] || 0

    tagged(:cut, held.cut == cut and held.floor == ordinal) and
      tagged(:cut_of_a_run_held, run["status"] != "rolled_back") and
      tagged(:cut_count, sub.kinds != nil or length(items) == cut.items) and
      tagged(
        :lacks_nothing_shown,
        not Enum.any?(lacks, fn {_, id, entity} ->
          entity["type"] in ~w(user_message subagent) or entity["role"] == "user" or
            id in pointed_to
        end) and not Enum.any?(items, &(&1["status"] in ~w(running waiting)))
      )
  end

  defp told_what_it_lacks?(_sub, held, _st), do: tagged(:no_cut, held.cut == nil)

  # Only deltas since the row was last seen: the stream put that row again or nothing,
  # and it is still the row.
  def postcondition(state, {:call, _, :shell_row, [id]}, got) do
    case state.shell do
      %{^id => %{now: seen}} -> tagged(:row_kept, kept?(seen, got))
      _ -> true
    end
  end

  # A stream with no thread has no row to put or store.
  def postcondition(_state, {:call, _, :remake_shell, [_id]}, %{now: now} = got) do
    if now,
      do: tagged(:remade_row, got.put == [now] and got.stored == now),
      else: tagged(:no_row_made, got.put == [] and got.stored == nil)
  end

  # Only the pending timer writes the row, as it is; one a flush or an earlier timer
  # overtook writes nothing.
  def postcondition(state, {:call, _, :debounce, [id]}, %{pushed: pushed, fired: fired}) do
    kept =
      case state.shell do
        %{^id => %{now: seen}} -> Enum.all?(pushed ++ fired, &(&1 == seen))
        _ -> true
      end

    tagged(:one_timer_writes, length(fired) <= 1) and
      tagged(:flush_settled, fired == [] or not MapSet.member?(state.flushed, id)) and
      tagged(:debounced_row_kept, kept)
  end

  # The reply changed nothing the row shows, nor did anything since it was last seen.
  def postcondition(state, {:call, _, :stream_reply, [id, _]}, got) do
    postcondition(state, {:call, __MODULE__, :shell_row, [id]}, got.before) and
      tagged(:reply_kept_row, kept?(got.before.now, got))
  end

  def postcondition(_state, {:call, _, :bulk, _}, {:ok, _}), do: true
  def postcondition(_state, _call, result), do: result == :ok

  # A subscription's messages: what it lacked, `live`, then every later change. What
  # it holds at the end is the stream as of the last change it was sent.
  defp check(:plain, sub, got, state, id, upto) do
    {initial, live} = split_live(got.msgs, &match?({:live, _}, &1))
    live = if live == :no_live, do: [:no_live], else: live
    events = events(state, id)
    missed = Enum.filter(events, &(&1.seq > (got.from || 0) and &1.seq <= sub.live))

    replays? =
      is_integer(got.from) and got.from <= sub.live and length(missed) <= @max_replay

    initial_ok =
      if replays?,
        do:
          match?([{:events, _}], initial) and
            strip(elem(hd(initial), 1)) == strip(Enum.reject(missed, &StreamState.void?/1)),
        else:
          snapshot_ok?(
            initial,
            sub.live,
            Enum.to_list(StreamState.rows(fold_until(state, id, sub.live)))
          )

    tail = Enum.filter(events, &(&1.seq > sub.live and &1.seq <= upto))

    tagged(:initial, initial_ok) and
      tagged(
        :live,
        Enum.flat_map(live, fn
          {:events, evs} -> strip(evs)
          other -> [other]
        end) == strip(tail)
      ) and
      tagged(:holds, got.entities == entities(fold_until(state, id, upto)))
  end

  defp check(:watch, sub, got, state, id, upto) do
    commits = state.streams |> get_in([id, :commits]) |> List.wrap()
    changed = for seq <- commits, seq > sub.live and seq <= upto, do: {:changed, seq}
    tagged(:watch, got.msgs == [{:live, sub.live} | changed])
  end

  defp check(:client, sub, got, state, id, upto) do
    {initial, live} = split_live(got.msgs, &match?({:live, _, _}, &1))
    view = %{kinds: sub.kinds, window: sub.window}

    expected =
      for {kind, eid, e} <- View.rows(view, fold_until(state, id, upto)),
          into: %{},
          do: {{kind, eid}, e}

    live = if live == :no_live, do: [:no_live], else: live
    fresh? = got.from == nil

    # Inside one commit a rolled-back run's items follow its other events, so it is
    # the offsets each message moves the client to that only go forward.
    sent = for {:events, evs, seq} <- live, do: {Enum.map(evs, & &1.seq), seq}
    offsets = Enum.map(sent, &elem(&1, 1))

    tagged(:live_marker, Enum.any?(got.msgs, &match?({:live, s, _} when s == sub.live, &1))) and
      tagged(:fresh_snapshot, not fresh? or match?([{:snapshot, _, _, _, _, _} | _], initial)) and
      tagged(
        :messages,
        Enum.all?(live, &(page?(&1, sub.partial) or match?({:events, _, _}, &1)))
      ) and
      tagged(
        :ordered,
        offsets == Enum.uniq(Enum.sort(offsets)) and
          Enum.all?(sent, fn {seqs, seq} -> Enum.all?(seqs, &(&1 > sub.live and &1 <= seq)) end) and
          Enum.all?(offsets, &(&1 <= upto))
      ) and
      tagged(:holds, got.entities == expected)
  end

  # Only a client that said it understands one is told of a cut.
  defp page?(message, true), do: match?({:page, _, _, _, _, _}, message)
  defp page?(message, false), do: match?({:page, _, _, _, _}, message)

  defp split_live(msgs, live?) do
    case Enum.split_while(msgs, &(not live?.(&1))) do
      {initial, [_live | rest]} -> {initial, rest}
      {initial, []} -> {initial, :no_live}
    end
  end

  defp snapshot_ok?(initial, seq, rows) do
    parts = for {:snapshot, ^seq, _at, part, more} <- initial, do: {part, more}
    mores = Enum.map(parts, &elem(&1, 1))

    length(parts) == length(initial) and parts != [] and List.last(mores) == :done and
      Enum.all?(Enum.drop(mores, -1), &(&1 == :more)) and
      strip_rows(Enum.flat_map(parts, &elem(&1, 0))) == strip_rows(rows)
  end

  defp tagged(_tag, true), do: true

  defp tagged(tag, false) do
    IO.puts("check failed: #{tag}")
    false
  end

  defp strip(:no_live), do: :no_live
  defp strip(events), do: Enum.map(events, &Map.take(&1, [:seq, :kind, :entity, :patch]))
  defp strip_rows(rows), do: rows

  defp entities(st),
    do: for({kind, id, e} <- StreamState.rows(st), into: %{}, do: {{kind, id}, e})

  # What anyone reading the stream sees, whichever of its runs memory holds: hot
  # and cold are the stream's business, so they must not show, but for running work.
  defp comparable(st) do
    changed =
      case StreamState.changed_since(st, 0) do
        :unknown -> :unknown
        {upserts, deletes} -> {Enum.to_list(upserts), deletes}
      end

    %{
      seq: st.seq,
      since: st.since,
      rows: Enum.to_list(StreamState.rows(st)),
      changed: changed,
      counts: StreamState.item_counts(st),
      # Read from memory alone, as what decides on running work does.
      working:
        for(
          %{"type" => type, "status" => status} = item <- StreamState.list(st, "turn-item"),
          type in ~w(command_execution dynamic_tool subagent) and status in ~w(running waiting),
          do: item
        )
        |> Enum.sort()
    }
  end

  # --- system under test --------------------------------------------------------

  defp collector(name), do: Process.get({:collector, name})

  def commit(id, changes), do: Streams.commit(id, :thread, changes) |> timer_set(id)

  def old_rows({name, id}, changes),
    do: %{committed: commit(id, changes), held: Collector.get(collector(name), id)}

  def transact(id, changes),
    do: Streams.transact(id, :thread, fn st -> {changes, comparable(st)} end) |> timer_set(id)

  # A failing decision fails its caller only: the stream, its state and its
  # subscribers stay as they were (`subscribers`/`check` see to the last two).
  def transact_raise(id) do
    pid = Streams.ensure(id)

    try do
      Streams.transact(id, :thread, fn _ -> raise ArgumentError, "decided badly" end)
    rescue
      ArgumentError -> if Streams.ensure(id) == pid, do: :ok, else: :restarted
    end
  end

  # Appends to the store, not through the stream, as an import does, then stops the
  # stream as the import then does.
  def write_behind(id, changes) do
    # Written as the server would record them: `:unchanged` never reaches the log.
    changes = Enum.reject(changes, &match?({_, _, :unchanged}, &1))
    if changes != [], do: {:ok, _} = Store.append([{:thread, id, changes}])
    Streams.stop(id)
  end

  def bulk(id, n), do: Streams.commit(id, :thread, bulk_changes(n)) |> timer_set(id)

  # Keeps the sidebar row timer the stream set (its message), for `debounce/1` to
  # deliver as time passing would; passes `result` through.
  defp timer_set(result, id) do
    with [{pid, _}] <- Registry.lookup(HalC2.Streams.Registry, id),
         %{shell_scheduled: ref} when is_reference(ref) <- :sys.get_state(pid),
         do: Process.put({:timers, id}, [{pid, ref} | Process.get({:timers, id}, [])])

    result
  end

  # Time passing for the stream's sidebar row: every timer it set fires, those a flush
  # or an earlier timer overtook as well, in the order they were set. `pushed` holds
  # the rows put before (a timer that fired on its own), `fired` the rows they put.
  def debounce(id) do
    timers = Process.delete({:timers, id}) || []
    pid = with [{pid, _}] <- Registry.lookup(HalC2.Streams.Registry, id), do: pid

    # What the stream already put reaches the recorder before this sync does.
    if is_pid(pid), do: :ok = Streams.flush_shell(id)
    pushed = ShellRecorder.take(Process.get(:shell), id)

    if is_pid(pid) do
      for {^pid, ref} <- Enum.reverse(timers), do: send(pid, {:shell, ref})
      # Nothing is pending now, so this only orders their rows before the take.
      :ok = Streams.flush_shell(id)
    end

    %{pushed: pushed, fired: ShellRecorder.take(Process.get(:shell), id)}
  end

  defp kept?(seen, got), do: got.now == seen and Enum.all?(got.pushed, &(&1 == seen))

  # The row before and after a reply streams in: the deltas, committed one flush apart
  # as the turn writer's throttle has them, each with its chance to reach the shell.
  def stream_reply(id, changes) do
    before = shell_row(id)

    for change <- changes do
      {:ok, _} = commit(id, [change])
      :ok = Streams.flush_shell(id)
    end

    Map.put(shell_row(id), :before, before)
  end

  # The rows the stream put to the shell since the last look, its pending one
  # included, and its row now.
  def shell_row(id) do
    :ok = Streams.flush_shell(id)
    pushed = ShellRecorder.take(Process.get(:shell), id)
    %{pushed: pushed, now: Streams.read(id, &Projection.row(Store.path(), id, &1))}
  end

  # What the stream put as it made its row again, the row stored then, and its row now.
  def remake_shell(id) do
    :ok = Streams.flush_shell(id)
    _ = ShellRecorder.take(Process.get(:shell), id)
    :ok = Streams.remake_shell(id)
    put = ShellRecorder.take(Process.get(:shell), id)
    stored = List.keyfind(Store.list_shell(Store.path()), id, 0)

    %{
      put: put,
      stored: with({^id, kind, row} <- stored, do: {kind, row}),
      now: Streams.read(id, &Projection.row(Store.path(), id, &1))
    }
  end

  # Deletions of entities that never were: each one is recorded, so enough of them
  # also move the point before which the stream forgets what changed.
  defp bulk_changes(n), do: for(i <- 1..n, do: {"note", "b#{i}", %{"d" => true}})

  def subscribe_plain(name, id, from) do
    offset = if from == :bogus, do: 1_000_000_000
    :ok = Collector.reset(collector(name), id, offset, false)
    :ok = Streams.subscribe(id, collector(name), offset)
    Collector.get(collector(name), id)
  end

  def watch(name, id) do
    :ok = Collector.reset(collector(name), id, nil, false)
    :ok = Streams.watch(id, collector(name))
    Collector.get(collector(name), id)
  end

  def subscribe_client(name, id, kinds, window, tag) do
    :ok = Collector.reset(collector(name), id, nil, false, tag)

    client =
      case window do
        {:partial, n} -> %{window: {:items, n}, partial: true}
        _ -> %{window: window}
      end

    client = client |> Map.put(:kinds, Enum.at(@kinds, kinds)) |> with_tag(tag)
    :ok = Streams.subscribe(id, collector(name), nil, client)
    Collector.get(collector(name), id)
  end

  defp with_tag(client, nil), do: client
  defp with_tag(client, tag), do: Map.put(client, :tag, tag)

  # Subscribes again from what the collector holds, asking for what it had.
  def resume({name, id}, {mode, kinds, windowed?, partial?}, tag) do
    pid = collector(name)
    held = Collector.get(pid, id)

    :ok =
      case mode do
        :plain ->
          :ok = Collector.reset(pid, id, held.offset, true)
          Streams.subscribe(id, pid, held.offset)

        :watch ->
          :ok = Collector.reset(pid, id, nil, false)
          Streams.watch(id, pid)

        :client ->
          :ok = Collector.reset(pid, id, held.offset, true, tag)
          client = held |> held_window(windowed?, partial?) |> Map.put(:kinds, kinds)
          Streams.subscribe(id, pid, held.offset, with_tag(client, tag))
      end

    Collector.get(pid, id)
  end

  defp held_window(held, windowed?, partial?) do
    client = %{handle: held.handle, window: if(windowed?, do: {:floor, held.floor})}
    if partial?, do: Map.merge(client, %{partial: true, cut: held.cut}), else: client
  end

  # Resumes a client from what it holds, but asking for other kinds: what it holds
  # is not a copy of those, so it must start over.
  def rekind({name, id}, kinds, {windowed?, partial?}, tag) do
    pid = collector(name)
    held = Collector.get(pid, id)
    :ok = Collector.reset(pid, id, held.offset, true, tag)
    client = held |> held_window(windowed?, partial?) |> Map.put(:kinds, Enum.at(@kinds, kinds))
    :ok = Streams.subscribe(id, pid, held.offset, with_tag(client, tag))
    Collector.get(pid, id)
  end

  def unsubscribe(name, id) do
    Streams.unsubscribe(id, collector(name))
  end

  # The unsubscribe of a follow that gave up, by a tag its subscription does not have
  # now: it ends nothing.
  def unsubscribe_stale(name, id, tag),
    do: Streams.unsubscribe(id, collector(name), real_tag(tag))

  def unsubscribe_tagged(name, id, tag), do: Streams.unsubscribe(id, collector(name), tag)

  defp real_tag(:unknown), do: {node(), make_ref()}
  defp real_tag(tag), do: tag

  def crash_subscriber(name) do
    pid = collector(name)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    receive do: ({:DOWN, ^ref, _, _, _} -> :ok)
    Process.put({:collector, name}, Collector.start())
    :ok
  end

  def more(key, items, tag), do: paging(key, items, tag)

  # A `more` of a subscription replaced since, or of one that never was.
  def more_stale(key, items, tag), do: paging(key, items, real_tag(tag))

  # What a `more` sent the subscription's own tag, and what its subscriber holds then.
  defp paging({name, id}, items, tag) do
    pid = collector(name)
    pages = fn held -> Enum.count(held.msgs, &(page?(&1, true) or page?(&1, false))) end
    before = pages.(Collector.get(pid, id))
    :ok = Streams.more(id, pid, items, tag)
    held = Collector.get(pid, id)
    %{pages: pages.(held) - before, held: held}
  end

  def check({name, id}), do: Collector.get(collector(name), id)

  def state(id), do: Streams.read(id, &comparable/1)

  # A reader takes the stream's state, and walks it only when `finish_read/1` says.
  def open_read(reader, id) do
    parent = self()

    pid =
      spawn(fn ->
        Streams.read(id, fn st ->
          send(parent, {:opened, self(), st.seq})
          receive do: (:walk -> send(parent, {:walked, self(), comparable(st)}))
        end)
      end)

    Process.put({:reader, reader}, pid)
    ref = Process.monitor(pid)

    receive do
      {:opened, ^pid, seq} ->
        Process.demonitor(ref, [:flush])
        {:ok, seq}

      {:DOWN, ^ref, :process, ^pid, reason} ->
        {:down, reason}
    end
  end

  def finish_read(reader) do
    pid = Process.delete({:reader, reader})
    ref = Process.monitor(pid)
    send(pid, :walk)

    receive do
      {:walked, ^pid, walked} ->
        Process.demonitor(ref, [:flush])
        walked

      {:DOWN, ^ref, :process, ^pid, reason} ->
        {:down, reason}
    end
  end

  def subscribers(id) do
    case Registry.lookup(HalC2.Streams.Registry, id) do
      # The registry forgets a stream a moment after it stops.
      [{pid, _}] ->
        try do
          pid |> :sys.get_state() |> Map.fetch!(:subscribers) |> Map.keys() |> MapSet.new()
        catch
          :exit, {:noproc, _} -> MapSet.new()
        end

      [] ->
        MapSet.new()
    end
  end

  # What its idle timeout does: the stream stops, and starts again on next use. The
  # Registry can still list a stream that stopped a moment ago; monitoring it gives
  # `:noproc`: already stopped, reason unknowable. That trades away crash evidence
  # in the lookup-to-monitor window (a crash there also reports `:noproc`), so do
  # not trust `idle_stop/1` as proof a stop was clean.
  def idle_stop(id) do
    case Registry.lookup(HalC2.Streams.Registry, id) do
      [{pid, _}] ->
        ref = Process.monitor(pid)
        send(pid, :timeout)

        receive do
          {:DOWN, ^ref, _, _, reason} -> if(reason in [:normal, :noproc], do: :ok, else: reason)
        end

      [] ->
        :ok
    end
  end

  def crash_stream(id, reason) do
    case Registry.lookup(HalC2.Streams.Registry, id) do
      [{pid, _}] ->
        ref = Process.monitor(pid)
        Process.exit(pid, reason)
        receive do: ({:DOWN, ^ref, _, _, _} -> :ok)

      [] ->
        :ok
    end
  end

  # The stream stops, and its storage is left as an older MC left it: no hot snapshot
  # nor cold rows, one whole snapshot as of `back` events before its last instead.
  def to_legacy(id, back) do
    crash_stream(id, :kill)
    path = Store.path()
    last = Store.reduce_stream(path, id, 0, 0, fn event, _ -> event.seq end)
    at = max(last - back, 0)

    legacy =
      Store.reduce_stream(path, id, 0, StreamState.new(), fn event, state ->
        if event.seq <= at, do: StreamState.apply_event(state, event), else: state
      end)

    if last > 0 do
      legacy = %{Map.from_struct(legacy) | v: 3} |> Map.drop([:floor, :dirty, :src])
      blob = :erlang.term_to_binary(Map.put(legacy, :__struct__, StreamState), [:compressed])
      {:ok, db} = Exqlite.Sqlite3.open(path)

      try do
        for sql <- [
              "DELETE FROM hot_snapshots WHERE stream = (SELECT key FROM streams WHERE id = ?1)",
              "DELETE FROM cold WHERE stream = (SELECT key FROM streams WHERE id = ?1)"
            ],
            do: sql!(db, sql, [id])

        sql!(
          db,
          "INSERT INTO snapshots (stream, seq, state) SELECT key, ?2, ?3 FROM streams WHERE id = ?1 ON CONFLICT(stream) DO UPDATE SET seq = excluded.seq, state = excluded.state",
          [id, at, {:blob, blob}]
        )
      after
        Exqlite.Sqlite3.close(db)
      end
    end

    :ok
  end

  defp sql!(db, sql, args) do
    {:ok, stmt} = Exqlite.Sqlite3.prepare(db, sql)
    :ok = Exqlite.Sqlite3.bind(stmt, args)
    :done = Exqlite.Sqlite3.step(db, stmt)
    :ok = Exqlite.Sqlite3.release(db, stmt)
  end

  # Loads a stream (either from its current storage or from a legacy snapshot)
  # while a second connection holds the write lock past the store's retries,
  # exercising `StreamState.load/3` (`put_snapshot`) and legacy `migrate/3`
  # (`put_cold`) without crashing the stream or losing any entities.
  def locked_load(id, mode) do
    if mode == :current, do: crash_stream(id, :kill), else: to_legacy(id, mode)
    store = Process.whereis(Store)
    turn = hold_migration_turn()

    under_lock(store, fn ->
      pid = Streams.ensure(id)
      migration = :sys.get_state(pid).migration

      if is_pid(migration) do
        ref = Process.monitor(migration)
        release_migration_turn(turn)
        receive do: ({:DOWN, ^ref, :process, ^migration, :normal} -> :ok)
      else
        release_migration_turn(turn)
      end

      state = :sys.get_state(pid)

      if state.migration == nil and Process.alive?(pid) and Streams.ensure(id) == pid and
           Process.whereis(Store) == store,
         do: :ok,
         else: {:unexpected_state, state.migration, Process.alive?(pid)}
    end)
  end

  # Exercises shell projection (`put_shell`), compaction (`put_snapshot`), and
  # commit (`append`) against a live stream while a second connection holds the
  # write lock past the store's retries: none of them crash the stream or store,
  # and memory keeps every entity unchanged.
  def locked_write(id) do
    store = Process.whereis(Store)
    pid = Streams.ensure(id)

    under_lock(store, fn ->
      send(pid, :shell)
      state = :sys.get_state(pid)
      compacted = StreamState.compact(state.stream, Store)

      commit_res =
        try do
          Streams.commit(id, :thread, [{"note", "locked", %{"s" => %{"v" => 1}}}])
        rescue
          e in HalC2.Streams.Unrecorded -> {:unrecorded, e.error}
        end

      if state.shell_scheduled == false and compacted == state.stream and
           commit_res == {:unrecorded, "database is locked"} and Process.alive?(pid) and
           Streams.ensure(id) == pid and Process.whereis(Store) == store,
         do: :ok,
         else: {:unexpected, commit_res, compacted == state.stream, Process.alive?(pid)}
    end)
  end

  defp under_lock(store, fun) do
    set_busy_timeout(store, 10)
    parent = self()

    locker =
      spawn_link(fn ->
        {:ok, db} = Exqlite.Sqlite3.open(Store.home_path())
        :ok = Exqlite.Sqlite3.execute(db, "BEGIN IMMEDIATE")
        send(parent, {:locked, self()})

        receive do
          {:release, from} ->
            :ok = Exqlite.Sqlite3.execute(db, "ROLLBACK")
            Exqlite.Sqlite3.close(db)
            send(from, {:released, self()})
        end
      end)

    receive do: ({:locked, ^locker} -> :ok)

    try do
      fun.()
    after
      send(locker, {:release, self()})
      receive do: ({:released, ^locker} -> :ok)
      if Process.alive?(store), do: set_busy_timeout(store, 5000)
    end
  end

  defp set_busy_timeout(store, ms) do
    :sys.replace_state(store, fn state ->
      :ok = Exqlite.Sqlite3.execute(state.db, "PRAGMA busy_timeout = #{ms}")
      state
    end)
  end

  defp hold_migration_turn do
    parent = self()

    pid =
      spawn_link(fn ->
        :ok = HalC2.Streams.Migrations.turn()
        send(parent, {:turn_held, self()})

        receive do
          {:release_turn, from} -> send(from, {:turn_released, self()})
        end
      end)

    receive do: ({:turn_held, ^pid} -> :ok)
    pid
  end

  defp release_migration_turn(pid) do
    ref = Process.monitor(pid)
    send(pid, {:release_turn, self()})
    receive do: ({:turn_released, ^pid} -> :ok)
    receive do: ({:DOWN, ^ref, :process, ^pid, :normal} -> :ok)
  end

  def restart_streams, do: HalC2.Prop.restart_service(Streams)
  def restart_store, do: HalC2.Prop.restart_service(Store)
end
