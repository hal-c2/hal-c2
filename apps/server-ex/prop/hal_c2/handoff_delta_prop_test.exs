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

  Forks are merged back between the runs. Their work goes with the next run, once, and with
  the one after it as long as the run it went with surely never got it to its agent
  (hal-c2#4201); from then on it is part of the run that brought it: a conversation handed
  that run is handed it, and no other is. No fresh session starts while one waits. A fork
  taken back past its work (`rewind`) has none to bring: the merge that waited for it ends
  with the next run that starts, which says so, and nobody is handed the work. What an agent
  got before that stays part of its run.

  The timeline marks a run handed what another conversation did, or the whole thread for a
  new one, once; it marks no run handed only its own unread messages (Upstream #28195).

  What each conversation holds is kept beside the stream, from what each run was handed.
  The stream is kept in memory (`HalC2.StreamState`); the plan is a read of it and of the
  forks' own streams.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Orchestration.Handoff
  alias HalC2.{StreamState, Streams}

  @outcomes [:completed, :failed, :cancelled, :interrupted, :unsure, :refused, :returned] ++
              [:unsent, :unasked, :unqueued]
  # What surely left the run's message, and what it was to bring, unread.
  @unread [:refused, :returned, :unsent, :unasked, :unqueued]
  # What leaves nothing of the run's plan: it did not start, or its start was taken back.
  @unstarted [:refused, :returned, :unqueued]
  # A conversation: the run it began with, the runs it surely holds, whether what it was
  # last handed may not have arrived, and whether an account left it for a new one.
  @empty %{since: 0, runs: [], unsure?: false, left?: false}
  @providers %{
    claude: {"claudeAgent", "provider-thread:claudeAgent:t"},
    work: {"claudeAgent", "provider-thread:claude-work:t"},
    codex: {"codex", "provider-thread:codex:t"}
  }

  @forks 5

  setup_all do
    home = HalC2.Prop.scratch_home_for_module("handoff-delta")
    start_supervised!({HalC2.Store, path: Path.join(home, "hal-c2.sqlite")})
    start_supervised!(Streams)
    for k <- 1..@forks, do: fork(k)
    :ok
  end

  property "a conversation is handed the runs it never read, once, by whichever account",
    numtests: HalC2.Prop.numtests(200),
    max_size: 25 do
    forall cmds <- commands(__MODULE__) do
      Process.put(:stream, stream())
      Process.put(:held, %{})
      for k <- 1..@forks, do: fork_ran(k, "completed")
      {history, state, result} = run_commands(__MODULE__, cmds)

      (result == :ok)
      |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
      |> aggregate(command_names(cmds))
    end
  end

  # --- model ----------------------------------------------------------------------

  # runs: `{ordinal, outcome}` newest first; fresh: the latest run that started a fresh
  # session, 0 for none; merges: by fork, the run that got its work to an agent, `:waiting`
  # while none has, `:over` once it ended without; rewound: the forks taken back; on: the
  # provider each run was sent to.
  def initial_state, do: %{runs: [], fresh: 0, merges: %{}, rewound: [], on: %{}}

  def command(state) do
    run =
      {:call, __MODULE__, :run,
       [
         length(state.runs) + 1,
         oneof(Map.keys(@providers)),
         oneof(@outcomes),
         if(waiting(state) == [], do: frequency([{4, false}, {1, true}]), else: false)
       ]}

    merge = {:call, __MODULE__, :merge, [map_size(state.merges) + 1]}
    merges = if merge?(state), do: [{1, merge}], else: []

    rewinds =
      for k <- Map.keys(state.merges) -- state.rewound,
          do: {1, {:call, __MODULE__, :rewind, [k]}}

    frequency([{3, run} | merges ++ rewinds])
  end

  def precondition(state, {:call, _, :run, [n, _, _, fresh?]}),
    do: n == length(state.runs) + 1 and not (fresh? and waiting(state) != [])

  def precondition(state, {:call, _, :merge, [k]}),
    do: k == map_size(state.merges) + 1 and merge?(state)

  def precondition(state, {:call, _, :rewind, [k]}),
    do: is_map_key(state.merges, k) and k not in state.rewound

  # One waits at most (`HalC2.Orchestration.Fork.refusal/3`).
  defp merge?(state), do: map_size(state.merges) < @forks and waiting(state) == []

  defp waiting(state), do: for({k, :waiting} <- state.merges, do: k)

  def next_state(state, _result, {:call, _, :run, [n, provider, outcome, fresh?]}) do
    fresh = if fresh? and outcome != :unqueued, do: n, else: state.fresh

    merges =
      Map.new(state.merges, fn
        {k, :waiting} ->
          cond do
            k in state.rewound -> {k, if(outcome in @unstarted, do: :waiting, else: :over)}
            outcome in @unread -> {k, :waiting}
            true -> {k, n}
          end

        ended ->
          ended
      end)

    %{
      state
      | runs: [{n, outcome} | state.runs],
        fresh: fresh,
        merges: merges,
        on: Map.put(state.on, n, provider)
    }
  end

  def next_state(state, _result, {:call, _, :merge, [k]}),
    do: put_in(state.merges[k], :waiting)

  def next_state(state, _result, {:call, _, :rewind, [k]}),
    do: %{state | rewound: [k | state.rewound]}

  def postcondition(_state, {:call, _, :rewind, [_k]}, result), do: result == :ok

  def postcondition(_state, {:call, _, :merge, [_k]}, refusal), do: is_binary(refusal)

  # A provider thread without a conversation starts one without having to leave any.
  def postcondition(_state, {:call, _, :run, [_n, _, _, true]}, {plan, found, _sharing}),
    do:
      plan.context == nil and plan.refusal == nil and marks(plan) == 0 and
        (plan.new_conversation or found == nil)

  def postcondition(state, {:call, _, :run, [_n, _, _, false]}, {plan, found, sharing}) do
    told = for {m, outcome} <- state.runs, m >= state.fresh, outcome != :unqueued, do: m
    handed = for {m, _} <- state.runs, String.contains?(plan.context || "", text(m)), do: m
    whole? = Enum.sort(handed) == Enum.sort(told)

    merges? =
      Enum.all?(state.merges, fn {k, got} ->
        brought? = if got == :waiting, do: k not in state.rewound, else: got in handed
        times(plan.context, work(k)) == if(brought?, do: 1, else: 0)
      end)

    over = for k <- waiting(state), k in state.rewound, do: "merge-#{k}"

    marked? =
      handed != [] and
        (found == nil or plan.new_conversation or
           Enum.any?(handed, &(state.on[&1] not in sharing)))

    merges? and marks(plan) == if(marked?, do: 1, else: 0) and
      Enum.sort(said_over(plan)) == Enum.sort(over) and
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
  # surely held, nil when it found none, and the providers that are in that conversation.
  def run(n, provider, outcome, fresh?) do
    stream = Process.get(:stream)
    {driver, thread} = @providers[provider]
    record = StreamState.get(stream, "provider-thread")[thread]
    native = record["nativeThreadRef"]["nativeId"]
    found = if native, do: Map.get(Process.get(:held), native, @empty)

    sharing =
      for {other, {_, id}} <- @providers,
          other == provider or
            (native != nil and
               StreamState.get(stream, "provider-thread")[id]["nativeThreadRef"]["nativeId"] ==
                 native),
          do: other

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

    # Of the plan's own changes, what it took of the merges counts once the run started;
    # the other handoff records are bookkeeping. Only the delivered run moves where its
    # provider thread has read to, and marks a handoff no answer confirmed, as
    # `HalC2.Orchestration` does.
    taken =
      if outcome in @unstarted,
        do: [],
        else:
          for(
            {kind, id, patch} when kind in ["context-transfer", "context-handoff"] <-
              plan.changes,
            do: {kind, HalC2.Patch.apply(StreamState.get(stream, kind)[id], patch)}
          )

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

    Process.put(:stream, put(stream, [{"run", run}, {"message", message}] ++ taken ++ seen))
    {plan, found, sharing}
  end

  # Fork `k` is merged back. Returns why a fresh session would now be refused.
  def merge(k) do
    transfer = %{
      "id" => "merge-#{k}",
      "type" => "merge_back",
      "status" => "pending",
      "sourceThreadId" => "fork-#{k}",
      "targetThreadId" => "t",
      "basePoint" => %{"type" => "run", "runId" => "fork-#{k}-run-1"},
      "sourcePoint" => %{"type" => "run", "runId" => "fork-#{k}-run-2"},
      "createdAt" => at(0)
    }

    stream = put(Process.get(:stream), [{"context-transfer", transfer}])
    Process.put(:stream, stream)
    Handoff.fresh_refusal(stream)
  end

  # Fork `k` is taken back to where it was forked.
  def rewind(k), do: fork_ran(k, "rolled_back")

  defp hold(native, held), do: Process.put(:held, Map.put(Process.get(:held), native, held))

  # --- helpers --------------------------------------------------------------------

  # A fork that ran one turn of its own since it was made at its first run.
  defp fork(k) do
    id = "fork-#{k}"

    changes =
      for n <- 1..2, {kind, entity} <- fork_run(id, n, if(n == 2, do: work(k), else: "before")) do
        {kind, entity["id"], %{"s" => entity}}
      end

    {:ok, _} =
      Streams.commit(id, :thread, [
        {"thread", id, %{"s" => %{"id" => id, "title" => id}}} | changes
      ])
  end

  # How fork `k`'s own turn stands. The forks are made once, for every case.
  defp fork_ran(k, status) do
    {:ok, _} =
      Streams.commit("fork-#{k}", :thread, [
        {"run", "fork-#{k}-run-2", %{"s" => %{"status" => status}}}
      ])

    :ok
  end

  # The merges the run says were not brought.
  defp said_over(plan) do
    for {"turn-item", "turn-item:merge-back-withdrawn:" <> merge, _patch} <- plan.changes,
        do: merge
  end

  defp marks(plan) do
    Enum.count(plan.changes, fn {kind, _id, patch} ->
      kind == "turn-item" and patch["s"]["type"] == "handoff"
    end)
  end

  defp fork_run(id, n, answer) do
    run = "#{id}-run-#{n}"

    [
      {"run",
       %{
         "id" => run,
         "ordinal" => n,
         "status" => "completed",
         "providerThreadId" => "other",
         "startedAt" => at(n),
         "completedAt" => at(n)
       }},
      {"message",
       %{
         "id" => "#{run}-answer",
         "role" => "assistant",
         "runId" => run,
         "text" => answer,
         "createdAt" => at(n)
       }}
    ]
  end

  defp times(context, text), do: length(String.split(context || "", text)) - 1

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
  defp work(k), do: "work of fork number #{k}."
  defp at(n), do: "2026-10-01T10:#{String.pad_leading("#{rem(n, 60)}", 2, "0")}:00Z"
end
