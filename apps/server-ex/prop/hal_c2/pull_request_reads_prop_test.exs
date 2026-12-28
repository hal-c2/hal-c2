defmodule HalC2.PullRequestReadsPropTest do
  @moduledoc """
  A state machine over `HalC2.PullRequests.Reads`: readers of a few keys (two accounts,
  two repositories, two pull requests and three listings) opening while other reads are
  under way, reads answered, failed and killed in any order, reads that share nothing,
  answers forgotten, expired and brought up to date by a host's reply to an action between
  any of them, and time passing. The model checks what a reader is promised:

  - it is answered from memory only by an answer to its own key, no older than it allows;
  - readers of one key share one read, a failure included, and a reader who dies hands
    the read to the next one waiting, so nobody is left without an answer;
  - an answer read before its key was forgotten or expired is not kept, and a reader who
    came after does not wait on it;
  - an expired detail or summary is still the last good one, a forgotten one is not;
  - a summary never gives way to one of an earlier update, nor a merged one to one that
    is not;
  - a reply to an action never puts an older state over a newer one read meanwhile: what
    it cannot tell the order of is read again, and so is all it says nothing of.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.PullRequests.Reads

  @moduletag timeout: :infinity

  @host "github.com"
  @repositories ["acme/web", "acme/docs"]
  @last_good 600_000
  @kept 660_000
  @open {:list, %{state: "open", query: nil, cursor: nil}}
  @all {:list, %{state: "all", query: nil, cursor: nil}}
  @search {:list, %{state: "all", query: "tax", cursor: nil}}

  property "a remembered read is never stale, foreign or lost",
    numtests: HalC2.Prop.numtests(300),
    max_size: 60 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            HalC2.Prop.start_services([Reads])
            {history, state, result} = run_commands(__MODULE__, cmds)
            for {{:reader, _} = id, pid} <- Process.get(), do: stop(id, pid)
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

  # --- model ----------------------------------------------------------------------

  # kept: `%{key => %{at, value, expired}}`; flights: `[%{key, joinable, readers}]`, the
  # first of `readers` (`{id, opened_at}`) being the one that reads; count: the readers
  # and answers so far, which name the next; told: the time a caller last gave the store,
  # which lets go of what is `@kept` older once it keeps something else.
  def initial_state, do: %{now: 0, told: 0, kept: %{}, flights: [], count: 0}

  def command(state) do
    frequency(
      [
        {6, {:call, __MODULE__, :open, [state.count, key(), state.now, ttl()]}},
        {2,
         let key <- key() do
           {:call, __MODULE__, :fresh, [key, state.now, answer(state, key), maybe_drop()]}
         end},
        {2, {:call, __MODULE__, :drop, [how(), scope()]}},
        {3, {:call, __MODULE__, :follow, [oneof(@repositories), 1, pull(), asked(state)]}},
        {2, {:call, __MODULE__, :last_good, [key(), state.now]}},
        {2, {:call, __MODULE__, :pass, [oneof([1_000, 14_000, 16_000, 61_000, 601_000])]}}
      ] ++
        for %{readers: readers, key: key} <- state.flights do
          ids = Enum.map(readers, &elem(&1, 0))

          outcome =
            frequency([{4, {:ok, answer(state, key)}}, {1, :failure}, {1, :crash}, {1, :killed}])

          {3, {:call, __MODULE__, :finish, [ids, outcome]}}
        end
    )
  end

  defp ttl, do: oneof([15_000, 60_000])
  defp how, do: oneof([:forget, :expire])
  defp maybe_drop, do: frequency([{2, nil}, {1, {how(), scope()}}])

  defp key do
    let {account, repository, {number, what}} <-
          {oneof([:a, :b]), oneof(@repositories),
           oneof([
             {1, :detail},
             {1, :summary},
             {2, :summary},
             {1, {:diff, nil}},
             {nil, oneof([@open, @all, @search])}
           ])} do
      {account, @host, repository, number, what}
    end
  end

  defp scope do
    oneof([
      :all,
      {oneof(@repositories), oneof([nil, 1, 2])},
      {oneof(@repositories), 1, oneof([[:diff], [:detail, :summary]])},
      {:every, oneof([[:diff], [:detail, :summary]])}
    ])
  end

  # The action was asked for now, or up to a while ago, so that reads began meanwhile.
  defp asked(state) do
    let(ago <- oneof([0, 1_000, 15_000]), do: max(state.now - ago, 0))
  end

  @updates for minute <- ~w(00 05 10), do: "2026-01-01T10:#{minute}:00Z"

  # Every answer differs by `n`; only a summary's `state` and `updatedAt` rank it.
  defp answer(state, {_, _, _, _, {:list, %{state: listed}}}) do
    let {one, two, both} <- {pull(), pull(), boolean()} do
      items =
        for {pull, number} <- [{one, 1}, {two, 2}],
            both or number == 2,
            listed in ["all", pull["state"]],
            do: Map.merge(pull, %{"n" => state.count, "number" => number})

      %{items: items}
    end
  end

  defp answer(state, _key), do: let(pull <- pull(), do: Map.put(pull, "n", state.count))

  defp pull do
    let {state, updated} <-
          {oneof(~w(open closed merged)), oneof(@updates)} do
      %{
        "state" => state,
        "updatedAt" => updated,
        "mergeability" => if(state == "open", do: "mergeable", else: "unknown")
      }
    end
  end

  # Shrinking may drop the command that opened the readers.
  def precondition(state, {:call, _, :finish, [ids, _]}), do: flight(state, ids) != nil
  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :open, [id, key, now, ttl]}) do
    state = %{state | count: state.count + 1, told: now}

    cond do
      held(state, key, now, ttl) ->
        state

      Enum.any?(state.flights, &joins?(&1, key)) ->
        join = &if joins?(&1, key), do: %{&1 | readers: &1.readers ++ [{id, now}]}, else: &1
        %{state | flights: Enum.map(state.flights, join)}

      true ->
        flight = %{key: key, joinable: true, readers: [{id, now}]}
        %{state | flights: state.flights ++ [flight]}
    end
  end

  def next_state(state, _result, {:call, _, :finish, [ids, outcome]}) do
    %{key: key, readers: [{_, at} | waiting]} = flight = flight(state, ids)
    rest = List.delete(state.flights, flight)

    case outcome do
      gone when gone in [:crash, :killed] and waiting != [] ->
        flights =
          Enum.map(state.flights, &if(&1 == flight, do: %{&1 | readers: waiting}, else: &1))

        %{state | flights: flights}

      {:ok, value} when flight.joinable ->
        keep(%{state | flights: rest, count: state.count + 1}, key, at, value)

      _ ->
        %{state | flights: rest, count: state.count + 1}
    end
  end

  def next_state(state, _result, {:call, _, :fresh, [key, now, value, drop]}) do
    state = %{state | count: state.count + 1, told: now}

    case drop do
      nil ->
        keep(state, key, now, value)

      {how, scope} ->
        dropped = drop_in(state, how, scope)
        if outdates?(key, scope), do: dropped, else: keep(dropped, key, now, value)
    end
  end

  def next_state(state, _result, {:call, _, :drop, [how, scope]}), do: drop_in(state, how, scope)

  def next_state(state, _result, {:call, _, :follow, [repository, number, reply, asked]}) do
    state = %{state | told: max(state.told, asked)}
    state = %{state | kept: unpruned(state)}

    followed =
      for {{_, _, _, _, what} = key, %{expired: false} = kept} <- state.kept,
          within?(key, {repository, number}),
          followed = followed(what, kept, number, reply, asked),
          into: %{},
          do: {key, followed}

    state = drop_in(state, :forget, {repository, number})
    %{state | kept: Map.merge(state.kept, followed)}
  end

  def next_state(state, _result, {:call, _, :pass, [ms]}), do: %{state | now: state.now + ms}
  def next_state(state, _result, _call), do: state

  defp flight(state, ids),
    do: Enum.find(state.flights, &(Enum.map(&1.readers, fn {id, _} -> id end) == ids))

  defp joins?(flight, key), do: flight.joinable and flight.key == key

  defp held(state, key, now, ttl) do
    with %{expired: false, at: at} = kept when now - at <= ttl <- state.kept[key],
         do: kept,
         else: (_ -> nil)
  end

  # What the store still has when it is given something more to keep.
  defp unpruned(state),
    do: Map.filter(state.kept, fn {_, kept} -> state.told - kept.at <= @kept end)

  defp keep(state, key, at, value) do
    state = %{state | kept: unpruned(state)}

    if stands?(key, state.kept[key], at, value),
      do: state,
      else: put_in(state.kept[key], %{at: at, value: value, expired: false})
  end

  # What `kept` is after a host's reply, or nil when it is to be read again.
  defp followed(what, kept, _number, reply, asked) when what in [:detail, :summary] do
    case latest(kept.value, kept.at, reply, asked) do
      :kept -> kept
      :reply -> %{kept | value: onto(kept.value, reply), at: max(kept.at, asked)}
      :unknown -> nil
    end
  end

  defp followed({:list, %{query: nil, state: listed}}, kept, number, reply, asked) do
    with %{} = row <- Enum.find(kept.value.items, &(&1["number"] == number)) do
      case latest(row, kept.at, reply, asked) do
        :kept ->
          kept

        :unknown ->
          nil

        :reply ->
          items =
            for item <- kept.value.items,
                item = if(item == row, do: onto(row, reply), else: item),
                listed in ["all", item["state"]],
                do: item

          %{kept | value: %{items: items}}
      end
    end
  end

  defp followed(_what, _kept, _number, _reply, _asked), do: nil

  # Which of the two is how the pull request is now.
  defp latest(pull, read_at, reply, asked) do
    cond do
      onto(pull, reply) == pull -> :kept
      later?(pull, reply) -> :kept
      later?(reply, pull) or read_at < asked -> :reply
      true -> :unknown
    end
  end

  # A reply says nothing of the mergeability, which only an open pull request has.
  defp onto(pull, reply) do
    pull = Map.merge(pull, Map.take(reply, ["state", "updatedAt"]))
    if pull["state"] == "open", do: pull, else: %{pull | "mergeability" => "unknown"}
  end

  defp later?(one, other) do
    case {one["state"] == "merged", other["state"] == "merged"} do
      {same, same} -> one["updatedAt"] > other["updatedAt"]
      {merged?, _} -> merged?
    end
  end

  # Whether what is kept stays when `value`, read at `at`, arrives.
  defp stands?(_key, nil, _at, _value), do: false

  defp stands?({_, _, _, _, :summary}, kept, at, value),
    do: later?(kept.value, value) or (not later?(value, kept.value) and kept.at > at)

  defp stands?(_key, kept, at, _value), do: kept.at > at

  # Kinds are only ever forgotten.
  defp drop_in(state, :expire, {_, _, _} = scope), do: drop_in(state, :forget, scope)
  defp drop_in(state, :expire, {:every, _} = scope), do: drop_in(state, :forget, scope)

  defp drop_in(state, how, scope) do
    kept =
      for {key, kept} <- state.kept,
          not within?(key, scope) or (how == :expire and lasting?(key)),
          into: %{},
          do: {key, %{kept | expired: kept.expired or within?(key, scope)}}

    flights =
      for flight <- state.flights,
          do: %{flight | joinable: flight.joinable and not within?(flight.key, scope)}

    %{state | kept: kept, flights: flights}
  end

  defp lasting?({_, _, _, _, what}), do: what in [:detail, :summary]

  defp within?(_key, :all), do: true
  defp within?({_, _, _, _, what}, {:every, kinds}), do: kind(what) in kinds
  defp within?({_, _, r, n, _}, {r, number}), do: number == nil or n in [nil, number]
  defp within?({_, _, r, n, what}, {r, n, kinds}), do: kind(what) in kinds
  defp within?(_key, _scope), do: false

  # What a read that shares nothing is told by its token: that something of its kind was
  # dropped, not whose.
  defp outdates?({_, _, _, _, what}, {_, _, kinds}), do: kind(what) in kinds
  defp outdates?({_, _, _, _, what}, {:every, kinds}), do: kind(what) in kinds
  defp outdates?(_key, _scope), do: true

  defp kind({kind, _}), do: kind
  defp kind(kind), do: kind

  def postcondition(state, {:call, _, :open, [_, key, now, ttl]}, result) do
    held = held(state, key, now, ttl)

    cond do
      held -> result == {:answered, {:ok, held.value, held.at}}
      Enum.any?(state.flights, &joins?(&1, key)) -> result == :waiting
      true -> result == :reading
    end
  end

  def postcondition(state, {:call, _, :finish, [ids, outcome]}, result) do
    %{key: key, readers: [{_, at} | _]} = flight = flight(state, ids)
    kept = unpruned(state)[key]

    case outcome do
      gone when gone in [:crash, :killed] ->
        result == if(tl(ids) == [], do: [], else: [:reading])

      :failure ->
        result == Enum.map(ids, fn _ -> {:answered, {:error, {:failed, "down"}}} end)

      {:ok, value} ->
        answer =
          if flight.joinable and stands?(key, kept, at, value),
            do: {:ok, kept.value, kept.at},
            else: {:ok, value, at}

        result == Enum.map(ids, fn _ -> {:answered, answer} end)
    end
  end

  def postcondition(_state, {:call, _, :fresh, [_, now, value, _]}, result),
    do: result == {:ok, value, now}

  def postcondition(state, {:call, _, :last_good, [key, now]}, result) do
    case state.kept[key] do
      %{at: at, value: value} when now - at <= @last_good -> result == {:ok, value, at}
      _ -> result == nil
    end
  end

  def postcondition(_state, _call, _result), do: true

  # --- commands -------------------------------------------------------------------

  # A reader is a process of its own, whose read waits for `finish/2`.
  def open(id, key, now, ttl) do
    test = self()

    pid =
      spawn(fn ->
        read = fn ->
          send(test, {id, :reading})

          receive do
            {:finish, {:ok, value}} -> {:ok, value}
            {:finish, :failure} -> {:error, {:failed, "down"}}
            {:finish, :crash} -> exit(:crashed)
          after
            60_000 -> exit(:never_told_to_finish)
          end
        end

        send(test, {id, {:answered, Reads.fetch(key, now, ttl, read)}})
      end)

    Process.put({:reader, id}, pid)
    opened(id, pid)
  end

  defp opened(id, pid) do
    receive do
      {^id, said} -> said
    after
      0 -> if waiting?(pid), do: :waiting, else: opened(id, pid)
    end
  end

  # The store has the reader's call and holds its answer back.
  defp waiting?(pid) do
    %{flights: flights} = :sys.get_state(Reads)
    Enum.any?(flights, fn {_, {_, waiting}} -> Enum.any?(waiting, &(elem(&1, 0) == pid)) end)
  end

  def finish([reader | waiting] = ids, outcome) do
    pid = Process.get({:reader, reader})

    if outcome == :killed,
      do: Process.exit(pid, :kill),
      else: send(pid, {:finish, outcome})

    if outcome in [:crash, :killed], do: let_go(pid)

    Enum.map(if(outcome in [:crash, :killed], do: Enum.take(waiting, 1), else: ids), &said/1)
  end

  # The store knows its reader is gone, so what comes next does not wait on it.
  defp let_go(pid) do
    {:monitors, monitors} = Process.info(Process.whereis(Reads), :monitors)
    if {:process, pid} in monitors, do: let_go(pid)
  end

  defp said(id) do
    receive do
      {^id, said} -> said
    after
      2_000 -> :nothing
    end
  end

  # A read that shares nothing, with something dropped while it runs, or not.
  def fresh(key, now, value, dropped) do
    Reads.fresh(key, now, fn ->
      with {how, scope} <- dropped, do: drop(how, scope)
      {:ok, value}
    end)
  end

  def drop(:forget, :all), do: Reads.forget_all()
  def drop(:expire, :all), do: Reads.expire_all()
  def drop(_how, {:every, kinds}), do: Reads.forget_kinds(kinds)
  def drop(:forget, {repository, number}), do: Reads.forget(@host, repository, number)
  def drop(:expire, {repository, number}), do: Reads.expire(@host, repository, number)
  def drop(_how, {repository, n, kinds}), do: Reads.forget_kinds(@host, repository, n, kinds)

  def follow(repository, number, reply, asked),
    do: Reads.follow(@host, repository, number, reply, asked)

  def last_good(key, now), do: Reads.last_good(key, now, @last_good)
  def pass(_ms), do: :ok

  defp stop(id, pid) do
    Process.exit(pid, :kill)
    Process.delete(id)
  end
end
