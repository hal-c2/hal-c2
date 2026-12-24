defmodule HalC2.RecentToolsPropTest do
  @moduledoc """
  The tools a source control scan keeps (`HalC2.SourceControl.RecentTools`), against a
  model of the last working answer per tool and when it was asked for. In any order of
  asks, time passing and restarts:

  - an ask is answered from what is kept only while it is under five seconds old;
  - otherwise the tool itself is asked, and what it says is the answer;
  - only a working tool's answer is kept, so any other is asked again at once;
  - a restart, or the process being gone, forgets everything and fails nobody.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.SourceControl.RecentTools

  @keep_ms 5_000
  @tools ["gh", "glab", "jj"]
  @answers [:working, :no_sign_in, :missing, :signed_out, :unsaid]

  property "a scan reuses only a working tool's answer, and only for five seconds" do
    forall cmds <- commands(__MODULE__) do
      clock = :atomics.new(1, signed: true)
      Application.put_env(:hal_c2, :source_control_clock, fn -> :atomics.get(clock, 1) end)
      HalC2.PersistentTerm.put(__MODULE__, clock)
      stop()
      {:ok, _} = GenServer.start(RecentTools, nil, name: RecentTools)

      {history, state, result} = run_commands(__MODULE__, cmds)
      stop()
      Application.delete_env(:hal_c2, :source_control_clock)

      (result == :ok)
      |> when_fail(IO.puts("#{inspect(history)}\n#{inspect(state)}\n#{inspect(result)}"))
      |> aggregate(command_names(cmds))
    end
  end

  # `kept`: tool => {the answer's number, when it was asked for}.
  def initial_state, do: %{now: 0, up: true, next: 1, kept: %{}}

  def command(state) do
    frequency([
      {8, {:call, __MODULE__, :ask, [elements(@tools), elements(@answers), state.next]}},
      {4, {:call, __MODULE__, :pass, [oneof([1, 2_500, 4_999, 5_000, 60_000])]}},
      {1, {:call, __MODULE__, :stop, []}},
      {1, {:call, __MODULE__, :restart, []}}
    ])
  end

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :pass, [ms]}), do: %{state | now: state.now + ms}
  def next_state(state, _result, {:call, _, :stop, []}), do: %{state | up: false, kept: %{}}
  def next_state(state, _result, {:call, _, :restart, []}), do: %{state | up: true, kept: %{}}

  def next_state(state, _result, {:call, _, :ask, [tool, answer, number]}) do
    kept =
      if state.up and fresh(state, tool) == nil and answer in [:working, :no_sign_in],
        do: Map.put(state.kept, tool, {number, state.now}),
        else: state.kept

    %{state | kept: kept, next: state.next + 1}
  end

  def postcondition(state, {:call, _, :ask, [tool, _answer, number]}, {said, asked?}) do
    case fresh(state, tool) do
      nil -> said == number and asked?
      kept -> said == kept and not asked?
    end
  end

  def postcondition(_state, _call, _result), do: true

  defp fresh(state, tool) do
    case state.kept[tool] do
      {number, at} when state.now - at < @keep_ms -> number
      _ -> nil
    end
  end

  def ask(tool, answer, number) do
    asked = :atomics.new(1, [])

    item =
      RecentTools.fetch(tool, fn ->
        :atomics.add(asked, 1, 1)
        Map.put(answer(answer), "number", number)
      end)

    {item["number"], :atomics.get(asked, 1) == 1}
  end

  def pass(ms), do: :atomics.add(:persistent_term.get(__MODULE__), 1, ms)

  def stop do
    if pid = GenServer.whereis(RecentTools), do: GenServer.stop(pid)
    :ok
  end

  def restart do
    stop()
    {:ok, _} = GenServer.start(RecentTools, nil, name: RecentTools)
    :ok
  end

  defp answer(:working), do: %{"status" => "available", "auth" => %{"status" => "authenticated"}}
  defp answer(:no_sign_in), do: %{"status" => "available"}
  defp answer(:missing), do: %{"status" => "missing", "auth" => %{"status" => "unknown"}}

  defp answer(:signed_out),
    do: %{"status" => "available", "auth" => %{"status" => "unauthenticated"}}

  defp answer(:unsaid), do: %{"status" => "available", "auth" => %{"status" => "unknown"}}
end
