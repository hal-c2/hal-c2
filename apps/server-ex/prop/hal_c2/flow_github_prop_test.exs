defmodule HalC2.FlowGitHubPropTest do
  @moduledoc """
  The GitHub trigger end to end (`HalC2.Flows.GitHubPoll` and each flow's
  `HalC2.Flows.Live`) against a model of who listens: two flows, each with a
  GitHub trigger on one repository, are turned on and off while issues open,
  gain labels and get comments, with looks, the flows' processes restarting and
  settles (looks enough to read every page) in between. The fake GitHub pages
  two rows at a time, so a look stops at its page cap and the next carries on.

  The model keeps, for each flow, the spans it was on, apart from the arm
  records the code keeps. After every command:

    * no flow started twice for the same happening (its runs' receipt keys never
      repeat);
    * a flow started only for what happened while it was on, from the moment it
      was turned on (a flow turned off and on again does not hear the time between);

  and after a settle, a flow that is on has started for everything that happened
  since it was last turned on.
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
  # Every command moves the clock this far first: no two happenings share a
  # second, and no label comes within the ten seconds an opening's labels do.
  @tick 11
  @per_page 2
  # Five pages a look, so a settle of this many looks reads any run's rows.
  @settle 12

  property "a flow starts once for each happening while it is on, and for nothing else",
    numtests: HalC2.Prop.numtests(40),
    max_size: 60 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        start()
        {history, state, result} = run_commands(__MODULE__, cmds)
        HalC2.Prop.stop_services()

        (result == :ok)
        |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
        |> aggregate(command_names(cmds))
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
             fn -> %{clock: @start, items: %{}, comments: [], events: [], ids: 0} end,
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

  # The three listings as GitHub sorts and filters them, `per_page` at a time,
  # with an ETag per page; and an issue on its own.
  defp answer(_repo, endpoint, etag) do
    %{path: path, query: query} = URI.parse(endpoint)
    query = URI.decode_query(query || "")
    state = github(& &1)
    since = if query["since"], do: GitHubEvents.unix(query["since"])

    rows =
      cond do
        String.ends_with?(path, "/issues/comments") ->
          state.comments |> Enum.filter(&fresh?(&1, since)) |> Enum.sort_by(& &1["id"], :desc)

        String.ends_with?(path, "/issues/events") ->
          Enum.sort_by(state.events, & &1["id"], :desc)

        String.ends_with?(path, "/issues") ->
          state.items
          |> Map.values()
          |> Enum.filter(&fresh?(&1, since))
          |> Enum.sort_by(& &1["number"], :desc)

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

  defp fresh?(_row, nil), do: true
  defp fresh?(row, since), do: GitHubEvents.unix(row["updated_at"]) >= since

  # --- model ----------------------------------------------------------------------------

  # `spans`: each flow's spans on, newest first, `{from, until or nil}`; `happened`:
  # `{key, second}` with keys as the runs' receipt keys end.
  def initial_state,
    do: %{clock: @start, spans: Map.new(@flows, &{&1, []}), items: 0, ids: 0, happened: []}

  def command(state) do
    on = for {flow, [{_, nil} | _]} <- state.spans, do: flow
    off = @flows -- on

    frequency(
      [
        {4, {:call, __MODULE__, :open, []}},
        {3, {:call, __MODULE__, :look, []}},
        {1, {:call, __MODULE__, :settle, []}},
        {1, {:call, __MODULE__, :restart, []}}
      ] ++
        if(off == [], do: [], else: [{2, {:call, __MODULE__, :turn_on, [oneof(off)]}}]) ++
        if(on == [], do: [], else: [{1, {:call, __MODULE__, :turn_off, [oneof(on)]}}]) ++
        if(state.items == 0,
          do: [],
          else: [
            {3, {:call, __MODULE__, :comment, [choose(1, state.items)]}},
            {3, {:call, __MODULE__, :label, [choose(1, state.items), oneof(~w(bug docs))]}}
          ]
        )
    )
  end

  def precondition(state, {:call, _, :turn_on, [flow]}), do: not on?(state, flow)
  def precondition(state, {:call, _, :turn_off, [flow]}), do: on?(state, flow)

  def precondition(state, {:call, _, fun, [n | _]}) when fun in [:comment, :label],
    do: n <= state.items

  def precondition(_state, _call), do: true

  defp on?(state, flow), do: match?([{_, nil} | _], state.spans[flow])

  def next_state(state, _result, call), do: happen(%{state | clock: state.clock + @tick}, call)

  defp happen(state, {:call, _, :turn_on, [flow]}),
    do: update_in(state.spans[flow], &[{state.clock, nil} | &1])

  defp happen(state, {:call, _, :turn_off, [flow]}) do
    [{from, nil} | rest] = state.spans[flow]
    put_in(state.spans[flow], [{from, state.clock} | rest])
  end

  defp happen(state, {:call, _, :open, []}) do
    n = state.items + 1
    %{state | items: n, happened: [{"#{n}:opened", state.clock} | state.happened]}
  end

  defp happen(state, {:call, _, :comment, [n]}),
    do: %{
      state
      | ids: state.ids + 1,
        happened: [{"#{n}:commented:#{state.ids + 1}", state.clock} | state.happened]
    }

  defp happen(state, {:call, _, :label, [n, _label]}),
    do: %{
      state
      | ids: state.ids + 1,
        happened: [{"#{n}:labelled:#{state.ids + 1}", state.clock} | state.happened]
    }

  defp happen(state, _call), do: state

  # `heard`: each flow's runs' receipt keys, as each command answers them.
  def postcondition(state, call, heard) do
    state = next_state(state, heard, call)

    Enum.all?(@flows, fn flow ->
      keys = heard[flow]
      may = for {key, second} <- state.happened, while_on?(state.spans[flow], second), do: key

      settled =
        case {call, state.spans[flow]} do
          {{:call, _, :settle, []}, [{from, nil} | _]} ->
            for {key, second} <- state.happened, second > from, do: key

          _ ->
            []
        end

      keys == Enum.uniq(keys) and keys -- may == [] and settled -- keys == []
    end)
  end

  defp while_on?(spans, second),
    do:
      Enum.any?(spans, fn {from, until} -> second > from and (until == nil or second < until) end)

  # --- commands -------------------------------------------------------------------------

  defp tick, do: Agent.update(__MODULE__.GitHub, &%{&1 | clock: &1.clock + @tick})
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

  def open do
    tick()

    Agent.update(__MODULE__.GitHub, fn state ->
      n = map_size(state.items) + 1

      item = %{
        "number" => n,
        "title" => "Thing #{n}",
        "state" => "open",
        "labels" => [],
        "user" => %{"login" => "dana"},
        "created_at" => at(state.clock),
        "updated_at" => at(state.clock)
      }

      put_in(state.items[n], item)
    end)

    heard()
  end

  def comment(n) do
    tick()

    Agent.update(__MODULE__.GitHub, fn state ->
      id = state.ids + 1

      comment = %{
        "id" => id,
        "body" => "Hi",
        "issue_url" => "https://api.github.com/repos/acme/widgets/issues/#{n}",
        "user" => %{"login" => "dana"},
        "created_at" => at(state.clock),
        "updated_at" => at(state.clock)
      }

      %{state | ids: id, comments: [comment | state.comments]}
      |> put_in([:items, n, "updated_at"], at(state.clock))
    end)

    heard()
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
        "issue" => item,
        "created_at" => at(state.clock)
      }

      %{state | ids: id, events: [event | state.events]} |> put_in([:items, n], item)
    end)

    heard()
  end

  def look do
    tick()
    :ok = GitHubPoll.poll_now()
    heard()
  end

  def settle do
    tick()
    for _ <- 1..@settle, do: :ok = GitHubPoll.poll_now()
    heard()
  end

  def restart do
    tick()
    :ok = HalC2.Prop.restart_service(HalC2.Flows.Supervisor)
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
