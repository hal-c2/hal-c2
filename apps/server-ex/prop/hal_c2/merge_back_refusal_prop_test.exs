defmodule HalC2.MergeBackRefusalPropTest do
  @moduledoc """
  The law `HalC2.Orchestration.Fork.refusal/3` promises: a parent takes a fork's
  merge-back only while it is there, has no run on its way (queued, being prepared,
  starting, running, or finished by its provider and not yet settled) and holds no
  merge from another fork that a run has not used yet (upstream #23554, #26901), nor one
  whose run surely never got it to its agent (hal-c2#4201). A
  newer merge from the same fork is taken: it supersedes its own. A plain `forall`:
  the decision is pure over the parent's state.

  The model generates what the parent is (there, deleted, unknown), each of its runs
  as on its way or settled, and each context transfer as a story (whose merge it is
  and whether a run has used it), renders those into the entities the MC would hold,
  and expects the refusal from the stories alone, the first reason that holds.
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.Orchestration.Fork
  alias HalC2.StreamState

  @going ~w(queued preparing starting running waiting)
  @settled ~w(completed failed interrupted cancelled rolled_back)

  property "a merge-back is refused exactly while the parent is gone, busy, or holds another fork's merge",
    numtests: HalC2.Prop.numtests(300) do
    forall {parent, runs, transfers} <-
             {oneof([:there, :deleted, :unknown]), list(run()), list(transfer())} do
      expected =
        cond do
          parent != :there ->
            "Thread t1 was not found."

          Enum.any?(runs, &match?({:going, _}, &1)) ->
            idle()

          Enum.any?(transfers, &match?({:merge_back, "f2", s} when s in [:pending, :lost], &1)) ->
            other()

          true ->
            nil
        end

      actual = Fork.refusal(state(parent, runs, transfers), "t1", "f1")

      (actual == expected)
      |> when_fail(
        IO.puts(
          "parent #{parent}; runs #{inspect(runs)}; transfers #{inspect(transfers)}; " <>
            "expected #{inspect(expected)}, got #{inspect(actual)}"
        )
      )
    end
  end

  defp idle,
    do: "Thread t1 must be idle with an empty queue before a fork is merged back into it."

  defp other, do: "Thread t1 already has pending context from another fork."

  defp run, do: oneof([{:going, oneof(@going)}, {:settled, oneof(@settled)}])

  # Whose transfer it is (this fork f1, another fork f2, or the fork the parent came
  # from) and whether a run has used it, or took it and never got it to its agent.
  defp transfer do
    oneof([
      {:merge_back, oneof(["f1", "f2"]),
       oneof([:pending, :consumed, :lost, :superseded, :failed])},
      {:fork, "t0", oneof([:pending, :consumed])}
    ])
  end

  defp state(parent, runs, transfers) do
    thread =
      case parent do
        :there -> [{"thread", "t1", %{"id" => "t1", "deletedAt" => nil}}]
        :deleted -> [{"thread", "t1", %{"id" => "t1", "deletedAt" => "2026-11-01T00:00:00Z"}}]
        :unknown -> []
      end

    run_entities =
      for {{_, status}, i} <- Enum.with_index(runs, 1),
          do: {"run", "run-#{i}", %{"id" => "run-#{i}", "status" => status}}

    took =
      for {id, unsent} <- [{"run-used", false}, {"run-lost", true}],
          do:
            {"run", id,
             %{"id" => id, "ordinal" => 0, "status" => "interrupted", "unsent" => unsent}}

    transfer_entities =
      for {{type, source, status}, i} <- Enum.with_index(transfers, 1),
          do:
            {"context-transfer", "ct-#{i}",
             %{
               "id" => "ct-#{i}",
               "type" => to_string(type),
               "sourceThreadId" => source,
               "targetThreadId" => "t1",
               "status" => to_string(if status == :lost, do: :consumed, else: status),
               "targetRunId" => %{consumed: "run-used", lost: "run-lost"}[status]
             }}

    (thread ++ took ++ run_entities ++ transfer_entities)
    |> Enum.with_index(1)
    |> Enum.reduce(StreamState.new(), fn {{kind, id, entity}, seq}, state ->
      StreamState.apply_event(state, %{seq: seq, kind: kind, entity: id, patch: %{"s" => entity}})
    end)
  end
end
