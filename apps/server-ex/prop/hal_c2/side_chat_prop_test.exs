defmodule HalC2.SideChatPropTest do
  @moduledoc """
  Side chats beside threads that go on without them (`HalC2.Orchestration.SideChat`): a
  case opens them, has them answer and wait on the user, brings answers back, and deletes
  them or their thread, while the threads run, queue and rewind turns of their own, a
  thread is deleted as a side chat of it is made, and the shell and the recorded work
  restart.

  After every step each thread's row names its living side chats, each once and oldest
  first, with its own tags (never the thread's), what each waits on the user for and no such
  request as the thread's own; no
  client is sent a side chat's row; a deleted thread leaves none behind. A side chat tells
  its agent the messages its thread's agent got since it was forked, the newest that fit,
  and never one that is queued or was rewound. Its answer, and only its own, can be brought
  back to a thread at rest, and not to one that starts a turn before the answer reaches it.
  A thread and its side chats each keep the permission mode they were last put in. It is held to have touched the files for what its own turns
  did, never for what it was forked with.
  """

  use ExUnit.Case, async: false
  use PropCheck

  alias HalC2.{Orchestration, Shell, Store, Streams, StreamState}
  alias HalC2.Orchestration.{Effects, Fork, SideChat}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @threads ~w(t0 t1)
  @start ~U[2026-12-01 10:00:00.000Z]

  setup_all do
    HalC2.Prop.trap_real_clis()
  end

  property "a thread's row names its living side chats, which hear what it did and go with it",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    forall steps <- non_empty(list(step())) do
      HalC2.Prop.explain(
        fn ->
          home = HalC2.Prop.scratch_home("side-chat")

          HalC2.Prop.start_services([
            {Store, path: Path.join(home, "hal-c2.sqlite")},
            HalC2.Settings,
            Streams,
            Effects,
            Shell
          ])

          try do
            for id <- @threads, do: commit(id, [thread(id)])
            new = %{alive?: true, runs: [], waiting: nil, mode: "full-access"}
            model = %{threads: Map.new(@threads, &{&1, new}), sides: %{}}

            steps
            |> Enum.with_index(1)
            |> Enum.reduce_while(model, fn {step, k}, model ->
              model = take(step, k, model)

              if model != nil and agrees?({k, step}, model),
                do: {:cont, model},
                else: {:halt, nil}
            end)
            |> is_map()
          after
            HalC2.Prop.stop_services()
          end
        end,
        fn -> %{steps: steps} end
      )
      |> aggregate(Enum.map(steps, &elem(&1, 0)))
    end
  end

  # `t` picks a thread and `s` a side chat, counted round them.
  defp step do
    frequency([
      {5, {:turn, nat(), oneof(~w(completed running queued)), oneof([:short, :long])}},
      {2, {:finish, nat()}},
      {2, {:rewind, nat()}},
      {5, {:open, nat()}},
      {1, {:open_from_side, nat()}},
      {2, {:open_deleting, nat(), oneof([:copied, :beside])}},
      {4, {:ask, nat(), oneof(~w(completed running)), boolean()}},
      {1, {:rewind_side, nat()}},
      {2, {:request, nat(), boolean()}},
      {3, {:bring_back, nat()}},
      {3, {:bring_back_starting, nat(), oneof(~w(running queued))}},
      {2, {:mode, oneof([:thread, :side]), nat(), mode()}},
      {6, {:tag, :side, nat(), oneof(~w(demo work)), frequency([{3, true}, {1, false}])}},
      {1, {:tag, :thread, nat(), oneof(~w(demo work)), boolean()}},
      {2, {:delete_side, nat()}},
      {1, {:delete_thread, nat(), boolean()}},
      {1, {:restart_shell}}
    ])
  end

  defp mode, do: oneof(~w(approval-required auto-accept-edits full-access))

  # model: threads => %{alive?, runs, waiting: the side chat whose answer waits there, mode};
  # sides => %{parent, from: the ordinal it was forked at, at, runs: its own, request, mode,
  # tags: its own}.
  # A run is %{n, ordinal, status, size, acts?}.

  defp take({:turn, t, status, size}, k, model) do
    {id, thread} = pick(model.threads, t)

    if thread.alive? do
      # One turn at a time: those before it are over, but for the queue.
      thread = settle(id, thread)
      run = %{n: k, ordinal: next(thread.runs, 0), status: status, size: size, acts?: true}
      commit(id, put_run(id, run) ++ said(id, run) ++ acted(id, run))
      put_thread(model, id, %{thread | runs: thread.runs ++ [run]})
    else
      model
    end
  end

  defp take({:finish, t}, _k, model) do
    {id, thread} = pick(model.threads, t)
    if thread.alive?, do: put_thread(model, id, settle(id, thread)), else: model
  end

  defp take({:rewind, t}, _k, model) do
    {id, thread} = pick(model.threads, t)
    if thread.alive?, do: put_thread(model, id, rewind(id, thread)), else: model
  end

  defp take({:open, t}, k, model) do
    {id, thread} = pick(model.threads, t)
    opened = open(id, "s#{k}", k)

    cond do
      not thread.alive? or thread.runs == [] ->
        if refused?(opened), do: model

      opened == :ok ->
        from = List.last(completed(thread.runs))

        put_side(model, "s#{k}", %{
          parent: id,
          from: if(from, do: from.ordinal, else: 0),
          at: at(k),
          runs: [],
          request: nil,
          mode: thread.mode,
          tags: []
        })

      true ->
        law({:open, id}, opened, :ok)
        nil
    end
  end

  defp take({:open_from_side, s}, k, model) do
    with_side(model, s, fn id, _side ->
      if law({:open_from_side, id}, refused?(open(id, "s#{k}", k)), true), do: model
    end)
  end

  # The thread is deleted while a side chat of it is being made: it is not made.
  defp take({:open_deleting, t, stage}, k, model) do
    {id, thread} = pick(model.threads, t)

    if thread.alive? and thread.runs != [] do
      Application.put_env(:hal_c2, :fork_hook, {__MODULE__, :delete_at, [stage]})

      opened =
        try do
          open(id, "s#{k}", k)
        after
          Application.delete_env(:hal_c2, :fork_hook)
        end

      if law({:open_deleting, id, stage}, refused?(opened), true), do: gone(model, id)
    else
      model
    end
  end

  defp take({:ask, s, status, acts?}, k, model) do
    with_side(model, s, fn id, side ->
      side = settle(id, side)

      run = %{
        n: k,
        ordinal: next(side.runs, side.from),
        status: status,
        size: :short,
        acts?: acts?
      }

      commit(id, put_run(id, run) ++ said(id, run) ++ acted(id, run))
      put_side(model, id, %{side | runs: side.runs ++ [run]})
    end)
  end

  defp take({:rewind_side, s}, _k, model),
    do: with_side(model, s, fn id, side -> put_side(model, id, rewind(id, side)) end)

  # The side chat asks the user something, or the answer to what it asked is in.
  defp take({:request, s, asks?}, k, model) do
    with_side(model, s, fn id, side ->
      if side.request, do: commit(id, [request(id, side.request, "resolved")])
      if asks?, do: commit(id, [request(id, "q#{k}", "pending")])
      put_side(model, id, %{side | request: if(asks?, do: "q#{k}")})
    end)
  end

  defp take({:mode, kind, n, mode}, k, model) do
    chats = if kind == :side, do: model.sides, else: living(model.threads)

    if chats == %{} do
      model
    else
      {id, chat} = pick(chats, n)

      {:ok, _} =
        Orchestration.dispatch(%{
          "type" => "thread.runtime-mode.set",
          "commandId" => "mode#{k}",
          "threadId" => id,
          "runtimeMode" => mode
        })

      put = if kind == :side, do: &put_side/3, else: &put_thread/3
      put.(model, id, %{chat | mode: mode})
    end
  end

  # A thread's tags are its own: none of its side chats has them, new or old.
  defp take({:tag, kind, n, tag, tagged}, k, model) do
    chats = if kind == :side, do: model.sides, else: living(model.threads)

    if chats == %{} do
      model
    else
      {id, chat} = pick(chats, n)

      {:ok, _} =
        Orchestration.dispatch(%{
          "type" => "thread.tag.set",
          "commandId" => "tag#{k}",
          "threadId" => id,
          "tag" => tag,
          "tagged" => tagged
        })

      tags = fn held -> if tagged, do: held ++ ([tag] -- held), else: held -- [tag] end
      if kind == :side, do: put_side(model, id, Map.update!(chat, :tags, tags)), else: model
    end
  end

  # The thread starts or is sent a turn after the answer was found and before the thread
  # takes it. A side chat with no answer gives one first.
  defp take({:bring_back_starting, s, status} = step, k, model) do
    with_side(model, s, fn id, side ->
      if completed(side.runs) == [] do
        model = take({:ask, s, "completed", false}, 1_000 + k, model)
        take(step, k, model)
      else
        bring_back_starting(id, side, status, k, model)
      end
    end)
  end

  defp bring_back_starting(id, side, status, k, model) do
    thread = settle(side.parent, model.threads[side.parent])
    run = %{n: k, ordinal: next(thread.runs, 0), status: status, size: :short, acts?: true}
    Application.put_env(:hal_c2, :fork_hook, {__MODULE__, :start_at, [run]})

    result =
      try do
        bring_back(id, side.parent, k)
      after
        Application.delete_env(:hal_c2, :fork_hook)
      end

    if law({:bring_back_starting, id}, refused?(result), true),
      do: put_thread(model, side.parent, %{thread | runs: thread.runs ++ [run]})
  end

  defp take({:bring_back, s}, k, model) do
    with_side(model, s, fn id, side ->
      thread = model.threads[side.parent]
      busy? = Enum.any?(thread.runs, &(&1.status in ~w(running queued)))

      taken? =
        completed(side.runs) != [] and not busy? and thread.waiting in [nil, id]

      result = bring_back(id, side.parent, k)

      if law({:bring_back, id, result}, result == :ok, taken?) do
        if taken?, do: put_thread(model, side.parent, %{thread | waiting: id}), else: model
      end
    end)
  end

  defp take({:delete_side, s}, _k, model) do
    with_side(model, s, fn id, _side ->
      delete(id)
      %{model | sides: Map.delete(model.sides, id)}
    end)
  end

  # With `restart?` the recorded work restarts before it is known to be done.
  defp take({:delete_thread, t, restart?}, _k, model) do
    {id, thread} = pick(model.threads, t)

    if thread.alive? do
      delete(id)
      if restart?, do: HalC2.Prop.restart_service(Effects)
      gone(model, id)
    else
      model
    end
  end

  defp take({:restart_shell}, _k, model) do
    drain(model)
    HalC2.Prop.restart_service(Shell)
    model
  end

  # --- what holds after every step ------------------------------------------------

  defp agrees?(step, model) do
    drain(model)

    held =
      for {{_mc, id}, {"thread", row}} <- Shell.rows(),
          SideChat.side_chat?(row) and row["deletedAt"] == nil,
          do: id

    sent = for {_mc, id, _kind, _row} <- Shell.snapshot().rows, do: id

    law({step, :living}, Enum.sort(held), Enum.sort(Map.keys(model.sides))) and
      law({step, :sent}, Enum.sort(sent), @threads) and
      Enum.all?(@threads, &row?(step, &1, model)) and
      Enum.all?(model.sides, &side?(step, &1, model))
  end

  defp row?(step, id, model) do
    {"thread", row} = Shell.row(node(), id)

    expected =
      for(
        {side, %{parent: ^id} = s} <- model.sides,
        do: {s.at, side, s.tags, List.wrap(s.request)}
      )
      |> Enum.sort()

    named =
      for s <- row["sideChats"] || [],
          do:
            {s["createdAt"], s["threadId"], s["tags"] || [],
             Enum.map(s["pendingRuntimeRequests"], & &1["id"])}

    law({step, id, :side_chats}, named, expected) and
      law(
        {step, id, :of},
        Enum.sort(SideChat.of(id)),
        Enum.sort(Enum.map(expected, &elem(&1, 1)))
      ) and
      law({step, id, :own_request}, row["pendingRuntimeRequest"], nil) and
      law({step, id, :mode}, mode_of(id), model.threads[id].mode)
  end

  defp side?(step, {id, side}, model) do
    touched? = Enum.any?(side.runs, &(&1.acts? or &1.status == "running"))
    own = Streams.read(id, fn state -> Enum.map(SideChat.own_runs(state), & &1["id"]) end)

    law({step, id, :mode}, mode_of(id), side.mode) and
      law({step, id, :touched?}, SideChat.touched?(id), touched?) and
      law({step, id, :own_runs}, Enum.sort(own), Enum.sort(Enum.map(side.runs, &"r#{&1.n}"))) and
      digest?({step, id}, id, side, model.threads[side.parent])
  end

  # The messages told are the newest of the thread's since the fork, in order. What was left
  # out is said, and the request of the turn in progress never is.
  defp digest?(step, id, side, thread) do
    since = Enum.filter(thread.runs, &(&1.ordinal > side.from))
    heard = for run <- since, run.status not in ~w(queued rolled_back), do: "w#{run.n}"
    running = for %{status: "running", n: n} <- since, do: "w#{n}"

    digest = SideChat.digest(StreamState.get(Streams.state(id), "thread")[id])
    told = for [_, word] <- Regex.scan(~r/^- User: (w\d+) /m, digest), do: word
    cut? = digest =~ "Earlier items truncated"
    newest = told -- running

    law({step, :length, String.length(digest)}, String.length(digest) <= 8_000, true) and
      law({step, :told}, newest, Enum.take(heard -- running, -length(newest))) and
      law({step, :request}, running -- told, []) and
      law({step, :cut}, cut? or told == heard, true)
  end

  # --- the store ------------------------------------------------------------------

  # Called by the fork at each of its stages (`:fork_hook`).
  def delete_at(stage, stage, id), do: delete(id)
  def delete_at(_at, _stage, _id), do: :ok

  def start_at(run, :merging, id), do: commit(id, put_run(id, run) ++ said(id, run))
  def start_at(_run, _stage, _id), do: :ok

  defp delete(id) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.delete",
        "commandId" => "delete-#{id}",
        "threadId" => id
      })
  end

  # Every row and all recorded work is in: receipts, not a wait.
  defp drain(model) do
    ids = @threads ++ Map.keys(model.sides)
    Enum.each(ids, &Streams.flush_shell/1)
    _ = :sys.get_state(Shell)
    :ok = Effects.drain()
    Enum.each(ids, &Streams.flush_shell/1)
    _ = :sys.get_state(Shell)
  end

  defp open(source, target, k),
    do:
      Fork.fork(%{
        "commandId" => "fork#{k}",
        "sourceThreadId" => source,
        "targetThreadId" => target,
        "sourcePoint" => %{"type" => "latest_stable"},
        "sideChat" => true,
        "createdAt" => at(k)
      })

  defp bring_back(id, parent, k),
    do:
      Fork.merge_back(%{
        "commandId" => "back#{k}",
        "sourceThreadId" => id,
        "targetThreadId" => parent,
        "sourcePoint" => %{"type" => "latest_stable"},
        "createdAt" => at(k)
      })

  defp mode_of(id), do: StreamState.get(Streams.state(id), "thread")[id]["runtimeMode"]
  defp living(threads), do: Map.filter(threads, fn {_, thread} -> thread.alive? end)

  defp refused?(result), do: match?({:error, message} when is_binary(message), result)

  defp gone(model, id) do
    model = put_thread(model, id, %{model.threads[id] | alive?: false})
    %{model | sides: Map.reject(model.sides, fn {_, side} -> side.parent == id end)}
  end

  defp settle(id, chat), do: change(id, chat, &(&1.status == "running"), "completed")

  defp rewind(id, chat) do
    case List.last(completed(chat.runs)) do
      nil -> chat
      last -> change(id, chat, &(&1.n == last.n), "rolled_back")
    end
  end

  defp change(id, chat, which, status) do
    runs = for run <- chat.runs, do: if(which.(run), do: %{run | status: status}, else: run)
    changed = runs -- chat.runs
    if changed != [], do: commit(id, Enum.flat_map(changed, &put_run(id, &1)))
    %{chat | runs: runs}
  end

  defp completed(runs), do: Enum.filter(runs, &(&1.status == "completed"))
  defp next(runs, from), do: 1 + Enum.reduce(runs, from, &max(&1.ordinal, &2))

  defp with_side(%{sides: sides} = model, _s, _fun) when sides == %{}, do: model

  defp with_side(model, s, fun) do
    {id, side} = pick(model.sides, s)
    fun.(id, side)
  end

  defp pick(map, n), do: Enum.at(Enum.sort(map), rem(n, map_size(map)))
  defp put_thread(model, id, thread), do: put_in(model, [:threads, id], thread)
  defp put_side(model, id, side), do: put_in(model, [:sides, id], side)

  defp at(k), do: @start |> DateTime.add(k) |> DateTime.to_iso8601()

  defp thread(id),
    do:
      {"thread", id,
       %{
         "s" => %{
           "id" => id,
           "projectId" => "p1",
           "title" => id,
           "runtimeMode" => "full-access",
           "createdAt" => at(0),
           "updatedAt" => at(0)
         }
       }}

  defp put_run(thread, run),
    do: [
      {"run", "r#{run.n}",
       %{
         "s" => %{
           "id" => "r#{run.n}",
           "threadId" => thread,
           "ordinal" => run.ordinal,
           "status" => run.status,
           "userMessageId" => "m#{run.n}"
         }
       }}
    ]

  # What was asked, and what was answered: a long turn says more than a digest holds.
  defp said(thread, %{size: :long} = run) do
    text = String.duplicate("x", 3_000)

    [
      message(thread, run, "m#{run.n}", "user", "w#{run.n} " <> text)
      | for(n <- 1..5, do: message(thread, run, "a#{run.n}-#{n}", "assistant", text))
    ]
  end

  defp said(thread, run), do: [message(thread, run, "m#{run.n}", "user", "w#{run.n} x")]

  defp message(thread, run, id, role, text),
    do:
      {"message", id,
       %{
         "s" => %{
           "id" => id,
           "threadId" => thread,
           "runId" => "r#{run.n}",
           "role" => role,
           "text" => text,
           "createdAt" => at(run.n)
         }
       }}

  defp acted(_thread, %{acts?: false}), do: []

  defp acted(thread, run),
    do: [
      {"turn-item", "i#{run.n}",
       %{
         "s" => %{
           "id" => "i#{run.n}",
           "threadId" => thread,
           "runId" => "r#{run.n}",
           "ordinal" => 100 * run.ordinal,
           "status" => "completed",
           "type" => "command_execution",
           "input" => "touch x",
           "startedAt" => at(run.n)
         }
       }}
    ]

  defp request(thread, id, status),
    do:
      {"runtime-request", id,
       %{
         "s" => %{
           "id" => id,
           "threadId" => thread,
           "kind" => "command",
           "status" => status,
           "createdAt" => at(0)
         }
       }}

  defp commit(id, changes), do: Streams.commit(id, :thread, changes)

  defp law(_what, same, same), do: true

  defp law(what, got, expected) do
    IO.puts("#{inspect(what)}: got #{inspect(got)}, expected #{inspect(expected)}")
    false
  end
end
