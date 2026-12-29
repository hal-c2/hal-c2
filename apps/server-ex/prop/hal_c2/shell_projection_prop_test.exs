defmodule HalC2.ShellProjectionPropTest do
  @moduledoc """
  A thread's sidebar row (`HalC2.Projection.row/3`) does not depend on how its log was
  folded: all at once in memory, from a snapshot taken partway and the events after it,
  or from the store, which keeps the patches as JSON and the row as JSON. The last is
  what this MC reads after a restart, so a difference is a row that changes when the
  shell starts again.

  The events are patches to the entities the row is built from, with values drawn from
  the shapes an earlier install's log holds: ISO dates, run and item statuses, nulls.
  """

  use ExUnit.Case, async: false
  use PropCheck

  alias HalC2.{Projection, Store, StreamState}

  @moduletag timeout: :infinity

  @thread "t1"
  @thread_wait "mcp__hal-c2__hal_c2_thread_wait"
  @t0 1_790_000_000_000

  property "a thread's row is the same however its events are folded",
    numtests: HalC2.Prop.numtests(100) do
    forall {events, split, batches} <- log() do
      HalC2.Prop.scratch_home("shell-projection")
      HalC2.Prop.start_services([{Store, path: Store.home_path()}])
      path = Store.path()

      try do
        in_memory = fold(StreamState.new(), events, 1)
        whole = Projection.row(path, @thread, in_memory)

        {first, rest} = Enum.split(events, split)

        resumed =
          StreamState.new()
          |> fold(first, 1)
          |> :erlang.term_to_binary()
          |> :erlang.binary_to_term()
          |> fold(rest, split + 1)

        {stored_first, stored_rest} = Enum.split(events, split)
        append(stored_first, batches)

        if stored_first != [] do
          state = StreamState.load(path, @thread)
          :ok = Store.put_snapshot(@thread, state.seq, state)
        end

        append(stored_rest, batches)
        loaded = StreamState.load(path, @thread)
        rebuilt = Projection.rebuild(@thread)

        persisted =
          for {@thread, kind, row} <- Store.list_shell(path), do: {kind, row}

        results = %{
          whole: whole,
          resumed: Projection.row(path, @thread, resumed),
          loaded: Projection.row(path, @thread, loaded),
          rebuilt: rebuilt,
          persisted: List.first(persisted)
        }

        (Enum.all?(Map.values(results), &(&1 == whole)) and
           (whole == nil or persisted == [whole]) and bounded?(whole, in_memory))
        |> when_fail(
          IO.puts("""
          events: #{inspect(events, pretty: true, limit: :infinity)}
          split: #{split}
          results: #{inspect(results, pretty: true, limit: :infinity)}
          """)
        )
        |> collect(if whole, do: :row, else: :no_row)
      after
        HalC2.Prop.stop_services()
      end
    end
  end

  # Upstream #21500: a running turn's row reads Waiting (the sidebar status every client
  # derives from it, `HalC2.Push.Alerts`) exactly while everything it has in flight
  # waits on another thread; a delegated task's own item is its child's work. A pending
  # approval or question wins either way, a question the agent does not wait on
  # included (upstream #28515).
  property "a running turn reads Waiting only while all it does is wait on another thread",
    numtests: HalC2.Prop.numtests(100) do
    forall {items, request} <-
             {resize(5, list(turn_item())), oneof([nil, "approval", "user_input"])} do
      HalC2.Prop.scratch_home("shell-projection-waiting")
      HalC2.Prop.start_services([{Store, path: Store.home_path()}])

      try do
        run = %{"id" => "r1", "ordinal" => 1, "status" => "running", "requestedAt" => iso0()}
        # Each item its own entity; a delegated task's keeps the id `Delegation` gives it.
        items =
          for {item, i} <- Enum.with_index(items),
              do: Map.merge(item, %{"id" => "#{item["id"]}-#{i}", "runId" => "r1"})

        events =
          [
            {"thread", @thread, %{"s" => %{"id" => @thread, "title" => "Build search"}}},
            {"run", "r1", %{"s" => run}}
          ] ++
            for(item <- items, do: {"turn-item", item["id"], %{"s" => item}}) ++
            if(request,
              do: [
                {"runtime-request", "q1",
                 %{
                   "s" => %{
                     "id" => "q1",
                     "runId" => "r1",
                     "kind" => request,
                     "status" => "pending"
                   }
                 }}
              ],
              else: []
            )

        state =
          events
          |> Enum.with_index()
          |> Enum.map(fn {{kind, id, patch}, i} -> {kind, id, patch, @t0 + i * 1_000} end)
          |> then(&fold(StreamState.new(), &1, 1))

        {"thread", row} = Projection.row(Store.path(), @thread, state)
        status = HalC2.Push.Alerts.thread("env", row, "shop").status

        busy =
          Enum.filter(
            items,
            &(&1["status"] in ~w(pending running) and &1["type"] != "assistant_message" and
                not String.starts_with?(&1["id"], "turn-item:subagent:"))
          )

        waiting = busy != [] and Enum.all?(busy, &waits_on_thread?/1)

        expected =
          case request do
            "approval" -> "approval"
            "user_input" -> "input"
            nil -> if waiting, do: "waiting", else: "working"
          end

        (status == expected)
        |> when_fail(
          IO.puts("""
          items: #{inspect(items, pretty: true)}
          request: #{inspect(request)}
          status: #{status}, expected: #{expected}
          row: #{inspect(row, pretty: true)}
          """)
        )
        |> collect(expected)
      after
        HalC2.Prop.stop_services()
      end
    end
  end

  # The row says why a goal stopped, and only of the conversation the thread is on now;
  # what the goal spent meanwhile neither shows on the row nor writes it again.
  property "a row says why its thread's goal stopped, and is not written for what a goal spends",
    numtests: HalC2.Prop.numtests(300) do
    forall steps <- list(goal_step()) do
      start = %{
        active: nil,
        instance: "codex",
        goals: %{"pt-codex" => nil, "pt-claude" => nil},
        moved: 2
      }

      state =
        fold(
          StreamState.new(),
          [
            {"thread", @thread,
             %{"s" => %{"id" => @thread, "modelSelection" => %{"instanceId" => "codex"}}}, at(0)},
            {"provider-thread", "pt-codex", provider_patch("codex"), at(1)},
            {"provider-thread", "pt-claude", provider_patch("claude"), at(2)}
          ],
          1
        )

      {_state, _model, wrong} =
        steps
        |> Enum.with_index(3)
        |> Enum.reduce_while({state, start, nil}, fn {step, i}, {state, model, nil} ->
          {kind, id, patch} = goal_patch(step)
          next = fold(state, [{kind, id, patch, at(i)}], i + 1)
          model = goal_model(step, i, model)
          row = Projection.Shell.thread_shell(next)

          expected =
            {stopped_status(model),
             at(model.moved) |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()}

          if {row["goalStatus"], row["updatedAt"]} == expected and
               not String.contains?(inspect(row), "Ship it"),
             do: {:cont, {next, model, nil}},
             else: {:halt, {next, model, {step, expected, row}}}
        end)

      (wrong == nil)
      |> when_fail(
        IO.puts("steps: #{inspect(steps, pretty: true)}\nwrong: #{inspect(wrong, pretty: true)}")
      )
      |> aggregate(Enum.map(steps, &elem(&1, 0)))
    end
  end

  defp at(i), do: @t0 + i * 1_000

  defp provider_patch(instance),
    do: %{"s" => %{"id" => "pt-#{instance}", "providerInstanceId" => instance, "goal" => nil}}

  defp goal_step do
    pt = oneof(~w(pt-codex pt-claude))

    frequency([
      {8,
       {:goal, pt, oneof(~w(active paused blocked usage_limited budget_limited complete)),
        integer(0, 3)}},
      {1, {:cleared, pt}},
      {2, {:active, oneof([nil, "pt-codex", "pt-claude"])}},
      {2, {:instance, oneof(~w(codex claude))}}
    ])
  end

  defp goal_patch({:goal, pt, status, spent}),
    do:
      {"provider-thread", pt,
       %{"s" => %{"goal" => goal(status, spent), "updatedAt" => "at #{spent}"}}}

  defp goal_patch({:cleared, pt}), do: {"provider-thread", pt, %{"s" => %{"goal" => nil}}}

  defp goal_patch({:active, pt}),
    do: {"thread", @thread, %{"s" => %{"activeProviderThreadId" => pt}}}

  defp goal_patch({:instance, instance}),
    do: {"thread", @thread, %{"s" => %{"modelSelection" => %{"instanceId" => instance}}}}

  defp goal(status, spent),
    do: %{"objective" => "Ship it", "status" => status, "tokensUsed" => spent}

  defp goal_model({:goal, pt, status, _spent}, i, model) do
    was = model.goals[pt]
    model = put_in(model.goals[pt], status)
    if was == status, do: model, else: %{model | moved: i}
  end

  defp goal_model({:cleared, pt}, i, model), do: %{put_in(model.goals[pt], nil) | moved: i}
  defp goal_model({:active, pt}, i, model), do: %{model | active: pt, moved: i}
  defp goal_model({:instance, instance}, i, model), do: %{model | instance: instance, moved: i}

  defp stopped_status(%{active: active, instance: instance, goals: goals}) do
    status = goals[active]

    if active == "pt-#{instance}" and
         status in ~w(paused blocked usage_limited budget_limited),
       do: status
  end

  defp waits_on_thread?(%{"toolName" => @thread_wait}), do: true

  defp waits_on_thread?(%{"toolName" => "hal-c2.delegate_task", "input" => input}),
    do: input == %{"mode" => "wait"}

  defp waits_on_thread?(_item), do: false

  # hal-c2#2768: a writer reads a thread's links through `Links.of/1`, which leaves
  # out the ones it cannot read; it owns only what it read, so every stored record
  # left out stays as it was, however the writes go. hal-c2#2795: so does a legacy
  # `linkedPullRequest` no reader can read, stored alone or beside the links, until a
  # legacy client's update replaces it.
  property "a pull request write never drops a stored link it could not read",
    numtests: HalC2.Prop.numtests(100) do
    forall {stored, legacy, writes} <-
             {oneof([:unset, resize(8, list(oneof([link(), broken_link()])))]),
              oneof([nil, legacy_link()]), resize(6, list(write()))} do
      HalC2.Prop.scratch_home("shell-projection-writes")
      HalC2.Prop.start_services([{Store, path: Store.home_path()}, HalC2.Streams])

      try do
        {:ok, _} =
          HalC2.Orchestration.dispatch(%{
            "type" => "thread.create",
            "threadId" => @thread,
            "projectId" => "p1",
            "title" => "Links",
            "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"}
          })

        patch =
          if stored == :unset,
            do: %{"s" => %{"linkedPullRequest" => legacy}, "u" => ["pullRequests"]},
            else: %{"s" => %{"pullRequests" => stored, "linkedPullRequest" => legacy}}

        {:ok, _} = HalC2.Streams.commit(@thread, :thread, [{"thread", @thread, patch}])
        read = fn -> StreamState.get(HalC2.Streams.state(@thread), "thread")[@thread] end
        before = HalC2.Projection.PullRequests.stored(read.())

        results =
          for write <- writes,
              do: HalC2.Orchestration.dispatch(Map.put(write, "threadId", @thread))

        thread = read.()
        after_writes = HalC2.Projection.PullRequests.stored(thread)
        unread = Enum.reject(before, &HalC2.Projection.PullRequests.link?/1)

        legacy_kept =
          HalC2.Projection.PullRequests.legacy_link(legacy) != nil or
            Enum.any?(writes, &(&1["type"] == "thread.metadata.update")) or
            HalC2.Projection.JS.json(thread["linkedPullRequest"]) == legacy

        (unread -- after_writes == [] and legacy_kept)
        |> when_fail(
          IO.puts("""
          stored: #{inspect(stored, pretty: true)}
          legacy: #{inspect(legacy, pretty: true)}
          writes: #{inspect(writes, pretty: true)}
          results: #{inspect(results, pretty: true)}
          after: #{inspect(thread, pretty: true)}
          """)
        )
        |> collect(if unread == [], do: :all_readable, else: :some_unreadable)
      after
        HalC2.Prop.stop_services()
      end
    end
  end

  # A row carries at most 20 finished links and no finished tombstone, and
  # every link it leaves out, a link that is not an object included, is counted.
  defp bounded?(nil, _state), do: true

  defp bounded?({"thread", row}, state) do
    all = HalC2.Projection.PullRequests.stored(StreamState.get(state, "thread")[@thread])

    if is_list(all) do
      finished =
        Enum.filter(row["pullRequests"], &(&1["snapshot"]["state"] in ~w(merged closed)))

      unfinished =
        all
        |> Enum.filter(&HalC2.Projection.PullRequests.link?/1)
        |> Enum.reject(&(&1["snapshot"]["state"] in ~w(merged closed)))

      length(finished) <= 20 and not Enum.any?(finished, &(&1["source"] == "stack-dismissed")) and
        Enum.all?(unfinished, &(&1 in row["pullRequests"])) and
        (row["pullRequestsOmitted"] || 0) == length(all) - length(row["pullRequests"])
    else
      # A malformed stored value: the row carries no links but says it left one out,
      # so readers that need every link read the thread instead of trusting an
      # empty row.
      row["pullRequests"] == [] and (row["pullRequestsOmitted"] || 0) == 1
    end
  end

  defp fold(state, events, seq) do
    events
    |> Enum.with_index(seq)
    |> Enum.reduce(state, fn {{kind, id, patch, at}, seq}, state ->
      StreamState.apply_event(state, %{seq: seq, kind: kind, entity: id, patch: patch, at: at})
    end)
  end

  # Appends `changes` a few at a time, as stream servers commit them.
  defp append([], _size), do: :ok

  defp append(changes, size) do
    {batch, rest} = Enum.split(changes, size)
    {:ok, _} = Store.append([{:thread, @thread, batch}])
    append(rest, size)
  end

  # --- generators -------------------------------------------------------------

  # The thread is created first, as every thread's log starts; the events after it
  # touch every entity the row reads.
  defp log do
    let {created, events, split, batches} <-
          {thread_fields(), resize(20, list(event())), integer(0, 21), integer(1, 4)} do
      events =
        [{"thread", @thread, %{"s" => Map.put(created, "id", @thread)}} | events]
        |> Enum.with_index()
        |> Enum.map(fn {{kind, id, patch}, i} -> {kind, id, patch, @t0 + i * 1_000} end)

      {events, min(split, length(events)), batches}
    end
  end

  defp event do
    frequency([
      {3, entity_event("thread", [@thread], thread_fields())},
      {3, entity_event("run", ~w(r1 r2), run_fields())},
      {1, entity_event("run-attempt", ~w(a1 a2), attempt_fields())},
      {4, entity_event("turn-item", ~w(i1 i2 i3), item_fields())},
      {2, entity_event("message", ~w(m1 m2), message_fields())},
      {1, entity_event("runtime-request", ~w(q1 q2), request_fields())},
      {1, entity_event("provider-session", ~w(ps1), session_fields())},
      {1, entity_event("provider-thread", ~w(pt1 pt2), provider_thread_fields())},
      {1, entity_event("plan", ~w(pl1), plan_fields())}
    ])
  end

  defp entity_event(kind, ids, fields) do
    let {id, patch} <- {oneof(ids), patch(fields)} do
      # Entities carry their own id, which the row reads.
      {kind, id, if(patch["s"], do: put_in(patch["s"]["id"], id), else: patch)}
    end
  end

  # A set of some fields, an unset, a delete, or a delete with a replacement; any of
  # them possibly quiet (no activity).
  defp patch(fields) do
    let {shape, set, unset, quiet} <-
          {frequency([{6, :set}, {2, :unset}, {1, :delete}, {1, :replace}]), fields,
           resize(3, list(oneof(["status", "title", "updatedAt", "runId", "lastError"]))),
           frequency([{4, false}, {1, true}])} do
      patch =
        case shape do
          :set -> %{"s" => set}
          :unset -> %{"u" => Enum.uniq(unset)}
          :delete -> %{"d" => true}
          :replace -> %{"d" => true, "s" => set}
        end

      if quiet, do: Map.put(patch, "q", true), else: patch
    end
  end

  # Some of `fields`, each with one of its values.
  defp some(fields) do
    {names, values} = Enum.unzip(fields)

    let {present, values} <- {vector(length(fields), boolean()), List.to_tuple(values)} do
      for {name, value, true} <- Enum.zip([names, Tuple.to_list(values), present]),
          into: %{},
          do: {name, value}
    end
  end

  defp iso, do: oneof([nil, "2026-09-10T09:13:16.387Z", "2026-09-10T10:00:00.000Z", "not a date"])
  defp maybe(gen), do: oneof([nil, gen])

  defp thread_fields do
    some([
      {"title", oneof(["Fix it", "  ", "Ünïcode"])},
      {"projectId", oneof(["p1", "p2"])},
      {"providerInstanceId", oneof(["codex", "claude"])},
      {"modelSelection",
       oneof([
         nil,
         %{"instanceId" => "codex", "model" => "gpt"},
         %{"provider" => "claude", "model" => "opus", "options" => %{"effort" => "high"}}
       ])},
      {"branch", maybe("main")},
      {"createdAt", iso()},
      {"updatedAt", iso()},
      {"archivedAt", iso()},
      {"activeProviderThreadId", maybe(oneof(["pt1", "pt2"]))},
      {"forkedFrom", oneof([nil, %{"type" => "run", "threadId" => "t0", "runId" => "r1"}])},
      {"pullRequests",
       oneof([
         [],
         [%{"url" => "https://example.com/a/b/pull/1"}],
         resize(10, list(link())),
         resize(10, list(oneof([link(), broken_link()]))),
         let(n <- integer(20, 60), do: vector(n, link())),
         oneof(["unreadable", 7, %{"number" => 1}, ["unreadable"], [%{}, 7]])
       ])},
      {"linkedPullRequest", maybe(legacy_link())},
      {"historyOrigin", maybe("v1_import")},
      {"moving", maybe(%{"to" => "env-b"})},
      {"settledOverride", maybe(oneof(["settled", "unsettled"]))},
      {"pinnedAt", iso()}
    ])
  end

  # Times drawn from a few seconds, so links tie and the row's order must hold anyway.
  # Older payloads stored some numbers as their decimal digits.
  defp link do
    let {number, digits, source, state, linked, done} <-
          {integer(1, 40), frequency([{4, false}, {1, true}]),
           oneof(~w(manual stack stack-dismissed)), oneof([nil, "open", "merged", "closed"]),
           integer(0, 3), integer(0, 3)} do
      at = &"2026-09-01T00:00:0#{&1}.000Z"

      %{
        "host" => "github.com",
        "repository" => "a/b",
        "number" => if(digits, do: Integer.to_string(number), else: number),
        "url" => "https://github.com/a/b/pull/#{number}",
        "source" => source,
        "linkedAt" => at.(linked),
        "snapshot" =>
          state &&
            %{
              "state" => state,
              "mergedAt" => state == "merged" && at.(done),
              "closedAt" => at.(done)
            },
        "stack" => nil
      }
    end
  end

  # A link missing a field readers need, or holding it as a type wrong for it.
  defp broken_link do
    let {field, how} <-
          oneof([
            {oneof(~w(host repository)), oneof([:missing, nil, 7, %{}])},
            {"number", oneof([:missing, nil, "x", "-1", 1.5, %{}])}
          ]) do
      base = %{"host" => "github.com", "repository" => "a/b", "number" => 1, "source" => "manual"}
      if how == :missing, do: Map.delete(base, field), else: Map.put(base, field, how)
    end
  end

  # A legacy `linkedPullRequest`: whole, without its repository, or without its address.
  defp legacy_link do
    let {number, shape} <- {integer(1, 5), oneof([:whole, :no_repository, :no_url])} do
      whole = %{
        "url" => "https://github.com/a/b/pull/#{number}",
        "repository" => "a/b",
        "number" => number
      }

      case shape do
        :whole -> whole
        :no_repository -> Map.delete(whole, "repository")
        :no_url -> Map.delete(whole, "url")
      end
    end
  end

  # Every command that writes a thread's links: link, unlink, a host read, a
  # subscription, and a legacy client's single link, whole or not.
  defp write do
    let {type, number, source, state, legacy} <-
          {oneof(~w(link unlink sync notify legacy)), integer(1, 5),
           oneof(~w(manual stack agent)), oneof(["open", "merged", "closed"]),
           oneof([legacy_link(), legacy_link(), nil])} do
      ref = %{"host" => "github.com", "repository" => "a/b", "number" => number}
      url = "https://github.com/a/b/pull/#{number}"

      case type do
        "link" ->
          Map.merge(ref, %{"type" => "thread.pull-request.link", "url" => url, "source" => source})

        "unlink" ->
          Map.put(ref, "type", "thread.pull-request.unlink")

        "sync" ->
          Map.merge(ref, %{
            "type" => "thread.pull-request-link.sync",
            "snapshot" => %{"state" => state, "title" => "PR #{number}"},
            "stack" => nil
          })

        "notify" ->
          Map.merge(ref, %{"type" => "thread.pull-request-link.notify", "notify" => ["checks"]})

        "legacy" ->
          %{"type" => "thread.metadata.update", "linkedPullRequest" => legacy}
      end
    end
  end

  @run_statuses ~w(preparing starting running waiting completed failed cancelled interrupted rolled_back)

  defp run_fields do
    some([
      {"status", oneof(@run_statuses)},
      {"ordinal", integer(1, 3)},
      {"rootNodeId", oneof(["n1", "n2"])},
      {"userMessageId", oneof(["m1", "m2"])},
      {"requestedAt", iso()},
      {"startedAt", iso()},
      {"completedAt", iso()}
    ])
  end

  defp attempt_fields do
    some([
      {"runId", oneof(["r1", "r2"])},
      {"rootNodeId", oneof(["n1", "n2"])},
      {"status", oneof(["superseded", "active"])}
    ])
  end

  defp item_fields do
    some([
      {"threadId", @thread},
      {"runId", maybe(oneof(["r1", "r2"]))},
      {"nodeId", maybe(oneof(["n1", "n2"]))},
      {"type",
       oneof(
         ~w(user_message assistant_message error command_execution subagent dynamic_tool run_interrupt_result run_interrupt_request)
       )},
      {"status", oneof(~w(completed failed running pending waiting))},
      {"inputIntent", maybe("queued_turn")},
      {"ordinal", integer(0, 3)},
      {"updatedAt", iso()},
      {"title", maybe(oneof(["  ", "Build"]))},
      {"input", oneof([nil, "make", %{"persistent" => true}, %{"mode" => "wait"}])},
      {"toolName", maybe(oneof([@thread_wait, "hal-c2.delegate_task", "Bash"]))},
      {"awaited", maybe(boolean())},
      {"nativeItemRef", maybe(%{"nativeId" => "task-1"})},
      {"failure",
       maybe(
         oneof([
           %{"message" => "boom", "class" => "usage_limit", "resetAt" => "2026-09-11T00:00:00Z"},
           %{"message" => "other", "class" => "provider"}
         ])
       )}
    ])
  end

  # An item of a running turn: what it says, a command, a delegated task's own item, or
  # a tool call that may wait on another thread.
  defp turn_item do
    let {kind, status, input} <-
          {oneof([:text, :command, :delegated, :wait, :delegate, :tool]),
           oneof(~w(pending running completed failed)),
           oneof([%{"mode" => "wait"}, %{"mode" => "async"}, %{}])} do
      case kind do
        :text ->
          %{"id" => "text", "type" => "assistant_message", "status" => status}

        :command ->
          %{"id" => "cmd", "type" => "command_execution", "status" => status}

        :delegated ->
          %{"id" => "turn-item:subagent:task", "type" => "subagent", "status" => status}

        :wait ->
          tool_item(@thread_wait, status, %{})

        :delegate ->
          tool_item("hal-c2.delegate_task", status, input)

        :tool ->
          tool_item("Bash", status, %{})
      end
    end
  end

  defp tool_item(name, status, input),
    do: %{
      "id" => "call",
      "type" => "dynamic_tool",
      "status" => status,
      "toolName" => name,
      "input" => input
    }

  defp iso0, do: "2026-09-10T09:13:16.387Z"

  # What a wake's message carries: the row says what started the run that answers it.
  defp message_fields do
    some([
      {"role", oneof(["user", "assistant"])},
      {"updatedAt", iso()},
      {"notification",
       oneof([
         nil
         | for(k <- ~w(background_command pull_request system), do: %{"source" => %{"kind" => k}})
       ])},
      {"delegatedCompletion", maybe(%{"taskId" => "task"})},
      {"scheduledTaskId", maybe("schedule")},
      {"resumedRunId", maybe("r1")}
    ])
  end

  defp request_fields do
    some([
      {"kind", oneof(["approval", "user_input"])},
      {"status", oneof(["pending", "resolved"])},
      {"createdAt", iso()}
    ])
  end

  defp session_fields do
    some([
      {"providerInstanceId", oneof(["codex", "claude"])},
      {"updatedAt", iso()},
      {"lastError", maybe(oneof(["boom", "other"]))}
    ])
  end

  defp provider_thread_fields do
    some([
      {"appThreadId", oneof([@thread, "t9"])},
      {"ownerNodeId", maybe("n1")},
      {"providerInstanceId", oneof(["codex", "claude"])},
      {"createdAt", iso()},
      {"goal",
       oneof([
         nil,
         %{"objective" => "Ship it", "status" => "blocked", "tokensUsed" => 1},
         %{"objective" => "Ship it", "status" => "blocked", "tokensUsed" => 2},
         %{"objective" => "Ship it", "status" => "active", "tokensUsed" => 3}
       ])},
      {"pendingBackgroundTasks",
       oneof([
         [],
         [%{"taskId" => "k1", "taskType" => "bash", "description" => " d "}],
         [%{"taskId" => "k1", "taskType" => "local_bash", "awaited" => true}],
         [%{"taskId" => "k1", "taskType" => "local_bash", "awaited" => false}]
       ])}
    ])
  end

  defp plan_fields,
    do: some([{"kind", oneof(["proposed_plan", "other"])}, {"status", oneof(["active", "done"])}])
end
