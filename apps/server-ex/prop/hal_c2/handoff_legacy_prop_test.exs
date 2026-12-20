defmodule HalC2.HandoffLegacyPropTest do
  @moduledoc """
  A state machine over one thread migrated from the version 1 orchestrator
  (`HalC2.Import.V1Thread`), whose runs go to one Codex provider thread and end as the
  provider refused them before the turn started (the agent never saw the message),
  failed after it started, or completed.

  The promise of `Handoff.plan/6`'s imported history: each run carries it until the
  provider has taken a run that carried it, so a run refused before it started hands
  it over again; once a run has completed, no run carries it.

  The stream is kept as its log of changes, folded again into a `HalC2.StreamState` for
  every run, as an MC that restarted between runs reads it: nothing but the log says
  whether a run completed.
  The bookkeeping around each run is what `HalC2.Orchestration` and
  `HalC2.Orchestration.TurnWriter` write: the provider thread's `lastRunOrdinal` and
  `unconfirmedRunId` mark as the run starts, the mark off and the native thread
  recorded once the provider takes the turn.
  """

  use ExUnit.Case, async: true
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Orchestration.Handoff
  alias HalC2.StreamState

  @provider_thread "provider-thread:codex:t"
  @imported "Fix the cart"
  @mark ["unconfirmedRunId", "unconfirmedSince"]

  property "the imported history goes with each run until the provider takes one",
    numtests: HalC2.Prop.numtests(200),
    max_size: 20 do
    forall cmds <- commands(__MODULE__) do
      Process.put(:log, [])
      put(migrated())
      {history, state, result} = run_commands(__MODULE__, cmds)

      (result == :ok)
      |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
      |> aggregate(command_names(cmds))
    end
  end

  # --- model ----------------------------------------------------------------------

  # runs: the outcomes so far, newest first.
  def initial_state, do: %{runs: []}

  def command(state) do
    {:call, __MODULE__, :run, [length(state.runs) + 1, oneof([:refused, :failed, :completed])]}
  end

  def precondition(state, {:call, _, :run, [n, _]}), do: n == length(state.runs) + 1

  def next_state(state, _result, {:call, _, :run, [_n, outcome]}),
    do: %{state | runs: [outcome | state.runs]}

  def postcondition(state, {:call, _, :run, _}, carried) do
    taken? = Enum.any?(state.runs, &(&1 != :refused))
    completed? = :completed in state.runs
    carried == not taken? and not (completed? and carried)
  end

  # --- commands -------------------------------------------------------------------

  # Run `n` starts: its plan is read, then it ends as `outcome`. Returns whether it
  # carried the imported history.
  def run(n, outcome) do
    stream = stream()

    ids = %{
      driver: "codex",
      run: "run-#{n}",
      message: "message:user-#{n}",
      thread: "t",
      provider_thread: @provider_thread
    }

    plan =
      Handoff.plan(
        stream,
        StreamState.get(stream, "provider-thread")[@provider_thread],
        ids,
        n,
        at(n),
        %{text: "message number #{n}.", attachments: []}
      )

    carried = String.contains?(plan.context || "", "<imported_history>")
    if carried, do: true = String.contains?(plan.context, @imported)

    # As the run starts (`HalC2.Orchestration`): the provider thread has been sent run
    # `n`, a new conversation forgets the native one, and handed history is marked
    # until the provider takes the turn.
    {marked, unmarked} =
      if plan.context,
        do: {%{"unconfirmedRunId" => ids.run, "unconfirmedSince" => plan.unconfirmed_since}, []},
        else: {%{}, @mark}

    replaced = if plan.new_conversation, do: %{"nativeThreadRef" => nil}, else: %{}

    put([
      {"provider-thread",
       Map.merge(%{"id" => @provider_thread, "lastRunOrdinal" => n}, Map.merge(replaced, marked)),
       unmarked},
      {"message",
       %{
         "id" => ids.message,
         "role" => "user",
         "runId" => ids.run,
         "text" => "message number #{n}.",
         "createdAt" => at(n)
       }}
    ])

    # As it ends (`HalC2.Orchestration.TurnWriter`): a turn the provider took confirms
    # the handoff and names the native thread; a refused one never started.
    started = if outcome == :refused, do: nil, else: at(n)

    taken =
      if started,
        do: [
          {"provider-thread",
           %{
             "id" => @provider_thread,
             "nativeThreadRef" => %{"driver" => "codex", "nativeId" => "native-t"}
           }, @mark}
        ],
        else: []

    put(
      taken ++
        [
          {"run",
           %{
             "id" => ids.run,
             "ordinal" => n,
             "status" => if(outcome == :completed, do: "completed", else: "failed"),
             "providerThreadId" => @provider_thread,
             "userMessageId" => ids.message,
             "startedAt" => started,
             "completedAt" => at(n)
           }}
        ]
    )

    carried
  end

  # --- helpers --------------------------------------------------------------------

  # The thread as `HalC2.Import.V2` leaves it: its version 1 messages are turn items
  # outside any run, and its provider thread is still to start a conversation.
  defp migrated do
    [
      {"thread", %{"id" => "t", "historyOrigin" => "v1_import"}},
      {"turn-item",
       %{"id" => "item-1", "type" => "user_message", "text" => @imported, "ordinal" => 1}},
      {"turn-item",
       %{
         "id" => "item-2",
         "type" => "assistant_message",
         "text" => "Fixed the cart total",
         "ordinal" => 2
       }},
      {"provider-thread",
       %{
         "id" => @provider_thread,
         "appThreadId" => "t",
         "lastRunOrdinal" => 0,
         "nativeThreadRef" => nil
       }}
    ]
  end

  # Appends changes to the log: `{kind, fields set}`, or `{kind, fields set, fields unset}`.
  defp put(changes) do
    log =
      Enum.reduce(changes, Process.get(:log), fn
        {kind, set}, log ->
          [%{seq: length(log) + 1, kind: kind, entity: set["id"], patch: %{"s" => set}} | log]

        {kind, set, unset}, log ->
          patch = if unset == [], do: %{"s" => set}, else: %{"s" => set, "u" => unset}
          [%{seq: length(log) + 1, kind: kind, entity: set["id"], patch: patch} | log]
      end)

    Process.put(:log, log)
  end

  defp stream do
    :log
    |> Process.get()
    |> Enum.reverse()
    |> Enum.reduce(StreamState.new(), &StreamState.apply_event(&2, &1))
  end

  defp at(n), do: "2026-10-01T10:#{String.pad_leading("#{rem(n, 60)}", 2, "0")}:00Z"
end
