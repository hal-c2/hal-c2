defmodule HalC2.ThreadReadMarksPropTest do
  @moduledoc """
  What `hal_c2_thread_read` and a thread's row say of a thread, whatever became of its
  turns: a case sends and queues messages, starts and cancels them, rewinds past turns,
  restarts an attempt, and forks threads and forks of them (`HalC2.Orchestration.Fork`),
  with most of each thread's history on disk.

  Pages read forwards and backwards put together are the whole read. An item the thread
  no longer shows is marked with why, no other item is, and the row's `visibleItemCount`
  counts each item the thread shows once, a fork's marker included.

  The messages a title or a summary is written from (`Timeline.shown_messages/1`) are the
  ones the thread shows, and reading a thread acknowledges exactly the delegated tasks
  whose result is one of its shown answers.
  """

  use ExUnit.Case, async: false
  use PropCheck

  alias HalC2.{Store, StreamState, Streams}
  alias HalC2.Mcp.Tools
  alias HalC2.Projection.Timeline

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @at "2026-12-01T10:00:00.000Z"
  @caller %{row: %{"id" => nil, "projectId" => "p1"}}

  setup do
    previous = Application.get_env(:hal_c2, :stream_hot_items)
    Application.put_env(:hal_c2, :stream_hot_items, 1)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, :stream_hot_items, previous),
        else: Application.delete_env(:hal_c2, :stream_hot_items)
    end)
  end

  property "pages add up to the whole read, hidden items are marked and counted once",
    numtests: HalC2.Prop.numtests(100),
    max_size: 25 do
    forall [steps <- non_empty(list(step())), limit <- range(1, 4)] do
      HalC2.Prop.explain(
        fn ->
          HalC2.Prop.scratch_home("thread-read-marks")
          HalC2.Prop.start_services([{Store, path: Store.home_path()}, Streams, HalC2.Shell])

          try do
            holds?(steps, limit)
          after
            HalC2.Prop.stop_services()
          end
        end,
        fn -> %{steps: steps, limit: limit} end
      )
    end
  end

  # `t` picks the thread and `n` the run a step is about, counted round them.
  defp step do
    frequency([
      {5, {:send, nat()}},
      {3, {:queue, nat()}},
      {3, {:start, nat(), nat()}},
      {3, {:cancel, nat(), nat()}},
      {3, {:rewind, nat(), nat()}},
      {2, {:interrupt, nat(), boolean()}},
      {3, {:fork, nat(), nat()}}
    ])
  end

  # model: thread id => %{fork?, runs: [run], items: [{id, run id, kind}]}, both oldest
  # first; a run is %{id, ordinal, status, superseded?, requested?}.
  defp holds?(steps, limit) do
    commit("t0", [thread("t0")])
    model = %{"t0" => %{fork?: false, runs: [], items: []}}
    model = steps |> Enum.with_index(1) |> Enum.reduce(model, &apply_step/2)

    Enum.all?(model, fn {id, thread} -> agrees?(id, thread, limit) end)
  end

  defp apply_step({{:send, t}, k}, model) do
    change(model, t, fn id, thread ->
      run = run(k, thread, "completed")
      items = [{"u#{k}", run.id, :said}, {"a#{k}", run.id, :answer}]
      commit(id, [put_run(id, run) | Enum.flat_map(items, &put_item(id, &1))])
      %{thread | runs: thread.runs ++ [run], items: thread.items ++ items}
    end)
  end

  defp apply_step({{:queue, t}, k}, model) do
    change(model, t, fn id, thread ->
      run = run(k, thread, "queued")
      commit(id, [put_run(id, run), message(id, "u#{k}", run.id, "user")])
      %{thread | runs: thread.runs ++ [run]}
    end)
  end

  defp apply_step({{:start, t, n}, k}, model) do
    change(model, t, fn id, thread ->
      with_run(thread, &(&1.status == "queued"), n, fn run ->
        items = [{"u#{run.n}", run.id, :from_queue}, {"a#{k}", run.id, :answer}]
        run = %{run | status: "completed"}
        commit(id, [put_run(id, run) | Enum.flat_map(items, &put_item(id, &1))])
        %{replace(thread, run) | items: thread.items ++ items}
      end)
    end)
  end

  # A queued turn, or one that came from the queue, is cancelled.
  defp apply_step({{:cancel, t, n}, _}, model) do
    change(model, t, fn id, thread ->
      from_queue = for {_, run, :from_queue} <- thread.items, into: MapSet.new(), do: run

      with_run(thread, &(&1.status == "queued" or &1.id in from_queue), n, fn run ->
        run = %{run | status: "cancelled"}
        commit(id, [put_run(id, run)])
        replace(thread, run)
      end)
    end)
  end

  # The turns after one of them are rolled back.
  defp apply_step({{:rewind, t, n}, _}, model) do
    change(model, t, fn id, thread ->
      with_run(thread, &(&1.status == "completed"), n, fn kept ->
        gone =
          for run <- thread.runs, run.ordinal > kept.ordinal, run.status == "completed" do
            %{run | status: "rolled_back"}
          end

        if gone != [], do: commit(id, Enum.map(gone, &put_run(id, &1)))
        Enum.reduce(gone, thread, &replace(&2, &1))
      end)
    end)
  end

  # The last turn's attempt is superseded, leaving an interrupt result behind.
  defp apply_step({{:interrupt, t, asked?}, k}, model) do
    change(model, t, fn id, thread ->
      with_run(thread, &(&1.status == "completed" and not &1.superseded?), 0, fn run ->
        items =
          if(asked?, do: [{"q#{k}", run.id, :request}], else: []) ++ [{"x#{k}", run.id, :result}]

        run = %{run | superseded?: true, requested?: asked?}

        commit(
          id,
          [
            {"run-attempt", "attempt#{run.n}",
             %{
               "s" => %{
                 "id" => "attempt#{run.n}",
                 "threadId" => id,
                 "runId" => run.id,
                 "rootNodeId" => "node#{run.n}",
                 "status" => "superseded"
               }
             }}
          ] ++ Enum.flat_map(items, &put_item(id, &1))
        )

        %{replace(thread, run) | items: thread.items ++ items}
      end)
    end)
  end

  defp apply_step({{:fork, t, n}, k}, model) do
    {source_id, source} = pick(model, t)

    case Enum.filter(source.runs, &(&1.status == "completed")) do
      [] ->
        model

      completed ->
        point = Enum.at(completed, rem(n, length(completed)))
        target = "f#{k}"

        :ok =
          HalC2.Orchestration.Fork.fork(%{
            "commandId" => "fork#{k}",
            "sourceThreadId" => source_id,
            "targetThreadId" => target,
            "sourcePoint" => %{"type" => "run", "runId" => point.id},
            "createdAt" => @at
          })

        runs =
          for run <- source.runs, run.ordinal <= point.ordinal do
            if run.status == "queued", do: %{run | status: "cancelled"}, else: run
          end

        kept = MapSet.new(runs, & &1.id)
        items = Enum.filter(source.items, fn {_, run, _} -> run in kept end)
        Map.put(model, target, %{fork?: true, runs: runs, items: items})
    end
  end

  # --- what is asked of each thread -----------------------------------------------

  defp agrees?(id, thread, limit) do
    expected =
      for {item, _, kind} = entry <- thread.items,
          do: {"item-" <> item, hidden(thread, entry), kind}

    activity = Enum.map(expected, fn {item, hidden, _} -> {item, hidden} end)

    messages =
      for {item, hidden, kind} <- expected,
          kind in [:said, :from_queue, :answer],
          do: {item, hidden}

    shown = for {item, nil} <- activity, do: item

    Streams.flush_shell(id)
    _ = :sys.get_state(HalC2.Shell)
    {"thread", row} = HalC2.Shell.row(node(), id)
    marker = if thread.fork?, do: 1, else: 0

    Enum.all?([{"activity", activity}, {"messages", messages}], fn {view, items} ->
      args = %{"threadId" => id, "view" => view}
      whole = read(Map.put(args, "limit", 100))

      law({id, view, :whole}, marks(whole["items"]), items) and
        law({id, view, :total}, whole["thread"]["totalItems"], length(items)) and
        law({id, view, :positions}, positions(whole["items"]), count(items)) and
        law({id, view, :backwards}, backwards(args, limit), whole["items"]) and
        law({id, view, :forwards}, forwards(args, limit), whole["items"])
    end) and
      law({id, :row}, row["visibleItemCount"], length(shown) + marker) and
      law({id, :transcript}, transcript(id), Enum.sort(shown)) and
      law({id, :shown_messages}, shown_messages(id), expected_messages(thread)) and
      law({id, :acknowledged}, acknowledged(id, thread), shown_answers(thread))
  end

  # A message goes with the item that shows it; one still waiting in the queue has none.
  defp expected_messages(thread) do
    said =
      for {item, _, kind} = entry <- thread.items,
          kind in [:said, :from_queue, :answer],
          hidden(thread, entry) == nil,
          do: "m-" <> item

    queued = for %{status: "queued", n: n} <- thread.runs, do: "m-u#{n}"

    Enum.sort(said ++ queued)
  end

  defp shown_messages(id) do
    Streams.read(id, fn state ->
      state |> Timeline.shown_messages() |> Enum.map(& &1["id"])
    end)
    |> Enum.sort()
  end

  defp shown_answers(thread) do
    for({item, _, :answer} = entry <- thread.items, hidden(thread, entry) == nil, do: item)
    |> Enum.sort()
  end

  # A parent holds a finished task for each answer the thread was ever given, then reads
  # the thread whole: the tasks it was acknowledged for, by the answer each holds.
  defp acknowledged(id, thread) do
    parent = "parent-" <> id
    answers = for {item, _, :answer} <- thread.items, do: item
    commit(parent, [thread(parent) | Enum.map(answers, &task(parent, id, &1))])

    {:ok, _} =
      Tools.run("hal_c2_thread_read", %{"threadId" => id, "limit" => 100}, %{
        row: %{"id" => parent, "projectId" => "p1"}
      })

    tasks = StreamState.get(Streams.state(parent), "subagent")

    for(
      answer <- answers,
      tasks[answer]["completionDelivery"]["state"] == "acknowledged",
      do: answer
    )
    |> Enum.sort()
  end

  defp task(parent, child, answer),
    do:
      {"subagent", answer,
       %{
         "s" => %{
           "id" => answer,
           "threadId" => parent,
           "origin" => "app_owned",
           "childThreadId" => child,
           "status" => "completed",
           "result" => answer,
           "completionDelivery" => %{"state" => "pending", "observedByRunId" => nil}
         }
       }}

  defp hidden(thread, {_, run_id, kind}) do
    run = Enum.find(thread.runs, &(&1.id == run_id))

    cond do
      run.status == "rolled_back" -> "rolled_back"
      run.status == "cancelled" and kind == :from_queue -> "cancelled"
      kind == :result and not run.requested? -> "superseded"
      true -> nil
    end
  end

  defp read(args) do
    {:ok, read} = Tools.run("hal_c2_thread_read", args, @caller)
    read
  end

  defp marks(items), do: for(item <- items, do: {item["itemId"], item["hidden"]})
  defp positions(items), do: Enum.map(items, & &1["position"])
  defp count(items), do: Enum.to_list(0..(length(items) - 1)//1)

  defp backwards(args, limit, before \\ nil, read_so_far \\ []) do
    args = Map.put(args, "limit", limit)
    page = read(if before, do: Map.put(args, "beforePosition", before), else: args)
    items = page["items"] ++ read_so_far

    if page["hasEarlier"],
      do: backwards(args, limit, page["earliestPosition"], items),
      else: items
  end

  defp forwards(args, limit) do
    first = read(Map.merge(args, %{"beforePosition" => 1, "limit" => 1}))
    forwards(Map.put(args, "limit", limit), first, first["items"])
  end

  defp forwards(args, %{"hasMore" => true, "nextPosition" => last}, items) do
    page = read(Map.put(args, "afterPosition", last))
    forwards(args, page, items ++ page["items"])
  end

  defp forwards(_args, _page, items), do: items

  # The items the transcript shows, but for the fork's marker.
  defp transcript(id) do
    resolve = &Streams.state/1

    for %{"type" => type, "id" => item} <- Timeline.visible_items(resolve.(id), resolve),
        type != "fork" do
      item
    end
    |> Enum.sort()
  end

  # --- the store ------------------------------------------------------------------

  defp change(model, t, fun) do
    {id, thread} = pick(model, t)
    Map.put(model, id, fun.(id, thread))
  end

  defp pick(model, t), do: Enum.at(Enum.sort(model), rem(t, map_size(model)))

  defp with_run(thread, filter, n, fun) do
    case Enum.filter(thread.runs, filter) do
      [] -> thread
      runs -> fun.(Enum.at(runs, rem(n, length(runs))))
    end
  end

  defp replace(thread, run),
    do: %{thread | runs: Enum.map(thread.runs, &if(&1.id == run.id, do: run, else: &1))}

  # Run ids are the step's number, so a fork's copies never clash with its own.
  defp run(k, thread, status),
    do: %{
      n: k,
      id: "r#{k}",
      ordinal: 1 + Enum.reduce(thread.runs, 0, &max(&1.ordinal, &2)),
      status: status,
      superseded?: false,
      requested?: false
    }

  defp thread(id),
    do:
      {"thread", id,
       %{
         "s" => %{
           "id" => id,
           "projectId" => "p1",
           "title" => id,
           "createdAt" => @at,
           "updatedAt" => @at
         }
       }}

  defp put_run(thread, run),
    do:
      {"run", run.id,
       %{
         "s" => %{
           "id" => run.id,
           "threadId" => thread,
           "ordinal" => run.ordinal,
           "status" => run.status
         }
       }}

  defp message(thread, id, run, role),
    do:
      {"message", "m-" <> id,
       %{
         "s" => %{
           "id" => "m-" <> id,
           "threadId" => thread,
           "runId" => run,
           "role" => role,
           "text" => id,
           "createdAt" => @at
         }
       }}

  defp put_item(thread, {id, run, kind}) do
    "r" <> n = run

    fields =
      case kind do
        :said -> %{"type" => "user_message", "inputIntent" => "turn_start"}
        :from_queue -> %{"type" => "user_message", "inputIntent" => "queued_turn"}
        :answer -> %{"type" => "assistant_message"}
        :request -> %{"type" => "run_interrupt_request"}
        :result -> %{"type" => "run_interrupt_result", "nodeId" => "node" <> n}
      end

    said =
      case kind do
        kind when kind in [:said, :from_queue] -> [message(thread, id, run, "user")]
        :answer -> [message(thread, id, run, "assistant")]
        _ -> []
      end

    fields =
      if said == [], do: fields, else: Map.put(fields, "messageId", "m-" <> id)

    said ++
      [
        {"turn-item", "item-" <> id,
         %{
           "s" =>
             Map.merge(fields, %{"id" => "item-" <> id, "threadId" => thread, "runId" => run})
         }}
      ]
  end

  defp commit(thread, changes), do: {:ok, _} = Streams.commit(thread, :thread, changes)

  defp law(_law, same, same), do: true

  defp law(law, got, expected) do
    IO.puts("law broken: #{inspect(law)}\n  got #{inspect(got)}\n  expected #{inspect(expected)}")
    false
  end
end
