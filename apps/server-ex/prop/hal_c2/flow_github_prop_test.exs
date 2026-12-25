defmodule HalC2.FlowGitHubPropTest do
  @moduledoc """
  The GitHub trigger end to end (`HalC2.Flows.GitHubPoll` and each flow's
  `HalC2.Flows.Live`) against a model of who listens: two flows, each with a
  GitHub trigger on one repository, are turned on and off while issues open,
  gain labels and get comments, with looks, the flows' processes restarting and
  settles (looks enough to read every page) in between, and comments deleted
  between looks. The fake GitHub lists each feed oldest change
  first from `since`, a row a page, so a look stops at its page cap and the next
  carries on.

  Also: a comment GitHub lists only some time after it was made, below newer
  ones already read (held, then revealed by hand or once `@reveal_s` old, as
  GitHub shows a row well within the poller's overlap); the poller losing its
  cursor, so everything since the earliest arm is delivered again, runs long
  pruned among it; a flow turned off and on within one second, or while its
  process is busy, armed only once the clock has moved past something that
  happened after it was turned on; a flow turned on while its process cannot
  start, which stays on with no arm (holding every flow's cursor on the
  repository) until a settle lets it start; a flow's process dying just before a
  look, which starts it again though the registry still names the dead one; an
  item opened with a label GitHub reports a few seconds after the opening, which
  starts a run of its own, as does a label put on just after a flow heard the
  opening and was turned off and on within its second;
  comments deleted while a look pages through them, once or twice, at any page
  it asks of a second it reads by page number, going on or reading back, so one
  can move an unread comment onto a page a look already read, in a second an
  earlier look read in part; comments GitHub shows in a
  second already read, at or behind the cursor; a node pointed at another
  repository, or at none, and back, or at the same one spelled in another case
  (which keeps what it hears), or collapsed and opened (which keeps it too); the
  repository going out of sight of the sign-in during a
  look, once its feeds have answered (GitHub then answers its items as gone);
  and the clock jumping past the poller's overlap.

  The model keeps, for each flow, the spans it listened (on and pointed at the
  repository), apart from the arm records the code keeps. After every command:

    * no flow started twice for the same happening (its runs' receipt keys never
      repeat);
    * a flow started only for what happened while it listened, from the moment
      it was turned on or pointed back (a flow turned off and on again, or
      pointed away and back, does not hear the time between), and a run it
      started anew only for what happened while it listened since the last
      command (one turned off and on again does not hear, late, what its earlier
      turning on missed);

  and after a settle, a flow that listens has started for everything that
  happened since it last began to and is still there.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Flows
  alias HalC2.Flows.{GitHubEvents, GitHubPoll}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @flows ~w(a b)
  @start 1_767_225_600
  # Every command moves the clock this far first, so no two happenings share a
  # second but those one command makes.
  @tick 11
  @per_page 1
  # A look reads five pages of rows it had not read, a row a page: a settle
  # looks enough times to read every row GitHub holds, and a few more for the
  # flows the first wakes (`settle/0`).
  @pages 5
  # A held comment shows by this age at the latest.
  @reveal_s 300
  # What `wait` moves the clock, past the poller's ten-minute overlap.
  @wait_s 700

  property "a flow starts once for each happening while it is on, and for nothing else",
    numtests: HalC2.Prop.numtests(40),
    max_size: 60 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start()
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

  defp start do
    home = HalC2.Prop.scratch_home("flow-github")
    HalC2.Prop.put_env(:flow_github_poll_ms, 3_600_000)
    HalC2.Prop.put_env(:flow_github_per_page, @per_page)
    HalC2.Prop.put_env(:flow_github_clock, fn -> DateTime.from_unix!(github(& &1.clock)) end)
    HalC2.Prop.put_env(:flow_github_api, &answer/3)

    HalC2.Prop.start_services([
      %{
        id: :github,
        start:
          {Agent, :start_link,
           [
             fn ->
               %{
                 clock: @start,
                 items: %{},
                 comments: [],
                 held: [],
                 events: %{},
                 ids: 0,
                 paged: nil,
                 deleting: nil,
                 hidden: false
               }
             end,
             [name: __MODULE__.GitHub]
           ]}
      },
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.ScheduledTasks,
      HalC2.Flows.Supervisor
    ])

    Process.put(:flows, Map.new(@flows, &{&1, create(&1)}))
  end

  @widgets "github.com/acme/widgets"

  defp create(name) do
    {:ok, %{"id" => flow_id}} = Flows.create("Prop #{name}")

    {:ok, _} =
      Flows.add_node(%{
        "flowId" => flow_id,
        "type" => "trigger.github",
        "position" => %{"x" => 0, "y" => 0},
        "config" => %{"repository" => "acme/widgets"}
      })

    flow_id
  end

  # --- the fake GitHub ------------------------------------------------------------------

  defp github(fun), do: Agent.get(__MODULE__.GitHub, fun)

  defp at(seconds), do: DateTime.from_unix!(seconds) |> DateTime.to_iso8601()

  # The two feeds as GitHub sorts and filters them (changed after `since`, oldest
  # change first, as the look must ask) and an item's issue events (oldest first), `per_page`
  # at a time, with an ETag per page; and an issue on its own.
  defp answer(repo, endpoint, etag) do
    answer =
      if github(& &1.hidden) and not String.contains?(endpoint, "sort=updated"),
        do:
          {:error, "GitHub has no such repository, or this machine's gh sign-in cannot see it."},
        else: answer_now(repo, endpoint, etag)

    # Each delete `look_deleting/4` holds goes once a look is to ask another page
    # of one second's comments (after a full page all changed at the second asked),
    # the first after `skip` such pages.
    with true <- String.contains?(endpoint, "/issues/comments?"),
         {:ok, [_ | _] = rows, _tag} <- answer,
         true <- length(rows) == @per_page,
         %{"since" => since} <- URI.decode_query(URI.parse(endpoint).query),
         true <- GitHubEvents.unix(List.last(rows)["updated_at"]) == GitHubEvents.unix(since) + 1,
         do: Agent.update(__MODULE__.GitHub, &paged_delete/1)

    answer
  end

  # Every other repository is empty.
  defp answer_now(repo, endpoint, etag) do
    %{path: path, query: query} = URI.parse(endpoint)
    query = URI.decode_query(query || "")
    state = github(& &1)

    state =
      if repo["key"] == @widgets,
        do: state,
        else: %{state | items: %{}, comments: [], events: %{}}

    since = if query["since"], do: GitHubEvents.unix(query["since"])

    rows =
      cond do
        String.ends_with?(path, "/issues/comments") ->
          changed(query, state.comments, since, & &1["id"])

        match = Regex.run(~r{/issues/(\d+)/events$}, path) ->
          state.events[String.to_integer(Enum.at(match, 1))] || []

        String.ends_with?(path, "/issues") ->
          changed(query, Map.values(state.items), since, & &1["number"])

        match = Regex.run(~r{/issues/(\d+)$}, path) ->
          {:item, state.items[String.to_integer(List.last(match))]}
      end

    case rows do
      {:item, item} ->
        {:ok, item}

      rows ->
        per_page = String.to_integer(query["per_page"])
        page = String.to_integer(query["page"] || "1")
        rows = rows |> Enum.drop((page - 1) * per_page) |> Enum.take(per_page)
        tag = "\"#{:erlang.phash2(rows)}\""
        if tag == etag, do: :not_modified, else: {:ok, rows, tag}
    end
  end

  defp changed(query, rows, since, id) do
    {"updated", "asc"} = {query["sort"], query["direction"]}

    rows
    |> Enum.filter(&(since == nil or GitHubEvents.unix(&1["updated_at"]) > since))
    |> Enum.sort_by(&{GitHubEvents.unix(&1["updated_at"]), id.(&1)})
  end

  # --- model ----------------------------------------------------------------------------

  # `spans`: each flow's spans listening, newest first, `{from, until or nil}`;
  # `on`: the flows on; `away`: those pointed at another repository; `paged`:
  # the second of the latest comments made together; `happened`:
  # `{key, second}` with keys as the runs' receipt keys end; `comments`: the
  # comments still there, newest first, `{id, item}`; `deleted`: the keys of those
  # that went; `held`: comments made but not yet shown, `{id, item, second}`;
  # `heard`: each flow's runs' receipt keys as the last command answered them.
  def initial_state,
    do: %{
      clock: @start,
      spans: Map.new(@flows, &{&1, []}),
      on: [],
      away: [],
      paged: nil,
      items: 0,
      ids: 0,
      happened: [],
      comments: [],
      held: [],
      deleted: [],
      heard: Map.new(@flows, &{&1, []})
    }

  def command(state) do
    on = state.on
    off = @flows -- on

    frequency(
      [
        {4, {:call, __MODULE__, :open, []}},
        {1, {:call, __MODULE__, :open_labelled, [choose(1, 4)]}},
        {3, {:call, __MODULE__, :look, []}},
        {1, {:call, __MODULE__, :look_hidden, []}},
        {1, {:call, __MODULE__, :settle, []}},
        {1, {:call, __MODULE__, :restart, []}},
        {1, {:call, __MODULE__, :rewind, []}},
        {1, {:call, __MODULE__, :wait, []}},
        {1,
         {:call, __MODULE__, :point,
          [oneof(@flows), oneof(["acme/widgets", "Acme/Widgets", "acme/gadgets", nil])]}},
        {1, {:call, __MODULE__, :tidy, [oneof(@flows)]}}
      ] ++
        if(off == [],
          do: [],
          else: [
            {2, {:call, __MODULE__, :turn_on, [oneof(off)]}},
            {1, {:call, __MODULE__, :turn_on_failing, [oneof(off)]}}
          ]
        ) ++
        if(on == [],
          do: [],
          else: [
            {1, {:call, __MODULE__, :turn_off, [oneof(on)]}},
            {1, {:call, __MODULE__, :bounce, [oneof(on)]}},
            {1, {:call, __MODULE__, :late_bounce, [oneof(on)]}},
            {1, {:call, __MODULE__, :look_crashed, [oneof(on)]}},
            {1, {:call, __MODULE__, :bounce_label, [oneof(on)]}}
          ]
        ) ++
        if(state.items == 0,
          do: [],
          else: [
            {3, {:call, __MODULE__, :comment, [choose(1, state.items), choose(1, 6)]}},
            {2, {:call, __MODULE__, :hold, [choose(1, state.items)]}},
            {3, {:call, __MODULE__, :label, [choose(1, state.items), oneof(~w(bug docs))]}}
          ]
        ) ++
        if(state.held == [], do: [], else: [{2, {:call, __MODULE__, :reveal, []}}]) ++
        if(state.comments == [],
          do: [],
          else: [
            # Among the newest, where what a look read sits above what it did not.
            {2,
             {:call, __MODULE__, :delete,
              [choose(1, min(length(state.comments), 6)), choose(1, 5)]}},
            {2,
             {:call, __MODULE__, :look_deleting,
              [
                choose(1, min(length(state.comments), 6)),
                choose(1, 5),
                choose(1, 2),
                choose(0, 6)
              ]}}
          ]
        ) ++
        if(late?(state),
          do: [{2, {:call, __MODULE__, :comment_late, [choose(1, state.items), choose(1, 3)]}}],
          else: []
        )
    )
  end

  def precondition(state, {:call, _, fun, [flow]}) when fun in [:turn_on, :turn_on_failing],
    do: not on?(state, flow)

  def precondition(state, {:call, _, fun, [flow]})
      when fun in [:turn_off, :bounce, :late_bounce, :look_crashed, :bounce_label],
      do: on?(state, flow)

  def precondition(state, {:call, _, fun, [n | _]})
      when fun in [:comment, :hold, :label, :comment_late],
      do: n <= state.items and (fun != :comment_late or late?(state))

  def precondition(state, {:call, _, :reveal, []}), do: state.held != []

  def precondition(state, {:call, _, fun, [from, _count | _]})
      when fun in [:delete, :look_deleting],
      do: from <= length(state.comments)

  def precondition(_state, _call), do: true

  defp on?(state, flow), do: flow in state.on

  defp listens?(state, flow), do: on?(state, flow) and flow not in state.away

  # Comments can still show in the second the latest ones were made together:
  # the next command's clock is within the age a held comment shows by.
  defp late?(state), do: state.paged != nil and state.clock + @tick - state.paged <= @reveal_s

  # Opens or closes the flow's span at the clock as `change` makes it listen or not.
  defp relisten(state, flow, change) do
    was = listens?(state, flow)
    state = change.(state)

    case {was, listens?(state, flow), state.spans[flow]} do
      {false, true, spans} ->
        put_in(state.spans[flow], [{state.clock, nil} | spans])

      {true, false, [{from, nil} | rest]} ->
        put_in(state.spans[flow], [{from, state.clock} | rest])

      _ ->
        state
    end
  end

  def next_state(state, heard, call) do
    state = %{
      state
      | clock:
          state.clock + @tick + if(match?({:call, _, :wait, []}, call), do: @wait_s, else: 0),
        heard: heard
    }

    happen(reveal(state, &(elem(&1, 2) <= state.clock - @reveal_s)), call)
  end

  # Shows the held comments `due?` picks, at the top of the list, keyed with
  # when they were made.
  defp reveal(state, due?) do
    {shown, held} = Enum.split_with(state.held, due?)

    %{
      state
      | held: held,
        comments: Enum.map(shown, &{elem(&1, 0), elem(&1, 1)}) ++ state.comments,
        happened: for({id, n, at} <- shown, do: {"#{n}:commented:#{id}", at}) ++ state.happened
    }
  end

  defp happen(state, {:call, _, fun, [flow]}) when fun in [:turn_on, :turn_on_failing],
    do: relisten(state, flow, &%{&1 | on: [flow | &1.on]})

  defp happen(state, {:call, _, :turn_off, [flow]}),
    do: relisten(state, flow, &%{&1 | on: &1.on -- [flow]})

  # Pointed away, or at nothing, it hears nothing; pointed back it hears from
  # then; the same repository spelled in another case keeps what it hears.
  defp happen(state, {:call, _, :point, [flow, repo]}) do
    relisten(state, flow, fn state ->
      away = state.away -- [flow]
      %{state | away: if(repo in ["acme/gadgets", nil], do: [flow | away], else: away)}
    end)
  end

  # Its label is put on `after_s` later, and heard apart from the opening.
  defp happen(state, {:call, _, :open_labelled, [after_s]}) do
    state = happen(state, {:call, nil, :open, []})
    id = state.ids + 1
    label = {"#{state.items}:labelled:#{id}", state.clock + after_s}
    %{state | ids: id, happened: [label | state.happened]}
  end

  defp happen(state, {:call, _, :open, []}) do
    n = state.items + 1
    %{state | items: n, happened: [{"#{n}:opened", state.clock} | state.happened]}
  end

  defp happen(state, {:call, _, :comment, [n, count]}),
    do: %{commented(state, n, count, state.clock) | paged: state.clock}

  defp happen(state, {:call, _, :comment_late, [n, count]}),
    do: commented(state, n, count, state.paged)

  defp happen(state, {:call, _, :hold, [n]}),
    do: %{state | ids: state.ids + 1, held: state.held ++ [{state.ids + 1, n, state.clock}]}

  defp happen(state, {:call, _, :reveal, []}), do: reveal(state, fn _ -> true end)

  defp happen(state, {:call, _, :bounce, [flow]}) do
    case state.spans[flow] do
      [{from, nil} | rest] ->
        put_in(state.spans[flow], [{state.clock, nil}, {from, state.clock} | rest])

      _away ->
        state
    end
  end

  # Turned off and on at the clock, and an item opened three seconds on, before
  # the flow's process arms it.
  defp happen(state, {:call, _, :late_bounce, [flow]}) do
    state = happen(state, {:call, nil, :bounce, [flow]})
    n = state.items + 1
    %{state | items: n, happened: [{"#{n}:opened", state.clock + 3} | state.happened]}
  end

  # An item opened at the clock, which the flow hears before it is turned off and
  # on within that second, and labelled the next: the flow's new turning on hears
  # the label (its old one the opening), as any other flow on does.
  defp happen(state, {:call, _, :bounce_label, [flow]}) do
    n = state.items + 1
    id = state.ids + 1

    state = %{
      state
      | items: n,
        ids: id,
        happened: [
          {"#{n}:labelled:#{id}", state.clock + 1},
          {"#{n}:opened", state.clock} | state.happened
        ]
    }

    case state.spans[flow] do
      [{from, nil} | rest] ->
        put_in(state.spans[flow], [{state.clock, nil}, {from, state.clock + 1} | rest])

      _away ->
        state
    end
  end

  defp happen(state, {:call, _, :look_deleting, [from, count, times, _skip]}),
    do:
      Enum.reduce(1..times, state, fn _, state ->
        happen(state, {:call, nil, :delete, [from, count]})
      end)

  defp happen(state, {:call, _, :delete, [from, count]}) do
    gone = Enum.slice(state.comments, from - 1, count)

    %{
      state
      | comments: state.comments -- gone,
        deleted: state.deleted ++ for({id, n} <- gone, do: "#{n}:commented:#{id}")
    }
  end

  defp happen(state, {:call, _, :label, [n, _label]}),
    do: %{
      state
      | ids: state.ids + 1,
        happened: [{"#{n}:labelled:#{state.ids + 1}", state.clock} | state.happened]
    }

  defp happen(state, _call), do: state

  # `count` comments on item `n` made at `second`, shown now.
  defp commented(state, n, count, second) do
    ids = (state.ids + 1)..(state.ids + count)

    %{
      state
      | ids: state.ids + count,
        comments: Enum.reverse(Enum.map(ids, &{&1, n})) ++ state.comments,
        happened: for(id <- ids, do: {"#{n}:commented:#{id}", second}) ++ state.happened
    }
  end

  # `heard`: each flow's runs' receipt keys, as each command answers them. A run
  # started by this command is of what happened in a span still open at the last.
  def postcondition(state, call, heard) do
    before = state
    state = next_state(state, heard, call)

    Enum.all?(@flows, fn flow ->
      keys = heard[flow]
      happened = state.happened
      may = for {key, second} <- happened, while_on?(state.spans[flow], second), do: key

      open =
        for {_, until} = span <- state.spans[flow], until == nil or until > before.clock, do: span

      may_now = for {key, second} <- happened, while_on?(open, second), do: key

      settled =
        case {call, state.spans[flow]} do
          {{:call, _, :settle, []}, [{from, nil} | _]} ->
            for {key, second} <- happened,
                second > from,
                key not in state.deleted,
                do: key

          _ ->
            []
        end

      keys == Enum.uniq(keys) and keys -- may == [] and
        (keys -- before.heard[flow]) -- may_now == [] and settled -- keys == []
    end)
  end

  defp while_on?(spans, second),
    do:
      Enum.any?(spans, fn {from, until} -> second > from and (until == nil or second < until) end)

  # --- commands -------------------------------------------------------------------------

  # Moves the clock, and shows the held comments `@reveal_s` old.
  defp tick(seconds \\ @tick) do
    Agent.update(__MODULE__.GitHub, fn state ->
      state = %{state | clock: state.clock + seconds}
      show(state, &(GitHubEvents.unix(&1["created_at"]) <= state.clock - @reveal_s))
    end)
  end

  defp show(state, due?) do
    {shown, held} = Enum.split_with(state.held, due?)
    %{state | held: held, comments: shown ++ state.comments}
  end

  defp flow_id(flow), do: Process.get(:flows)[flow]

  def turn_on(flow) do
    tick()
    {:ok, _} = Flows.set_enabled(flow_id(flow), true)
    heard()
  end

  def turn_off(flow) do
    tick()
    {:ok, _} = Flows.set_enabled(flow_id(flow), false)
    heard()
  end

  # Turned on while its process cannot start: it stays on with no arm until a
  # settle (or a `late_bounce/1`) lets it start, and the looks in between hold
  # the repository's cursor.
  def turn_on_failing(flow) do
    tick()
    id = flow_id(flow)

    with [{live, _}] <- Registry.lookup(HalC2.Flows.Registry, id) do
      ref = Process.monitor(live)
      Process.exit(live, :kill)

      receive do
        {:DOWN, ^ref, :process, _, _} -> :ok
      end
    end

    HalC2.Prop.put_env(:streams_hook, {__MODULE__, :fail, [Flows.stream_id(id)]})
    {:ok, %{"enabled" => true}} = Flows.set_enabled(id, true)
    heard()
  end

  defp mend, do: Application.delete_env(:hal_c2, :streams_hook)

  # Points the flow's GitHub trigger at `repo`.
  def point(flow, repo) do
    tick()
    id = flow_id(flow)
    [node_id] = Map.keys(Flows.graph(HalC2.Streams.state(Flows.stream_id(id))).nodes)

    {:ok, _} =
      Flows.update_node(%{
        "flowId" => id,
        "nodeId" => node_id,
        "config" => %{"repository" => repo}
      })

    heard()
  end

  # Collapses the flow's GitHub trigger, or opens it: what it hears stays.
  def tidy(flow) do
    tick()
    id = flow_id(flow)
    [node] = Map.values(Flows.graph(HalC2.Streams.state(Flows.stream_id(id))).nodes)

    {:ok, _} =
      Flows.update_node(%{
        "flowId" => id,
        "nodeId" => node["id"],
        "collapsed" => !node["collapsed"]
      })

    heard()
  end

  @doc false
  def fail(stream, :ensured, stream) do
    if Process.get(:"$initial_call") == {HalC2.Flows.Live, :init, 1},
      do: raise("the flow's stream is not there"),
      else: :ok
  end

  def fail(_stream, _stage, _stream_id), do: :ok

  # Off and on again within the second.
  def bounce(flow) do
    tick()
    {:ok, _} = Flows.set_enabled(flow_id(flow), false)
    {:ok, _} = Flows.set_enabled(flow_id(flow), true)
    heard()
  end

  # Off and on again while the flow's process is busy, which arms it only once the
  # clock is five seconds on, past an item opened three seconds on.
  def late_bounce(flow) do
    tick()
    mend()
    id = flow_id(flow)
    live = HalC2.Flows.Live.ensure(id)
    :ok = :sys.suspend(live)
    :erlang.trace(live, true, [:receive])
    off = Task.async(fn -> Flows.set_enabled(id, false) end)
    called(live)
    on = Task.async(fn -> Flows.set_enabled(id, true) end)
    called(live)
    :erlang.trace(live, false, [:receive])
    shift(3)
    add_item()
    shift(2)
    :ok = :sys.resume(live)
    {:ok, _} = Task.await(off, 30_000)
    {:ok, _} = Task.await(on, 30_000)
    shift(-5)
    heard()
  end

  # An item opened, looked at until the flow hears it (when it watches this
  # repository), the flow turned off and on within that second, and a label put
  # on the next.
  def bounce_label(flow) do
    tick()
    mend()
    add_item()
    n = github(&map_size(&1.items))
    rows = github(&max(n, length(&1.comments)))

    opened =
      Enum.reduce_while(1..(div(rows, @pages) + 3), false, fn _, _ ->
        :ok = GitHubPoll.poll_now()
        if "#{n}:opened" in heard()[flow], do: {:halt, true}, else: {:cont, false}
      end)

    if watches?(flow) and not opened, do: raise("flow #{flow} never heard item #{n} open")

    {:ok, _} = Flows.set_enabled(flow_id(flow), false)
    {:ok, _} = Flows.set_enabled(flow_id(flow), true)

    Agent.update(__MODULE__.GitHub, fn state ->
      id = state.ids + 1
      second = state.clock + 1
      item = state.items[n]

      item = %{
        item
        | "labels" => [%{"name" => "bug"}],
          "updated_at" => at(second)
      }

      event = %{
        "id" => id,
        "event" => "labeled",
        "label" => %{"name" => "bug"},
        "created_at" => at(second)
      }

      %{state | ids: id, events: Map.put(state.events, n, [event])}
      |> put_in([:items, n], item)
    end)

    heard()
  end

  defp watches?(flow) do
    id = flow_id(flow)
    [node] = Map.values(Flows.graph(HalC2.Streams.state(Flows.stream_id(id))).nodes)
    String.downcase(node["config"]["repository"] || "") == "acme/widgets"
  end

  defp called(live) do
    receive do
      {:trace, ^live, :receive, {:"$gen_call", _, _}} -> :ok
    after
      10_000 -> raise "the flow's process was never asked"
    end
  end

  defp shift(seconds), do: Agent.update(__MODULE__.GitHub, &%{&1 | clock: &1.clock + seconds})

  def wait do
    tick(@tick + @wait_s)
    heard()
  end

  def open do
    tick()
    add_item()
    heard()
  end

  # An item opened with a label, which GitHub reports as put on `after_s` later.
  def open_labelled(after_s) do
    tick()
    add_item(["bug"])

    Agent.update(__MODULE__.GitHub, fn state ->
      n = map_size(state.items)
      id = state.ids + 1

      event = %{
        "id" => id,
        "event" => "labeled",
        "label" => %{"name" => "bug"},
        "created_at" => at(state.clock + after_s)
      }

      %{state | ids: id, events: Map.put(state.events, n, [event])}
      |> put_in([:items, n, "updated_at"], at(state.clock + after_s))
    end)

    heard()
  end

  defp add_item(labels \\ []) do
    Agent.update(__MODULE__.GitHub, fn state ->
      n = map_size(state.items) + 1

      item = %{
        "number" => n,
        "title" => "Thing #{n}",
        "state" => "open",
        "labels" => Enum.map(labels, &%{"name" => &1}),
        "user" => %{"login" => "dana"},
        "created_at" => at(state.clock),
        "updated_at" => at(state.clock)
      }

      put_in(state.items[n], item)
    end)
  end

  # `count` comments on item `n` in the same second, so a look can find more than
  # its page cap holds.
  def comment(n, count) do
    tick()

    Agent.update(__MODULE__.GitHub, fn state ->
      %{add_comments(state, n, count, state.clock) | paged: state.clock}
      |> put_in([:items, n, "updated_at"], at(state.clock))
    end)

    heard()
  end

  # `count` more comments on item `n` in the second the latest `comment/2` made
  # its own, listed only now: below that second's rows a look may have read
  # already, at the cursor or behind it.
  def comment_late(n, count) do
    tick()

    Agent.update(__MODULE__.GitHub, &add_comments(&1, n, count, &1.paged))

    heard()
  end

  defp add_comments(state, n, count, second) do
    comments =
      for id <- (state.ids + count)..(state.ids + 1)//-1, do: comment_row(id, n, second)

    %{state | ids: state.ids + count, comments: comments ++ state.comments}
  end

  # A comment on item `n` that GitHub lists only once shown.
  def hold(n) do
    tick()

    Agent.update(__MODULE__.GitHub, fn state ->
      id = state.ids + 1

      %{state | ids: id, held: state.held ++ [comment_row(id, n, state.clock)]}
      |> put_in([:items, n, "updated_at"], at(state.clock))
    end)

    heard()
  end

  # Shows every held comment, once two looks have read the pages above them as
  # they stand (the first may move the cursor, and with it the listing asked for):
  # a held comment older than a shown one then shows below a first page that does
  # not change.
  def reveal do
    tick()
    for _ <- 1..2, do: :ok = GitHubPoll.poll_now()
    Agent.update(__MODULE__.GitHub, &show(&1, fn _ -> true end))
    heard()
  end

  defp comment_row(id, n, clock) do
    %{
      "id" => id,
      "body" => "Hi",
      "issue_url" => "https://api.github.com/repos/acme/widgets/issues/#{n}",
      "user" => %{"login" => "dana"},
      "created_at" => at(clock),
      "updated_at" => at(clock)
    }
  end

  def label(n, label) do
    tick()

    Agent.update(__MODULE__.GitHub, fn state ->
      id = state.ids + 1
      item = state.items[n]

      item = %{
        item
        | "labels" => Enum.uniq(item["labels"] ++ [%{"name" => label}]),
          "updated_at" => at(state.clock)
      }

      event = %{
        "id" => id,
        "event" => "labeled",
        "label" => %{"name" => label},
        "created_at" => at(state.clock)
      }

      %{state | ids: id, events: Map.update(state.events, n, [event], &(&1 ++ [event]))}
      |> put_in([:items, n], item)
    end)

    heard()
  end

  # Deletes `count` comments from the `from`th newest on, as `happen/2` does.
  def delete(from, count) do
    tick()
    Agent.update(__MODULE__.GitHub, &delete_held(%{&1 | deleting: {from, count, 1, 0}}))
    heard()
  end

  # `times` looks during which the same delete goes `times` times, each as a look
  # pages through one second's comments (a row a page), the first once `skip`
  # pages of such a second were asked, a second one at the next: the same look's
  # next page or one it reads back, or the next look's. What did not go during
  # them goes after.
  def look_deleting(from, count, times, skip) do
    tick()
    Agent.update(__MODULE__.GitHub, &%{&1 | deleting: {from, count, times, skip}})
    for _ <- 1..times, do: :ok = GitHubPoll.poll_now()
    for _ <- 1..times, do: Agent.update(__MODULE__.GitHub, &delete_held/1)
    heard()
  end

  defp paged_delete(%{deleting: {from, count, times, skip}} = state) when skip > 0,
    do: %{state | deleting: {from, count, times, skip - 1}}

  defp paged_delete(state), do: delete_held(state)

  defp delete_held(%{deleting: nil} = state), do: state

  defp delete_held(%{deleting: {from, count, times, _skip}} = state) do
    gone = state.comments |> Enum.slice(from - 1, count) |> MapSet.new(& &1["id"])

    %{
      state
      | comments: Enum.reject(state.comments, &(&1["id"] in gone)),
        deleting: if(times > 1, do: {from, count, times - 1, 0})
    }
  end

  def look do
    tick()
    :ok = GitHubPoll.poll_now()
    heard()
  end

  # A look just after the flow's process died, while the registry still names it: the
  # look starts the flow again all the same.
  def look_crashed(flow) do
    tick()
    mend()
    id = flow_id(flow)
    dead = HalC2.Flows.Live.ensure(id)
    [{_, names, _, _}] = Supervisor.which_children(HalC2.Flows.Registry)
    :ok = :sys.suspend(names)
    ref = Process.monitor(dead)
    Process.exit(dead, :kill)

    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    end

    :ok = GitHubPoll.poll_now()
    started = Registry.lookup(HalC2.Flows.Registry, id)
    :ok = :sys.resume(names)

    if match?([{^dead, _}], started), do: raise("the look left flow #{flow} without its process")
    heard()
  end

  # A look whose feeds answer, and then nothing else: the repository is out of
  # sight of the sign-in for the rest of it.
  def look_hidden do
    tick()
    Agent.update(__MODULE__.GitHub, &%{&1 | hidden: true})
    :ok = GitHubPoll.poll_now()
    Agent.update(__MODULE__.GitHub, &%{&1 | hidden: false})
    heard()
  end

  # Looks enough to read every row GitHub holds however far behind the cursor
  # is (a lost cursor reads from the earliest arm): each look reads `@pages`
  # rows of each feed it had not read. Then three more: one wakes a flow whose
  # Live is down (letting one `turn_on_failing/1` kept from starting start), and
  # that one hears what it missed on the next.
  def settle do
    tick()
    mend()
    rows = github(&max(map_size(&1.items), length(&1.comments)))
    for _ <- 1..(div(rows, @pages) + 3), do: :ok = GitHubPoll.poll_now()
    heard()
  end

  def restart do
    tick()
    :ok = HalC2.Prop.restart_service(HalC2.Flows.Supervisor)
    heard()
  end

  # The poller loses its cursors, so its next looks read from the earliest arm.
  def rewind do
    tick()

    :ok =
      HalC2.Prop.restart_service(HalC2.Flows.Supervisor, fn ->
        for {meta, _} <- HalC2.Store.metas(HalC2.Store.path(), "flow-github:"),
            do: HalC2.Store.delete_meta(meta)
      end)

    heard()
  end

  # Every run each flow ever started, read from its stream's log: the flow keeps
  # only its latest runs, and forgets an older run's receipts with it. (The log's
  # kind filter takes only lower-case kinds, so the fold picks the runs out.)
  defp heard do
    Map.new(@flows, fn flow ->
      runs =
        HalC2.Store.reduce_stream(
          HalC2.Store.path(),
          Flows.stream_id(flow_id(flow)),
          0,
          %{},
          fn
            %{kind: "flowRun", entity: run, patch: %{"s" => %{"trigger" => %{"key" => key}}}},
            runs ->
              Map.put_new(runs, run, key)

            _event, runs ->
              runs
          end
        )

      {flow,
       for(
         {_run, key} <- Enum.sort(runs),
         do: String.replace(key, ~r/^github:[^:]+:github\.com\/acme\/widgets:/, "")
       )}
    end)
  end
end
