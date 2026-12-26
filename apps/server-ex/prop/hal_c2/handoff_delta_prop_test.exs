defmodule HalC2.HandoffDeltaPropTest do
  @moduledoc """
  A state machine over one thread whose runs go to two provider threads (Claude and
  Codex), each run finishing as it was delivered (completed, or failed or cancelled after
  the provider read it), refused before the provider read it, or taken out of the queue.
  A refused run hands its provider thread's `lastRunOrdinal` back, as Claude's
  `ThreadRuntime.unsent/2` does.

  The promise of `Handoff.plan/5`'s delta: the next run on a provider thread is handed
  every message it has not seen, that is each run after the last one it read, by the
  other provider thread or refused on its own (Upstream #16287), and none it read. A
  message taken out of the queue is handed to nobody.

  A run may be sent as a fresh session (`Handoff.fresh_session/6`), which is handed nothing
  and starts a new conversation. No run after it is handed anything from before it, and a
  provider thread whose conversation began before it starts a new one, which is handed all
  since. One taken out of the queue started none.

  The stream is kept in memory (`HalC2.StreamState`); the plan is a pure read of it.
  """

  use ExUnit.Case, async: true
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Orchestration.Handoff
  alias HalC2.StreamState

  @outcomes [:completed, :failed, :cancelled, :refused, :unqueued]
  @unread [:refused, :unqueued]
  @providers %{claude: "provider-thread:claudeAgent:t", codex: "provider-thread:codex:t"}

  property "a provider thread is handed the runs it never read, once",
    numtests: HalC2.Prop.numtests(200),
    max_size: 25 do
    forall cmds <- commands(__MODULE__) do
      Process.put(:stream, stream())
      {history, state, result} = run_commands(__MODULE__, cmds)

      (result == :ok)
      |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
      |> aggregate(command_names(cmds))
    end
  end

  # --- model ----------------------------------------------------------------------

  # runs: `{ordinal, provider, outcome}` newest first; fresh: the runs that started a
  # fresh session, newest first.
  def initial_state, do: %{runs: [], fresh: []}

  def command(state) do
    {:call, __MODULE__, :run,
     [
       length(state.runs) + 1,
       oneof([:claude, :codex]),
       oneof(@outcomes),
       frequency([{4, false}, {1, true}])
     ]}
  end

  def precondition(state, {:call, _, :run, [n, _, _, _]}), do: n == length(state.runs) + 1

  def next_state(state, _result, {:call, _, :run, [n, provider, outcome, fresh?]}) do
    fresh = if fresh? and outcome != :unqueued, do: [n | state.fresh], else: state.fresh
    %{state | runs: [{n, provider, outcome} | state.runs], fresh: fresh}
  end

  def postcondition(_state, {:call, _, :run, [_n, _, _, true]}, plan),
    do: plan.context == nil and plan.new_conversation and plan.refusal == nil

  def postcondition(state, {:call, _, :run, [_n, provider, _, false]}, plan) do
    fresh = List.first(state.fresh, 0)

    seen =
      Enum.find_value(state.runs, 0, fn {m, p, outcome} ->
        if p == provider and outcome not in @unread, do: m
      end)

    expected =
      for {m, p, outcome} <- state.runs,
          m > seen and m >= fresh,
          outcome != :unqueued,
          p != provider or outcome == :refused,
          do: m

    handed = for {m, _, _} <- state.runs, String.contains?(plan.context || "", text(m)), do: m

    # The provider's conversation is the one its latest fresh session, or run after that,
    # began: this run leaves any from before.
    left? =
      fresh > 0 and
        not Enum.any?(state.runs, fn {m, p, o} ->
          m >= fresh and p == provider and o != :unqueued
        end)

    Enum.sort(handed) == Enum.sort(expected) and plan.new_conversation == left?
  end

  # --- commands -------------------------------------------------------------------

  # Run `n` starts on `provider`, sent as a fresh session when `fresh?`: its plan is read,
  # then the run finishes as `outcome`. Returns the plan.
  def run(n, provider, outcome, fresh?) do
    stream = Process.get(:stream)
    thread = @providers[provider]

    ids = %{
      driver: if(provider == :claude, do: "claudeAgent", else: "codex"),
      run: "run-#{n}",
      message: "message:user-#{n}",
      thread: "t",
      provider_thread: thread
    }

    provider_thread = StreamState.get(stream, "provider-thread")[thread]
    message = %{text: text(n), attachments: []}

    plan =
      if fresh?,
        do: Handoff.fresh_session(stream, provider_thread, ids, n, at(n), message),
        else: Handoff.plan(stream, provider_thread, ids, n, at(n), message)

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

    message = %{
      "id" => "message:user-#{n}",
      "role" => "user",
      "runId" => "run-#{n}",
      "text" => text(n),
      "createdAt" => at(n)
    }

    # The plan's own changes (the handoff records) are bookkeeping; only the delivered
    # run moves where its provider thread has read to.
    seen =
      if outcome in @unread,
        do: [],
        else: [{"provider-thread", %{"id" => thread, "lastRunOrdinal" => n}}]

    # A new conversation begins with the run, which names it.
    began =
      if plan.new_conversation and outcome != :unqueued,
        do: [{"provider-thread", %{"id" => thread, "nativeSinceRunOrdinal" => n}}],
        else: []

    Process.put(:stream, put(stream, [{"run", run}, {"message", message}] ++ began ++ seen))
    plan
  end

  # --- helpers --------------------------------------------------------------------

  defp stream do
    put(
      StreamState.new(),
      [{"thread", %{"id" => "t"}}] ++
        for {provider, id} <- @providers do
          {"provider-thread",
           %{
             "id" => id,
             "appThreadId" => "t",
             "lastRunOrdinal" => 0,
             "nativeThreadRef" => %{"driver" => "#{provider}", "nativeId" => "native-#{provider}"}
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
