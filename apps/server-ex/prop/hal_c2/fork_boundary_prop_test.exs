defmodule HalC2.ForkBoundaryPropTest do
  @moduledoc """
  The law `HalC2.Orchestration.Handoff.fork_boundary/3` promises, for any
  recorded source turns: a fork point with a native reference cuts there, one
  without is trimmed by the finished turns after it on Codex and refused on
  Claude once later turns exist, and a fork point with no recorded turn is
  refused. Pi and OpenCode (`next_turn/2`) cut before the first turn after the
  fork point still in the conversation that they named; OpenCode 2 names none.
  Any of the later turns may belong to a run the user undid before forking,
  which is in no conversation. A plain
  `forall`: the cut is pure over the source's state.
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.Orchestration.Handoff
  alias HalC2.StreamState

  @point %{
    "runId" => "run-1",
    "providerThreadRef" => %{"driver" => "x", "nativeId" => "native-thread-1"}
  }

  property "the boundary follows the recorded turns", numtests: HalC2.Prop.numtests(100) do
    forall {driver, first, undone} <-
             {oneof(["codex", "claudeAgent"]), oneof([:recorded, :missing, :gone]),
              resize(4, list(boolean()))} do
      kept = Enum.count(undone, &(not &1))

      Handoff.fork_boundary(source(first, undone), @point, driver) ==
        expected(driver, first, kept, length(undone), first_kept(undone))
    end
  end

  property "Pi and OpenCode cut before the first later turn still in the conversation",
    numtests: HalC2.Prop.numtests(100) do
    forall {first, undone} <-
             {oneof([:recorded, :missing, :gone]),
              resize(4, list(oneof([true, false, :unnamed])))} do
      cut = Handoff.next_turn(source(first, undone), %{"nativeId" => "native-1"})

      case first do
        :recorded -> cut == %{before: first_kept(undone), head: nil}
        # The fork point is not among the recorded turns: the runtime finds the cut.
        _ -> cut == %{before: nil}
      end
    end
  end

  # The native id of the first later turn named and not undone: run 2's is "native-2".
  defp first_kept(undone) do
    case Enum.find_index(undone, &(&1 == false)) do
      nil -> nil
      index -> "native-#{index + 2}"
    end
  end

  defp expected(_driver, :recorded, _kept, _total_after, _cut), do: {:native, "native-1"}

  # The cut is before the first turn still in the conversation.
  defp expected("codex", :missing, kept, _total_after, cut), do: {:trim, kept, cut}

  defp expected("claudeAgent", :missing, 0, _total_after, _cut), do: {:trim, 0, nil}

  defp expected("claudeAgent", :missing, _kept, _total_after, _cut) do
    {:error,
     "Cannot fork Claude thread from that turn: no message position was recorded for that turn."}
  end

  # No recorded turns at all: the boundary is unknown, not an error.
  defp expected(_driver, :gone, _kept, 0, _cut), do: :unknown

  defp expected(driver, :gone, _kept, _total_after, _cut) do
    label = if driver == "codex", do: "Codex", else: "Claude"

    {:error,
     "Cannot fork #{label} thread from that turn: the source turn was not found in the provider's conversation."}
  end

  # Run 1's provider turn (absent for :gone, referenceless for :missing) and a
  # finished turn after it for each of `undone`, all on one provider thread: one
  # marked true belongs to a run since rolled back, and an :unnamed one has no reference.
  defp source(first, undone) do
    turn = fn ordinal, native ->
      {"provider-turn",
       %{
         "id" => "pturn-#{ordinal}",
         "providerThreadId" => "pthread-1",
         "runAttemptId" => "attempt-#{ordinal}",
         "nativeTurnRef" => %{"driver" => "x", "nativeId" => native},
         "ordinal" => ordinal,
         "status" => "completed"
       }}
    end

    first =
      case first do
        :recorded -> turn.(1, "native-1")
        :missing -> turn.(1, nil)
        :gone -> nil
      end

    later =
      undone
      |> Enum.with_index(2)
      |> Enum.flat_map(fn {undone?, ordinal} ->
        status = if undone? == true, do: "rolled_back", else: "completed"
        {kind, entity} = turn.(ordinal, "native-#{ordinal}")
        entity = if undone? == :unnamed, do: Map.delete(entity, "nativeTurnRef"), else: entity

        [
          {"run-attempt", %{"id" => "attempt-#{ordinal}", "runId" => "run-#{ordinal}"}},
          {"run", %{"id" => "run-#{ordinal}", "ordinal" => ordinal, "status" => status}},
          {kind, entity}
        ]
      end)

    ([{"run-attempt", %{"id" => "attempt-1", "runId" => "run-1"}}, first] ++ later)
    |> Enum.filter(& &1)
    |> Enum.with_index(1)
    |> Enum.reduce(StreamState.new(), fn {{kind, entity}, seq}, state ->
      StreamState.apply_event(state, %{
        seq: seq,
        kind: kind,
        entity: entity["id"],
        patch: %{"s" => entity}
      })
    end)
  end
end
