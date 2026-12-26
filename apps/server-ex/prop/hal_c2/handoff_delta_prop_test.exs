defmodule HalC2.HandoffDeltaPropTest do
  @moduledoc """
  A state machine over one thread whose runs go to three provider threads: Codex and two
  Claude accounts, which share a home and so start out in one conversation. Each run
  finishes as it was delivered: completed, or failed or cancelled after the provider read
  it; failed with no word of whether the provider read it (`:unsure`); refused before the
  provider read it; interrupted after the provider read it, or before (`:unsent`,
  hal-c2#4060), or failed before it did (`:unasked`, hal-c2#4185); or taken out of the
  queue. A refused run hands its provider thread's place back, as Claude's
  `ThreadRuntime.unsent/2` does, and says that it was unsent too if that is known
  (`:returned`). An unsent or unasked one leaves it moved, as every other runtime does,
  and its run says so.

  The promise of `Handoff.plan/6`: a run is handed every message the conversation it goes
  on in does not surely hold, whoever ran it: each run by a provider thread of another
  conversation, and each one refused, unsent or unasked in its own (Upstream #16287). It is handed none the
  conversation surely holds (but for what only an account knew that has left it since, for
  a new one: that costs a repeat, never a loss), and only a conversation that may lack history it was sent is
  left for a new one, which gets the whole thread. A message taken out of the queue is
  handed to nobody.

  A run may be sent as a fresh session (`Handoff.fresh_session/6`), which is handed nothing
  and starts a new conversation. No run after it is handed anything from before it, and a
  provider thread whose conversation began before it starts a new one, which is handed all
  since. One taken out of the queue started none.

  What each conversation holds is kept beside the stream, from what each run was handed.
  The stream is kept in memory (`HalC2.StreamState`); the plan is a pure read of it.
  """

  use ExUnit.Case, async: true
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Orchestration.Handoff
  alias HalC2.StreamState

  @outcomes [:completed, :failed, :cancelled, :interrupted, :unsure, :refused, :returned] ++
              [:unsent, :unasked, :unqueued]
  # A conversation: the run it began with, the runs it surely holds, whether what it was
  # last handed may not have arrived, and whether an account left it for a new one.
  @empty %{since: 0, runs: [], unsure?: false, left?: false}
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

  # runs: `{ordinal, outcome}` newest first; fresh: the latest run that started a fresh
  # session, 0 for none.
  def initial_state, do: %{runs: [], fresh: 0}

  def command(state) do
    {:call, __MODULE__, :run,
     [
       length(state.runs) + 1,
       oneof(Map.keys(@providers)),
       oneof(@outcomes),
       frequency([{4, false}, {1, true}])
     ]}
  end

  def precondition(state, {:call, _, :run, [n, _, _, _]}), do: n == length(state.runs) + 1

  def next_state(state, _result, {:call, _, :run, [n, _provider, outcome, fresh?]}) do
    fresh = if fresh? and outcome != :unqueued, do: n, else: state.fresh
    %{state | runs: [{n, outcome} | state.runs], fresh: fresh}
  end

  # A provider thread without a conversation starts one without having to leave any.
  def postcondition(_state, {:call, _, :run, [_n, _, _, true]}, {plan, found}),
    do: plan.context == nil and plan.refusal == nil and (plan.new_conversation or found == nil)

  def postcondition(state, {:call, _, :run, [_n, _, _, false]}, {plan, found}) do
    told = for {m, outcome} <- state.runs, m >= state.fresh, outcome != :unqueued, do: m
    handed = for {m, _} <- state.runs, String.contains?(plan.context || "", text(m)), do: m
    whole? = Enum.sort(handed) == Enum.sort(told)

    cond do
      found == nil -> whole?
      found.since < state.fresh -> plan.new_conversation and whole?
      plan.new_conversation -> found.unsure? and whole?
      found.left? -> (told -- found.runs) -- handed == []
      true -> Enum.sort(handed) == Enum.sort(told -- found.runs)
    end
  end

  # --- commands -------------------------------------------------------------------

  # Run `n` starts on `provider`, sent as a fresh session when `fresh?`: its plan is read,
  # then the run finishes as `outcome`. Returns the plan, and what the conversation it found
  # surely held, nil when it found none.
  def run(n, provider, outcome, fresh?) do
    stream = Process.get(:stream)
    {driver, thread} = @providers[provider]
    record = StreamState.get(stream, "provider-thread")[thread]
    native = record["nativeThreadRef"]["nativeId"]
    found = if native, do: Map.get(Process.get(:held), native, @empty)

    ids = %{
      driver: driver,
      run: "run-#{n}",
      message: "message:user-#{n}",
      thread: "t",
      provider_thread: thread
    }

    message = %{text: text(n), attachments: []}

    plan =
      if fresh?,
        do: Handoff.fresh_session(stream, record, ids, n, at(n), message),
        else: Handoff.plan(stream, record, ids, n, at(n), message)

    run = %{
      "id" => "run-#{n}",
      "ordinal" => n,
      "status" => status(outcome),
      "providerThreadId" => thread,
      "userMessageId" => "message:user-#{n}",
      "startedAt" => if(outcome != :unqueued, do: at(n)),
      "completedAt" => at(n),
      "freshSession" => fresh? and outcome != :unqueued
    }

    run =
      if outcome in [:unsent, :unasked, :returned], do: Map.put(run, "unsent", true), else: run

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

    new? = plan.new_conversation or found == nil

    seen =
      cond do
        outcome == :unqueued ->
          []

        # The run had left its conversation before the provider refused it: the next one
        # finds none, with nothing sent there.
        outcome in [:refused, :returned] and new? ->
          [
            {"provider-thread",
             %{
               "id" => thread,
               "nativeThreadRef" => nil,
               "nativeSinceRunOrdinal" => n,
               "lastRunOrdinal" => 0
             }}
          ]

        outcome in [:refused, :returned] ->
          []

        # The run's start moved its provider thread on, and marked what it handed over; its
        # end moved nothing back.
        outcome in [:unsent, :unasked] ->
          [
            {"provider-thread",
             %{
               "id" => thread,
               "lastRunOrdinal" => n,
               "nativeThreadRef" => if(not new?, do: %{"driver" => driver, "nativeId" => native}),
               "nativeSinceRunOrdinal" => if(new?, do: n, else: record["nativeSinceRunOrdinal"]),
               "unconfirmedRunId" => if(plan.context != nil, do: "run-#{n}"),
               "unconfirmedSince" => if(plan.context != nil, do: plan.unconfirmed_since)
             }}
          ]

        true ->
          {native, before} =
            if new?, do: {"native-#{n}", %{@empty | since: n}}, else: {native, found}

          # A conversation holds what each run was handed once the provider answered it.
          hold(
            native,
            if(unsure?, do: %{before | unsure?: true}, else: %{before | runs: Enum.to_list(1..n)})
          )

          [
            {"provider-thread",
             %{
               "id" => thread,
               "lastRunOrdinal" => n,
               "nativeThreadRef" => %{"driver" => driver, "nativeId" => native},
               "nativeSinceRunOrdinal" => if(new?, do: n, else: record["nativeSinceRunOrdinal"]),
               "unconfirmedRunId" => if(unsure?, do: "run-#{n}"),
               "unconfirmedSince" => if(unsure?, do: plan.unconfirmed_since)
             }}
          ]
      end

    if new? and found != nil and outcome != :unqueued,
      do: hold(native, %{found | left?: true})

    Process.put(:stream, put(stream, [{"run", run}, {"message", message}] ++ seen))
    {plan, found}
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
             # It began before the runs here, so a fresh session of any of them leaves it.
             "firstRunOrdinal" => 0,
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
  defp status(outcome) when outcome in [:interrupted, :unsent], do: "interrupted"
  defp status(_outcome), do: "failed"

  defp text(n), do: "message number #{n}."
  defp at(n), do: "2026-10-01T10:#{String.pad_leading("#{rem(n, 60)}", 2, "0")}:00Z"
end
