defmodule HalC2.HandoffMergePropTest do
  @moduledoc """
  A fork merged back into a thread that then starts a new conversation, over how long the
  fork's work and the thread's own history are and how big the provider's window is: what
  `Handoff.plan/6` hands over fits the window beside the message and the reserve, the fork
  is in it once with what the user asked of it, and whole when it fits the half of the
  room that is its. Neither it nor the history takes more than the operator's cap allows,
  whatever number that is.
  """

  use ExUnit.Case, async: false
  use PropCheck

  alias HalC2.Orchestration.Handoff
  alias HalC2.{StreamState, Streams}

  @at "2026-10-01T10:00:00Z"

  # A plan reads each fork's own stream.
  setup_all do
    home = HalC2.Prop.scratch_home_for_module("handoff-merge")
    start_supervised!({HalC2.Store, path: Path.join(home, "hal-c2.sqlite")})
    start_supervised!(Streams)
    on_exit(fn -> Application.delete_env(:hal_c2, :handoff_token_cap) end)
    :ok
  end

  property "a fork merged back shares one budget with the thread's own history",
    numtests: HalC2.Prop.numtests(60),
    max_size: 20 do
    forall {window, own, size, cap} <-
             {window(), size(), size(), cap()} do
      Application.put_env(:hal_c2, :handoff_token_cap, cap)
      id = fork(size)
      state = thread(window, own, id)
      provider_thread = StreamState.get(state, "provider-thread")["pt"]
      message = %{text: "next", attachments: []}
      ids = %{driver: "claudeAgent", run: "run-2", thread: "t", provider_thread: "pt"}

      plan = Handoff.plan(state, provider_thread, ids, 2, @at, message)
      room = Handoff.room(state, provider_thread, message)

      [merged] =
        Regex.run(~r{<merged_work>\n(.*)\n</merged_work>}s, plan.context, capture: :all_but_first)

      [history] =
        Regex.run(
          ~r{<conversation_history>\n(.*)\n</conversation_history>}s,
          plan.context,
          capture: :all_but_first
        )

      most = if cap, do: 4 * (cap |> max(1_024) |> min(64_000)), else: 60_000 + 400
      its = div((room.window - room.reserve - room.message) * 4, 2)

      whole? = merged =~ "#{id}-start #{filler(size)} #{id}-end"

      checks = [
        fits: plan.sent_tokens + room.reserve <= room.window,
        once: Regex.scan(~r/User: ask (\S+)$/m, merged) |> Enum.map(&List.last/1) == [id],
        # Beside the 1,000 characters at most that a transcript puts around the answer.
        whole_when_it_fits: whole? or size + 1_000 > min(its, most - 400),
        within_the_cap: String.length(merged) <= most and String.length(history) <= most,
        history: plan.context =~ "User: own request"
      ]

      failed = for {name, false} <- checks, do: name

      (failed == [])
      |> when_fail(IO.puts("failed #{inspect(failed)}:\n#{plan.context}"))
      |> collect(if whole?, do: :whole, else: :cut)
    end
  end

  # Any whole number, as the operator may set any: often one the cap's bounds hold back.
  defp cap, do: oneof([nil, between(-5, 1_100), between(1_024, 20_000), between(20_000, 90_000)])

  # As often one the fork's work alone can fill as a bigger one.
  defp window, do: oneof([between(12_000, 40_000), between(40_000, 200_000)])

  defp size, do: oneof([between(1, 500), between(500, 80_000)])

  # Over the whole range from the first case on: PropEr grows a plain `integer/2` from its
  # lower end.
  defp between(low, high), do: resize(high, integer(low, high))

  defp filler(size), do: String.duplicate("x", size)

  # A fork that ran one turn since it was made at run 1.
  defp fork(size) do
    id = "fork-#{System.unique_integer([:positive])}"
    answer = "#{id}-start #{filler(size)} #{id}-end"

    changes =
      for {kind, entity} <-
            [{"thread", %{"id" => id, "title" => id}}] ++
              run(1, "own request", "own answer") ++ run(2, "ask #{id}", answer),
          do: {kind, entity["id"], %{"s" => entity}}

    {:ok, _} = Streams.commit(id, :thread, changes)
    id
  end

  defp thread(window, own, fork) do
    provider_thread = %{
      "id" => "pt",
      "appThreadId" => "t",
      "contextUsage" => %{"usedTokens" => 0, "maxTokens" => window}
    }

    transfer = %{
      "id" => "transfer",
      "type" => "merge_back",
      "status" => "pending",
      "sourceThreadId" => fork,
      "targetThreadId" => "t",
      "basePoint" => %{"type" => "run", "runId" => "run-1"},
      "sourcePoint" => %{"type" => "run", "runId" => "run-2"},
      "createdAt" => "2026-10-01T09:00:00Z"
    }

    ([{"thread", %{"id" => "t"}}, {"provider-thread", provider_thread}] ++
       run(1, "own request", filler(own)) ++ [{"context-transfer", transfer}])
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

  defp run(n, asked, answered) do
    at = "2026-10-01T10:00:0#{n}Z"

    [
      {"run",
       %{
         "id" => "run-#{n}",
         "ordinal" => n,
         "status" => "completed",
         "providerThreadId" => "other",
         "userMessageId" => "user-#{n}",
         "startedAt" => at,
         "completedAt" => at
       }}
      | for({role, text} <- [{"user", asked}, {"assistant", answered}]) do
          {"message",
           %{
             "id" => "#{role}-#{n}",
             "role" => role,
             "runId" => "run-#{n}",
             "text" => text,
             "createdAt" => at
           }}
        end
    ]
  end
end
