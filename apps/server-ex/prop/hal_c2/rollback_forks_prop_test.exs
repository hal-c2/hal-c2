defmodule HalC2.RollbackForksPropTest do
  @moduledoc """
  The law `HalC2.Orchestration.Rollback.reopened_forks/4` promises: a rewind
  gives back exactly the forks whose history a rolled-back run took over natively, on a
  provider thread now left no conversation: the rewound one as the rewind says, another
  as it stands. A plain `forall`: the selection is pure over the thread's state.

  The model does not restate the rule's field checks. It generates what happened to
  each context transfer (a story: still pending, failed while a run tried it, taken
  over natively or as portable context by a run, a merge-back), which runs were the
  rewound provider's, and what became of each provider's conversation. It renders those
  into the entities and the patch the MC would hold, and expects the reopened forks from
  the stories alone.
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.Orchestration.Rollback
  alias HalC2.StreamState

  @runs ~w(run-1 run-2 run-3)
  @named %{"nativeThreadRef" => %{"nativeId" => "session-1"}}

  property "only forks a rolled-back run took over natively reopen, and only with no conversation left",
    numtests: HalC2.Prop.numtests(300) do
    forall {stories, rolled, others, rewind, other} <-
             {list(story()), list(oneof(@runs)), list(oneof(@runs)), rewind(), other()} do
      transfers =
        stories
        |> Enum.with_index(1)
        |> Enum.map(fn {story, i} -> {"ct-#{i}", story} end)

      rolled = MapSet.new(rolled)

      expected =
        for {id, {:fork, {:native, run}}} <- transfers,
            if(run in others, do: other, else: rewind) in [:no_conversation, :never_named],
            run in rolled,
            do: id

      {provider_thread, patch} = rewound(rewind)
      threads = %{"rewound" => provider_thread, "other" => elem(rewound(other), 0)}
      state = state(transfers, others, threads)
      actual = Rollback.reopened_forks(state, rolled, "rewound", patch)

      (Enum.sort(actual) == Enum.sort(expected))
      |> when_fail(IO.puts("stories #{inspect(transfers)}; expected #{inspect(expected)}"))
    end
  end

  # What happened to one transfer.
  defp story do
    run = oneof(@runs)

    oneof([
      {:fork, :pending},
      {:fork, {:failed, oneof([nil | @runs])}},
      {:fork, {:native, run}},
      {:fork, {:portable, run}},
      {:merge_back, {:native, run}},
      {:merge_back, {:portable, run}},
      {:merge_back, :pending}
    ])
  end

  # What the provider's rewind left of its conversation.
  defp rewind,
    do: oneof([:no_conversation, :never_named, :kept_head, :kept_thread, :kept, :kept_carried])

  # How the conversation of a provider the rewind does not go to stands.
  defp other, do: oneof([:never_named, :kept, :kept_carried])

  # The provider thread each outcome finds, and the patch it is written as.
  defp rewound(:no_conversation),
    do: {@named, %{"nativeThreadRef" => nil, "nativeConversationHeadRef" => nil}}

  defp rewound(:never_named), do: {%{"nativeThreadRef" => nil}, %{}}

  defp rewound(:kept_head),
    do: {@named, %{"nativeConversationHeadRef" => %{"nativeId" => "uuid-1"}}}

  defp rewound(:kept_thread), do: {@named, @named}
  defp rewound(:kept), do: {@named, %{}}

  defp rewound(:kept_carried),
    do: {%{"nativeThreadRef" => nil, "carriedSession" => %{"nativeId" => "session-1"}}, %{}}

  # A transfer as the MC records it after its story.
  defp render({type, outcome}) do
    base = %{"type" => to_string(type), "createdAt" => "2026-11-01T00:00:00Z"}

    case outcome do
      :pending ->
        Map.put(base, "status", "pending")

      {:failed, run} ->
        Map.merge(base, %{
          "status" => "failed",
          "targetRunId" => run,
          "resolution" => %{"strategy" => "native_fork"}
        })

      {how, run} ->
        strategy = if how == :native, do: "native_fork", else: "portable_context"

        Map.merge(base, %{
          "status" => "consumed",
          "targetRunId" => run,
          "consumedAt" => "2026-11-01T00:01:00Z",
          "resolution" => %{"strategy" => strategy}
        })
    end
  end

  defp state(transfers, others, threads) do
    rows =
      for({id, story} <- transfers, do: {"context-transfer", id, render(story)}) ++
        for({id, thread} <- threads, do: {"provider-thread", id, thread}) ++
        for run <- @runs do
          {"run", run, %{"providerThreadId" => if(run in others, do: "other", else: "rewound")}}
        end

    rows
    |> Enum.with_index(1)
    |> Enum.reduce(StreamState.new(), fn {{kind, id, fields}, seq}, state ->
      StreamState.apply_event(state, %{
        seq: seq,
        kind: kind,
        entity: id,
        patch: %{"s" => Map.put(fields, "id", id)}
      })
    end)
  end
end
