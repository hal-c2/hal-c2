defmodule HalC2.PullRequests.Reads do
  @moduledoc """
  What a host answered about its pull requests a moment ago, so opening one again does
  not ask again: details, summaries, checks, diffs, viewed files and listings.

  `fetch/4` answers from what is kept, else reads. Readers of one key at once share one
  read: the first reads, the others wait for its answer, a failure included. If the
  reader dies, the next one waiting reads instead. A failure is never kept.

  A key is `{account, host, repository, number, what}`: `account` whoever the host is
  asked as, so an answer is never another account's; host and repository lowercase;
  `number` nil for a listing; `what` an atom, or a tuple starting with one.

  `forget/3` drops answers, and `follow/5` those a host's reply does not bring up to
  date. `expire/3` does too, but leaves details and summaries to `last_good/3`, for a
  refresh that then fails. A read under way when its key is forgotten or expired still
  answers those already waiting, but is not kept, and a later reader does not join it.

  Of two answers the one read last stands, except that a summary gives way only to one
  updated since, and a merged one only to a merged one: hosts answer from replicas.

  At most 500 answers and 32 MiB are kept, the oldest going first; an answer over 1 MiB
  is returned and not kept. Times are milliseconds from the caller's clock. With the
  service down every read asks the host.
  """

  use GenServer

  alias HalC2.PullRequests.Reply

  @max_entries 500
  @max_bytes 32 * 1024 * 1024
  @max_entry_bytes 1024 * 1024

  # How long an answer is kept at all: past what any read accepts as fresh, for
  # `last_good/3`.
  @kept 660_000

  @lasting [:detail, :summary]

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  The answer for `key` no older than `ttl` at `now`, else what `read` (which returns
  `{:ok, value}` or an error) answers: `{:ok, value, read_at}`, or the error.
  """
  def fetch(key, now, ttl, read) do
    case call({:take, key, now, ttl}, :down) do
      {:held, at, body} -> {:ok, value(body), at}
      {:failed, error} -> error
      {:read, ref} -> lead(ref, key, now, read)
      :down -> with {:ok, value} <- read.(), do: {:ok, value, now}
    end
  end

  @doc """
  Reads past what is kept and shares nothing, for a caller that acts on the answer; the
  answer is kept for the readers that follow.
  """
  def fresh(key, now, read) do
    token = token()

    with {:ok, value} <- read.() do
      put(key, now, value, token)
      {:ok, value, now}
    end
  end

  @doc """
  A token for a read about to start: `put/4` drops its answer if anything of its kind was
  forgotten since.
  """
  def token, do: call(:token, nil)

  @doc "Keeps `value`, read for `key` at `at`."
  def put(key, at, value, token), do: call({:put, key, entry(key, at, value), token}, :ok)

  @doc """
  The answer kept for `key`, expired or not, up to `age` old at `now`:
  `{:ok, value, read_at}` or nil.
  """
  def last_good(key, now, age) do
    case call({:last_good, key, now, age}, nil) do
      {at, body} -> {:ok, value(body), at}
      nil -> nil
    end
  end

  @doc """
  Drops what is kept of pull request `number` of `repository` on `host` and of the
  repository's listings, or with no number everything of the repository.
  """
  def forget(host, repository, number \\ nil),
    do: call({:drop, :forget, {lower(host), lower(repository), number}}, :ok)

  @doc """
  As `forget/3`, but what the host's `reply` to an action asked for at `asked_at` can
  bring up to date is kept with it (`HalC2.PullRequests.Reply.kept/6`).
  """
  def follow(host, repository, number, reply, asked_at),
    do: call({:follow, {lower(host), lower(repository), number}, reply, asked_at}, :ok)

  @doc "Drops what is kept of one pull request's `kinds` (`what`, or its first element)."
  def forget_kinds(host, repository, number, kinds),
    do: call({:drop, :forget, {lower(host), lower(repository), number, kinds}}, :ok)

  @doc "As `forget_kinds/4`, of every pull request."
  def forget_kinds(kinds), do: call({:drop, :forget, {:every, kinds}}, :ok)

  @doc "As `forget/3`, for a reader who wants the host asked again (see the moduledoc)."
  def expire(host, repository, number \\ nil),
    do: call({:drop, :expire, {lower(host), lower(repository), number}}, :ok)

  def expire_all, do: call({:drop, :expire, :all}, :ok)
  def forget_all, do: call({:drop, :forget, :all}, :ok)

  @doc "Whether anything is kept or being read, so a caller can skip working out what to forget."
  def holding?, do: call(:holding?, false)

  @doc "How many answers are kept, and their bytes."
  def size, do: call(:size, {0, 0})

  # The read runs in the caller. One that raises or is killed hands the read on.
  defp lead(ref, key, now, read) do
    result =
      try do
        read.()
      catch
        kind, reason ->
          call({:abandon, ref}, :ok)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    case result do
      {:ok, value} ->
        case call({:done, ref, entry(key, now, value)}, :ok) do
          {:held, at, body} -> {:ok, value(body), at}
          :ok -> {:ok, value, now}
        end

      error ->
        call({:failed, ref, error}, :ok)
        error
    end
  end

  defp entry(key, at, value), do: {rank(key, value), at, :erlang.term_to_binary(value)}

  # Only ever a body `entry/3` made, in this VM.
  # sobelow_skip ["Misc.BinToTerm"]
  defp value(body), do: :erlang.binary_to_term(body)

  defp rank({_, _, _, _, :summary}, summary),
    do: {if(summary["state"] == "merged", do: 1, else: 0), summary["updatedAt"] || ""}

  defp rank(_key, _value), do: nil

  defp call(message, down) do
    if GenServer.whereis(__MODULE__),
      do: GenServer.call(__MODULE__, message, :infinity),
      else: down
  catch
    :exit, _ -> down
  end

  defp lower(nil), do: ""
  defp lower(text), do: String.downcase(text)

  # `kept`: `%{key => {rank, at, body}}`; `expired`: the kept keys only `last_good/3`
  # answers from. `flights`: `%{ref => {key, waiting}}`, the ref monitoring its reader.
  # `current`: the flight a new reader of a key joins. `epochs`: how often
  # answers of a kind were dropped, those of every kind under `:all`. `now`: the clock as
  # callers last told it.
  @impl true
  def init(nil) do
    {:ok,
     %{
       kept: %{},
       expired: MapSet.new(),
       bytes: 0,
       flights: %{},
       current: %{},
       epochs: %{},
       now: 0
     }}
  end

  @impl true
  def handle_call({:take, key, now, ttl}, {pid, _} = from, state) do
    state = %{state | now: now}
    held = if key not in state.expired, do: aged(state, key, now, ttl)

    case {held, state.current[key]} do
      {{at, body}, _} ->
        {:reply, {:held, at, body}, state}

      {nil, nil} ->
        {ref, state} = start(state, key, pid, [])
        {:reply, {:read, ref}, state}

      {nil, ref} ->
        {:noreply, update_in(state.flights[ref], fn {k, w} -> {k, w ++ [from]} end)}
    end
  end

  # Everyone gets the answer that stands, which for a summary may be one already kept.
  def handle_call({:done, ref, {_, at, body} = entry}, _from, state) do
    case land(state, ref) do
      {nil, state} ->
        {:reply, :ok, state}

      {{key, waiting, current?}, state} ->
        state = if current?, do: keep(state, key, entry), else: state

        case state.kept[key] do
          {_, kept_at, kept} when current? and {kept_at, kept} != {at, body} ->
            answer(waiting, {:held, kept_at, kept})
            {:reply, {:held, kept_at, kept}, state}

          _ ->
            answer(waiting, {:held, at, body})
            {:reply, :ok, state}
        end
    end
  end

  def handle_call({:failed, ref, error}, _from, state) do
    {flight, state} = land(state, ref)
    with {_key, waiting, _current?} <- flight, do: answer(waiting, {:failed, error})
    {:reply, :ok, state}
  end

  def handle_call({:abandon, ref}, _from, state), do: {:reply, :ok, hand_on(state, ref)}

  def handle_call(:token, _from, state), do: {:reply, state.epochs, state}

  def handle_call({:put, key, {_, at, _} = entry, token}, _from, state) do
    state = %{state | now: max(state.now, at)}
    kinds = [:all, kind(elem(key, 4))]
    current? = token != nil and Map.take(token, kinds) == Map.take(state.epochs, kinds)
    {:reply, :ok, if(current?, do: keep(state, key, entry), else: state)}
  end

  def handle_call({:last_good, key, now, age}, _from, state),
    do: {:reply, aged(state, key, now, age), state}

  def handle_call({:drop, how, scope}, _from, state), do: {:reply, :ok, drop(state, how, scope)}

  def handle_call({:follow, {_, _, number} = scope, reply, asked_at}, _from, state) do
    state = prune(%{state | now: max(state.now, asked_at)})

    followed =
      for {{_, _, _, _, what} = key, {_, at, body}} <- state.kept,
          within?(key, scope) and key not in state.expired,
          {:ok, value, at} <- [Reply.kept(what, value(body), at, number, reply, asked_at)],
          do: {key, entry(key, at, value)}

    state = drop(state, :forget, scope)
    {:reply, :ok, Enum.reduce(followed, state, fn {key, kept}, acc -> keep(acc, key, kept) end)}
  end

  def handle_call(:holding?, _from, state),
    do: {:reply, state.kept != %{} or state.flights != %{}, state}

  def handle_call(:size, _from, state), do: {:reply, {map_size(state.kept), state.bytes}, state}

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state),
    do: {:noreply, hand_on(state, ref)}

  def handle_info(_other, state), do: {:noreply, state}

  # Either way of `now`: a clock set back must not keep an answer fresh until it catches up.
  defp aged(state, key, now, age) do
    case state.kept[key] do
      {_, at, body} when abs(now - at) <= age -> {at, body}
      _ -> nil
    end
  end

  defp answer(waiting, reply), do: Enum.each(waiting, &GenServer.reply(&1, reply))

  defp start(state, key, pid, waiting) do
    ref = Process.monitor(pid)

    {ref,
     %{
       state
       | flights: Map.put(state.flights, ref, {key, waiting}),
         current: Map.put(state.current, key, ref)
     }}
  end

  # Ends the flight `ref`, and says whether a new reader of its key would have joined it.
  defp land(state, ref) do
    Process.demonitor(ref, [:flush])

    case Map.pop(state.flights, ref) do
      {nil, _} ->
        {nil, state}

      {{key, waiting}, flights} ->
        current? = state.current[key] == ref
        current = if current?, do: Map.delete(state.current, key), else: state.current
        {{key, waiting, current?}, %{state | flights: flights, current: current}}
    end
  end

  # Its reader is gone: the first one waiting reads, and the rest wait on that. A
  # flight whose key was forgotten stays apart from the one that replaced it.
  defp hand_on(state, ref) do
    case land(state, ref) do
      {{key, [{pid, _} = from | waiting], current?}, state} ->
        {next, started} = start(state, key, pid, waiting)
        GenServer.reply(from, {:read, next})
        if current?, do: started, else: %{started | current: state.current}

      {_, state} ->
        state
    end
  end

  defp keep(state, key, {rank, at, body} = entry) do
    state = prune(state)

    case state.kept[key] do
      {kept_rank, kept_at, _} when {kept_rank, kept_at} > {rank, at} ->
        state

      _ ->
        state = remove(state, [key])

        if byte_size(body) > @max_entry_bytes,
          do: state,
          else:
            evict(%{
              state
              | kept: Map.put(state.kept, key, entry),
                bytes: state.bytes + byte_size(body)
            })
    end
  end

  defp remove(state, keys) do
    {gone, kept} = Map.split(state.kept, keys)
    bytes = Enum.sum_by(gone, fn {_, {_, _, body}} -> byte_size(body) end)

    %{
      state
      | kept: kept,
        bytes: state.bytes - bytes,
        expired: MapSet.difference(state.expired, MapSet.new(keys))
    }
  end

  # Either way of the clock, as `aged/4`.
  defp prune(state),
    do: remove(state, for({key, {_, at, _}} <- state.kept, abs(state.now - at) > @kept, do: key))

  defp evict(state) do
    if map_size(state.kept) > @max_entries or state.bytes > @max_bytes do
      {key, _} = Enum.min_by(state.kept, fn {_, {_, at, _}} -> at end)
      state |> remove([key]) |> evict()
    else
      state
    end
  end

  defp drop(state, how, scope) do
    {lasting, gone} =
      state.kept
      |> Map.keys()
      |> Enum.filter(&within?(&1, scope))
      |> Enum.split_with(&(how == :expire and elem(&1, 4) in @lasting))

    state = remove(state, gone)

    %{
      state
      | expired: Enum.into(lasting, state.expired),
        current: Map.reject(state.current, fn {key, _} -> within?(key, scope) end),
        epochs: Enum.reduce(kinds(scope), state.epochs, &Map.update(&2, &1, 1, fn n -> n + 1 end))
    }
  end

  defp kinds({_host, _repository, _number, kinds}), do: kinds
  defp kinds({:every, kinds}), do: kinds
  defp kinds(_scope), do: [:all]

  defp within?(_key, :all), do: true
  defp within?({_, _, _, _, what}, {:every, kinds}), do: kind(what) in kinds

  defp within?({_, h, r, n, _}, {host, repository, number}),
    do: h == host and r == repository and (number == nil or n in [nil, number])

  defp within?({_, h, r, n, what}, {host, repository, number, kinds}),
    do: {h, r, n} == {host, repository, number} and kind(what) in kinds

  defp kind(what) when is_tuple(what), do: elem(what, 0)
  defp kind(what), do: what
end
