defmodule HalC2.HandoffLegacyPropTest do
  @moduledoc """
  A state machine over one thread migrated from the version 1 orchestrator
  (`HalC2.Import.V1Thread`), or imported from an agent's own session
  (`HalC2.AgentSessions`), or over a fork of one (`HalC2.Orchestration.Fork`), whose runs
  go to four provider threads: Codex, two Claude accounts with homes of their own, and an
  ACP agent. Any run may be the first on its provider, a switch, or a switch back. A
  fork's first run goes on in its source's own conversation when its provider ran that,
  and may carry a restart's note, which marks it unconfirmed. The source ran one message
  there (`:plain`), then maybe a `/clear` (`:cleared`), or only a `/compact` that opened the
  conversation after another provider's message (`:command`).

  The promise of `Handoff.plan/6`'s imported history: once a provider has taken a run,
  its conversation holds every imported message exactly once, in order and ahead of the
  MC's own runs (#3184). An agent session's own conversation holds them already, and so does the one a
  fork continues (#3752). After a
  completed Claude `/clear` no run carries them, until a rewind takes the `/clear` back.
  The messages of the MC's runs keep the same promise: the conversation holds each one
  the thread shows since its latest `/clear` once, in order, also those a rewind past a
  `/clear` brought back (#3754). Only a message its own provider refused
  or never answered may be missing.

  Any message may be sent as a fresh session (`Handoff.fresh_session/6`): its provider's
  conversation then holds nothing from before it, nor does one any later run goes to,
  whichever provider that is and whatever became of the conversation, until a rewind takes
  the fresh session back. It is refused only while a fork is pending or work runs in the
  conversation it leaves, and the message then goes as any other. A provider with work in a
  conversation from before the fresh session takes a run once that work is done.

  A run ends as one of:

    * `:completed`, `:interrupted`, `:failed`: the provider took it;
    * `:refused`: before the turn started, so the agent never saw the message;
    * `:opened`: refused too, but by an agent whose session had opened (ACP, Claude), or
      once Codex had forked the source's;
    * `:lost`: the turn started and the provider never answered it, so what it was handed
      may be gone and the next run starts a new conversation, or sends it again into one
      that background work runs in;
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

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Orchestration.{Handoff, Rollback}
  alias HalC2.StreamState

  @drivers %{codex: "codex", claude: "claudeAgent", work: "claudeAgent", cursor: "cursor"}
  @claude [:claude, :work]
  @imported ["Fix the cart", "Fixed the cart total"]
  @mark ["unconfirmedRunId", "unconfirmedSince"]
  @taken [:completed, :interrupted, :failed]

  # A fork's plan reads its source's stream. This one was never written to, so the plan
  # goes by what the transfer names.
  setup_all do
    home = HalC2.Prop.scratch_home_for_module("handoff-legacy")
    start_supervised!({HalC2.Store, path: Path.join(home, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    :ok
  end

  property "each provider's conversation holds the thread's history once",
    numtests: HalC2.Prop.numtests(400),
    max_size: 25 do
    forall start <- start() do
      forall cmds <- commands(__MODULE__, initial_state(start)) do
        Process.put(:log, [])
        Process.put(:conversations, %{})
        Process.put(:left, %{})
        Process.put(:clock, 0)
        Process.put(:source, [])
        put(migrated())

        case start do
          :migrated -> :ok
          {:session, provider} -> import_session(provider)
          {:fork, provider, noted?, source} -> fork(provider, noted?, source)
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

  defp start do
    provider = oneof([:claude, :codex])

    frequency([
      {1, :migrated},
      {2, {:session, provider}},
      {3, {:fork, provider, boolean(), oneof([:plain, :command])}},
      {2, {:fork, :claude, boolean(), :cleared}}
    ])
  end

  # --- model ----------------------------------------------------------------------

  # next: the next run's ordinal; runs: `{ordinal, provider, outcome}` no rewind took
  # back, newest first; busy: the provider whose conversation background work may run in.
  def initial_state, do: %{next: 1, runs: [], busy: nil}

  # A fork has its source's runs (`copied/2`).
  defp initial_state({:fork, _, _, :plain}), do: %{initial_state() | next: 2}
  defp initial_state({:fork, _, _, :command}), do: %{initial_state() | next: 3}

  defp initial_state({:fork, _, _, :cleared}),
    do: %{initial_state() | next: 3, runs: [{2, :source, :clear}]}

  defp initial_state(_start), do: initial_state()

  def command(state) do
    run =
      let {provider, outcome, fresh?} <-
            {oneof(free(state)), outcome(), frequency([{4, false}, {1, true}])} do
        {:call, __MODULE__, :run, [state.next, provider, outcome(provider, outcome), fresh?]}
      end

    rewind =
      case targets(state) do
        [] -> []
        targets -> [{1, rewind_to(state, targets)}]
      end

    background =
      case state do
        %{busy: nil, runs: [{_, provider, _} | _]} when provider != :source ->
          [{1, {:call, __MODULE__, :background, [provider]}}]

        %{busy: nil} ->
          []

        %{busy: provider} ->
          [{1, {:call, __MODULE__, :background_ended, [provider]}}]
      end

    frequency([{8, run} | rewind ++ background])
  end

  # The providers a run may go to: one that shares its runtime with work still running in
  # another's conversation is refused (`Handoff.left_busy/2`).
  defp free(%{busy: busy}) when busy in @claude, do: Map.keys(@drivers) -- (@claude -- [busy])
  defp free(_state), do: Map.keys(@drivers)

  defp outcome,
    do:
      frequency([
        {6, oneof(@taken)},
        {4, oneof([:refused, :opened, :lost, :command])},
        {1, :clear}
      ])

  # Only Claude has a `/clear` of its own.
  defp outcome(provider, :clear) when provider not in @claude, do: :completed
  defp outcome(_provider, outcome), do: outcome

  defp rewind_to(state, targets) do
    [{_, provider, _} | _] = state.runs

    let target <- oneof(targets) do
      {:call, __MODULE__, :rewind, [provider, target]}
    end
  end

  # What a rewind may go back to: the start, or a run the thread's provider took. After a
  # command, which is no turn to go back to, only the start is offered.
  defp targets(%{runs: [{_, provider, _} | _] = runs}) when provider not in [:cursor, :source] do
    own = for {n, ^provider, outcome} <- runs, do: {n, outcome}

    if Enum.any?(own, &(elem(&1, 1) == :command)),
      do: [0],
      else: [0 | for({n, outcome} <- own, outcome in @taken, do: n)]
  end

  defp targets(_state), do: []

  def precondition(state, {:call, _, :run, [n, provider, _, _]}),
    do: n == state.next and provider in free(state)

  def precondition(state, {:call, _, :background, [provider]}),
    do: state.busy == nil and match?([{_, ^provider, _} | _], state.runs)

  def precondition(state, {:call, _, :background_ended, [provider]}), do: state.busy == provider

  def precondition(state, {:call, _, :rewind, [provider, target]}),
    do: match?([{_, ^provider, _} | _], state.runs) and target in targets(state)

  def next_state(state, _result, {:call, _, :run, [n, provider, outcome, _]}),
    do: %{state | next: n + 1, runs: [{n, provider, outcome} | state.runs]}

  def next_state(state, _result, {:call, _, :rewind, [provider, target]}) do
    busy = if state.busy != provider, do: state.busy
    %{state | runs: Enum.filter(state.runs, &(elem(&1, 0) <= target)), busy: busy}
  end

  def next_state(state, _result, {:call, _, :background, [provider]}),
    do: %{state | busy: provider}

  def next_state(state, _result, {:call, _, :background_ended, _}), do: %{state | busy: nil}

  def postcondition(_state, {:call, _, command, _}, _result) when command != :run, do: true
  def postcondition(_state, {:call, _, :run, _}, %{quiet: true}), do: true

  def postcondition(state, {:call, _, :run, [n, provider, outcome, _]}, result) do
    cleared? = result.fresh > 0 or Enum.any?(state.runs, &match?({_, _, :clear}, &1))
    taken? = outcome in [:command | @taken]

    imported? =
      cond do
        cleared? -> times(result.handed) == [0, 0]
        taken? -> times(result.holds) == [1, 1] and ordered?(result.holds, result.shown)
        true -> Enum.all?(times(result.handed), &(&1 <= 1))
      end

    # A message its own provider never answered is not said to it again, nor one it refused,
    # but for Claude, which says that it never got it.
    unheard =
      for {n, ^provider, outcome} <- state.runs,
          outcome == :lost or (outcome in [:refused, :opened] and provider not in @claude),
          do: n

    said = said(result.holds, result.shown)

    # What the provider was handed and, once it took the run, the conversation it did so
    # in: one it never answered may not have opened the new conversation.
    reached =
      if taken? or outcome == :clear, do: result.handed <> result.holds, else: result.handed

    left_behind = reached |> said(Enum.to_list(1..n)) |> Enum.filter(&(&1 < result.fresh))
    fresh? = result.fresh == 0 or (left_behind == [] and times(reached) == [0, 0])

    result.refused_rightly? and fresh? and imported? and
      (not taken? or
         (said == Enum.uniq(Enum.sort(said)) and (result.shown -- said) -- unheard == []))
  end

  # The runs whose messages the text holds, of `shown`, in the text's order.
  defp said(text, shown) do
    for [_, n] <- Regex.scan(~r/message number (\d+)\./, text),
        n = String.to_integer(n),
        n in shown,
        do: n
  end

  # How often the text holds each imported message.
  defp times(text), do: for(message <- @imported, do: length(String.split(text, message)) - 1)

  # The imported messages in order, then the messages of the runs the thread shows. A
  # conversation may hold runs a rewind took back ahead of them.
  defp ordered?(text, shown) do
    [first, second] = for message <- @imported, do: place(text, message)
    first < second and Enum.all?(shown, &(second < place(text, "message number #{&1}.")))
  end

  defp place(text, part) do
    [before | _] = String.split(text, part, parts: 2)
    String.length(before)
  end

  # --- commands -------------------------------------------------------------------

  # Run `n` starts on `provider`, sent as a fresh session when `fresh?`, then ends as
  # `outcome`. Returns what it was `handed`, what the provider's conversation then `holds`,
  # and the run that started the thread's latest `fresh` session (0 for none).
  def run(n, provider, outcome, fresh?) do
    stream = stream()
    before = StreamState.get(stream, "provider-thread")[thread_id(provider)]
    native = get_in(before || %{}, ["nativeThreadRef", "nativeId"])

    # One in a conversation from before a fresh session is planned as any run is.
    if outcome == :command and not fresh? and not pending_fork?(stream) and
         (before == nil or native != nil) and not Handoff.before_fresh?(stream, before, n),
       do: quiet(n, provider, before, native),
       else: planned(stream, n, provider, outcome, before, fresh?)
  end

  # A fork's first command has the history it inherited to run on.
  defp pending_fork?(stream),
    do: stream |> StreamState.list("context-transfer") |> Enum.any?(&(&1["status"] == "pending"))

  # A command is sent as it is and leaves the provider's place where it was; one that
  # opens the provider's first conversation says it holds none of the thread. It is a turn
  # there, which a rewind can cut at.
  defp quiet(n, provider, before, native) do
    hold(provider, if(native == nil, do: [], else: conversation(provider)) ++ [{n, ""}])
    put(Handoff.goes_on(stream(), before))
    first = if before == nil, do: %{"firstRunOrdinal" => n, "lastRunOrdinal" => 0}, else: %{}

    put([
      provider_thread(provider, Map.merge(first, native(provider, native || "native-#{n}"))),
      message(n, "/compact"),
      usage(n, provider)
      | run_rows(n, provider, "completed", now(), %{"startedAt" => now(), "sentTokens" => 0})
    ])

    %{quiet: true}
  end

  defp planned(stream, n, provider, outcome, before, fresh?) do
    {text, decided} = {text(n, outcome), now()}

    ids = %{
      driver: @drivers[provider],
      instance: "#{provider}",
      run: "run-#{n}",
      message: "message:user-#{n}",
      thread: "t",
      provider_thread: thread_id(provider)
    }

    message = %{text: text, attachments: []}
    fresh = if fresh?, do: Handoff.fresh_session(stream, before, ids, n, decided, message)
    fresh? = fresh? and fresh.refusal == nil
    plan = if fresh?, do: fresh, else: Handoff.plan(stream, before, ids, n, decided, message)

    # The user waits for the work a refused run would end, and sends it again.
    busy? = (before || %{})["pendingBackgroundTasks"] not in [nil, []]

    {stream, before, plan} =
      if plan.refusal != nil and busy? do
        background_ended(provider)
        before = Map.delete(before, "pendingBackgroundTasks")
        {stream(), before, Handoff.plan(stream(), before, ids, n, decided, message)}
      else
        {stream, before, plan}
      end

    refused_rightly? =
      plan.refusal == nil and (fresh == nil or fresh? or busy? or pending_fork?(stream))

    native = get_in(before || %{}, ["nativeThreadRef", "nativeId"])
    new? = plan.new_conversation or native == nil

    # Codex names the conversation it forks, but one it starts only with the turn.
    outcome =
      if {provider, outcome, plan.fork} == {:codex, :opened, nil}, do: :refused, else: outcome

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
    put(plan.changes)

    if new? and outcome != :refused do
      open(provider)
      if plan.fork, do: hold(provider, Process.get(:source))
    end

    opens? = plan.new_conversation or (native == nil and plan.fork == nil)
    found = if opens?, do: Map.put(before || %{}, "lastRunOrdinal", 0), else: before
    ended(outcome, n, provider, found, if(new?, do: "native-#{n}", else: native))

    if outcome in [:clear, :command | @taken],
      do: hold(provider, conversation(provider) ++ [{n, sent(outcome, plan.context, text)}])

    status = if outcome in [:completed, :interrupted], do: "#{outcome}", else: status(outcome)
    started = if outcome not in [:refused, :opened], do: now()
    fields = %{"startedAt" => started, "sentTokens" => plan.sent_tokens}
    fields = if fresh?, do: Map.put(fields, "freshSession", true), else: fields
    put([message(n, text) | run_rows(n, provider, status, decided, fields)])

    %{
      quiet: false,
      handed: plan.context || "",
      holds: held(provider),
      shown: shown(),
      fresh: fresh(),
      refused_rightly?: refused_rightly?
    }
  end

  # The run that started the latest fresh session no rewind took back, 0 for none.
  defp fresh do
    for %{"freshSession" => true} = run <- StreamState.list(stream(), "run"),
        run["status"] != "rolled_back",
        reduce: 0,
        do: (latest -> max(latest, run["ordinal"]))
  end

  # The runs whose messages the thread shows since its latest `/clear` or fresh session.
  defp shown do
    stream = stream()
    messages = StreamState.get(stream, "message")
    fresh = fresh()

    stream
    |> StreamState.list("run")
    |> Enum.reject(&(&1["status"] == "rolled_back" or &1["ordinal"] < fresh))
    |> Enum.map(&{&1["ordinal"], messages[&1["userMessageId"]]["text"]})
    |> Enum.sort(:desc)
    |> Enum.take_while(&(elem(&1, 1) != "/clear"))
    |> Enum.reject(&(elem(&1, 1) == "/compact"))
    |> Enum.map(&elem(&1, 0))
    |> Enum.reverse()
  end

  defp status(outcome) when outcome in [:clear, :command], do: "completed"
  defp status(_outcome), do: "failed"

  defp text(_n, :clear), do: "/clear"
  defp text(n, _outcome), do: "message number #{n}."

  defp sent(:clear, _context, _text), do: :clear
  defp sent(_outcome, context, text), do: Handoff.prompt(context, text)

  # What the runtime records as the run ends: a turn the provider took confirms the
  # handoff and names the native thread (`TurnWriter`).
  defp ended(outcome, n, provider, _before, native) when outcome in [:clear, :command | @taken],
    do:
      put([
        provider_thread(provider, native(provider, native), @mark),
        usage(n, provider) | note_heard(n)
      ])

  defp ended(:opened, n, :codex, _before, native) do
    forked = %{"lastRunOrdinal" => n - 1, "forkedRunId" => "run-#{n}"}
    put([provider_thread(:codex, Map.merge(forked, native(:codex, native)))])
  end

  defp ended(:opened, n, provider, before, native) when provider in @claude do
    put([provider_thread(provider, native(provider, native))])
    ended(:refused, n, provider, before, native)
  end

  # An ACP session is named as it opens.
  defp ended(:opened, _n, provider, _before, native),
    do: put([provider_thread(provider, native(provider, native))])

  # A prompt Claude never saw leaves the provider thread as the run found it, holding
  # nothing when the run was to open a conversation (`ThreadRuntime.unsent/2`); Codex leaves the
  # mark, and its run says it never started.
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

  # Claude names its session as it opens, before the turn is answered.
  defp ended(:lost, n, provider, _before, native) when provider in @claude,
    do: put([provider_thread(provider, native(provider, native)), usage(n, provider)])

  defp ended(:lost, n, provider, _before, _native), do: put([usage(n, provider)])
  defp ended(_outcome, _n, _provider, _before, _native), do: :ok

  # The thread keeps a restart's note until the run that carried it is confirmed.
  defp note_heard(n) do
    case StreamState.get(stream(), "thread")["t"]["restartNoteRunId"] == "run-#{n}" do
      true -> [{"thread", %{"id" => "t"}, ["restartNote", "restartNoteRunId"]}]
      false -> []
    end
  end

  # The thread goes back to run `target` of `provider`, which its latest run was on, or to
  # its start: Claude then starts a new session, and Codex keeps the thread it reverted. A
  # target in a conversation the provider has left since resumes that one (#3415).
  def rewind(provider, target) do
    stream = stream()
    before = StreamState.get(stream, "provider-thread")[thread_id(provider)]
    status = Map.new(StreamState.list(stream, "run"), &{&1["ordinal"], &1["status"]})
    finished? = &(status[elem(&1, 0)] in ~w(completed interrupted failed))

    current = conversation(provider)

    resumed =
      if target > 0 and not List.keymember?(current, target, 0),
        do: Enum.find(Process.get(:left)[provider], &List.keymember?(&1, target, 0)),
        else: current

    # Claude drops all after the target's turn, and Codex all from the first turn the
    # rewind takes back (`thread/revert`): one a rewind of another provider took out of
    # the thread before stays in its conversation ahead of that.
    cut =
      if provider == :codex,
        do: Enum.find(resumed, {:end, nil}, &(elem(&1, 0) > target and finished?.(&1))),
        else: {target + 1, nil}

    kept = Enum.filter(resumed, &(elem(&1, 0) < elem(cut, 0)))

    hold(provider, kept)

    # What the provider says of where it stands (`Rollback`'s patch).
    patch =
      if target == 0 and kept != current and provider in @claude,
        do: %{"nativeThreadRef" => nil},
        else: Map.take(before, ["nativeThreadRef"])

    at = now()

    runs =
      for run <- StreamState.list(stream, "run"),
          run["ordinal"] > target and run["status"] in ~w(completed interrupted failed),
          do: {"run", %{"id" => run["id"], "status" => "rolled_back", "completedAt" => at}}

    last = if target > 0, do: target
    fields = Map.put(patch, "lastRunOrdinal", last)

    # With the conversation gone, the next begins after the runs taken back.
    fields =
      if runs != [] and Map.get(patch, "nativeThreadRef", :kept) == nil,
        do: Map.put(fields, "nativeSinceRunOrdinal", latest(runs) + 1),
        else: fields

    # Only Codex says which of its runs the conversation it goes back to began with.
    fields =
      if provider == :codex and resumed != current,
        do:
          Map.put(
            fields,
            "nativeSinceRunOrdinal",
            resumed |> Enum.map(&elem(&1, 0)) |> Enum.find(&(&1 > 0))
          ),
        else: fields

    # The next run makes a fork again that is left no conversation.
    rolled = MapSet.new(runs, fn {"run", %{"id" => id}} -> id end)

    forks =
      for id <- Rollback.reopened_forks(stream, rolled, thread_id(provider), patch),
          do:
            {"context-transfer", %{"id" => id, "status" => "pending"},
             ["targetRunId", "consumedAt", "resolution"]}

    put([provider_thread(provider, fields, ["pendingBackgroundTasks"]) | runs ++ forks])
    :ok
  end

  defp latest(runs),
    do:
      runs
      |> Enum.map(fn {"run", %{"id" => "run-" <> n}} -> String.to_integer(n) end)
      |> Enum.max()

  # Work a turn started runs on in the provider's conversation. One no turn began in has
  # none: an agent that refused its first message ran nothing there.
  def background(provider) do
    row = StreamState.get(stream(), "provider-thread")[thread_id(provider)] || %{}
    since = row["nativeSinceRunOrdinal"] || 0

    began? =
      stream()
      |> StreamState.list("provider-turn")
      |> Enum.any?(&(&1["providerThreadId"] == row["id"] and &1["ordinal"] >= since))

    if get_in(row, ["nativeThreadRef", "nativeId"]) != nil and began? do
      task = %{"taskId" => "task-1", "taskType" => "local_bash"}
      put([provider_thread(provider, %{"pendingBackgroundTasks" => [task]})])
    end

    :ok
  end

  def background_ended(provider) do
    if StreamState.get(stream(), "provider-thread")[thread_id(provider)],
      do: put([provider_thread(provider, %{}, ["pendingBackgroundTasks"])])

    :ok
  end

  # --- the providers --------------------------------------------------------------

  # What each provider's conversation was sent, as `{run ordinal, text}`, oldest first.
  defp conversation(provider), do: Process.get(:conversations)[provider] || []

  defp hold(provider, sent),
    do: Process.put(:conversations, Map.put(Process.get(:conversations), provider, sent))

  # The provider goes on in a new conversation, and may be taken back to the one it leaves.
  defp open(provider) do
    left =
      Map.update(
        Process.get(:left),
        provider,
        [conversation(provider)],
        &[conversation(provider) | &1]
      )

    Process.put(:left, left)
    hold(provider, [])
  end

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

  # A fork at the source's last run, before its own first run: the copied runs keep the
  # source's provider threads, which the fork has no row of, and their drivers (`Fork`).
  defp fork(provider, noted?, source) do
    {copied, held} = copied(provider, source)
    Process.put(:source, held)
    last = length(Enum.filter(copied, &match?({"run", _}, &1)))
    first = if source == :command, do: last, else: 1
    note = if noted?, do: %{"restartNote" => "The server stopped."}, else: %{}

    own =
      Map.merge(native(provider, "source"), %{
        "id" => source_id(provider),
        "firstRunOrdinal" => first,
        "lastRunOrdinal" => if(source == :command, do: 0, else: last)
      })

    log = Process.get(:log)
    put([{"provider-thread", own} | copied])
    lacks = Handoff.source_held(stream(), source_id(provider), last)
    Process.put(:log, log)

    transfer = %{
      "id" => "transfer-1",
      "type" => "fork",
      "status" => "pending",
      "sourceThreadId" => "source",
      "sourceProviderInstanceId" => "#{provider}",
      "sourcePoint" => %{
        "type" => "run",
        "runId" => "run-#{last}",
        "providerThreadRef" => native(provider, "source")["nativeThreadRef"],
        "providerTurnRef" => %{"nativeId" => "source-turn-#{last}"}
      }
    }

    transfer = if lacks, do: Map.put(transfer, "sourceHeld", lacks), else: transfer
    put([{"thread", Map.put(note, "id", "t")}, {"context-transfer", transfer} | copied])
  end

  # The source's runs, and what its conversation held after them.
  defp copied(provider, :plain) do
    sent = Enum.join(@imported ++ [text(1, nil)], "\n")
    {source_run(1, provider, text(1, nil)), [{0, sent}]}
  end

  defp copied(provider, :cleared) do
    {rows, held} = copied(provider, :plain)
    {rows ++ source_run(2, provider, "/clear"), held ++ [{0, :clear}]}
  end

  defp copied(provider, :command) do
    other = if provider == :codex, do: :claude, else: :codex
    command = source_run(2, provider, "/compact", %{"sentTokens" => 0})
    {source_run(1, other, text(1, nil)) ++ command, []}
  end

  defp source_run(n, provider, text, fields \\ %{}) do
    ran = %{
      "startedAt" => now(),
      "sentTokens" => 10,
      "providerThreadId" => source_id(provider),
      "driver" => @drivers[provider]
    }

    [message(n, text) | run_rows(n, provider, "completed", now(), Map.merge(ran, fields))]
  end

  defp source_id(provider), do: "provider-thread:#{provider}:source"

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

  # What a turn reports of its conversation: that it has room for all it may be handed.
  defp usage(n, provider),
    do:
      {"provider-turn",
       %{
         "id" => "turn-#{n}",
         "ordinal" => n,
         "providerThreadId" => thread_id(provider),
         "tokenUsage" => %{"usedTokens" => 10, "maxTokens" => 10_000_000}
       }}

  # A run, decided at `at`, with its attempt and root node.
  defp run_rows(n, provider, status, at, fields) do
    run = %{
      "id" => "run-#{n}",
      "ordinal" => n,
      "status" => status,
      "providerThreadId" => thread_id(provider),
      "providerInstanceId" => "#{provider}",
      "userMessageId" => "message:user-#{n}",
      "activeAttemptId" => "attempt-#{n}",
      "rootNodeId" => "node-#{n}",
      "completedAt" => now()
    }

    [
      {"run", Map.merge(run, fields)},
      {"run-attempt", %{"id" => "attempt-#{n}", "runId" => "run-#{n}", "status" => status}},
      {"node", %{"id" => "node-#{n}", "runId" => "run-#{n}", "startedAt" => at}}
    ]
  end

  defp message(n, text),
    do:
      {"message",
       %{
         "id" => "message:user-#{n}",
         "role" => "user",
         "runId" => "run-#{n}",
         "text" => text,
         "createdAt" => now()
       }}

  # Appends changes to the log: `{kind, fields set}`, `{kind, fields set, fields unset}`,
  # or `{kind, id, patch}` as a plan has them.
  defp put(changes) do
    log =
      Enum.reduce(changes, Process.get(:log), fn change, log ->
        {kind, id, patch} =
          case change do
            {kind, id, patch} when is_binary(id) -> {kind, id, patch}
            {kind, set, [_ | _] = unset} -> {kind, set["id"], %{"s" => set, "u" => unset}}
            {kind, set, []} -> {kind, set["id"], %{"s" => set}}
            {kind, set} -> {kind, set["id"], %{"s" => set}}
          end

        [%{seq: length(log) + 1, kind: kind, entity: id, patch: patch} | log]
      end)

    Process.put(:log, log)
  end

  defp stream do
    :log
    |> Process.get()
    |> Enum.reverse()
    |> Enum.reduce(StreamState.new(), &StreamState.apply_event(&2, &1))
  end

  # A clock that never says the same time twice.
  defp now do
    Process.put(:clock, Process.get(:clock) + 1)
    ~U[2026-10-01 10:00:00Z] |> DateTime.add(Process.get(:clock)) |> DateTime.to_iso8601()
  end
end
