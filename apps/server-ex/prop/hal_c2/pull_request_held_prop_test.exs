defmodule HalC2.PullRequestHeldPropTest do
  @moduledoc """
  A state machine over `HalC2.PullRequests.Held`: previews, details and commit ids put for a few
  pull requests of two repositories on two hosts, some by a read that something was
  forgotten during, pull requests, repositories and everything forgotten, and time
  passing, with lookups between any of them. The model checks what
  `pullRequests.preview`, and a one-commit diff's membership check, are promised:

  - a lookup answers the newest preview or details put for that pull request in the
    last 15 seconds, and nothing older;
  - commit ids are those last put for that pull request in the last 15 seconds, else
    none;
  - nothing forgotten is answered again, and a read started before a forget never
    puts back what it read;
  - forgetting one pull request or repository leaves every other one held.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.PullRequests.Held

  @moduletag timeout: :infinity

  @hosts ["github.com", "ghe.test"]
  @repositories ["acme/web", "acme/docs"]
  @numbers [1, 2]
  @ttl 15_000

  property "previews are held for a moment and forgotten when asked",
    numtests: HalC2.Prop.numtests(300),
    max_size: 50 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            HalC2.Prop.start_services([Held])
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

  # --- model ----------------------------------------------------------------------

  # held: `%{{table, key} => {at, value}}`.
  def initial_state, do: %{now: 0, held: %{}, puts: 0}

  def command(state) do
    frequency([
      {4, {:call, __MODULE__, :lookup, [key(), state.now]}},
      {2, {:call, __MODULE__, :commits, [key(), state.now]}},
      {3, {:call, __MODULE__, :put, [table(), key(), state.now, state.puts]}},
      {1, {:call, __MODULE__, :put_after_forget, [table(), key(), state.now, state.puts]}},
      {1, {:call, __MODULE__, :forget, [oneof(@hosts), oneof(@repositories), maybe_number()]}},
      {1, {:call, __MODULE__, :forget_all, []}},
      {2, {:call, __MODULE__, :pass, [oneof([1_000, 5_000, 14_000, 16_000, 60_000])]}}
    ])
  end

  defp table, do: oneof([:previews, :details, :commits])
  defp key, do: {oneof(@hosts), oneof(@repositories), oneof(@numbers), "p"}
  defp maybe_number, do: oneof([nil | @numbers])

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :put, [table, key, now, n]}),
    do: %{state | held: Map.put(state.held, {table, key}, {now, n}), puts: n + 1}

  def next_state(state, _result, {:call, _, :put_after_forget, [_, {h, r, n, _}, _, p]}),
    do: %{forget_in(state, h, r, n) | puts: p + 1}

  def next_state(state, _result, {:call, _, :forget, [host, repository, number]}),
    do: forget_in(state, host, repository, number)

  def next_state(state, _result, {:call, _, :forget_all, []}), do: %{state | held: %{}}

  def next_state(state, _result, {:call, _, :pass, [ms]}), do: %{state | now: state.now + ms}
  def next_state(state, _result, _call), do: state

  defp forget_in(state, host, repository, number) do
    held =
      Map.reject(state.held, fn {{_, {h, r, n, _}}, _} ->
        h == host and r == repository and number in [nil, n]
      end)

    %{state | held: held}
  end

  def postcondition(state, {:call, _, :lookup, [key, now]}, result) do
    fresh =
      for table <- [:previews, :details],
          {at, value} <- [state.held[{table, key}]],
          now - at <= @ttl,
          do: {at, value}

    case {Enum.max_by(fresh, &elem(&1, 0), fn -> nil end), result} do
      {{at, _}, {:ok, value}} -> Enum.any?(fresh, &(&1 == {at, value}))
      {nil, {:miss, _}} -> true
      _ -> false
    end
  end

  def postcondition(state, {:call, _, :commits, [key, now]}, result) do
    case state.held[{:commits, key}] do
      {at, n} when now - at <= @ttl -> result == [n]
      _ -> result == []
    end
  end

  def postcondition(_state, _call, _result), do: true

  # --- commands -------------------------------------------------------------------

  def lookup(key, now), do: Held.lookup(key, now)
  def commits(key, now), do: Held.commits(key, now)

  # A read that nothing interrupted: its value is `n`, the count of puts before it.
  def put(table, key, now, n), do: do_put(table, key, now, n, Held.token())

  # A read during which its own pull request was forgotten (a change, a refresh).
  def put_after_forget(table, {host, repository, number, _} = key, now, n) do
    token = Held.token()
    Held.forget(host, repository, number)
    do_put(table, key, now, n, token)
  end

  defp do_put(:previews, key, now, n, token), do: Held.put_preview(key, n, now, token)
  defp do_put(:details, key, now, n, token), do: Held.put_detail(key, n, now, token)
  defp do_put(:commits, key, now, n, token), do: Held.put_commits(key, [n], now, token)

  def forget(host, repository, number), do: Held.forget(host, repository, number)
  def forget_all, do: Held.forget_all()
  def pass(_ms), do: :ok
end
