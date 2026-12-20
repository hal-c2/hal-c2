defmodule HalC2.SourceControl.BitbucketGate do
  @moduledoc """
  The MC's requests to Bitbucket's API (`HalC2.SourceControl.bitbucket_request/2`) go
  through here, so a rate limit is not met by every queued read at once.

  - At most 4 requests are out at once; the rest wait their turn, the user's own
    (`:user`) ahead of background reads (`:background`).
  - A `429 Too Many Requests` pauses background reads until its `Retry-After`, or for
    30 seconds doubling with each limit in a row up to 15 minutes. A limit reported
    while a pause holds changes nothing, and the first answer after a pause ends the
    doubling.
  - While paused, a background read fails as rate limited at once, unsent, and so does
    every background read waiting its turn when the limit comes. What the user asked
    for still goes out.

  Times are the caller's (`now`, ms); nothing here keeps a timer. A caller that dies
  holding a turn gives it back, and one that died waiting is passed over. A restart
  forgets the pause and the requests out, as the MC forgets them when it restarts, and
  while the gate is down requests go out ungated.
  """
  use GenServer

  @slots 4
  @first_backoff 30_000
  @max_backoff 15 * 60_000

  @type kind :: :user | :background
  @type outcome :: :answered | {:limited, non_neg_integer() | nil} | :failed

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  Runs `fun` (returning `{outcome, result}`) once a turn is free: `result`, or
  `{:error, {:rate_limited, until}}` when a background read is held back by a pause
  that lasts until `until` (ms on the caller's clock).
  """
  @spec run(kind(), (-> {outcome(), result}), (-> integer())) ::
          result | {:error, {:rate_limited, integer()}}
        when result: term()
  def run(kind, fun, now) do
    case call({:acquire, kind, now.()}) do
      {:error, {:rate_limited, _}} = held ->
        held

      turn ->
        {outcome, result} =
          try do
            fun.()
          rescue
            error -> {:failed, {:error, {:failed, Exception.message(error)}}}
          end

        with {:ok, ref} <- turn, do: call({:release, ref, outcome, now.()})
        result
    end
  end

  # A gate that is not running (restarting, or never started by a test) lets the
  # request through: a restart forgets the pause and the requests out anyway.
  defp call(message) do
    GenServer.call(__MODULE__, message, :infinity)
  catch
    :exit, _ -> :ungated
  end

  @doc "How many requests are out now, and until when background reads are paused (or nil)."
  def state, do: GenServer.call(__MODULE__, :state)

  @impl true
  def init(nil) do
    {:ok,
     %{
       out: %{},
       waiting: %{user: :queue.new(), background: :queue.new()},
       until: nil,
       backoff: nil
     }}
  end

  @impl true
  def handle_call(:state, _from, state),
    do: {:reply, %{out: map_size(state.out), until: state.until}, state}

  def handle_call({:acquire, kind, now}, {pid, _} = from, state) do
    cond do
      kind == :background and paused?(state, now) ->
        {:reply, {:error, {:rate_limited, state.until}}, state}

      map_size(state.out) < @slots ->
        {ref, state} = grant(state, pid)
        {:reply, {:ok, ref}, state}

      true ->
        waiting = Map.update!(state.waiting, kind, &:queue.in({from, now}, &1))
        {:noreply, %{state | waiting: waiting}}
    end
  end

  def handle_call({:release, ref, outcome, now}, _from, state) do
    Process.demonitor(ref, [:flush])
    state = %{state | out: Map.delete(state.out, ref)} |> answered(outcome, now)
    {:reply, :ok, admit(state, now)}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _}, state),
    do: {:noreply, admit(%{state | out: Map.delete(state.out, ref)}, nil)}

  defp grant(state, pid) do
    ref = Process.monitor(pid)
    {ref, %{state | out: Map.put(state.out, ref, pid)}}
  end

  defp paused?(%{until: until}, now), do: is_integer(until) and is_integer(now) and now < until

  # A limit while a pause holds changes nothing. Else it pauses until Retry-After, or
  # for the next step of the backoff, and fails the background reads waiting their turn.
  defp answered(state, {:limited, _}, now) when state.until != nil and now < state.until,
    do: state

  defp answered(state, {:limited, retry_after}, now) do
    {wait, backoff} =
      case retry_after do
        ms when is_integer(ms) -> {ms, state.backoff}
        nil -> next_backoff(state.backoff) |> then(&{&1, &1})
      end

    state = %{state | until: now + wait, backoff: backoff}
    fail_background(state)
  end

  # An answer after a pause ends the doubling.
  defp answered(state, :answered, now) do
    if paused?(state, now), do: state, else: %{state | backoff: nil, until: nil}
  end

  defp answered(state, :failed, _now), do: state

  defp next_backoff(nil), do: @first_backoff
  defp next_backoff(ms), do: min(ms * 2, @max_backoff)

  defp fail_background(state) do
    for {from, _} <- :queue.to_list(state.waiting.background),
        do: GenServer.reply(from, {:error, {:rate_limited, state.until}})

    put_in(state.waiting.background, :queue.new())
  end

  # Free turns go to the user's waiting requests first, then to background reads, which
  # a pause that holds at `now` fails instead (a turn freed by a caller's death has no
  # `now`, so its waiter's own time is taken).
  defp admit(state, now) do
    cond do
      map_size(state.out) >= @slots ->
        state

      not :queue.is_empty(state.waiting.user) ->
        {{:value, {from, _}}, rest} = :queue.out(state.waiting.user)
        state |> put_in([:waiting, :user], rest) |> admit_one(from) |> admit(now)

      not :queue.is_empty(state.waiting.background) ->
        {{:value, {from, asked}}, rest} = :queue.out(state.waiting.background)
        state = put_in(state.waiting.background, rest)

        if paused?(state, now || asked) do
          GenServer.reply(from, {:error, {:rate_limited, state.until}})
          admit(state, now)
        else
          state |> admit_one(from) |> admit(now)
        end

      true ->
        state
    end
  end

  defp admit_one(state, {pid, _} = from) do
    if Process.alive?(pid) do
      {ref, state} = grant(state, pid)
      GenServer.reply(from, {:ok, ref})
      state
    else
      state
    end
  end
end
