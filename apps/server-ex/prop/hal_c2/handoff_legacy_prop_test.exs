defmodule HalC2.HandoffLegacyPropTest do
  @moduledoc """
  A state machine over one thread migrated from the version 1 orchestrator
  (`HalC2.Import.V1Thread`), or imported from an agent's own session
  (`HalC2.AgentSessions`), or over a fork of one that went on in its source's own
  conversation (`HalC2.Orchestration.Fork`), whose runs go to four provider threads: Codex, two Claude
  accounts with homes of their own, and an ACP agent. Any run may be the first on its
  provider, a switch, or a switch back.

  The promise of `Handoff.plan/6`'s imported history: once a provider has taken a run,
  its conversation holds every imported message exactly once, in order and ahead of the
  MC's own runs (#3184). An agent session's own conversation holds them already, and so does the one a
  fork continues (#3752). After a
  completed Claude `/clear` no run carries them, until a rewind takes the `/clear` back.

  A run ends as one of:

    * `:completed`, `:interrupted`, `:failed`: the provider took it;
    * `:refused`: before the turn started, so the agent never saw the message;
    * `:opened`: refused too, but by an agent whose session had opened (ACP);
    * `:lost`: the turn started and the provider never answered it, so what it was handed
      may be gone and the next run starts a new conversation;
    * `:clear`: a completed Claude `/clear`;
    * `:command`: a `/compact`, which is handed nothing where it runs on a conversation
      of the provider's own or opens its first, and the thread as any run is where
      the provider lost its conversation.

  The provider side is kept apart from the stream: each provider's conversation is the
  list of what it was sent, by run. The stream is kept as its log of changes, folded
  again into a `HalC2.StreamState` for every run, as an MC that restarted between runs
  reads it. The bookkeeping around each run is what `HalC2.Orchestration`, the runtimes
  and `HalC2.Orchestration.TurnWriter` write, and around a rewind what
  `HalC2.Orchestration.Rollback` does.
  """

  use ExUnit.Case, async: true
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Orchestration.Handoff
  alias HalC2.StreamState

  @drivers %{codex: "codex", claude: "claudeAgent", work: "claudeAgent", cursor: "cursor"}
  @claude [:claude, :work]
  @imported ["Fix the cart", "Fixed the cart total"]
  @mark ["unconfirmedRunId", "unconfirmedSince"]
  @taken [:completed, :interrupted, :failed]

  property "each provider's conversation holds the imported history once",
    numtests: HalC2.Prop.numtests(400),
    max_size: 25 do
    forall start <- start() do
      forall cmds <- commands(__MODULE__, initial_state(start)) do
        Process.put(:log, [])
        Process.put(:conversations, %{})
        put(migrated())

        case start do
          :migrated -> :ok
          {:session, provider} -> import_session(provider)
          {:fork, provider} -> fork(provider)
        end

        {history, state, result} = run_commands(__MODULE__, cmds)

        (result == :ok)
        |> when_fail(
          IO.puts("start: #{inspect(start)}\n#{HalC2.Prop.report(cmds, history, state, result)}")
        )
        |> aggregate(command_names(cmds))
      end
    end
  end

  defp start,
    do: oneof([:migrated | for(kind <- [:session, :fork], p <- [:claude, :codex], do: {kind, p})])

  # --- model ----------------------------------------------------------------------

  # next: the next run's ordinal; runs: `{ordinal, provider, outcome}` no rewind took
  # back, newest first; emptied: the providers but the rewound one, once a rewind took a
  # `/clear` back. A conversation that was cleared, or opened since, stays without what
  # came before the `/clear`: as in any thread, that is not handed to it later.
  def initial_state, do: %{next: 1, runs: [], emptied: []}

  # A fork has its source's run 1, and has run once itself (`fork/1`).
  defp initial_state({:fork, provider}),
    do: %{initial_state() | next: 3, runs: [{2, provider, :completed}]}

  defp initial_state(_start), do: initial_state()

  def command(state) do
    run =
      let {provider, outcome} <- {oneof(Map.keys(@drivers)), outcome()} do
        {:call, __MODULE__, :run, [state.next, provider, outcome(provider, outcome)]}
      end

    case targets(state) do
      [] -> run
      targets -> frequency([{8, run}, {1, rewind_to(state, targets)}])
    end
  end

  defp outcome,
    do:
      frequency([
        {6, oneof(@taken)},
        {4, oneof([:refused, :opened, :lost, :command])},
        {1, :clear}
      ])

  # Only an ACP agent opens a session before it is sent the message, and only Claude has
  # a `/clear` of its own.
  defp outcome(provider, :opened) when provider != :cursor, do: :refused
  defp outcome(provider, :clear) when provider not in @claude, do: :completed
  defp outcome(_provider, outcome), do: outcome

  defp rewind_to(state, targets) do
    [{_, provider, _} | _] = state.runs

    let target <- oneof(targets) do
      {:call, __MODULE__, :rewind, [provider, target]}
    end
  end

  # What a rewind may go back to: the start, or a run the thread's provider took. One that
  # lost a run went on in a new conversation, and only the start is offered.
  defp targets(%{runs: [{_, provider, _} | _] = runs}) when provider != :cursor do
    own = for {n, ^provider, outcome} <- runs, do: {n, outcome}

    if Enum.any?(own, &(elem(&1, 1) in [:lost, :command])),
      do: [0],
      else: [0 | for({n, outcome} <- own, outcome in @taken, do: n)]
  end

  defp targets(_state), do: []

  def precondition(state, {:call, _, :run, [n, _, _]}), do: n == state.next

  def precondition(state, {:call, _, :rewind, [provider, target]}),
    do: match?([{_, ^provider, _} | _], state.runs) and target in targets(state)

  def next_state(state, _result, {:call, _, :run, [n, provider, outcome]}),
    do: %{state | next: n + 1, runs: [{n, provider, outcome} | state.runs]}

  def next_state(state, _result, {:call, _, :rewind, [provider, target]}) do
    {kept, dropped} = Enum.split_with(state.runs, &(elem(&1, 0) <= target))
    cleared? = Enum.any?(dropped, &match?({_, _, :clear}, &1))
    emptied = if cleared?, do: Map.keys(@drivers) -- [provider], else: []

    %{
      state
      | runs: kept,
        emptied: Enum.uniq(emptied ++ state.emptied) -- [if(target == 0, do: provider)]
    }
  end

  def postcondition(_state, {:call, _, :rewind, _}, _result), do: true
  def postcondition(_state, {:call, _, :run, _}, %{quiet: true}), do: true

  def postcondition(state, {:call, _, :run, [_n, provider, outcome]}, result) do
    cond do
      Enum.any?(state.runs, &match?({_, _, :clear}, &1)) -> times(result.handed) == [0, 0]
      provider in state.emptied -> Enum.all?(times(result.holds), &(&1 <= 1))
      outcome in [:command | @taken] -> times(result.holds) == [1, 1] and ordered?(result.holds)
      true -> Enum.all?(times(result.handed), &(&1 <= 1))
    end
  end

  # How often the text holds each imported message.
  defp times(text), do: for(message <- @imported, do: length(String.split(text, message)) - 1)

  # The imported messages in order, then the messages of the MC's runs.
  defp ordered?(text) do
    [first, second] = for message <- @imported, do: place(text, message)
    first < second and second < place(text, "message number ")
  end

  defp place(text, part) do
    [before | _] = String.split(text, part, parts: 2)
    String.length(before)
  end

  # --- commands -------------------------------------------------------------------

  # Run `n` starts on `provider`, then ends as `outcome`. Returns what it was `handed`
  # and what the provider's conversation then `holds`.
  def run(n, provider, outcome) do
    stream = stream()
    before = StreamState.get(stream, "provider-thread")[thread_id(provider)]
    native = get_in(before || %{}, ["nativeThreadRef", "nativeId"])

    if outcome == :command and (before == nil or native != nil),
      do: quiet(n, provider, before, native),
      else: planned(stream, n, provider, outcome, before)
  end

  # A command is sent as it is and leaves the provider's place where it was; one that
  # opens the provider's first conversation says it holds none of the thread.
  defp quiet(n, provider, before, native) do
    if native == nil, do: hold(provider, [])
    first = if before == nil, do: %{"firstRunOrdinal" => n, "lastRunOrdinal" => 0}, else: %{}

    put([
      provider_thread(provider, Map.merge(first, native(provider, native || "native-#{n}"))),
      run_row(n, provider, "completed", at(n)),
      message(n, "/compact")
    ])

    %{quiet: true}
  end

  defp planned(stream, n, provider, outcome, before) do
    text = text(n, outcome)

    ids = %{
      driver: @drivers[provider],
      run: "run-#{n}",
      message: "message:user-#{n}",
      thread: "t",
      provider_thread: thread_id(provider)
    }

    plan = Handoff.plan(stream, before, ids, n, at(n), %{text: text, attachments: []})
    native = get_in(before || %{}, ["nativeThreadRef", "nativeId"])
    new? = plan.new_conversation or native == nil

    # As the run starts (`HalC2.Orchestration`): the provider thread has been sent run
    # `n`, a new conversation forgets the native one, and handed history is marked until
    # the provider takes the turn.
    first = if before == nil, do: %{"firstRunOrdinal" => n}, else: %{}

    replaced =
      if plan.new_conversation,
        do: %{"nativeThreadRef" => nil, "nativeSinceRunOrdinal" => n},
        else: %{}

    marked = %{"unconfirmedRunId" => ids.run, "unconfirmedSince" => plan.unconfirmed_since}
    {marked, unmarked} = if plan.context, do: {marked, []}, else: {%{}, @mark}

    fields = first |> Map.merge(replaced) |> Map.merge(marked)
    put([provider_thread(provider, Map.put(fields, "lastRunOrdinal", n), unmarked)])

    if new? and outcome != :refused, do: hold(provider, [])
    ended(outcome, n, provider, before, if(new?, do: "native-#{n}", else: native))

    if outcome in [:clear, :command | @taken],
      do: hold(provider, conversation(provider) ++ [{n, sent(outcome, plan.context, text)}])

    put([
      run_row(
        n,
        provider,
        if(outcome in [:completed, :interrupted], do: "#{outcome}", else: status(outcome)),
        if(outcome not in [:refused, :opened], do: at(n))
      ),
      message(n, text)
    ])

    %{quiet: false, handed: plan.context || "", holds: held(provider)}
  end

  defp status(outcome) when outcome in [:clear, :command], do: "completed"
  defp status(_outcome), do: "failed"

  defp text(_n, :clear), do: "/clear"
  defp text(n, _outcome), do: "message number #{n}."

  defp sent(:clear, _context, _text), do: :clear
  defp sent(_outcome, context, text), do: Handoff.prompt(context, text)

  # What the runtime records as the run ends: a turn the provider took confirms the
  # handoff and names the native thread (`TurnWriter`).
  defp ended(outcome, _n, provider, _before, native) when outcome in [:clear, :command | @taken],
    do: put([provider_thread(provider, native(provider, native), @mark)])

  # An ACP session is named as it opens.
  defp ended(:opened, _n, provider, _before, native),
    do: put([provider_thread(provider, native(provider, native))])

  # A prompt Claude never saw leaves the provider thread as the run found it
  # (`ThreadRuntime.unsent/2`); Codex leaves the mark, and its run says it never started.
  defp ended(:refused, _n, provider, before, _native) when provider in @claude do
    found = Map.take(before || %{}, @mark)

    put([
      provider_thread(
        provider,
        Map.put(found, "lastRunOrdinal", (before || %{})["lastRunOrdinal"]),
        if(found == %{}, do: @mark, else: [])
      )
    ])
  end

  defp ended(_outcome, _n, _provider, _before, _native), do: :ok

  # The thread goes back to run `target` of `provider`, which its latest run was on, or to
  # its start: Claude then starts a new session, and Codex keeps the thread it reverted.
  def rewind(provider, target) do
    stream = stream()
    before = StreamState.get(stream, "provider-thread")[thread_id(provider)]
    kept = Enum.filter(conversation(provider), &(elem(&1, 0) <= target))
    dropped? = kept != conversation(provider)
    hold(provider, kept)

    native =
      if target == 0 and dropped? and provider in @claude,
        do: nil,
        else: before["nativeThreadRef"]

    runs =
      for run <- StreamState.list(stream, "run"),
          run["ordinal"] > target and run["status"] in ~w(completed interrupted failed),
          do: {"run", %{"id" => run["id"], "status" => "rolled_back"}}

    last = if target > 0, do: target
    fields = %{"nativeThreadRef" => native, "lastRunOrdinal" => last}
    put([provider_thread(provider, fields) | runs])
    :ok
  end

  # --- the providers --------------------------------------------------------------

  # What each provider's conversation was sent, as `{run ordinal, text}`, oldest first.
  defp conversation(provider), do: Process.get(:conversations)[provider] || []

  defp hold(provider, sent),
    do: Process.put(:conversations, Map.put(Process.get(:conversations), provider, sent))

  # What the agent has of it: all it was sent since its last `/clear`.
  defp held(provider) do
    provider
    |> conversation()
    |> Enum.reverse()
    |> Enum.take_while(&(elem(&1, 1) != :clear))
    |> Enum.reverse()
    |> Enum.map_join("\n\n", &elem(&1, 1))
  end

  # --- helpers --------------------------------------------------------------------

  # The thread as an import leaves it: its messages are turn items outside any run.
  defp migrated do
    [user, assistant] = @imported

    [
      {"thread", %{"id" => "t", "historyOrigin" => "v1_import"}},
      {"turn-item",
       %{"id" => "item-1", "type" => "user_message", "text" => user, "ordinal" => 1}},
      {"turn-item",
       %{"id" => "item-2", "type" => "assistant_message", "text" => assistant, "ordinal" => 2}}
    ]
  end

  # An agent session's import (`HalC2.AgentSessions`) also makes its provider thread, whose
  # conversation the messages came from.
  defp import_session(provider) do
    hold(provider, [{0, Enum.join(@imported, "\n")}])

    fields = %{
      "firstRunOrdinal" => nil,
      "lastRunOrdinal" => nil,
      "importedTranscript" => "1:2:3:4"
    }

    put([provider_thread(provider, Map.merge(fields, native(provider, "own-session")))])
  end

  # A fork at the source's run 1, after its own first run: the copied run keeps the
  # source's provider thread, which the fork has no row of, and the conversation goes on
  # from all the source's held (`Handoff.plan/6`, a native fork).
  defp fork(provider) do
    hold(provider, [{0, Enum.join(@imported ++ [text(1, nil)], "\n")}, {2, text(2, nil)}])
    {"run", copied} = run_row(1, provider, "completed", at(1))
    fields = %{"firstRunOrdinal" => 2, "lastRunOrdinal" => 2}

    put([
      {"run", %{copied | "providerThreadId" => "provider-thread:#{provider}:source"}},
      message(1, text(1, nil)),
      provider_thread(provider, Map.merge(fields, native(provider, "forked"))),
      run_row(2, provider, "completed", at(2)),
      message(2, text(2, nil)),
      {"context-transfer",
       %{
         "id" => "transfer-1",
         "type" => "fork",
         "status" => "consumed",
         "targetRunId" => "run-2",
         "resolution" => %{"strategy" => "native_fork"}
       }}
    ])
  end

  defp thread_id(provider), do: "provider-thread:#{provider}:t"

  defp provider_thread(provider, fields, unset \\ []),
    do:
      {"provider-thread",
       Map.merge(
         %{"id" => thread_id(provider), "appThreadId" => "t", "driver" => @drivers[provider]},
         fields
       ), unset}

  defp native(provider, id),
    do: %{"nativeThreadRef" => %{"driver" => @drivers[provider], "nativeId" => id}}

  defp run_row(n, provider, status, started),
    do:
      {"run",
       %{
         "id" => "run-#{n}",
         "ordinal" => n,
         "status" => status,
         "providerThreadId" => thread_id(provider),
         "providerInstanceId" => "#{provider}",
         "userMessageId" => "message:user-#{n}",
         "startedAt" => started,
         "completedAt" => at(n)
       }}

  defp message(n, text),
    do:
      {"message",
       %{
         "id" => "message:user-#{n}",
         "role" => "user",
         "runId" => "run-#{n}",
         "text" => text,
         "createdAt" => at(n)
       }}

  # Appends changes to the log: `{kind, fields set}`, or `{kind, fields set, fields unset}`.
  defp put(changes) do
    log =
      Enum.reduce(changes, Process.get(:log), fn change, log ->
        {kind, set, unset} =
          case change do
            {kind, set} -> {kind, set, []}
            change -> change
          end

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
