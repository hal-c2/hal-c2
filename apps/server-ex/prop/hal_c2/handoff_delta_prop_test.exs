defmodule HalC2.HandoffDeltaPropTest do
  @moduledoc """
  A state machine over one thread whose runs go to three provider threads: Codex and two
  Claude accounts, which share a home and so start out in one conversation. Each run
  finishes as it was delivered: completed, or failed or cancelled after the provider read
  it; failed with no word of whether the provider read it (`:unsure`); refused before the
  provider read it; or taken out of the queue. A refused run hands its provider thread's
  place back, as Claude's `ThreadRuntime.unsent/2` does.

  The promise of `Handoff.plan/6`: a run is handed every message the conversation it goes
  on in does not surely hold, whoever ran it: each run by a provider thread of another
  conversation, and each one refused in its own (Upstream #16287). It is handed none the
  conversation surely holds (but for what only an account knew that has left it since, for
  a new one: that costs a repeat, never a loss), and only a conversation that may lack history it was sent is
  left for a new one, which gets the whole thread. A message taken out of the queue is
  handed to nobody.

  What each conversation holds is kept beside the stream, from what each run was handed.
  The stream is kept in memory (`HalC2.StreamState`); the plan is a pure read of it.
  """

  use ExUnit.Case, async: true
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Orchestration.Handoff
  alias HalC2.StreamState

  @outcomes [:completed, :failed, :cancelled, :unsure, :refused, :unqueued]
  # A conversation: the runs it surely holds, whether what it was last handed may not have
  # arrived, and whether an account left it for a new one.
  @empty %{runs: [], unsure?: false, left?: false}
  @unread [:refused, :unqueued]
  @providers %{
    claude: {"claudeAgent", "provider-thread:claudeAgent:t"},
    work: {"claudeAgent", "provider-thread:claude-work:t"},
    codex: {"codex", "provider-thread:codex:t"}
  }

  property "a conversation is handed the runs it never read, once, by whichever account",
    numtests: HalC2.Prop.numtests(200),
    max_size: 25 do
    forall cmds <- commands(__MODULE__) do
      Process.put(:stream, stream())
      Process.put(:held, %{})
      {history, state, result} = run_commands(__MODULE__, cmds)

      (result == :ok)
      |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
      |> aggregate(command_names(cmds))
    end
  end

  # --- model ----------------------------------------------------------------------

  # runs: `{ordinal, outcome}` newest first.
  def initial_state, do: %{runs: []}

  def command(state) do
    {:call, __MODULE__, :run,
     [length(state.runs) + 1, oneof(Map.keys(@providers)), oneof(@outcomes)]}
  end

  def precondition(state, {:call, _, :run, [n, _, _]}), do: n == length(state.runs) + 1

  def next_state(state, _result, {:call, _, :run, [n, _provider, outcome]}),
    do: %{state | runs: [{n, outcome} | state.runs]}

  def postcondition(state, {:call, _, :run, _}, {context, new?, held}) do
    told = for {m, outcome} <- state.runs, outcome != :unqueued, do: m
    handed = for {m, _} <- state.runs, String.contains?(context || "", text(m)), do: m

    cond do
      new? -> held.unsure? and Enum.sort(handed) == Enum.sort(told)
      held.left? -> (told -- held.runs) -- handed == []
      true -> Enum.sort(handed) == Enum.sort(told -- held.runs)
    end
  end

  # --- commands -------------------------------------------------------------------

  # Run `n` starts on `provider`: its plan is read, then the run finishes as `outcome`.
  # Returns the context it was handed, whether in a new conversation, and what the one it
  # found surely held.
  def run(n, provider, outcome) do
    stream = Process.get(:stream)
    {driver, thread} = @providers[provider]
    record = StreamState.get(stream, "provider-thread")[thread]
    native = record["nativeThreadRef"]["nativeId"]
    found = Map.get(Process.get(:held), native, @empty)

    ids = %{
      driver: driver,
      run: "run-#{n}",
      message: "message:user-#{n}",
      thread: "t",
      provider_thread: thread
    }

    plan = Handoff.plan(stream, record, ids, n, at(n), %{text: text(n), attachments: []})

    run = %{
      "id" => "run-#{n}",
      "ordinal" => n,
      "status" => status(outcome),
      "providerThreadId" => thread,
      "userMessageId" => "message:user-#{n}",
      "startedAt" => if(outcome != :unqueued, do: at(n)),
      "completedAt" => at(n)
    }

    message = %{
      "id" => "message:user-#{n}",
      "role" => "user",
      "runId" => "run-#{n}",
      "text" => text(n),
      "createdAt" => at(n)
    }

    # The plan's own changes (the handoff records) are bookkeeping; only the delivered
    # run moves where its provider thread has read to, and marks a handoff no answer
    # confirmed, as `HalC2.Orchestration` does.
    unsure? = outcome == :unsure and plan.context != nil

    seen =
      if outcome in @unread do
        []
      else
        if plan.new_conversation, do: hold(native, %{found | left?: true})

        {native, before} =
          if plan.new_conversation, do: {"native-#{n}", @empty}, else: {native, found}

        # A conversation holds what each run was handed once the provider answered it.
        hold(
          native,
          if(unsure?, do: %{before | unsure?: true}, else: %{before | runs: Enum.to_list(1..n)})
        )

        moved = %{
          "lastRunOrdinal" => n,
          "nativeThreadRef" => %{"driver" => driver, "nativeId" => native},
          "nativeSinceRunOrdinal" =>
            if(plan.new_conversation, do: n, else: record["nativeSinceRunOrdinal"]),
          "unconfirmedRunId" => if(unsure?, do: "run-#{n}"),
          "unconfirmedSince" => if(unsure?, do: plan.unconfirmed_since)
        }

        [{"provider-thread", Map.put(moved, "id", thread)}]
      end

    Process.put(:stream, put(stream, [{"run", run}, {"message", message}] ++ seen))
    {plan.context, plan.new_conversation, found}
  end

  defp hold(native, held), do: Process.put(:held, Map.put(Process.get(:held), native, held))

  # --- helpers --------------------------------------------------------------------

  defp stream do
    put(
      StreamState.new(),
      [{"thread", %{"id" => "t"}}] ++
        for {_provider, {driver, id}} <- @providers do
          native = if driver == "codex", do: "native-codex", else: "native-claude"

          {"provider-thread",
           %{
             "id" => id,
             "appThreadId" => "t",
             "firstRunOrdinal" => 1,
             "lastRunOrdinal" => 0,
             "nativeThreadRef" => %{"driver" => driver, "nativeId" => native}
           }}
        end
    )
  end

  defp put(stream, entities) do
    Enum.reduce(entities, stream, fn {kind, entity}, stream ->
      StreamState.apply_event(stream, %{
        seq: stream.seq + 1,
        kind: kind,
        entity: entity["id"],
        patch: %{"s" => Map.merge(StreamState.get(stream, kind)[entity["id"]] || %{}, entity)}
      })
    end)
  end

  defp status(:completed), do: "completed"
  defp status(outcome) when outcome in [:cancelled, :unqueued], do: "cancelled"
  defp status(_outcome), do: "failed"

  defp text(n), do: "message number #{n}."
  defp at(n), do: "2026-10-01T10:#{String.pad_leading("#{rem(n, 60)}", 2, "0")}:00Z"
end
