defmodule HalC2.HostGatePropTest do
  @moduledoc """
  A state machine over `HalC2.SourceControl.HostGate`: the user's requests and
  background reads asking Bitbucket and two GitLab hosts for a turn, requests out
  answered, rate limited with and without a wait of the host's own, or failed, callers
  dying while out or while waiting, and time passing. After each step every caller's lot
  is read from the caller itself, and each host's pause from the gate. The model checks
  what `HalC2.SourceControl.bitbucket_request/2` and `HalC2.SourceControl.Glab` are
  promised, of each host on its own, whatever the others answer:

  - no more than 4 requests are ever out at once, and the rest wait their turn, the
    user's ahead of background reads, each kind in the order it asked;
  - a limit pauses background reads for as long as the host said, or for 30 seconds
    doubling with each limit in a row up to 15 minutes; one reported while the pause
    holds changes nothing, and an answer once it is over ends the doubling;
  - while paused, a background read gets no turn: it fails as rate limited at once,
    and so does every background read waiting when the limit comes;
  - the user's own requests are never held back, only made to wait for a turn;
  - a caller that dies holding a turn gives it back, and one that died waiting is
    passed over.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.SourceControl.HostGate

  @moduletag timeout: :infinity

  @gate HostGate
  @hosts ["bitbucket.org", "gitlab.com", "gitlab.acme.test"]

  property "a host gets no more than 4 requests, and none in the background while paused",
    numtests: HalC2.Prop.numtests(300),
    max_size: 60 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            HalC2.Prop.start_services([HostGate])
            Process.put(:holders, %{})
            {history, state, result} = run_commands(__MODULE__, cmds)
            for {_, pid} <- Process.get(:holders), do: Process.exit(pid, :kill)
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

  # hosts: each host's callers `%{id => %{kind, lot: :out | :waiting | {:held, until} |
  # :done | :dead, asked}}`, the ids waiting a turn, per kind, in the order they asked,
  # and its pause. asked: how many callers there were, on any host.
  def initial_state do
    host = %{callers: %{}, waiting: %{user: [], background: []}, until: nil, backoff: nil}
    %{now: 0, asked: 0, hosts: Map.new(@hosts, &{&1, host})}
  end

  def command(state) do
    out = for host <- @hosts, id <- ids(state.hosts[host], :out), do: {host, id}
    live = out ++ for host <- @hosts, id <- ids(state.hosts[host], :waiting), do: {host, id}

    frequency(
      [
        {5, {:call, __MODULE__, :ask, [{host(), state.asked}, kind(), state.now]}},
        {2, {:call, __MODULE__, :pass, [oneof([1, 999, 29_999, 30_000, 120_000, 900_000])]}}
      ] ++
        if(out == [],
          do: [],
          else: [
            {6, {:call, __MODULE__, :release, [oneof(out), outcome(), state.now]}}
          ]
        ) ++
        if(live == [], do: [], else: [{1, {:call, __MODULE__, :crash, [oneof(live)]}}])
    )
  end

  # Mostly one host, so its turns run out.
  defp host, do: frequency([{4, "gitlab.com"}, {1, "gitlab.acme.test"}, {1, "bitbucket.org"}])
  defp kind, do: oneof([:user, :background, :background])

  defp outcome,
    do:
      oneof([
        :answered,
        :answered,
        :failed,
        {:limited, nil},
        {:limited, nil},
        {:limited, 120_000}
      ])

  defp ids(state, lot), do: for({id, %{lot: ^lot}} <- state.callers, do: id) |> Enum.sort()

  def precondition(state, {:call, _, :ask, [{_, id}, _, now]}),
    do: id == state.asked and now == state.now

  def precondition(state, {:call, _, :release, [{host, id}, _, now]}),
    do: now == state.now and match?(%{lot: :out}, state.hosts[host].callers[id])

  def precondition(state, {:call, _, :crash, [{host, id}]}),
    do: match?(%{lot: lot} when lot in [:out, :waiting], state.hosts[host].callers[id])

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :pass, [ms]}), do: %{state | now: state.now + ms}

  def next_state(state, _result, {:call, _, :ask, [{host, id}, kind, now]}),
    do: %{update_in(state.hosts[host], &asked(&1, id, kind, now)) | asked: id + 1}

  def next_state(state, _result, {:call, _, :release, [{host, id}, outcome, now]}),
    do: update_in(state.hosts[host], &released(&1, id, outcome, now))

  def next_state(state, _result, {:call, _, :crash, [{host, id}]}),
    do: update_in(state.hosts[host], &crashed(&1, id))

  # What a call does to the one host it is about.
  defp asked(state, id, kind, now) do
    lot =
      cond do
        kind == :background and paused?(state, now) -> {:held, state.until}
        length(ids(state, :out)) < 4 -> :out
        true -> :waiting
      end

    state = put_in(state.callers[id], %{kind: kind, lot: lot, asked: now})
    if lot == :waiting, do: update_in(state.waiting[kind], &(&1 ++ [id])), else: state
  end

  defp released(state, id, outcome, now) do
    state
    |> put_in([:callers, id, :lot], :done)
    |> answered(outcome, now)
    |> admit(now)
  end

  defp crashed(state, id) do
    was = state.callers[id].lot
    state = put_in(state.callers[id].lot, :dead)

    case was do
      :out -> admit(state, nil)
      :waiting -> %{state | waiting: Map.new(state.waiting, fn {k, ids} -> {k, ids -- [id]} end)}
    end
  end

  defp paused?(state, now), do: is_integer(state.until) and is_integer(now) and now < state.until

  defp answered(state, {:limited, _}, now) when state.until != nil and now < state.until,
    do: state

  defp answered(state, {:limited, said}, now) do
    {wait, backoff} =
      case said do
        nil ->
          wait = if state.backoff, do: min(state.backoff * 2, 900_000), else: 30_000
          {wait, wait}

        ms ->
          {ms, state.backoff}
      end

    until = now + wait

    callers =
      Enum.reduce(state.waiting.background, state.callers, fn id, callers ->
        put_in(callers[id].lot, {:held, until})
      end)

    %{
      state
      | until: until,
        backoff: backoff,
        callers: callers,
        waiting: %{state.waiting | background: []}
    }
  end

  defp answered(state, :answered, now),
    do: if(paused?(state, now), do: state, else: %{state | until: nil, backoff: nil})

  defp answered(state, :failed, _now), do: state

  defp admit(state, now) do
    cond do
      length(ids(state, :out)) >= 4 ->
        state

      state.waiting.user != [] ->
        [id | rest] = state.waiting.user
        state = put_in(state.waiting.user, rest) |> put_in([:callers, id, :lot], :out)
        admit(state, now)

      state.waiting.background != [] ->
        [id | rest] = state.waiting.background
        state = put_in(state.waiting.background, rest)

        lot =
          if paused?(state, now || state.callers[id].asked), do: {:held, state.until}, else: :out

        admit(put_in(state.callers[id].lot, lot), now)

      true ->
        state
    end
  end

  def postcondition(state, call, {seen, pauses}) do
    model = next_state(state, nil, call)

    Enum.all?(@hosts, fn host ->
      seen = for {{^host, id}, lot} <- seen, into: %{}, do: {id, lot}

      holds?(host, state.hosts[host], model.hosts[host], model.now, seen) and
        pause_holds?(host, model.hosts[host].until, pauses[host])
    end)
  end

  defp pause_holds?(_host, until, until), do: true

  defp pause_holds?(host, expected, until) do
    IO.puts("#{host} is paused until #{inspect(until)}, not #{inspect(expected)}")
    false
  end

  defp holds?(host, state, model, now, seen) do
    expected =
      for {id, %{lot: lot}} <- model.callers, lot not in [:done, :dead], into: %{}, do: {id, lot}

    out = Enum.count(seen, &match?({_, :out}, &1))

    cond do
      out > 4 ->
        IO.puts("#{out} requests out to #{host} at once: #{inspect(seen)}")
        false

      Enum.any?(seen, fn {id, lot} ->
        model.callers[id].kind == :user and match?({:held, _}, lot)
      end) ->
        IO.puts("a user's request to #{host} was held back: #{inspect(seen)}")
        false

      Enum.any?(seen, fn {id, lot} ->
        lot == :out and model.callers[id].kind == :background and
          state.callers[id][:lot] != :out and paused?(model, now)
      end) ->
        IO.puts(
          "a background read got a turn while #{host} is paused until #{model.until}: " <>
            inspect(seen)
        )

        false

      seen != expected ->
        IO.puts("expected of #{host} #{inspect(expected)}, saw #{inspect(seen)}")
        false

      true ->
        true
    end
  end

  # --- the gate -------------------------------------------------------------------

  # A caller is `{host, id}`. It asks as one of the processes `HostGate.run/4` runs in
  # would: the ask is sent from here on the caller's behalf, so it has been
  # decided once the following read of the gate's state returns.
  def ask({host, _} = id, kind, now) do
    tag = make_ref()
    pid = spawn(fn -> caller(tag, :waiting) end)
    Process.put(:holders, Map.put(Process.get(:holders), id, pid))
    send(@gate, {:"$gen_call", {pid, tag}, {:acquire, host, kind, now}})
    seen()
  end

  def pass(_ms), do: seen()

  def release({host, _} = id, outcome, now) do
    {:ok, ref} = lot(holder(id))
    :ok = GenServer.call(@gate, {:release, host, ref, outcome, now})
    send(holder(id), :done)
    forget(id)
    seen()
  end

  # A caller that dies while out is given up once the gate has its `:DOWN`, which the
  # trace tells of; one that dies waiting has no monitor, and is passed over once dead.
  def crash(id) do
    pid = holder(id)
    gate = Process.whereis(@gate)
    out = match?({:ok, _}, lot(pid))
    if out, do: :erlang.trace(gate, true, [:receive, {:tracer, self()}])
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    receive do: ({:DOWN, ^ref, :process, _, _} -> :ok)

    if out do
      receive do: ({:trace, ^gate, :receive, {:DOWN, _, :process, ^pid, _}} -> :ok)
      :erlang.trace(gate, false, [:receive])
      flush_traces(gate)
    end

    forget(id)
    seen()
  end

  defp flush_traces(gate) do
    receive do
      {:trace, ^gate, :receive, _} -> flush_traces(gate)
    after
      0 -> :ok
    end
  end

  defp holder(id), do: Map.fetch!(Process.get(:holders), id)
  defp forget(id), do: Process.put(:holders, Map.delete(Process.get(:holders), id))

  # Every live caller's lot, once the gate has decided all that was sent to it, and
  # until when each host is paused.
  defp seen do
    pauses = Map.new(@hosts, &{&1, HostGate.state(&1).until})
    {lots(), pauses}
  end

  defp lots do
    for {id, pid} <- Process.get(:holders), into: %{} do
      case lot(pid) do
        {:ok, _} -> {id, :out}
        {:error, {:rate_limited, until}} -> {id, {:held, until}}
        :waiting -> {id, :waiting}
      end
    end
  end

  defp lot(pid) do
    ref = make_ref()
    send(pid, {:lot, self(), ref})
    receive do: ({^ref, lot} -> lot)
  end

  defp caller(tag, lot) do
    receive do
      {^tag, reply} ->
        caller(tag, reply)

      {:lot, from, ref} ->
        send(from, {ref, lot})
        caller(tag, lot)

      :done ->
        :ok
    end
  end
end
