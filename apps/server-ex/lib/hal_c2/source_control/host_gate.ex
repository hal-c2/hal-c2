defmodule HalC2.SourceControl.HostGate do
  @moduledoc """
  The MC's requests to a host that limits them, Bitbucket's API
  (`HalC2.SourceControl.bitbucket_request/2`) and each GitLab host's
  (`HalC2.SourceControl.Glab`), go through here, so a rate limit is not met by every
  queued read at once. Each host has its own turns, pause and backoff: one host's limit
  holds back no other's requests.

  - At most 4 requests to a host are out at once; the rest wait their turn, the user's
    own (`:user`) ahead of background reads (`:background`).
  - A rate limit pauses the host's background reads for as long as the host said, or for
    30 seconds doubling with each limit in a row up to 15 minutes. A limit reported
    while a pause holds changes nothing, and the first answer after a pause ends the
    doubling.
  - While paused, a background read fails as rate limited at once, unsent, and so does
    every background read waiting its turn when the limit comes. What the user asked
    for still goes out.

  Times are the caller's (`now`, ms, one clock per host); nothing here keeps a timer. A
  caller that dies holding a turn gives it back, and one that died waiting is passed
  over. A restart forgets the pauses and the requests out, as the MC forgets them when
  it restarts, and while the gate is down requests go out ungated.
  """
  use GenServer

  @slots 4
  @first_backoff 30_000
  @max_backoff 15 * 60_000

  @type kind :: :user | :background
  @type outcome :: :answered | {:limited, non_neg_integer() | nil} | :failed

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  Runs `fun` (returning `{outcome, result}`) once a turn at `host` is free: `result`, or
  `{:error, {:rate_limited, until}}` when a background read is held back by a pause
  that lasts until `until` (ms on the caller's clock).
  """
  @spec run(String.t(), kind(), (-> {outcome(), result}), (-> integer())) ::
          result | {:error, {:rate_limited, integer()}}
        when result: term()
  def run(host, kind, fun, now) do
    case call({:acquire, host, kind, now.()}) do
      {:error, {:rate_limited, _}} = held ->
        held

      turn ->
        {outcome, result} =
          try do
            fun.()
          rescue
            error -> {:failed, {:error, {:failed, Exception.message(error)}}}
          end

        with {:ok, ref} <- turn, do: call({:release, host, ref, outcome, now.()})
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

  @doc """
  How many requests to `host` are out now, and until when its background reads are
  paused (or nil); `:ungated` while the gate is down.
  """
  def state(host), do: call({:state, host})

  @impl true
  def init(nil), do: {:ok, %{}}

  # A host not asked yet.
  @idle %{
    out: %{},
    waiting: %{user: :queue.new(), background: :queue.new()},
    until: nil,
    backoff: nil
  }

  @impl true
  def handle_call({:state, host}, _from, hosts) do
    state = Map.get(hosts, host, @idle)
    {:reply, %{out: map_size(state.out), until: state.until}, hosts}
  end

  def handle_call({:acquire, host, kind, now}, {pid, _} = from, hosts) do
    state = Map.get(hosts, host, @idle)

    cond do
      kind == :background and paused?(state, now) ->
        {:reply, {:error, {:rate_limited, state.until}}, hosts}

      map_size(state.out) < @slots ->
        {ref, state} = grant(state, pid)
        {:reply, {:ok, ref}, Map.put(hosts, host, state)}

      true ->
        waiting = Map.update!(state.waiting, kind, &:queue.in({from, now}, &1))
        {:noreply, Map.put(hosts, host, %{state | waiting: waiting})}
    end
  end

  def handle_call({:release, host, ref, outcome, now}, _from, hosts) do
    Process.demonitor(ref, [:flush])
    state = hosts |> Map.get(host, @idle) |> free(ref) |> answered(outcome, now)
    {:reply, :ok, Map.put(hosts, host, admit(state, now))}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _}, hosts) do
    {:noreply,
     Map.new(hosts, fn {host, state} ->
       {host, if(is_map_key(state.out, ref), do: state |> free(ref) |> admit(nil), else: state)}
     end)}
  end

  defp free(state, ref), do: %{state | out: Map.delete(state.out, ref)}

  defp grant(state, pid) do
    ref = Process.monitor(pid)
    {ref, %{state | out: Map.put(state.out, ref, pid)}}
  end

  defp paused?(%{until: until}, now), do: is_integer(until) and is_integer(now) and now < until

  # A limit while a pause holds changes nothing. Else it pauses for as long as the host
  # said, or for the next step of the backoff, and fails the background reads waiting
  # their turn.
  defp answered(state, {:limited, _}, now) when state.until != nil and now < state.until,
    do: state

  defp answered(state, {:limited, said}, now) do
    {wait, backoff} =
      case said do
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
