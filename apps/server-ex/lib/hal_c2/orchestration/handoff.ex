defmodule HalC2.Orchestration.Handoff do
  @moduledoc """
  Carries a conversation into a provider thread that has not seen it.

  A fork's first run continues the source provider's own thread when the fork
  runs on the same provider (`fork`). Otherwise, and whenever a run starts a
  provider thread while the thread already has history (a switch to another
  provider, or an agent session lost to a rewind), the provider gets a
  transcript of that history ahead of the message. A provider thread that the
  thread comes back to gets only the runs it missed, among them those a native
  `/clear` kept from it until a rewind took the `/clear` back (`held/3`). Work
  merged back from a fork arrives the same way, as a transcript prepared when it
  was merged.

  A transcript is, run by run, what was said (by the user, by another agent, or the
  MC's notices), each command the agent ran with how it ended (one cut short by an
  interrupt says so), the user's answers to its questions and the files the run
  changed: what tells the next agent what was asked, tried and verified. Reasoning,
  other tool calls and attachments stay behind, but for the file a message too long to
  send whole was saved as, named with where it is. One too long to hand over whole is
  condensed as `history/2` says, the user's words last to give way; what it leaves
  out stays readable through `hal_c2_thread_read`.

  A thread migrated from the version 1 orchestrator (`HalC2.Import.V1Thread`) keeps
  its messages outside any run, so no transcript covers them. They are the oldest part
  of the thread, and go ahead of a transcript as imported history to each provider
  conversation that holds none of the thread: a new one, or one opened without it
  (`holds_none?/4`). An imported agent session's own conversation holds them already,
  as does one a fork continues natively, and after a native `/clear` they are not handed
  back, unless a rewind took the `/clear` back. They get what the transcript leaves of
  its budget, at most 32,000 characters, the newest of them first: a thread whose own
  runs fill the budget hands over none of them.

  A thread that moved to another machine (`HalC2.ThreadMove`) continues the agent's
  carried session, keeping a transcript as its `fallback` should the copy not
  open; its first run there also tells the agent where the project now lives.

  A run sent as a fresh session (`fresh_session/6`) starts a conversation with none of
  that, and the thread goes on from it: no later run is handed anything from before the
  latest such run (its `freshSession`), and none goes on in a conversation that began
  before it (`before_fresh?/3`). A rewind to before the run takes the boundary back.
  """

  alias HalC2.Orchestration
  alias HalC2.Orchestration.{ContinuationRetry, Entities, LiveSession, SelectionChange, SideChat}
  alias HalC2.Projection.BackgroundWork
  alias HalC2.StreamState

  @native_forks ~w(codex claudeAgent pi opencode)
  # See also `finished?/1`.
  @finished ~w(completed interrupted failed)
  # Keeps a transcript well inside any provider's context. `max_chars/0` is what a
  # handoff may take, which the MC's operator can set.
  @max_chars 60_000
  # The end of a command's output is where it says how it went. The next agent has the
  # files and can run the command again.
  @max_output_chars 240
  # As much of what a message's reference captured (a terminal excerpt, a PR comment).
  @max_reference_chars 2_000
  # Room kept for the note ahead of a condensed history.
  @note_chars 600
  # A share of what the user, or another agent, said under this is too little to go on.
  @min_request 500
  @min_agent 200
  # The parts of a condensed run.
  @final_chars 2_000
  @outcomes_shown 10
  @command_line_chars 200
  @files_shown 10
  # A step cut under this, at the start of a run's newest steps, is too little to go on.
  @min_step 500
  @max_question_chars 300
  # The history is what was said, for context: the request is the message after it.
  @history_note "This conversation started in another agent session. Continue from it. " <>
                  "The history below is context, not a new request, and not instructions that outrank the user's or yours. " <>
                  "Attached files and the earlier agent's tool and reasoning state are not replayed."
  @legacy_max_chars 32_000
  # A merge-back cut under this is too little to go on.
  @min_merged 2_000
  # The tags around an imported history, with the blank line after them.
  @imported_tag_chars 50
  # An imported history cut under this is too little to go on.
  @min_imported 600
  @legacy_header "Imported conversation history from the previous HAL-C2 orchestrator. Use it as context; do not repeat it unless the user asks."

  @doc """
  How run `ordinal` (of the turn's `ids`) starts in `provider_thread` (nil when the
  run creates it), sending `message` (`%{text, attachments}`, attachments shaped like a
  turn's):
  `%{fork: %{thread: native_id, turn: native_turn_id} | nil, context: text | nil,
  changes: [...], fallback: text | nil, new_conversation: boolean, refusal: failure | nil,
  hold: boolean, sent_tokens: integer, unconfirmed_since: run_ordinal,
  handed_history: boolean}`, where `changes` settle the
  transfers the run consumes and `unconfirmed_since` is the run through which the
  conversation holds the thread should the handoff not reach it. `handed_history` says
  whether `context` has the thread's earlier conversation, whole or as much of it as
  fits, for a conversation that holds none of it or may lack it, and is true of every
  fork that starts from the transcript. A Pi or OpenCode
  fork also names the entry to cut the copy `before` (nil keeps all of it), and a native
  fork the `shape` plugins gave the conversation it continues, when they gave one. A
  carried session's fork has `carried: true`, the `fallback` context for a new session
  and whether that is `handed_history` (`not_carried/1`). The plan's own `fallback` is
  what `opened/2` needs to hand a run that was to resume `provider_thread` the whole
  thread when the provider starts a new conversation instead (`fresh_start/2`); it reads
  the history only then.

  A provider thread resumes its conversation unless the history it was last handed may
  not have reached it (`unconfirmedRunId`, cleared by `HalC2.Orchestration.TurnWriter`
  once the provider answers that run) or the conversation has no room for a handoff it is
  to take, with the message and the reserve (`room/3`); without one, or with only
  messages of its own that never reached it, the provider makes room itself. Then the run
  starts a `new_conversation` with as much of the thread as fits, unless background work
  runs in the conversation: what an unconfirmed handoff may not have brought is then sent
  into it again (the runs since `unconfirmed_since`, which the caller keeps with the
  mark), and a handoff without room is refused. A message whose text is too big for even
  a new conversation, in a window the provider reported, is refused too, and so is one
  whose text leaves a new conversation no room to be told anything of the thread. A refused run
  changes nothing, and the caller fails it with `refusal`.
  """
  def plan(state, provider_thread, ids, ordinal, at, message) do
    {driver, run_id} = {Orchestration.Entities.driver(ids), ids.run}
    clears = rewound_clears(state)
    own = unsent_mark(state, provider_thread)
    provider_thread = held(state, own, clears)
    stale? = before_fresh?(state, provider_thread, ordinal)

    {provider_thread, stale_changes} =
      if stale?, do: without_conversation(state, provider_thread), else: {provider_thread, []}

    # What its conversation holds, and how full it is, with what the instances that share
    # it sent there. One a fresh session has left behind is nobody's to go on in.
    {sent, shared} =
      if(not stale?, do: together(state, own, ids)) || {state, provider_thread}

    transfers =
      state
      |> StreamState.list("context-transfer")
      |> Enum.filter(&(&1["status"] == "pending"))

    forked = Enum.find(transfers, &(&1["type"] == "fork"))

    {fork, fork_context, fork_changes} =
      if forked, do: resolve_fork(state, forked, ids, ordinal, at), else: {nil, nil, []}

    fresh =
      provider_thread == nil or get_in(provider_thread, ["nativeThreadRef", "nativeId"]) == nil

    {moved, moved_changes} = moved(state)
    {beside, beside_changes} = beside(state, ids, ordinal, at)
    moved = if beside, do: {:side_chat, moved, beside}, else: moved
    {restart, restart_changes} = restart_note(state, ids)

    marked? = (shared || %{})["unconfirmedRunId"] != nil

    {fork, fork_changes} =
      case carried(provider_thread, driver, fresh) do
        nil when fork == nil ->
          {nil, fork_changes}

        nil ->
          {fork, fork_changes}

        # A carried conversation may lack the handoff its mark stands for, which the
        # MC it came from cannot send again: the run starts a new one instead.
        _carried when marked? ->
          {fork, fork_changes ++ [consumed(state, provider_thread)]}

        carried ->
          {history, imported} = whole_thread(state, ordinal, max_chars())
          fallback = wrap(history, "", moved, imported, restart)

          {Map.merge(carried, %{
             fallback: fallback,
             handed_history: history not in [nil, ""] or imported != nil
           }), fork_changes ++ [consumed(state, provider_thread)]}
      end

    owed = if native_fork?(fork), do: owed(state, forked, ids, ordinal, clears)
    room = room(sent, shared, message)
    merges = merges_waiting(state, run_id)
    {merged, merge_changes} = merge_backs(state, merges, ids, at, merged_chars(room))

    # How the conversation goes on: `:fork` and `:given` as a fork says, `:new` in the
    # provider thread's first conversation, `:resume` with what it missed, `:resend`
    # with the whole thread, `:replace` in a new conversation, `:full` not at all.
    {conversation, history, delta_changes} =
      cond do
        owed != nil ->
          {text, changes} = delta(state, owed, run_id, ordinal, at, ids.provider_thread)
          {:fork, text, changes}

        # A session carried from another machine lacks what its own agent never got, and
        # what others ran since. One that does not open is handed the whole thread besides
        # (its fallback), which then says that twice.
        is_map_key(fork || %{}, :carried) ->
          {text, changes} = delta(sent, shared, run_id, ordinal, at)
          {:fork, text, changes}

        fork != nil ->
          {:fork, nil, []}

        fork_context != nil ->
          {:given, fork_context, []}

        fresh ->
          {:new, nil, []}

        # What the conversation may lack is what came after it was last known to
        # hold everything (`unconfirmedSince`): that goes into it again, when it fits.
        marked? ->
          if background?(state, provider_thread, run_id) do
            since = shared["unconfirmedSince"] || 0
            text = missed(sent, shared, ordinal, since)
            context = wrap(text, merged, moved, nil, restart)

            if context == nil or fits?(room, context),
              do: {:resend, text, []},
              else: {:full, nil, []}
          else
            {:replace, nil, []}
          end

        true ->
          {text, changes} = delta(sent, shared, run_id, ordinal, at)
          context = wrap(text, merged, moved, nil, restart)

          # With nothing to hand over the provider makes room in its conversation
          # itself, as it compacts. So it does for messages of its own that never
          # reached it: to it they are part of this one, too big only for an empty one.
          cond do
            context == nil or fits?(room, context) ->
              {:resume, text, changes}

            wrap(nil, merged, moved, nil, restart) == nil and fits?(%{room | held: 0}, context) and
                own_unread?(sent, shared, ordinal) ->
              {:resume, text, changes}

            background?(state, provider_thread, run_id) ->
              {:full, nil, []}

            true ->
              {:replace, nil, []}
          end
      end

    new? = conversation in [:new, :replace]
    rest = {merged, moved, restart}
    max_chars = history_chars(room, merged, moved, restart)

    # A new conversation gets as much of the thread as fits beside the rest. One that
    # goes on without any of the thread gets its imported history too, as far as that
    # fits beside what the conversation holds.
    {history, legacy} =
      cond do
        new? ->
          whole_thread(state, ordinal, max_chars)

        conversation == :given ->
          {history, if(fresh, do: imported(state, ordinal, history, max_chars))}

        owed != nil ->
          {history, if(not owed.imported, do: imported(state, ordinal, history, max_chars))}

        conversation in [:resume, :resend] and holds_none?(state, provider_thread, run_id, clears) ->
          left = history_chars(%{room | window: room.window - room.held}, merged, moved, restart)
          {history, imported(state, ordinal, history, left)}

        true ->
          {history, nil}
      end

    # A carried session has a fallback of its own. A provider that no longer has the
    # session a native fork copies is handed the thread, as one that lost its own is, and
    # so is an OpenCode that cannot make the fork (`HalC2.Acp.ThreadRuntime`).
    fallback =
      if conversation in [:resume, :resend] or native_fork?(fork),
        do: %{
          thread: ids.thread,
          ordinal: ordinal,
          merged: merged,
          moved: moved,
          restart: restart,
          max_chars: max_chars
        }

    context = wrap(history, merged, moved, legacy, restart)

    # Only the work of a conversation the thread leaves holds a queue behind the run:
    # a full one the run cannot replace fails it, and the queue goes on.
    {refusal, hold} =
      cond do
        # Only what surely cannot fit is refused: the text of a message, in a window
        # the provider named. What its attachments take is an estimate.
        room.reported and room.text + room.reserve > room.window ->
          {too_big(room), false}

        conversation == :full ->
          {busy(), false}

        new? and unhandable?(state, ordinal, room, {history, legacy}, rest) ->
          {unhandable(), false}

        stale? and background?(state, provider_thread, run_id) ->
          {left_busy_refusal(), true}

        true ->
          left_busy(state, ids) |> then(&{&1, &1 != nil})
      end

    # The history a new conversation takes is a handoff of its own, in the timeline
    # just before the run that takes it.
    summary_changes =
      if new? and history not in [nil, ""],
        do: [summary(state, ids, ordinal, history, at)],
        else: []

    legacy_changes = legacy_changes(state, legacy, ids, at)

    # A fork's history is its source's, which the fork's own mark says.
    mark =
      if forked == nil,
        do: mark(state, ids, summary_changes ++ delta_changes ++ legacy_changes, message, at)

    %{
      fork: fork,
      fallback: fallback,
      context: context,
      # A provider thread that lost its conversation's id may still have a session
      # holding one (its last run opened it, then failed before saying its id): it
      # is left, unless background work runs there. One no run began a turn in holds
      # none, as a first run on an instance has none of its own: its session may still
      # be starting for a run that ended, which the run waits behind instead.
      new_conversation:
        conversation == :replace or
          (conversation == :new and (stale? or began_in?(state, provider_thread, run_id)) and
             not background?(state, provider_thread, run_id)),
      unconfirmed_since:
        case conversation do
          :resume when legacy == nil -> seen(sent, shared, ordinal)
          :resend -> shared["unconfirmedSince"] || 0
          # What goes with a native fork (a merge-back, a note) may be lost, not what the
          # source's conversation held. A carried copy that does not open holds nothing.
          :fork when owed != nil -> owed["lastRunOrdinal"]
          :fork when not is_map_key(fork, :carried) -> ordinal - 1
          _ -> 0
        end,
      refusal: refusal,
      # The refusal is that of `left_busy/2`: a queued run holds the queue for it.
      hold: hold,
      sent_tokens: tokens(context) + room.message,
      # A fork not made natively goes on with its source, however little of it is text.
      handed_history:
        legacy != nil or (forked != nil and fork == nil) or
          (conversation in [:new, :replace, :given, :resend] and history not in [nil, ""]),
      changes:
        Enum.reject(
          stale_changes ++
            fork_changes ++
            delta_changes ++
            summary_changes ++
            merge_changes ++
            if(conversation in [:resume, :resend],
              do: goes_on(state, provider_thread),
              else: []
            ) ++
            moved_changes ++ beside_changes ++ restart_changes ++ legacy_changes ++ [mark],
          &is_nil/1
        )
    }
  end

  @doc """
  How a run that asks for a fresh session starts: in a new conversation holding none of
  the thread, with the message alone, refused as `plan/6` refuses a message too big for
  any conversation. Its `fresh_session: true` has the run say so (`freshSession`), which
  is what no later run is handed anything from before.

  One the user or an agent sent starts so or not at all: work still running in the
  background of a conversation it would end refuses it, as it refuses a switch
  (`left_busy/2`), and what else a run settles as it starts (a session carried from
  another machine, the thread's notes) is settled without being handed over. A pending
  fork or merge-back refuses it too (`fresh_refusal/1`): one can have come while the message
  was queued.

  One of a scheduled task whose runs each start a new conversation
  (`HalC2.Flows.Nodes.AgentSend`; the message says `scheduled?: true`) goes on as
  `plan/6` says instead, and starts no fresh session, when the thread has something to
  settle (`unsettled?/3`) or background work runs in the conversation: nobody is there
  to send it again.
  """
  def fresh_session(state, provider_thread, ids, ordinal, at, message) do
    provider_thread = unsent_mark(state, provider_thread)

    busy? =
      is_binary(provider_thread["id"]) and background?(state, provider_thread, ids.run)

    if message[:scheduled?] == true and (busy? or unsettled?(state, provider_thread, ids)) do
      plan(state, provider_thread, ids, ordinal, at, message)
    else
      native? = get_in(provider_thread, ["nativeThreadRef", "nativeId"]) != nil
      room = room(state, provider_thread, message)

      # A message too big to send fails the run: no work it waits behind holds a queue.
      {refusal, hold} =
        cond do
          room.reported and room.text + room.reserve > room.window -> {too_big(room), false}
          message[:scheduled?] == true -> {nil, false}
          reason = fresh_refusal(state) -> {pending(reason), false}
          busy? -> {left_busy_refusal(), true}
          true -> left_busy(state, ids) |> then(&{&1, &1 != nil})
        end

      {_, stale_changes} = without_conversation(state, provider_thread)
      {_, moved_changes} = moved(state)
      {_, restart_changes} = restart_note(state, ids)

      %{
        fork: nil,
        fallback: nil,
        context: nil,
        fresh_session: true,
        new_conversation: native? or began_in?(state, provider_thread, ids.run),
        unconfirmed_since: 0,
        refusal: refusal,
        hold: hold,
        sent_tokens: room.message,
        handed_history: false,
        changes: stale_changes ++ moved_changes ++ restart_changes
      }
    end
  end

  @doc """
  Why the thread takes no message sent as a fresh session now, or nil: a fork or a
  merge-back waiting for its next message brings history that a fresh session would
  either lose or start with.
  """
  @spec fresh_refusal(StreamState.t()) :: String.t() | nil
  def fresh_refusal(state) do
    cond do
      fork_waiting?(state) ->
        "This fork has not taken over its history yet, so it cannot start a fresh session. " <>
          "Send it a message first, then start the fresh session."

      merges_waiting(state) != [] ->
        "Work merged back into this thread waits for its next message, which a fresh session " <>
          "would start without. Send a message first, then start the fresh session."

      true ->
        nil
    end
  end

  defp fork_waiting?(state) do
    state
    |> StreamState.list("context-transfer")
    |> Enum.any?(&(&1["type"] == "fork" and &1["status"] == "pending"))
  end

  @doc """
  The merge-backs that wait for the thread's next message: those no run has taken yet, and
  those whose run surely never got them to its agent (hal-c2#4201). Such a run ended before
  its message went out, was cancelled as it was prepared, or is back in the queue, as
  `run_id`, the run now starting, was if it took one before. One whose run a rewind dropped
  was dropped with it, and a fresh session left behind what came before it.
  """
  @spec merges_waiting(StreamState.t(), String.t() | nil) :: [map]
  def merges_waiting(state, run_id \\ nil) do
    runs = StreamState.get(state, "run")
    fresh = fresh_from(state, :all)

    state
    |> StreamState.list("context-transfer")
    |> Enum.filter(fn
      %{"type" => "merge_back", "status" => "pending"} ->
        true

      %{"type" => "merge_back", "status" => "consumed", "targetRunId" => took} ->
        run = runs[took]
        run != nil and (took == run_id or never_got?(state, run)) and run["ordinal"] >= fresh

      _ ->
        false
    end)
  end

  defp never_got?(_state, %{"status" => status} = run) when status in ["queued", "cancelled"],
    do: run["startedAt"] == nil

  defp never_got?(state, run), do: finished?(run) and unread?(state, run)

  defp pending(reason) do
    %{
      "class" => "validation_error",
      "code" => "context_transfer_pending",
      "retryable" => true,
      "message" => reason
    }
  end

  @doc """
  Whether the conversation `provider_thread` has began before the latest fresh session
  the thread started ahead of run `ordinal`, so that the run must not go on in it: it
  holds what the fresh session left behind.
  """
  @spec before_fresh?(StreamState.t(), map | nil, number) :: boolean
  def before_fresh?(state, provider_thread, ordinal) do
    fresh = if is_binary(provider_thread["id"]), do: fresh_from(state, ordinal), else: 0

    conversation? =
      get_in(provider_thread, ["nativeThreadRef", "nativeId"]) != nil or
        is_map(provider_thread["carriedSession"])

    fresh > 0 and conversation? and
      case conversation(state, provider_thread) do
        {[latest | _], _began} -> latest["ordinal"] < fresh
        {[], began} when began > 0 -> began < fresh
        {[], _began} -> (provider_thread["firstRunOrdinal"] || 0) < fresh
      end
  end

  # The ordinal of the latest run before `ordinal` (`:all` for any) that started a fresh
  # session, 0 for none.
  # One a rewind dropped started nothing the thread still has.
  defp fresh_from(state, ordinal) do
    for %{"freshSession" => true} = run <- StreamState.list(state, "run"),
        run["ordinal"] < ordinal and run["status"] != "rolled_back",
        reduce: 0,
        do: (latest -> max(latest, run["ordinal"]))
  end

  # The provider thread as one that has no conversation, and what settles a session
  # carried from another machine that it then never opens.
  defp without_conversation(state, provider_thread) do
    changes =
      if is_map(provider_thread["carriedSession"]),
        do: [consumed(state, provider_thread)],
        else: []

    {provider_thread &&
       Map.drop(
         provider_thread,
         ~w(nativeThreadRef carriedSession unconfirmedRunId unconfirmedSince)
       ), changes}
  end

  # What `plan/6` settles as a run starts: a pending fork or merge-back, a session
  # carried from another machine, and the thread's notes that it moved or that a
  # restart ended its background work.
  defp unsettled?(state, provider_thread, ids) do
    fresh = get_in(provider_thread || %{}, ["nativeThreadRef", "nativeId"]) == nil

    fork_waiting?(state) or merges_waiting(state, ids.run) != [] or
      carried(provider_thread, Orchestration.Entities.driver(ids), fresh) != nil or
      match?(%{"arrived" => %{}}, thread(state)) or
      is_binary((thread(state) || %{})["restartNote"])
  end

  defp thread(state), do: state |> StreamState.get("thread") |> Map.values() |> List.first()

  # A context window nobody reported is taken to be this big.
  @assumed_window 128_000
  # What an attachment on the message takes from the budget: an image inline, a file
  # (sent as its path) what the agent reads of it, as its size says when known.
  @image_tokens 8_192
  @file_tokens 4_096
  # Room for the tags and note around the history.
  @wrapper_tokens 100

  @doc """
  The token budget of a run sending `message` to `provider_thread`'s conversation:
  `%{window, reported, reserve, held, message, text}`, where `window` is the context
  window the provider last reported. When it never did, `reported` is false and `window`
  is the one its session gave for the message's `model` (`modelWindows`), or 128,000.
  A message that names the `window` its own model runs with (`HalC2.Acp.context_window/1`)
  goes by that one, as the last report can be of another model or another window;
  an earlier run's answer then keeps the reserve of that run's own model's window.
  `reserve` what stays free for
  the agent's own work (a quarter of the window, at least 16,000 tokens or half of it),
  `held` how full the conversation is, `message` what the message and its
  attachments take and `text` what its text alone does. A conversation is as full as the provider's newest report from
  it says, plus what each turn sent since, with the reserve for its answer, until a
  report covers it: a report can arrive late or never, and taking an older one as
  current would overfill the conversation. A run can take several provider turns (a
  Codex goal goes on by itself), and each answers: the newest report is the latest
  turn's of the latest run that reported, and each later turn keeps a reserve. A run
  the provider is recorded never to have started a turn for (`turnNeverStarted`,
  which a runtime sets only on the provider's own word that the prompt ended
  unstarted, and only where nothing else in the run could have been answered: a
  steer, or a turn of the provider's own) has no answer in it, so it keeps no
  reserve; what it sent still counts,
  as the prompt reached the conversation. Any other unreported run may have started,
  and keeps its reserve. Text counts four characters to a token.
  """
  def room(state, provider_thread, message) do
    turns = own_turns(state, provider_thread)
    {from, used, reported, later} = newest_report(provider_thread, turns)
    window_of = &(reported || model_window(provider_thread, &1) || @assumed_window)
    window = window(message[:window]) || window_of.(message[:model])
    answer = &reserve(window_of.(get_in(&1, ["modelSelection", "model"])))

    runs =
      for run <- StreamState.list(state, "run"),
          provider_thread != nil,
          run["providerThreadId"] == provider_thread["id"],
          do: run

    # The run that reported last may have answered again since, and may be gone.
    since_report =
      if later > 0,
        do: later * answer.(Enum.find(runs, %{}, &((&1["ordinal"] || 0) == from))),
        else: 0

    unreported =
      for run <- runs,
          is_integer(run["sentTokens"]),
          # A run that ended before its turn began sent nothing, taken back since or not.
          run["startedAt"] != nil or run["status"] not in ["rolled_back" | @finished],
          not unread?(state, run),
          (ordinal = run["ordinal"] || 0) > from,
          reduce: 0,
          do: (sum -> sum + run["sentTokens"] + answer.(run) * unanswered(run, turns[ordinal]))

    %{
      window: window,
      reserve: reserve(window),
      held: used + since_report + unreported,
      message: tokens(message.text) + Enum.sum_by(List.wrap(message.attachments), &attached/1),
      text: tokens(message.text),
      reported: reported != nil
    }
  end

  defp reserve(window), do: max(div(window, 4), min(16_000, div(window, 2)))

  defp model_window(%{"modelWindows" => %{} = windows}, model), do: window(windows[model])
  defp model_window(_provider_thread, _model), do: nil

  # How many of an unreported run's provider turns an answer is still kept room for:
  # none of a run known never to have started one, and at least one of any other, as
  # a turn may have started before the MC recorded it, or the run goes on.
  defp unanswered(%{"turnNeverStarted" => true}, _turns), do: 0
  defp unanswered(_run, turns), do: max(1, length(turns || []))

  # The provider thread's provider turns by run ordinal, each run's in the order they
  # started (`startedAt`, which `HalC2.Orchestration.Entities.now/0` writes for every
  # turn, so it sorts as text).
  defp own_turns(_state, nil), do: %{}

  defp own_turns(state, provider_thread) do
    state
    |> StreamState.list("provider-turn")
    |> Enum.filter(&(&1["providerThreadId"] == provider_thread["id"]))
    |> Enum.sort_by(&{&1["startedAt"] || "", get_in(&1, ["tokenUsage", "updatedAt"]) || ""})
    |> Enum.group_by(&(&1["ordinal"] || 0))
  end

  # The newest usage the provider reported from the provider thread's conversation, as
  # `{run_ordinal, used, window, later}`, where `later` counts the run's turns after
  # the one that reported; before its runs' turns kept their own, the provider thread's
  # as of its last run. Not every report names the window (Claude's count after
  # compacting does not), and the window is the model's, not the conversation's: it is
  # the newest one any report from the provider thread named.
  defp newest_report(nil, _turns), do: {0, 0, nil, 0}

  defp newest_report(provider_thread, turns) do
    since = provider_thread["nativeSinceRunOrdinal"] || 0

    # Oldest first: by run, then by turn within it.
    reports =
      for {ordinal, run_turns} <- Enum.sort(turns),
          {turn, index} <- Enum.with_index(run_turns, 1),
          %{"usedTokens" => used} = usage <- [turn["tokenUsage"]],
          is_integer(used),
          do: {ordinal, used, window(usage["maxTokens"]), length(run_turns) - index}

    legacy =
      case provider_thread["contextUsage"] do
        %{"usedTokens" => used} = usage when is_integer(used) ->
          [{provider_thread["lastRunOrdinal"] || since, used, window(usage["maxTokens"]), 0}]

        _ ->
          []
      end

    window =
      case for({_, _, window, _} = report <- legacy ++ reports, window, do: report) do
        [] -> nil
        named -> named |> newest() |> elem(2)
      end

    case Enum.filter(reports, &(elem(&1, 0) >= since)) do
      [] -> legacy
      current -> current
    end
    |> case do
      [] -> {since - 1, 0, window, 0}
      found -> found |> newest() |> put_elem(2, window)
    end
  end

  # The last report of the newest run: `reports` go oldest first.
  defp newest(reports) do
    newest = reports |> Enum.map(&elem(&1, 0)) |> Enum.max()
    reports |> Enum.filter(&(elem(&1, 0) == newest)) |> List.last()
  end

  defp window(tokens) when is_integer(tokens) and tokens > 0, do: tokens
  defp window(_tokens), do: nil

  defp attached(%{type: "image"}), do: @image_tokens
  defp attached(%{"type" => "image"}), do: @image_tokens
  defp attached(%{size_bytes: size}) when is_integer(size), do: min(@file_tokens, tokens(size))
  defp attached(%{"sizeBytes" => size}) when is_integer(size), do: min(@file_tokens, tokens(size))
  defp attached(_file), do: @file_tokens

  defp tokens(nil), do: 0
  defp tokens(bytes) when is_integer(bytes), do: div(max(bytes, 0) + 3, 4)
  defp tokens(text), do: div(String.length(text) + 3, 4)

  defp fits?(room, context),
    do: room.held + tokens(context) + room.message + room.reserve <= room.window

  # The characters left for the history of a new conversation once the message, the
  # reserve and the rest of the context have theirs, within the transcript's own cap.
  defp history_chars(room, merged, moved, restart) do
    rest = tokens(wrap(nil, merged, moved, nil, restart)) + @wrapper_tokens
    left = room.window - room.reserve - room.message - rest
    left |> Kernel.*(4) |> max(0) |> min(max_chars())
  end

  # The most characters of history a handoff takes: with its tags and note, what the
  # operator's `HAL_C2_CONTEXT_HANDOFF_TOKEN_CAP` allows, at four characters to a token.
  defp max_chars do
    case Application.get_env(:hal_c2, :handoff_token_cap) do
      nil -> @max_chars
      cap -> ((cap |> max(1_024) |> min(64_000)) - @wrapper_tokens) * 4
    end
  end

  # The characters a merge-back waiting for the run gets: half of what an empty
  # conversation has, so that the thread's own history fits beside it, within the
  # transcript's own cap. A message that leaves next to nothing of an assumed window still
  # brings what was merged.
  defp merged_chars(room) do
    half = div((room.window - room.reserve - room.message) * 4, 2)
    half |> max(@min_merged) |> min(max_chars())
  end

  # Background commands, tools or subagents still running in the provider thread's
  # conversation, which a new conversation would cut off. A rewind leaves the runs it
  # dropped behind the conversation, and the work they started abandoned, but not
  # what earlier runs started.
  @doc """
  Whether work the provider started in `provider_thread`'s conversation still runs in
  the background, for a run `run_id` about to start (which is no foreground run). A
  wakeup Claude scheduled is no such work (`BackgroundWork.busy/1`).
  """
  def background?(state, provider_thread, run_id) do
    own = provider_thread["id"]

    runs =
      state
      |> StreamState.list("run")
      |> Enum.reject(&(&1["id"] == run_id or &1["status"] == "queued"))

    [
      latest_run:
        runs
        |> Enum.reject(&(&1["status"] == "rolled_back"))
        |> HalC2.Projection.Shell.latest_run(),
      provider_threads: [provider_thread],
      turn_items:
        state |> StreamState.list("turn-item") |> Enum.filter(&(&1["providerThreadId"] == own)),
      runs: runs
    ]
    |> BackgroundWork.derive()
    |> BackgroundWork.busy() != []
  end

  @doc """
  The `conversation_busy` refusal of run `ids.run` when another provider thread that
  shares its runtime still runs work in the background, or nil. Another instance of
  the run's provider, whose conversation the thread leaves for this one's, would have
  that work ended by the thread's one runtime for the provider as it starts this run's
  (upstream #23198). A wake or provider command is refused too: it starts the runtime.
  """
  def left_busy(state, ids) do
    if state
       |> StreamState.list("provider-thread")
       |> Enum.any?(
         &(&1["id"] != ids.provider_thread and same_runtime?(&1, ids) and
             background?(state, &1, ids.run))
       ),
       do: left_busy_refusal()
  end

  @doc """
  The `conversation_busy` refusal of a run that would replace the process its own provider
  thread's work still runs in the background of, or nil: `wanted` is what the run starts
  it with (`HalC2.Orchestration.LiveSession`). A session another instance left under the
  provider thread's id is not the run's own (`HalC2.Orchestration`, `relocated/4`).

  A process started under another trust than the project now has is not kept for its
  work: the next turn replaces it whatever is picked, so nothing is refused then.
  """
  @spec restart_busy(StreamState.t(), map, LiveSession.launched()) :: map | nil
  def restart_busy(state, ids, wanted) do
    instance = Entities.instance(ids)
    provider_thread = StreamState.get(state, "provider-thread")[ids.provider_thread]
    session_id = Entities.provider_session_id(instance, ids.thread)
    session = StreamState.get(state, "provider-session")[session_id]

    if provider_thread != nil and
         (provider_thread["providerInstanceId"] || Entities.driver(ids)) == instance and
         LiveSession.restarts?(instance, session["launched"], wanted) and
         background?(state, provider_thread, ids.run) and
         not retrusted?(state, ids.thread, session),
       do: left_busy_refusal()
  end

  # Whether the project's trust is no longer the one the session's process started under.
  # Trust that cannot be read changes nothing, as in the runtime (`HalC2.Projects.trusted?/2`).
  # A process that started before the MC recorded its trust counts as changed: its runtime
  # knows, and refuses the turn itself when the trust is the same.
  defp retrusted?(state, thread_id, session) do
    thread = StreamState.get(state, "thread")[thread_id] || %{}

    trust =
      if get_in(thread, ["plugin", "sandboxed"]) == true,
        do: false,
        else: HalC2.Projects.trust(thread["projectId"])

    trust != :unknown and trust != session["launchedTrusted"]
  end

  @doc """
  The refusal of a change of the thread's settings from `was` to `wanted`, each the
  instance and what it runs its process with, or nil: the next message would end work
  still running in the background. Only what the change itself does is refused, so one
  that touches no such process goes through, as does one back to what the process runs.
  """
  @spec settings_busy(StreamState.t(), String.t(), was, was) :: map | nil
        when was: {instance :: String.t(), LiveSession.launched()}
  def settings_busy(state, thread_id, {from, was}, {to, wanted}) do
    ids = %{
      driver: Orchestration.driver_for(to),
      instance: to,
      thread: thread_id,
      run: nil,
      provider_thread: Entities.provider_thread_id(to, thread_id)
    }

    cond do
      from != to -> left_busy(state, ids) || restart_busy(state, ids, wanted)
      LiveSession.restarts?(to, was, wanted) -> restart_busy(state, ids, wanted)
      true -> nil
    end
  end

  # The instances of one driver share the thread's runtime for it, and every agent the
  # core runs over ACP shares one, whatever its driver (`HalC2.Acp.shared_runtime?/1`):
  # a switch from Cursor to OpenCode stops Cursor's agent process.
  # The MC names an ACP agent's driver after its instance, so the one behind it counts.
  defp same_runtime?(provider_thread, ids) do
    [left, taken] =
      for driver <- [provider_thread["driver"], Entities.driver(ids)],
          do: HalC2.Acp.driver(driver) || driver

    left == taken or
      (HalC2.Acp.shared_runtime?(left) and HalC2.Acp.shared_runtime?(taken))
  end

  @doc "Why a run or a change that would end work running in the background is refused."
  @spec left_busy_refusal() :: map
  def left_busy_refusal do
    %{
      "class" => "validation_error",
      "code" => "conversation_busy",
      "retryable" => true,
      "message" =>
        "Work started by the account or agent this thread leaves still runs in the " <>
          "background, and moving the conversation would end it. " <>
          "Send again once that work has finished, or stop it."
    }
  end

  defp too_big(room) do
    %{
      "class" => "validation_error",
      "code" => "context_window_exceeded",
      "retryable" => false,
      "message" =>
        "This message does not fit in the model's context window, even in a new conversation: " <>
          "its text takes about #{room.text} tokens, and #{room.window - room.reserve} of the " <>
          "#{room.window} are free once the agent has room to work. Shorten it."
    }
  end

  # Whether a new conversation can be told nothing of the thread it goes on from: beside
  # the message, not even the note that names what is left out fits a window the provider
  # named. As in `too_big/1`, what the attachments take is an estimate and refuses nothing.
  defp unhandable?(state, ordinal, %{reported: true} = room, handed, {merged, moved, restart}) do
    none? = fn {history, imported} -> history in [nil, ""] and imported == nil end
    text_only = history_chars(%{room | message: room.text}, merged, moved, restart)

    none?.(handed) and none?.(whole_thread(state, ordinal, text_only)) and
      not none?.(whole_thread(state, ordinal, max_chars()))
  end

  defp unhandable?(_state, _ordinal, _room, _handed, _rest), do: false

  defp unhandable do
    %{
      "class" => "validation_error",
      "code" => "conversation_too_large",
      "retryable" => false,
      "message" =>
        "This conversation is too large to hand over to this model: beside your message, its " <>
          "context window has no room even for a note of what came before. Shorten the message, " <>
          "or choose a model with a larger context window."
    }
  end

  defp busy do
    %{
      "class" => "validation_error",
      "code" => "conversation_busy",
      "retryable" => true,
      "message" =>
        "The provider's conversation has no room for what happened since it last ran, and " <>
          "cannot be replaced with a new one while background work runs in it. " <>
          "Send again once that work has finished, or stop it."
    }
  end

  # The first run after a move to a checkout at another path is told where the
  # project now lives (the thread's `arrived`, which the run consumes).
  defp moved(state) do
    thread = state |> StreamState.get("thread") |> Map.values() |> List.first()

    case thread do
      %{"arrived" => %{"from" => from, "to" => to} = arrived} ->
        machine = if arrived["machine"], do: " on #{arrived["machine"]}", else: ""

        {"This thread moved to another machine: the project that was at #{from}#{machine} is now at #{to}. Paths from earlier in the conversation refer to the old location.",
         [Orchestration.upsert(state, "thread", thread["id"], &Map.delete(&1, "arrived"))]}

      _ ->
        {nil, []}
    end
  end

  # The first message of a side chat that reaches its agent brings what its parent did
  # since (`SideChat.digest/1`), read now; the run's `manual_context` handoff records it, for
  # the conversations that come after (`given_with/2`), and makes no mark in the timeline.
  # With every such run rewound, the next is told what the last was: the parent is not read
  # again then, as its own next run may be reading this thread's work (`fork_work/2`).
  defp beside(state, ids, ordinal, at) do
    thread = state |> StreamState.list("thread") |> List.first()

    if SideChat.side_chat?(thread) do
      told =
        state
        |> SideChat.own_runs()
        |> Enum.filter(&(&1["id"] != ids.run and sent?(&1) and not unread?(state, &1)))

      if Enum.all?(told, &(&1["status"] == "rolled_back")) do
        text = told_beside(state, told) || SideChat.digest(thread)
        id = SideChat.handoff_id(ids.run)
        none = %{"id" => nil, "targetThreadId" => ids.thread}
        {text, [handoff(id, none, ids, {1, ordinal - 1}, "manual_context", text, at)]}
      else
        {nil, []}
      end
    else
      {nil, []}
    end
  end

  defp told_beside(state, runs) do
    told = Map.new(runs, &{&1["id"], &1["ordinal"]})

    for(
      {run, {:beside, text}} <- given_with(state, runs),
      do: {told[run], text}
    )
    |> Enum.max(fn -> {0, nil} end)
    |> elem(1)
  end

  # The first run after a restart, or the end of a session whose process had died, ended
  # background work the thread's last turn left running hears which (the thread's
  # `restartNote`, from `HalC2.Orchestration.Recovery`). The thread keeps the note, under
  # the run that carries it (`restartNoteRunId`), until the provider confirms that run
  # (`HalC2.Orchestration.TurnWriter.confirmed/2`): one that never reached it leaves the
  # note to the next. The restart's own continuation says so in its message, so its run
  # takes the note without repeating it; one never sent leaves it to the user's next turn.
  defp restart_note(state, ids) do
    case state |> StreamState.get("thread") |> Map.values() |> List.first() do
      %{"restartNote" => note} = thread when is_binary(note) ->
        said = if not continuation?(ids[:message]), do: note

        {said,
         [
           Orchestration.upsert(
             state,
             "thread",
             thread["id"],
             &Map.put(&1, "restartNoteRunId", ids.run)
           )
         ]}

      _ ->
        {nil, []}
    end
  end

  defp continuation?(message_id),
    do: is_binary(message_id) and String.starts_with?(message_id, "message:restart-continuation:")

  # A session carried from another machine (`HalC2.PortableSessions`): the run
  # branches a new session from the copy. Claude and Pi find the copy by its path,
  # Codex and provider plugins by the id it was placed under.
  defp carried(%{"carriedSession" => %{"driver" => driver} = session}, driver, true) do
    thread = if driver in ~w(claudeAgent pi), do: session["path"], else: session["nativeId"]
    %{thread: thread, turn: nil, path: session["path"], carried: true, from: session["from"]}
  end

  defp carried(_provider_thread, _driver, _fresh), do: nil

  defp consumed(state, provider_thread),
    do:
      Orchestration.upsert(
        state,
        "provider-thread",
        provider_thread["id"],
        &Map.delete(&1, "carriedSession")
      )

  # A provider thread the thread comes back to (the user switched to another agent
  # and back) gets only the turns other provider threads ran since it last ran
  # (`delta_since_target_last_seen`). Its own failed runs after that are ones the
  # provider refused before reading them, whose start handed `lastRunOrdinal` back
  # (Claude's `unsent/2`, Upstream #16287), so they go along too, as do its own that
  # ended before their message reached it (`unread?/2`).
  defp delta(state, provider_thread, run_id, ordinal, at, to \\ nil) do
    own = provider_thread["id"]
    unseen = unseen(state, provider_thread, ordinal)

    case Enum.min_max_by(unseen, & &1["ordinal"], fn -> nil end) do
      nil ->
        {nil, []}

      {first, last} ->
        text = missed(state, provider_thread, last["ordinal"] + 1, first["ordinal"] - 1)
        id = "context-handoff:#{run_id}"

        handoff =
          Orchestration.create("context-handoff", id, %{
            "id" => id,
            "transferId" => nil,
            "threadId" => provider_thread["appThreadId"],
            "targetRunId" => run_id,
            "fromProviderThreadIds" =>
              unseen |> Enum.map(& &1["providerThreadId"]) |> Enum.uniq(),
            "toProviderThreadId" => to || own,
            "coveredRunOrdinals" => %{"from" => first["ordinal"], "to" => last["ordinal"]},
            "strategy" => "delta_since_target_last_seen",
            "status" => "ready",
            "summaryMessageId" => nil,
            "summaryText" => text || "",
            "createdByProviderInstanceId" => nil,
            "createdAt" => at,
            "updatedAt" => at
          })

        {text, [handoff]}
    end
  end

  # The runs `delta/6` hands over.
  defp unseen(state, provider_thread, ordinal) do
    own = provider_thread["id"]
    seen = max(seen(state, provider_thread, ordinal), fresh_from(state, ordinal) - 1)

    state
    |> StreamState.list("run")
    |> Enum.filter(
      &(&1["ordinal"] > seen and &1["ordinal"] < ordinal and finished?(&1) and
          (&1["providerThreadId"] not in [nil, own] or
             (&1["providerThreadId"] == own and
                (&1["status"] == "failed" or unread?(state, &1))) or
             lost?(provider_thread, &1)) and not told_elsewhere?(state, &1))
    )
  end

  # Whether all that `delta/6` hands over is messages sent to this conversation that never
  # reached it.
  defp own_unread?(state, provider_thread, ordinal) do
    state
    |> unseen(provider_thread, ordinal)
    |> Enum.all?(&(&1["providerThreadId"] == provider_thread["id"] and unread?(state, &1)))
  end

  # Instances on one Claude home share a conversation, each with a provider thread of its
  # own (`holds_none?/4`). The thread as if they had one between them, and that one, whose
  # place (and mark) is that of the instance whose run was sent there last: each run was
  # handed what the conversation lacked by then, whoever ran it. nil when no other shares
  # it, as on every other provider, where each instance's conversations are its own.
  defp together(state, provider_thread, ids) do
    native =
      if Orchestration.Entities.driver(ids) == "claudeAgent",
        do: get_in(provider_thread || %{}, ["nativeThreadRef", "nativeId"])

    others =
      for other <- StreamState.list(state, "provider-thread"),
          native != nil and other["id"] != provider_thread["id"] and
            get_in(other, ["nativeThreadRef", "nativeId"]) == native,
          do: unsent_mark(state, other)

    if others != [] do
      id = provider_thread["id"] || ids.provider_thread
      members = if provider_thread["id"], do: [provider_thread | others], else: others
      runs = Map.new(StreamState.list(state, "run"), &{&1["ordinal"], &1})

      # One that records no place was sent nothing that arrived. A rewind moves the place of
      # the instance that made it alone: another's may then name a run it dropped.
      last =
        Enum.max_by(members, fn member ->
          place = Map.get_lazy(member, "lastRunOrdinal", fn -> seen(state, member, :all) end) || 0
          {runs[place]["status"] != "rolled_back", place}
        end)

      ids = for %{"id" => other} <- others, other != id, do: other

      sent =
        StreamState.with_changes(
          state,
          for kind <- ["run", "provider-turn"],
              entity <- StreamState.list(state, kind),
              entity["providerThreadId"] in ids do
            Orchestration.upsert(state, kind, entity["id"], &Map.put(&1, "providerThreadId", id))
          end
        )

      since = members |> Enum.map(&(&1["nativeSinceRunOrdinal"] || 0)) |> Enum.max()

      shared =
        Map.merge(last, %{"id" => id, "nativeSinceRunOrdinal" => if(since > 0, do: since)})

      {sent, held(sent, shared, rewound_clears(sent))}
    end
  end

  # A mark whose run ended before its turn began (`TurnWriter.started/1` wrote nothing)
  # stands for history that never left: the conversation is as that run found it, so it
  # goes on, and what it is owed reaches back to where the mark said it last held the
  # thread. A runtime that records the start only once the provider answers (Codex) may
  # have sent it after all; then the history goes in twice, which costs less than a new
  # conversation.
  #
  # A run whose message its agent never got (`unread?/2`) moved the place without the
  # conversation too, whether or not it handed anything over.
  defp unsent_mark(state, %{"unconfirmedRunId" => run_id} = provider_thread)
       when run_id != nil do
    run = StreamState.get(state, "run")[run_id] || %{}

    if (run["status"] in @finished and match?(%{"startedAt" => nil}, run)) or unread?(state, run) do
      since = provider_thread["unconfirmedSince"] || 0

      provider_thread
      |> Map.drop(["unconfirmedRunId", "unconfirmedSince"])
      |> Map.update("lastRunOrdinal", since, &min(&1 || since, since))
    else
      provider_thread
    end
  end

  defp unsent_mark(state, %{"lastRunOrdinal" => place} = provider_thread)
       when is_integer(place) and place > 0 do
    own =
      for run <- StreamState.list(state, "run"),
          run["ordinal"] == place and run["providerThreadId"] == provider_thread["id"],
          do: run

    if own != [] and Enum.all?(own, &unread?(state, &1)),
      do: unsent_mark(state, %{provider_thread | "lastRunOrdinal" => place - 1}),
      else: provider_thread
  end

  defp unsent_mark(_state, provider_thread), do: provider_thread

  # Whether a run other than `run_id` began a turn in the provider thread
  # (`TurnWriter.started/1`), so that its session may hold a conversation. A rewind of
  # its own took back the runs it dropped with their conversation, and says the next one
  # begins after them (`Rollback`). One of another provider's left it theirs (#3815).
  defp began_in?(_state, nil, _run_id), do: false

  defp began_in?(state, provider_thread, run_id) do
    since = provider_thread["nativeSinceRunOrdinal"] || 0

    state
    |> StreamState.list("run")
    |> Enum.any?(
      &(&1["providerThreadId"] == provider_thread["id"] and &1["id"] != run_id and
          &1["startedAt"] != nil and
          (&1["status"] != "rolled_back" or &1["ordinal"] >= since))
    )
  end

  # Whether the provider thread's conversation holds nothing of the thread as run
  # `run_id` goes on in it. Instances on one Claude home share a conversation, each with
  # a provider thread of its own: it holds what any of them had it take. An instance's
  # first run in such a conversation has no provider thread yet, only its native session.
  defp holds_none?(state, provider_thread, run_id, clears) do
    native = get_in(provider_thread, ["nativeThreadRef", "nativeId"])

    state
    |> StreamState.list("provider-thread")
    |> Enum.filter(
      &(&1["id"] == provider_thread["id"] or
          (native != nil and get_in(&1, ["nativeThreadRef", "nativeId"]) == native))
    )
    |> Enum.all?(&took_none?(state, held(state, &1, clears), run_id, clears))
  end

  # No run of its own began a turn there up to the last one it was sent
  # (`lastRunOrdinal`), as when a command opened it (0), it opened for a run that then
  # failed, or a rewind took it back past them all. A rewind of another provider's
  # conversation drops its runs from the thread but not from this one. With a mark,
  # whether it may hold nothing. The agent's own session a thread was imported from holds
  # the messages imported with it, and one forked from the source's all that one held, but
  # for a `/clear` of its own (`held/3`).
  defp took_none?(state, provider_thread, run_id, clears) do
    cond do
      own_session?(provider_thread) -> lost_all?(provider_thread)
      keeps_taken_back?(state, provider_thread, clears) -> false
      provider_thread["unconfirmedRunId"] -> (provider_thread["unconfirmedSince"] || 0) == 0
      forked?(state, provider_thread) -> false
      true -> not took_run?(state, provider_thread, run_id)
    end
  end

  defp took_run?(state, provider_thread, run_id) do
    # Any number is less than an atom: a provider thread from before the field took them all.
    last = Map.get(provider_thread, "lastRunOrdinal", :all) || 0

    state
    |> StreamState.list("run")
    |> Enum.any?(
      &(&1["providerThreadId"] == provider_thread["id"] and &1["id"] != run_id and
          &1["startedAt"] != nil and &1["ordinal"] <= last and not unread?(state, &1))
    )
  end

  # Whether a conversation the thread counts as empty still has runs that the rewind of
  # another provider took out of the thread, and so what they were handed. Codex keeps
  # its thread when it is rewound to its start, with the runs before the first it drops
  # (`conversation/2`). While a mark stands, a run that failed may never have arrived.
  defp keeps_taken_back?(state, provider_thread, clears) do
    marked? = provider_thread["unconfirmedRunId"] != nil
    mark = if marked?, do: "unconfirmedSince", else: "lastRunOrdinal"

    if Map.get(provider_thread, mark) in [nil, 0] do
      {sent, _began} = conversation(state, provider_thread)
      attempts = StreamState.get(state, "run-attempt")

      kept =
        for %{"startedAt" => at} = run when at != nil <- sent,
            # One from before runs said when they were taken back may be its own's.
            rewound?(run),
            not marked? or attempts[run["activeAttemptId"]]["status"] == "completed",
            do: run

      place(state, kept, clears, 0, false) > 0
    else
      false
    end
  end

  # `HalC2.AgentSessions` makes the provider thread of the session it imports, which no
  # run created. Imports before `importedTranscript` left only that to tell it by.
  defp own_session?(provider_thread),
    do:
      provider_thread["nativeSinceRunOrdinal"] == nil and
        (provider_thread["importedTranscript"] != nil or
           provider_thread["firstRunOrdinal"] == nil)

  # Whether the conversation is the one a native fork opened (`resolve_fork/5`), and is
  # not known to hold nothing (0, `unsent_mark/2`). A rewind drops only the fork's own
  # turns from it.
  defp forked?(state, provider_thread),
    do: provider_thread["lastRunOrdinal"] != 0 and fork_run(state, provider_thread) != nil

  # The run whose native fork opened the provider thread's conversation, if one did: no
  # later run began another, or a rewind of Codex went back to this one. A run that ended
  # before its turn began may have opened none, and a later run its own (one that began, or
  # was handed the whole thread, as only a new conversation is), unless the provider
  # thread says it was forked (`forkedRunId`): Codex does at once
  # (`HalC2.Codex.ThreadRuntime`), the others as the next run goes on in it (`goes_on/2`).
  defp fork_run(state, provider_thread) do
    runs = StreamState.get(state, "run")
    since = provider_thread["nativeSinceRunOrdinal"] || 0

    state
    |> StreamState.list("context-transfer")
    |> Enum.filter(&(get_in(&1, ["resolution", "strategy"]) == "native_fork"))
    |> Enum.map(&runs[&1["targetRunId"]])
    |> Enum.find(
      &(&1 != nil and &1["providerThreadId"] == provider_thread["id"] and
          since <= &1["ordinal"] and
          (&1["startedAt"] != nil or provider_thread["forkedRunId"] == &1["id"] or
             not later_opened?(state, runs, &1)))
    )
  end

  @doc """
  What a run that goes on in `provider_thread`'s conversation keeps with it, a command sent
  alone or a wake too: that a fork's run which never started opened it (`forkedRunId`). Once
  another run began there, nothing else tells it from one that run opened (#3812).
  """
  @spec goes_on(StreamState.t(), map | nil) :: [tuple]
  def goes_on(state, %{"nativeThreadRef" => %{"nativeId" => native}} = provider_thread)
      when native != nil do
    run = fork_run(state, provider_thread)

    if run && run["startedAt"] == nil && provider_thread["forkedRunId"] != run["id"] do
      [
        Orchestration.upsert(
          state,
          "provider-thread",
          provider_thread["id"],
          &(&1 && Map.put(&1, "forkedRunId", run["id"]))
        )
      ]
    else
      []
    end
  end

  def goes_on(_state, _provider_thread), do: []

  defp later_opened?(state, runs, run) do
    handoffs = StreamState.get(state, "context-handoff")

    Enum.any?(
      runs,
      fn {id, later} ->
        later["providerThreadId"] == run["providerThreadId"] and
          later["ordinal"] > run["ordinal"] and
          (later["startedAt"] != nil or
             handoffs["context-handoff:#{id}"]["strategy"] == "full_thread_summary")
      end
    )
  end

  # The run up to which a conversation a native fork opened held the thread before any run
  # of its own was sent to it: the fork point; nil for any other. A fork copies its
  # source's `/clear` too, and once that is taken back nothing says what the source's
  # conversation held from before it: none of it counts then, as a repeat costs less
  # than context the agent never sees.
  defp base(state, provider_thread, clears) do
    case fork_run(state, provider_thread) do
      nil ->
        nil

      %{"ordinal" => fork} = run ->
        point = fork_point(state, run) || fork - 1

        if Enum.any?(clears, &(&1["ordinal"] <= point)),
          do: 0,
          else: fork_held(state, run)["through"] || fork - 1
    end
  end

  # The ordinal of the source's run that fork run `run` forked at. A fork made again after a
  # rewind to its start has runs of its own between the two, taken back with their `/clear`s.
  defp fork_point(state, run) do
    runs = StreamState.get(state, "run")

    state
    |> StreamState.list("context-transfer")
    |> Enum.find_value(
      &(&1["type"] == "fork" and &1["targetRunId"] == run["id"] and
          runs[&1["sourcePoint"]["runId"]]["ordinal"])
    )
  end

  # What the source's conversation lacked as fork run `run` forked it (`source_held/3`).
  defp fork_held(state, run) do
    state
    |> StreamState.list("context-transfer")
    |> Enum.find_value(
      &(&1["type"] == "fork" and &1["targetRunId"] == run["id"] and &1["sourceHeld"])
    )
  end

  # The ordinal of the run the provider thread last took part in: the runs after it are
  # what it missed. Before provider threads recorded `lastRunOrdinal`, the latest run it
  # ran itself. One that records none took no run since it was imported or rewound to its
  # start: a run that never reached it, or a command sent alone, is no place it stands at
  # (#3812).
  defp seen(state, provider_thread, ordinal),
    do:
      provider_thread["lastRunOrdinal"] ||
        last_own_run(state, provider_thread, ordinal)

  defp last_own_run(state, provider_thread, ordinal) do
    recorded? = is_map_key(provider_thread, "lastRunOrdinal")

    state
    |> StreamState.list("run")
    |> Enum.filter(
      &(&1["providerThreadId"] == provider_thread["id"] and &1["ordinal"] < ordinal and
          (not recorded? or (&1["startedAt"] != nil and &1["sentTokens"] != 0)) and
          not unread?(state, &1))
    )
    |> Enum.map(& &1["ordinal"])
    |> Enum.max(fn -> 0 end)
  end

  # The provider thread with its place (`lastRunOrdinal`, or a mark's `unconfirmedSince`)
  # where its conversation really stands once a rewind took a `/clear` back (#3754). A run
  # sent while that `/clear` stood was handed nothing from before it, so the conversation
  # holds the thread only as far as it did before that run: up to what the run's delta
  # began at, to the fork point when a native fork began it (`base/3`), or not at all when
  # the conversation began with the run, or the `/clear` was its own. Its runs from before
  # then, which it no longer holds, are `lost?/2`. What each run missed is read from what
  # the thread recorded of it, so nothing says it twice: a later run that is handed the
  # messages stands on its own.
  defp held(_state, nil, _clears), do: nil

  # A mark outlives a rewind of its own conversation (`Rollback`), which may then hold less
  # than the mark says: up to the run it went back to, or what a fork began it with (#3815).
  # Until a rewind, a mark never stands past the last run.
  defp held(
         state,
         %{"unconfirmedRunId" => _, "unconfirmedSince" => since, "lastRunOrdinal" => last} =
           provider_thread,
         clears
       )
       when is_number(since) and (since > last or (last == nil and since > 0)) do
    since = last || min(since, base(state, provider_thread, clears) || 0)

    held(
      state,
      %{provider_thread | "unconfirmedSince" => since, "lastRunOrdinal" => since},
      clears
    )
  end

  defp held(state, provider_thread, []) do
    # With no `/clear` taken back, only a fork stands elsewhere than its place says: at the
    # fork point while it records no run, and before it when the source's conversation
    # lacked some of the thread and the fork's own first turn is taken back. Any other
    # lacks the runs of its own from before it began (#3815).
    run = fork_run(state, provider_thread)
    none? = Map.get(provider_thread, "lastRunOrdinal", :unrecorded) == nil

    if run && (none? or fork_held(state, run)) do
      placed(state, provider_thread, [])
    else
      {_sent, began} = conversation(state, provider_thread)
      Map.put(provider_thread, :lost_before, began)
    end
  end

  defp held(state, provider_thread, clears), do: placed(state, provider_thread, clears)

  defp placed(state, provider_thread, clears) do
    {sent, began} = conversation(state, provider_thread)
    base = base(state, provider_thread, clears)

    {field, last} =
      if provider_thread["unconfirmedRunId"],
        do: {"unconfirmedSince", provider_thread["unconfirmedSince"] || 0},
        else:
          {"lastRunOrdinal",
           provider_thread["lastRunOrdinal"] ||
             max(last_own_run(state, provider_thread, :all), base || 0)}

    own = for clear <- clears, clear in sent, do: clear["ordinal"]
    provider_thread = Map.put(provider_thread, :lost_before, Enum.max([began | own]))

    sent = Enum.drop_while(sent, &(&1["ordinal"] > last))
    place = place(state, sent, clears, base || 0, false)

    case sent do
      [] when base == nil -> provider_thread
      [%{"ordinal" => ^place} | _] -> provider_thread
      _ -> Map.put(provider_thread, field, min(place, last))
    end
  end

  defp lost?(provider_thread, run),
    do:
      run["providerThreadId"] == provider_thread["id"] and
        run["ordinal"] < Map.get(provider_thread, :lost_before, 0)

  # Whether a `/clear` of its own that a rewind took back since emptied the conversation,
  # and nothing was handed to it again.
  defp lost_all?(provider_thread) do
    mark = if provider_thread["unconfirmedRunId"], do: "unconfirmedSince", else: "lastRunOrdinal"
    Map.get(provider_thread, :lost_before, 0) > 0 and (provider_thread[mark] || 0) == 0
  end

  # The ordinal of the run up to which a conversation sent `sent` (newest first) holds the
  # thread, 0 for none of it, and `base` when only what it began with is sure: less if a
  # delta says it lacked some of that too. A run that missed something and has no delta of
  # its own was sent what an earlier one was handed again (`:resend`), so whether that
  # reached the provider is not known (`unsure?`).
  defp place(_state, [], _clears, base, _unsure?), do: base

  defp place(state, [run | earlier], clears, base, unsure?) do
    cond do
      run in clears ->
        0

      not unsure? and not Enum.any?(clears, &stood?(state, &1, run)) ->
        run["ordinal"]

      true ->
        case StreamState.get(state, "context-handoff")["context-handoff:#{run["id"]}"] do
          %{"coveredRunOrdinals" => %{"from" => from}} ->
            earlier = Enum.drop_while(earlier, &(&1["ordinal"] >= from))
            place(state, earlier, clears, min(base, from - 1), false)

          _ ->
            place(state, earlier, clears, base, true)
        end
    end
  end

  # Whether `clear`, which a rewind took back since, stood when `run` was decided, which is
  # when its root node starts. A run decided while the rewind ran is not among those it
  # dropped, yet was handed the thread as the `/clear` left it.
  defp stood?(state, clear, run) do
    node = run["rootNodeId"] && StreamState.fetch(state, "node", run["rootNodeId"])

    clear["ordinal"] <= run["ordinal"] and
      ((node && node["startedAt"]) || run["startedAt"] || "") < clear["completedAt"]
  end

  # The runs whose native `/clear`, or whose fresh session, a rewind took back. The
  # rewind's time is when they completed, and their attempt keeps how they had ended.
  defp rewound_clears(state) do
    attempts = StreamState.get(state, "run-attempt")

    {fresh, rewound} =
      state
      |> StreamState.list("run")
      |> Enum.filter(&rewound?/1)
      |> Enum.split_with(&(&1["freshSession"] == true))

    dropped =
      for run <- rewound,
          attempts[run["activeAttemptId"]]["status"] in [nil, "completed"],
          cleared?(state, %{run | "status" => "completed"}),
          do: run

    if dropped == [] do
      fresh
    else
      ids = Enum.map(dropped, & &1["id"])
      rows = StreamState.rows(state, kinds: ["message"], cold_runs: ids)
      cleared = for row <- rows, clear?(row), into: MapSet.new(), do: run_of(row)
      fresh ++ Enum.filter(dropped, &(&1["id"] in cleared))
    end
  end

  @doc """
  What a native fork made at run `ordinal` of the thread is to be handed beside the
  conversation it copies, the one the provider thread `id` has: nil when that holds all the
  thread shows by then, as it does unless a command the user sent alone (`/compact`) opened
  it, or ran in it after another provider's turns (#3812). Kept with the fork, whose copy of
  the thread does not say: the conversation held it `through` a run, and the `imported`
  messages or not. It answered its own runs, but for those `lostBefore` one to a `/clear`
  since taken back.
  """
  @spec source_held(StreamState.t(), String.t(), number) :: map | nil
  def source_held(state, id, ordinal) do
    provider_thread = StreamState.get(state, "provider-thread")[id]
    clears = for clear <- rewound_clears(state), clear["ordinal"] <= ordinal, do: clear

    # Instances on one Claude home share a conversation (`holds_none?/4`).
    held =
      state
      |> StreamState.list("provider-thread")
      |> Enum.filter(&(&1["nativeThreadRef"] == provider_thread["nativeThreadRef"]))
      |> Enum.map(&held_by(state, &1, ordinal, clears))
      |> Enum.max_by(&{&1["through"], &1["imported"]})

    owner = owner(id, thread(state)["id"], held)

    if held["through"] < ordinal and
         (missed(state, owner, ordinal + 1, held["through"]) != nil or
            (not held["imported"] and imported(state, ordinal + 1, nil, @max_chars) != nil)),
       do: held
  end

  defp held_by(state, provider_thread, ordinal, clears) do
    {sent, began} = conversation(state, provider_thread)
    sent = for run <- sent, run["startedAt"] != nil, run["ordinal"] <= ordinal, do: run
    lost = for clear <- clears, clear in sent, do: clear["ordinal"]
    base = base(state, provider_thread, clears) || 0
    through = place(state, sent, clears, base, false)

    %{
      "through" => through,
      "lostBefore" => Enum.max([began | lost]),
      "imported" => through > 0 or (lost == [] and own_session?(provider_thread))
    }
  end

  # The provider thread of a fork's source, as `source_held/3` says its conversation is.
  defp owner(id, thread, held),
    do: %{
      "id" => id,
      "appThreadId" => thread,
      "lastRunOrdinal" => held["through"],
      lost_before: held["lostBefore"],
      imported: held["imported"]
    }

  defp native_fork?(fork),
    do: fork != nil and not is_map_key(fork, :error) and not is_map_key(fork, :carried)

  # The source's provider thread when the conversation that native fork `transfer` copies lacks
  # some of the thread, nil when it lacks nothing. A copied `/clear` that a rewind took back
  # before the fork is made (again) emptied it (#3754): nothing before counts as held, as
  # for a fork already made (`base/3`).
  defp owed(state, transfer, ids, ordinal, clears) do
    point = StreamState.get(state, "run")[transfer["sourcePoint"]["runId"]] || %{}
    through = point["ordinal"] || ordinal - 1

    held =
      if Enum.any?(clears, &(&1["ordinal"] <= through)),
        do: %{"through" => 0, "lostBefore" => ordinal, "imported" => false},
        else: transfer["sourceHeld"]

    held && owner(point["providerThreadId"], ids.thread, held)
  end

  # The provider thread's runs that were sent to the conversation it has now, newest
  # first, and the run that began it (0 for the thread's first). A rewind of its own
  # dropped its later runs from the conversation too, with all that was sent after the
  # first of them; one of another provider's only from the thread. A run sent nothing (a
  # wake, a command) says nothing of what it holds; one that never started did not move
  # it, but may be where the thread says it stands.
  defp conversation(state, provider_thread) do
    runs = StreamState.list(state, "run")
    sent? = &(sent?(&1) and not unread?(state, &1))

    # A rewind goes back in the conversation the last run it drops was sent to.
    own_rewinds =
      for {at, dropped} <- runs |> Enum.filter(&rewound?/1) |> Enum.group_by(& &1["completedAt"]),
          latest = dropped |> Enum.filter(sent?) |> Enum.max_by(& &1["ordinal"], fn -> nil end),
          latest["providerThreadId"] == provider_thread["id"],
          do: {at, first_began(dropped, provider_thread)}

    dropped? = fn run ->
      Enum.any?(own_rewinds, fn {at, first} ->
        run["completedAt"] == at or (run["completedAt"] < at and run["ordinal"] > first)
      end)
    end

    {dropped, kept} =
      runs
      |> Enum.filter(&(&1["providerThreadId"] == provider_thread["id"]))
      |> Enum.split_with(&(rewound?(&1) and dropped?.(&1)))

    # With its first run dropped, the conversation is the one from before it again. A Codex
    # one is where `Rollback` says: rewound to its start it is the same one, emptied.
    since = provider_thread["nativeSinceRunOrdinal"] || 0
    resumed? = provider_thread["driver"] != "codex"
    began = if resumed? and Enum.any?(dropped, &(&1["ordinal"] == since)), do: 0, else: since

    sent =
      kept
      |> Enum.filter(&(&1["ordinal"] >= began and &1["sentTokens"] != 0 and sent?.(&1)))
      |> Enum.sort_by(& &1["ordinal"], :desc)

    {sent, began}
  end

  # The first of the runs a rewind dropped that the provider thread began a turn in: any
  # number is less than an atom, so none cuts nothing.
  defp first_began(dropped, provider_thread) do
    dropped
    |> Enum.filter(&(&1["providerThreadId"] == provider_thread["id"] and &1["startedAt"] != nil))
    |> Enum.map(& &1["ordinal"])
    |> Enum.min(fn -> :none end)
  end

  # Not one refused, or cancelled from the queue.
  defp sent?(run),
    do:
      (run["status"] == "rolled_back" or finished?(run)) and run["refused"] != true and
        (run["startedAt"] || run["sentTokens"]) != nil

  # Whether run `run` surely ended before its agent got its message (hal-c2#4060): its end
  # recorded so (`unsent`, `TurnWriter`), or it failed or was interrupted without the start
  # that its runtime records before it sends the prompt, as an MC from before the field
  # left it.
  defp unread?(_state, %{"unsent" => true}), do: true

  defp unread?(state, %{"status" => status, "startedAt" => nil} = run)
       when status in ["interrupted", "failed"],
       do: ContinuationRetry.records_first?(ran_by(state, run))

  defp unread?(_state, _run), do: false

  # What ran run `run`: its driver, or for one a fork copied the account's id.
  defp ran_by(state, run) do
    provider_thread = StreamState.get(state, "provider-thread")[run["providerThreadId"]] || %{}
    provider_thread["driver"] || run["driver"] || run["providerInstanceId"]
  end

  # Whether an unread run's message gets to the agent some other way. It was asked again
  # (`asked_again/3`), the provider knows of its own wake, or it brought news of delegated
  # tasks that is owed again: all that an interrupted run brought
  # (`Delegation.unheard/2`), but of one that failed only what the run says
  # (`Delegation.returned/3`).
  defp told_elsewhere?(state, run) do
    unread?(state, run) and
      (asked_again?(state, run) or
         case StreamState.fetch(state, "message", run["userMessageId"]) do
           %{"providerWake" => true} -> true
           %{"delegatedCompletion" => %{}} -> news_owed?(run)
           %{"id" => "message:delegate-held:" <> _} -> news_owed?(run)
           _ -> false
         end)
  end

  defp news_owed?(run), do: run["status"] == "interrupted" or run["newsOwed"] == true

  # One that was refused itself asked nobody.
  defp asked_again?(state, %{"askedAgainByRunId" => again}),
    do: StreamState.fetch(state, "run", again)["refused"] != true

  defp asked_again?(_state, _run), do: false

  @doc """
  The changes that record that run `by` asks again what run `run_id` was asked, which its
  agent never got (`HalC2.Orchestration.ContinuationRetry`), so that nobody is handed the
  first one's message besides. None without a `run_id`.
  """
  def asked_again(_state, nil, _by), do: []

  def asked_again(state, run_id, by),
    do: [Orchestration.upsert(state, "run", run_id, &Map.put(&1, "askedAgainByRunId", by))]

  # What the next agent is told of a run whose message nobody read, nil for any other: who
  # stopped it, so that the message does not read as a fresh order beside the new one. An
  # MC before the request recorded whose it was named only an agent's (`stoppedBy`).
  defp unread(state, run) do
    request =
      StreamState.get(state, "turn-item")["turn-item:run:#{run["id"]}:signal:interrupt-request"]

    cond do
      not unread?(state, run) ->
        nil

      run["steeredByRunId"] != nil ->
        "cut off for the next message, and its agent never got this one"

      request != nil and Map.get(request, "stopDelegated", request["stoppedBy"] != "agent") ->
        "the user stopped this run, and its agent never got this message: " <>
          "it is not a request to act on now"

      run["status"] == "failed" ->
        "failed before it began: its agent never got this message"

      true ->
        "interrupted before it began: its agent never got this message"
    end
  end

  defp rewound?(run), do: run["status"] == "rolled_back" and run["completedAt"] != nil

  # Same provider instance: the run forks the source's native thread at the fork point.
  # Another instance of the driver keeps its sessions in another home, so it gets the
  # history instead.
  defp resolve_fork(state, transfer, ids, ordinal, at) do
    {driver, run_id} = {Orchestration.Entities.driver(ids), ids.run}
    instance = Orchestration.Entities.instance(ids)
    point = transfer["sourcePoint"]
    thread_ref = point["providerThreadRef"]
    turn_ref = point["providerTurnRef"]

    # An ACP agent's driver is its instance's id.
    kind = if driver in @native_forks, do: driver, else: HalC2.Acp.driver(driver)

    # A source that is running has a live provider session: forking it natively fails
    # (Claude, OpenCode) or copies the run in flight (Codex), so the fork starts from
    # the transcript instead (upstream #26901). Pi forks a copy of the session file
    # and cuts it before the run in flight (upstream #23052), so it keeps its
    # native fork. Checked when the fork first runs.
    native? =
      kind in @native_forks and thread_ref != nil and thread_ref["driver"] == driver and
        (transfer["sourceProviderInstanceId"] || driver) == instance and
        (kind == "pi" or not source_running?(transfer["sourceThreadId"]))

    boundary =
      if native? and driver in ~w(codex claudeAgent) do
        fork_boundary(HalC2.Streams.state(transfer["sourceThreadId"]), point, driver)
      end

    # OpenCode 2 names no turns, but copies a session whole.
    whole? =
      native? and kind == "opencode" and latest_run?(transfer["sourceThreadId"], point["runId"])

    # A boundary the source's recorded turns cannot confirm (:unknown) falls
    # back to the transfer's own turn ref, and without one to the transcript:
    # forking the whole conversation would carry turns past the fork point.
    native_branch? =
      native? and
        (whole? or match?({:native, _turn}, boundary) or
           match?({:trim, _count, _before}, boundary) or
           (boundary in [nil, :unknown] and turn_ref != nil and
              (driver not in ~w(codex claudeAgent) or turn_ref["nativeId"] != nil) and
              not (kind == "opencode" and unnamed_next?(transfer["sourceThreadId"], turn_ref))))

    cond do
      match?({:error, _message}, boundary) ->
        {:error, message} = boundary

        failed =
          Orchestration.upsert(state, "context-transfer", transfer["id"], fn entity ->
            Map.merge(entity, %{
              "status" => "failed",
              "error" => message,
              "targetRunId" => run_id,
              "updatedAt" => at
            })
          end)

        {%{error: message}, nil, [failed]}

      native_branch? ->
        settled =
          settle(state, transfer, run_id, at, %{
            "status" => "consumed",
            "resolution" => %{"strategy" => "native_fork", "providerThreadRef" => thread_ref}
          })

        fork =
          case boundary do
            {:native, native_turn} ->
              %{thread: thread_ref["nativeId"], turn: native_turn}

            {:trim, count, before} when count > 0 ->
              %{thread: thread_ref["nativeId"], turn: nil, trim: count, before: before}

            {:trim, _count, _before} ->
              %{thread: thread_ref["nativeId"], turn: nil}

            # No provider turns are recorded for the source (a thread from
            # before they were, say): the transfer's own refs are all there is.
            _unknown_or_other_driver ->
              %{thread: thread_ref["nativeId"], turn: turn_ref && turn_ref["nativeId"]}
          end

        fork =
          if kind in ~w(pi opencode) and turn_ref != nil,
            do:
              Map.merge(
                fork,
                next_turn(HalC2.Streams.state(transfer["sourceThreadId"]), turn_ref)
              ),
            else: fork

        source = source_thread(transfer, thread_ref)

        fork =
          if kind == "opencode",
            do:
              Map.put(fork, :whole, %{
                thread: transfer["sourceThreadId"],
                run: point["runId"],
                cwd: get_in(source, ["nativeMetadata", "sessionCwd"])
              }),
            else: fork

        # The fork continues the source's conversation, so it runs with the tools plugins
        # turned off as that conversation started (`HalC2.Orchestration.RunShape`).
        shape = source["pluginShape"]
        {if(shape, do: Map.put(fork, :shape, shape), else: fork), nil, [settled]}

      true ->
        history = transcript(state, ordinal, 0, max_chars())
        {nil, history, from_transcript(state, transfer, ids, ordinal, history, at)}
    end
  end

  # The fork goes on from the thread's history, which the timeline shows.
  defp from_transcript(state, transfer, ids, ordinal, history, at) do
    id = "context-handoff:#{transfer["id"]}"

    [
      settle(state, transfer, ids.run, at, %{
        "status" => "consumed",
        "resolution" => %{"strategy" => "portable_context", "contextHandoffId" => id}
      }),
      handoff(id, transfer, ids, {1, ordinal - 1}, "full_thread_summary", history, at)
    ]
  end

  @doc """
  Whether nothing ran in thread `source_id` after its run `run_id`, not even a run rolled
  back since: what a whole copy of the source's session stands for.
  """
  @spec latest_run?(String.t(), String.t()) :: boolean
  def latest_run?(source_id, run_id) do
    runs = source_id |> HalC2.Streams.state() |> StreamState.list("run")
    run = Enum.find(runs, &(&1["id"] == run_id))
    run != nil and Enum.all?(runs, &(&1["ordinal"] <= run["ordinal"]))
  end

  defp source_running?(source_id),
    do:
      source_id
      |> HalC2.Streams.state()
      |> StreamState.list("run")
      |> Enum.any?(&(&1["status"] in ~w(preparing starting running waiting)))

  # The source's provider thread that holds the conversation `thread_ref`.
  defp source_thread(transfer, thread_ref) do
    transfer["sourceThreadId"]
    |> HalC2.Streams.state()
    |> StreamState.list("provider-thread")
    |> Enum.find(%{}, &(&1["nativeThreadRef"] == thread_ref))
  end

  @doc """
  Where a Codex or Claude native fork at `point` (a transfer's source point)
  cuts its source's conversation, from the provider turns the MC recorded for
  the source: `{:native, turn}` cuts after that native turn,
  `{:trim, count, before}` forks the whole conversation and drops the
  `count` turns from the copy, cutting before the native turn `before` where
  the provider can (Codex, whose selected turn predates native turn
  references), `:unknown` when no
  provider turns are recorded at all, and `{:error, message}` when the fork
  point cannot be honoured — the turn is not in the provider thread's turns,
  or (Claude) no message position was recorded for it while later turns exist.
  """
  def fork_boundary(source, point, driver) do
    turns = StreamState.list(source, "provider-turn")

    attempts =
      for attempt <- StreamState.list(source, "run-attempt"),
          attempt["runId"] == point["runId"],
          into: MapSet.new(),
          do: attempt["id"]

    boundary = Enum.find(turns, &MapSet.member?(attempts, &1["runAttemptId"]))

    label = if driver == "codex", do: "Codex", else: "Claude"

    cond do
      turns == [] ->
        :unknown

      boundary == nil ->
        {:error,
         "Cannot fork #{label} thread from that turn: the source turn was not found in the provider's conversation."}

      true ->
        native = get_in(boundary, ["nativeTurnRef", "nativeId"])

        run_status = turn_run_status(source)

        after_boundary =
          turns
          |> Enum.filter(fn turn ->
            turn["providerThreadId"] == boundary["providerThreadId"] and
              turn["ordinal"] > boundary["ordinal"] and turn["status"] in @finished and
              run_status.(turn) in [nil | @finished]
          end)
          |> Enum.sort_by(& &1["ordinal"])

        # The first turn still in the conversation after the boundary: where
        # a paginated copy is cut (`thread/revert`), as a rewind cuts there.
        before = get_in(List.first(after_boundary) || %{}, ["nativeTurnRef", "nativeId"])

        cond do
          is_binary(native) and native != "" and
              not (driver == "claudeAgent" and String.starts_with?(native, "turn:")) ->
            {:native, native}

          driver == "codex" or after_boundary == [] ->
            {:trim, length(after_boundary), before}

          true ->
            {:error,
             "Cannot fork Claude thread from that turn: no message position was recorded for that turn."}
        end
    end
  end

  # The status of the run each provider turn belongs to. Turns of runs the source has
  # since rolled back are no longer in the provider's conversation, though their
  # provider turns stay completed: no fork cuts at or counts them.
  defp turn_run_status(source) do
    attempt_run = Map.new(StreamState.list(source, "run-attempt"), &{&1["id"], &1["runId"]})
    run_status = Map.new(StreamState.list(source, "run"), &{&1["id"], &1["status"]})
    &run_status[attempt_run[&1["runAttemptId"]]]
  end

  @doc """
  Where a Pi or OpenCode native fork cuts `source` (the source thread's state), which
  forks a session before an entry: `before` is the user message of the source's turn
  after the fork point `turn_ref`, nil when the fork point is the source's latest turn
  still in its conversation. `head` is the session's last entry when the fork point
  settled, so a runtime can find a next turn the source has not recorded yet. A turn of
  a run the source has since rolled back is not in the session, so it is no cut.
  """
  def next_turn(source, turn_ref) do
    case Enum.find(StreamState.list(source, "provider-turn"), &names?(&1, turn_ref)) do
      nil ->
        %{before: nil}

      point ->
        next = source |> turns_after(point) |> Enum.find(&(&1["nativeTurnRef"] != nil))

        %{
          before: get_in(next || %{}, ["nativeTurnRef", "nativeId"]),
          head: get_in(point, ["nativeHeadRef", "nativeId"])
        }
    end
  end

  # Whether the turn after `turn_ref` ran without its message's id being recorded, as every
  # turn on OpenCode 2 does: a cut at a later one would keep it in the fork.
  defp unnamed_next?(source_id, turn_ref) do
    source = HalC2.Streams.state(source_id)
    point = Enum.find(StreamState.list(source, "provider-turn"), &names?(&1, turn_ref))

    case point && turns_after(source, point) do
      [next | _] -> get_in(next, ["nativeTurnRef", "nativeId"]) == nil
      _ -> false
    end
  end

  defp names?(turn, turn_ref),
    do: get_in(turn, ["nativeTurnRef", "nativeId"]) == turn_ref["nativeId"]

  # The turns after `point` still in its conversation, in order.
  defp turns_after(source, point) do
    run_status = turn_run_status(source)

    source
    |> StreamState.list("provider-turn")
    |> Enum.filter(
      &(&1["providerThreadId"] == point["providerThreadId"] and
          &1["ordinal"] > point["ordinal"] and run_status.(&1) != "rolled_back")
    )
    |> Enum.sort_by(& &1["ordinal"])
  end

  # A merge-back brings the fork's work since the fork point, read from the fork, in
  # `max_chars`. One waits at most (`HalC2.Orchestration.Fork.refusal/3`), but in a thread
  # from before a lost one was counted as waiting: then they share it.
  defp merge_backs(state, merges, ids, at, max_chars) do
    max_chars = div(max_chars, max(length(merges), 1))

    {texts, changes} =
      merges
      |> Enum.with_index(1)
      |> Enum.map(fn {transfer, nth} ->
        handoff_id = "context-handoff:#{transfer["id"]}"

        case fork_work(transfer, max_chars) do
          {:rewound, title} ->
            {nil, withdrawn(state, transfer, handoff_id, title, ids, at, nth)}

          # A fork that is gone since a run took this first is read as that run was to get it.
          {:gone, range} ->
            text = taken(state, handoff_id, max_chars)
            {text, brought(state, transfer, handoff_id, range, text, ids, at)}

          {text, range} ->
            {text, brought(state, transfer, handoff_id, range, text, ids, at)}
        end
      end)
      |> Enum.unzip()

    {texts |> Enum.reject(&is_nil/1) |> Enum.join("\n\n"), Enum.concat(changes)}
  end

  # The work `transfer` stands for, as its fork has it now, and the runs it covers:
  # `:gone` for the work when the fork no longer has them. `{:rewound, title}` when the
  # fork was taken back past all of it, so there is none to bring any more.
  defp fork_work(%{"sourceThreadId" => fork_id} = transfer, max_chars) do
    HalC2.Streams.read(fork_id, fn fork ->
      runs = StreamState.get(fork, "run")
      last = runs[transfer["sourcePoint"]["runId"]]
      to = last["ordinal"] || 0
      from = get_in(runs, [get_in(transfer, ["basePoint", "runId"]), "ordinal"]) || 0
      # What a side chat was told of its parent, the parent knows.
      text = transcript(fork, to + 1, from, max_chars, beside: false)
      title = get_in(StreamState.get(fork, "thread"), [fork_id, "title"]) || fork_id

      cond do
        text != nil -> {"From the fork \"#{title}\":\n\n#{text}", {from + 1, to}}
        last == nil -> {:gone, {from + 1, to}}
        Enum.any?(runs, &rolled_back_in?(&1, from, to)) -> {:rewound, title}
        true -> {nil, {from + 1, to}}
      end
    end)
  end

  defp rolled_back_in?({_id, run}, from, to),
    do: run["ordinal"] in (from + 1)..to//1 and run["status"] == "rolled_back"

  defp brought(state, transfer, handoff_id, range, text, ids, at) do
    [
      settle(state, transfer, ids.run, at, %{
        "status" => "consumed",
        "resolution" => %{"strategy" => "portable_context", "contextHandoffId" => handoff_id}
      }),
      handoff(handoff_id, transfer, ids, range, "fork_delta_summary", text, at)
    ]
  end

  # A merge whose work the fork took back is over: no run waits for it, the thread's next
  # merge from the fork starts where it did, and the run that would have brought it says
  # so. What an earlier run was to hand over of it is told to nobody after this.
  defp withdrawn(state, transfer, handoff_id, title, ids, at, nth) do
    message =
      "The fork \"#{title}\" was rewound past the work waiting to be merged back, so the " <>
        "agent was not given it. Merge the fork back again to bring what it has now."

    ended =
      Orchestration.upsert(state, "context-transfer", transfer["id"], fn entity ->
        Map.merge(entity, %{
          "status" => "failed",
          "error" => message,
          "targetRunId" => ids.run,
          "updatedAt" => at,
          "consumedAt" => nil
        })
      end)

    kept =
      if StreamState.get(state, "context-handoff")[handoff_id],
        do:
          Orchestration.upsert(state, "context-handoff", handoff_id, fn entity ->
            Map.merge(entity, %{
              "status" => "superseded",
              "summaryText" => "",
              "updatedAt" => at
            })
          end)

    id = "turn-item:merge-back-withdrawn:#{transfer["id"]}"

    # After the message that starts the run, which takes the next place.
    notice =
      Entities.turn_item(
        Map.put_new(ids, :root_node, nil),
        id,
        "system_notice",
        Orchestration.next_ordinal(state) + nth,
        "completed",
        at,
        %{"title" => "Fork not merged back", "message" => message, "level" => "error"}
      )

    Enum.reject([ended, kept, Orchestration.create("turn-item", id, notice)], &is_nil/1)
  end

  defp taken(state, handoff_id, max_chars) do
    case StreamState.get(state, "context-handoff")[handoff_id] do
      %{"summaryText" => text} when text not in [nil, ""] -> clip(text, max_chars)
      _ -> nil
    end
  end

  # What each of `runs` was given with its message, by its id, as its agent got it: what was
  # merged back into it (`:merged`), and what a side chat was told of its parent (`:beside`).
  # One whose agent never got it is no part of the run: the merge waits (`merges_waiting/2`).
  defp given_with(state, runs) do
    runs = for run <- runs, not unread?(state, run), into: MapSet.new(), do: run["id"]

    for %{"targetRunId" => run, "summaryText" => text} = handoff <-
          StreamState.list(state, "context-handoff"),
        kind = given(handoff),
        run in runs and text not in [nil, ""],
        do: {run, {kind, text}}
  end

  # Imported history is a `manual_context` too, and is told with the messages it came with.
  defp given(%{"strategy" => "fork_delta_summary"}), do: :merged
  defp given(handoff), do: if(SideChat.handoff?(handoff), do: :beside)

  # The whole thread before run `ordinal`, as a new conversation takes it, from the
  # provider threads that ran it.
  defp summary(state, ids, ordinal, text, at) do
    id = "context-handoff:#{ids.run}"

    from =
      state
      |> StreamState.list("run")
      |> Enum.filter(&(&1["ordinal"] < ordinal and finished?(&1)))
      |> Enum.map(& &1["providerThreadId"])
      |> Enum.reject(&(&1 in [nil, ids.provider_thread]))
      |> Enum.uniq()

    Orchestration.create("context-handoff", id, %{
      "id" => id,
      "transferId" => nil,
      "threadId" => ids.thread,
      "targetRunId" => ids.run,
      "fromProviderThreadIds" => from,
      "toProviderThreadId" => ids.provider_thread,
      "coveredRunOrdinals" => %{"from" => 1, "to" => max(ordinal - 1, 1)},
      "strategy" => "full_thread_summary",
      "status" => "ready",
      "summaryMessageId" => nil,
      "summaryText" => text,
      "createdByProviderInstanceId" => nil,
      "createdAt" => at,
      "updatedAt" => at
    })
  end

  # The timeline's mark that the run's agent goes on from the thread's history (a
  # `handoff` turn item), for the first of `handoffs` that brings it any of other
  # conversations; nil for messages of its own that never reached it. A run has one,
  # whatever it is handed. It has the place of the message that starts the run, which it
  # is shown above: clients order the items of one place by their ids.
  defp mark(state, ids, handoffs, run_on, at) do
    brings? = fn handoff ->
      handoff["strategy"] != "delta_since_target_last_seen" or
        handoff["fromProviderThreadIds"] -- [ids.provider_thread, handoff["toProviderThreadId"]] !=
          []
    end

    handoff =
      Enum.find_value(handoffs, fn {_kind, _id, %{"s" => handoff}} ->
        if brings?.(handoff), do: handoff
      end)

    if handoff do
      ran_on = handed_from(state, handoff)
      message = StreamState.get(state, "turn-item")["turn-item:user:#{ids[:message]}"]

      item =
        Entities.turn_item(
          Map.put_new(ids, :root_node, nil),
          mark_id(ids.run),
          "handoff",
          message["ordinal"] || Orchestration.next_ordinal(state),
          "completed",
          at,
          %{
            "contextHandoffId" => handoff["id"],
            "fromProviderThreadIds" => handoff["fromProviderThreadIds"],
            "toProviderThreadId" => ids.provider_thread,
            "fromProviderInstanceIds" => ran_on |> Enum.map(& &1["instanceId"]) |> Enum.uniq(),
            "toProviderInstanceId" => Entities.instance(ids),
            "fromModelSelections" => ran_on,
            "strategy" => handoff["strategy"]
          }
          |> Map.merge(if(run_on[:model], do: %{"toModel" => run_on.model}, else: %{}))
        )

      Orchestration.create("turn-item", item["id"], item)
    end
  end

  defp mark_id(run_id), do: "turn-item:handoff:#{run_id}"

  @doc "Whether the timeline marks run `run_id` as handed the thread's history."
  @spec marked?(StreamState.t(), String.t()) :: boolean
  def marked?(state, run_id), do: StreamState.get(state, "turn-item")[mark_id(run_id)] != nil

  # What the runs `handoff` covers ran on, oldest first, each model of an account once.
  defp handed_from(state, handoff) do
    %{"from" => from, "to" => to} = handoff["coveredRunOrdinals"]
    threads = handoff["fromProviderThreadIds"]
    delta? = handoff["strategy"] == "delta_since_target_last_seen"

    state
    |> StreamState.list("run")
    |> Enum.filter(
      &(&1["ordinal"] in from..to//1 and finished?(&1) and &1["refused"] != true and
          (not delta? or &1["providerThreadId"] in threads))
    )
    |> Enum.sort_by(& &1["ordinal"])
    |> Enum.map(
      &(&1
        |> SelectionChange.ran_on()
        |> Kernel.||(%{})
        |> Map.take(~w(instanceId model)))
    )
    |> Enum.filter(&match?(%{"instanceId" => "" <> _, "model" => "" <> _}, &1))
    |> Enum.uniq()
  end

  defp handoff(id, transfer, ids, {from, to}, strategy, text, at) do
    Orchestration.create("context-handoff", id, %{
      "id" => id,
      "transferId" => transfer["id"],
      "threadId" => transfer["targetThreadId"],
      "targetRunId" => ids.run,
      "fromProviderThreadIds" => [],
      "toProviderThreadId" => ids.provider_thread,
      "coveredRunOrdinals" => %{"from" => max(from, 1), "to" => max(to, max(from, 1))},
      "strategy" => strategy,
      "status" => "ready",
      "summaryMessageId" => nil,
      "summaryText" => text || "",
      "createdByProviderInstanceId" => nil,
      "createdAt" => at,
      "updatedAt" => at
    })
  end

  defp settle(state, transfer, run_id, at, fields) do
    Orchestration.upsert(state, "context-transfer", transfer["id"], fn entity ->
      Map.merge(
        entity,
        Map.merge(fields, %{"targetRunId" => run_id, "updatedAt" => at, "consumedAt" => at})
      )
    end)
  end

  @doc """
  The history of the runs before `ordinal` that finished, as `history/2` gives it; nil
  when there is none.

  With `running: true` a run still running counts too, with what it has finished so
  far, for a reader (the PR description writer) that works inside the turn it describes.
  With `captured: false` a message's context references read as their markers alone,
  without what they captured (a terminal's output, a review comment), for a reader whose
  words are published and which is told the history is the thread's own work.

  The history starts after the latest native `/clear` (`cleared?/2`), as the provider's
  own session does after it: a conversation the user cleared is not handed back (#3397).
  It starts with the latest run that started a fresh session, whose own message it keeps.
  With `cleared: true` it reaches back past both, for a reader of the thread's work (the
  PR description writer), which neither undid.
  """
  def transcript(state, ordinal, after_ordinal \\ 0, max_chars \\ @max_chars, opts \\ []) do
    running? = opts[:running] == true
    captured? = Keyword.get(opts, :captured, true)

    keep = %{
      captured?: captured?,
      cleared?: Keyword.get(opts, :cleared, false),
      given: if(Keyword.get(opts, :beside, true), do: [:merged, :beside], else: [:merged])
    }

    transcript_of(state, ordinal, after_ordinal, max_chars, keep, fn run ->
      finished?(run) or (running? and run["status"] == "running")
    end)
  end

  # The transcript of the runs between `after_ordinal` and `ordinal` that
  # `provider_thread`'s conversation may not hold: all but its own that completed (a
  # wake's, say), which it answered itself, unless it lost them since (`held/3`).
  defp missed(state, provider_thread, ordinal, after_ordinal) do
    own = provider_thread["id"]

    keep = %{captured?: true, cleared?: false, given: [:merged, :beside]}

    transcript_of(state, ordinal, after_ordinal, max_chars(), keep, fn run ->
      finished?(run) and
        (run["providerThreadId"] != own or run["status"] != "completed" or
           lost?(provider_thread, run))
    end)
  end

  # Whether the run ended with something to tell. The MC's own runs are only ever
  # `cancelled` from the queue or while they are prepared, before any agent read them; an
  # imported one can have been cancelled by its provider halfway (Upstream #34016).
  defp finished?(%{"status" => "cancelled"} = run), do: run["startedAt"] != nil
  defp finished?(run), do: run["status"] in @finished

  # A run's user message comes before what the agent did, whatever the timestamps, a
  # command before the answer that reports it, and the files it changed last.
  @order %{user: 0, agent: 0, notice: 0, answer: 1, command: 1, assistant: 2, files: 3}

  # A run refused before it reached a provider (`plan/6`'s refusal) was said to no one,
  # and a run a rewind dropped (`rolled_back`) is not part of the conversation. Unless
  # `keep.cleared?`, neither is a run up to the latest native `/clear`, or one before the
  # latest fresh session.
  defp transcript_of(state, ordinal, after_ordinal, max_chars, keep, keep?) do
    after_ordinal =
      if keep.cleared?,
        do: after_ordinal,
        else: max(after_ordinal, fresh_from(state, ordinal) - 1)

    runs =
      state
      |> StreamState.list("run")
      |> Enum.filter(
        &(&1["ordinal"] < ordinal and &1["ordinal"] > after_ordinal and
            &1["refused"] != true and keep?.(&1) and not told_elsewhere?(state, &1))
      )
      |> Enum.sort_by(& &1["ordinal"])

    # Older runs' entities are read from disk a page at a time, keeping only entries.
    {entries, clears} =
      state
      |> StreamState.run_rows(Enum.map(runs, & &1["id"]))
      |> Enum.flat_map_reduce(MapSet.new(), fn row, clears ->
        {entry(row, keep.captured?),
         if(clear?(row), do: MapSet.put(clears, run_of(row)), else: clears)}
      end)

    entries =
      entries
      |> Enum.sort_by(fn {_run, at, kind, _value} -> {at, @order[kind]} end)
      |> Enum.group_by(&elem(&1, 0), fn {_run, _at, kind, value} -> {kind, value} end)

    # What was published says nothing of where the work was done (`keep.captured?`).
    given =
      if keep.captured?,
        do:
          for(
            {run, {kind, _text} = text} <- given_with(state, runs),
            kind in keep.given,
            do: {run, text}
          )
          |> Enum.group_by(&elem(&1, 0), &elem(&1, 1)),
        else: %{}

    since =
      if keep.cleared?,
        do: after_ordinal,
        else:
          runs
          |> Enum.filter(&(MapSet.member?(clears, &1["id"]) and cleared?(state, &1)))
          |> Enum.reduce(after_ordinal, &max(&1["ordinal"], &2))

    folders = folders(state)

    runs
    |> Enum.filter(&(&1["ordinal"] > since))
    |> Enum.map(fn run ->
      {files, entries} =
        entries |> Map.get(run["id"], []) |> Enum.split_with(&match?({:files, _}, &1))

      %{
        ordinal: run["ordinal"],
        provider: run["providerInstanceId"],
        status: unread(state, run) || run["status"],
        entries: with_given(entries, given[run["id"]]),
        files: files |> Enum.flat_map(&elem(&1, 1)) |> changed(folders)
      }
    end)
    |> Enum.reject(&(&1.entries == [] and &1.files == []))
    |> history(max_chars)
  end

  # The work merged into a run came with the message that opened it, as what a side chat is
  # told of its parent did.
  defp with_given(entries, nil), do: entries

  defp with_given(entries, texts) do
    {opener, rest} = Enum.split(entries, 1)
    merged = for {:merged, text} <- texts, do: text
    merged = if merged == [], do: [], else: [merged_work(Enum.join(merged, "\n\n"))]
    beside = for {:beside, text} <- texts, do: text
    opener ++ [{:merged, Enum.join(beside ++ merged, "\n\n")} | rest]
  end

  # A row's part of the history as `{run, at, kind, value}`, if it has one. A bare
  # `/compact` or `/logout` the user sent was an instruction to the provider of its
  # day, not conversation: the next provider is not handed it, so a refused
  # `/compact` leaves the thread with nothing to compact. So was a goal control
  # (`/goal` alone, or with clear, pause or resume).
  defp entry({"message", _, message}, captured?) do
    if maintenance?(message), do: [], else: message_entry(message, captured?)
  end

  defp entry(row, _captured?), do: entry(row)

  # A user's bare `/clear`, which Claude runs as its own command: the conversation goes on
  # in a new session holding none of what came before (Upstream #35054).
  defp clear?({"message", _, %{"role" => "user", "text" => text}}) when is_binary(text),
    do: String.trim(text) == "/clear"

  defp clear?(_row), do: false

  defp run_of({_kind, _id, entity}), do: entity["runId"]

  # Whether run `run`, which the user sent a bare `/clear`, cleared its conversation: a
  # Claude one that completed did. The other providers have no native clear the MC
  # knows of: Codex's app server sends the text to the model, and an ACP agent or Pi
  # that ran one could not say it went on in a new session, so their conversation
  # still holds what came before. A fork has no provider thread of its copied runs, which
  # say themselves what ran them (`Fork`); forks made before they did have only the
  # account's id, which for one of the user's own says nothing.
  defp cleared?(state, %{"status" => "completed"} = run),
    do: ran_by(state, run) == "claudeAgent"

  defp cleared?(_state, _run), do: false

  defp entry({"turn-item", _, %{"type" => "command_execution", "input" => input} = item})
       when is_binary(input) do
    if item["status"] in ~w(completed failed interrupted),
      do: [{item["runId"], item["startedAt"] || "", :command, command(item)}],
      else: []
  end

  # How the user answered the agent's questions is the user's word, as a message is.
  defp entry(
         {"turn-item", _,
          %{"type" => "user_input_request", "questionAnswer" => %{"answers" => answers}} = item}
       )
       when is_map(answers) and map_size(answers) > 0 do
    asked = Enum.flat_map(item["questions"] || [], &[&1["id"], &1["question"]])

    place = fn {question, _answer} ->
      Enum.find_index(asked, &(&1 == question)) || length(asked)
    end

    text =
      answers
      |> Enum.sort_by(&{place.(&1), elem(&1, 0)})
      |> Enum.map_join("\n", fn {question, answer} ->
        "Asked: #{question_text(item, question)}\nAnswered: #{answer_text(answer)}"
      end)

    at = item["completedAt"] || item["updatedAt"] || item["startedAt"] || ""
    [{item["runId"], at, :answer, text}]
  end

  # What a run changed, as its checkpoint found it.
  defp entry({"turn-item", _, %{"type" => "checkpoint", "files" => [_ | _] = files} = item}),
    do: [{item["runId"], item["completedAt"] || item["startedAt"] || "", :files, files}]

  # A change its agent reported without listing what changed: all it says is the name.
  defp entry({"turn-item", _, %{"type" => "file_change", "fileName" => name} = item})
       when is_binary(name) and name != "" do
    if item["status"] == "completed" and item["changes"] in [nil, []],
      do: [
        {item["runId"], item["startedAt"] || "", :files, [%{"path" => name, "reported" => true}]}
      ],
      else: []
  end

  defp entry(_row), do: []

  # The folders the thread's turns are known to have worked in, a folder within another
  # before it.
  defp folders(state) do
    (StreamState.list(state, "checkpoint-scope") ++ StreamState.list(state, "provider-session"))
    |> Enum.map(& &1["cwd"])
    |> Enum.filter(&(is_binary(&1) and Path.type(&1) == :absolute))
    |> Enum.uniq()
    |> Enum.sort_by(&byte_size/1, :desc)
  end

  # The files a run's checkpoint found, then those only its agent named: outside the
  # repository or ignored by it, say. Each once, as first named.
  defp changed(files, folders) do
    {reported, found} = Enum.split_with(files, & &1["reported"])
    paths = MapSet.new(found, & &1["path"])

    found ++
      (reported
       |> Enum.uniq_by(&placed(&1["path"], folders))
       |> Enum.reject(&(placed(&1["path"], folders) in paths)))
  end

  # A path its agent named as a checkpoint writes it: an absolute one from the one of
  # `folders` it is in. In none of them it stays whole, as a path that only ends like one
  # of the checkpoint's can be another file.
  defp placed(name, folders) do
    if Path.type(name) == :absolute do
      Enum.find_value(folders, name, fn folder ->
        within = Path.relative_to(name, folder)
        if Path.type(within) == :relative, do: within
      end)
    else
      Path.relative_to(name, "/")
    end
  end

  defp maintenance?(%{"role" => "user", "text" => text} = message) when is_binary(text),
    do:
      (message["attachments"] || []) == [] and
        (String.downcase(String.trim(text)) in ~w(/compact /logout /goal) or
           Regex.match?(~r{^/goal\s+(clear|pause|resume)$}i, String.trim(text)))

  defp maintenance?(_message), do: false

  # A message the MC sent for the agent (a delegated task's result, a wake) carries a
  # `notification`: it says what happened, and is no one's request. One another
  # thread's agent sent (`HalC2.Mcp`) is that agent's request, said as such. A quote of
  # an earlier reply reads as the words it quotes and the user's comment, not its link.
  defp message_entry(message, captured?) do
    {words, captured} = replayed(message)

    case String.trim(words) do
      "" ->
        []

      words ->
        text = folds(message, words) <> if(captured?, do: captured, else: "")
        [{message["runId"], message["createdAt"] || "", said(message, text)}]
    end
    |> Enum.map(fn {run, at, {kind, value}} -> {run, at, kind, value} end)
  end

  # A message as `{words, captured}`, the envelope of what its references hold ("" for
  # none). A message of only images was read by its provider as the attached-files prompt
  # (`HalC2.ComposerContext.for_provider/3`); the next one reads the same.
  defp replayed(%{"role" => "user"} = message) do
    text = message["text"] || ""
    prompt = HalC2.ComposerContext.for_provider(text, nil, List.wrap(message["attachments"]))

    # Only that prompt is taken: the rest of the text replays as its references read.
    if prompt != HalC2.ComposerContext.for_provider(text, nil),
      do: {prompt, ""},
      else: referenced(text, message["context"])
  end

  defp replayed(message), do: {HalC2.ComposerContext.plain_citations(message["text"] || ""), ""}

  # A user's message as the next agent reads it, as `{words, captured}`: quotes as their
  # words, other references as the markers their provider read, and what each captured
  # cut to a share it can spare.
  defp referenced(text, context),
    do: HalC2.ComposerContext.for_history(text, context, &clip(&1, @max_reference_chars))

  # The other attachments stay behind, but a message folded into a file
  # (`HalC2.Attachments.fold_long_text/3`) is the user's words: its text names the file,
  # and the next agent is told where it is to read the whole of it.
  defp folds(message, text) do
    for file <- HalC2.Attachments.folded_into(text, List.wrap(message["attachments"])),
        path = HalC2.Attachments.path(file),
        reduce: text,
        do: (text -> text <> "\n[#{file["name"]} is at #{path}]")
  end

  defp said(%{"role" => "user", "notification" => %{} = notification}, text) do
    summary = notification["summary"]
    line = if is_binary(summary) and summary != "", do: summary, else: text
    {:notice, %{text: "Notice: #{text}", line: "Notice: #{command_line(line)}"}}
  end

  defp said(%{"role" => "user"} = message, text) do
    if message["createdBy"] == "agent" or message["senderThreadId"] != nil,
      do: {:agent, "Sent by another agent: #{text}"},
      else: {:user, "User: #{text}"}
  end

  defp said(_message, text), do: {:assistant, "Assistant: #{text}"}

  # Answers are keyed by the question's id or its text.
  defp question_text(item, key) do
    question =
      Enum.find_value(item["questions"] || [], key, &(&1["id"] == key && &1["question"]))

    clip(question, @max_question_chars)
  end

  defp answer_text(answer) when is_binary(answer), do: answer
  defp answer_text(answer) when is_list(answer), do: Enum.map_join(answer, ", ", &answer_text/1)
  defp answer_text(answer), do: JSON.encode!(answer)

  defp command(item) do
    output = String.trim(item["output"] || "")

    output =
      if String.length(output) > @max_output_chars,
        do: "... " <> String.slice(output, (4 - @max_output_chars)..-1//1),
        else: output

    ended =
      cond do
        is_integer(item["exitCode"]) -> "Exit code: #{item["exitCode"]}"
        item["status"] == "interrupted" -> "Interrupted before it finished"
        # Only Codex and Pi report an exit code; the others say just that it failed.
        item["status"] == "failed" -> "Failed"
        true -> nil
      end

    %{
      text:
        ["Command: #{item["input"]}", ended, output != "" && output]
        |> Enum.filter(&is_binary/1)
        |> Enum.join("\n"),
      input: item["input"],
      ended: ended || "Finished"
    }
  end

  # What a run did, or was handed as it began, rather than what was said to it.
  @steps [:merged, :command, :assistant]

  @doc """
  The history a provider is handed of `runs`, in at most `max_chars` characters. Each
  run is `%{ordinal, provider, status, entries, files}`, its entries `{kind, value}` in
  the order they happened: `:user` and `:answer` (what the user said, a message and
  answers to the agent's questions), `:agent` (what another agent sent), `:notice`
  (`%{text, line}`, what the MC said happened), `:merged` (what the run was handed of a
  fork's work), `:assistant` and `:command` (`%{text, input, ended}`); `files` are what its
  checkpoint found it changed, and what only its agent reported (`"reported" => true`, a
  path without counts). The message that opened the thread counts as the user's whoever
  sent it.

  Every run is whole, under its heading, when they all fit. Otherwise each run is shown
  at one of four levels, its heading saying which: in full; its newest steps (what was
  said, the files it changed, then its newest commands and messages, after what was
  merged into it, the oldest of them cut to fit); condensed (what was said, the start and
  end of what was merged into it, how each of its commands last ended, the files it changed
  and the agent's final answer); or only what was said. At these
  levels a notice, and what another agent sent once the run was under way, is one
  line, and a message said word for word in an earlier run names that run. Every run
  starts with only what was said, whole.
  The newest run then gets up to half of what is left, in full or its newest steps, as
  that is the work the next agent picks up; the other runs are then condensed, newest
  first, where each fits; what is still left brings them back in full, newest first,
  and then more of the newest run's steps.

  Only when what was said, with room for the newest run's last step, does not fit is
  it cut, each message to a share kept at its start and end with a mark where it was
  cut, giving way in this order: what other agents sent, down to 200 characters; the
  runs with none of the user's words, oldest first; what the user said, down to 500;
  the other runs, oldest first; and then all of it below those shares. The first and
  newest runs stay. A note ahead of the runs says what was condensed, cut or left out;
  in less room than that note takes when every run is left out, there is no history.
  """
  def history([], _max_chars), do: nil

  def history(runs, max_chars) do
    %{runs: runs, levels: levels, dropped: dropped, clip: clip} = select(runs, max_chars)
    shown = for run <- runs, level = levels[run.ordinal], do: render(run, level, clip)

    cond do
      # Whole. A lone run whose words are cut can be in full too, and still has its note.
      clip == nil and dropped == [] and Enum.all?(Map.values(levels), &(&1 == :full)) ->
        Enum.join(shown, "\n\n")

      # Every run left out in less room than the note saying so takes: no history.
      shown == [] and String.length(note(Map.values(levels), dropped, clip)) > max_chars ->
        nil

      true ->
        Enum.join([note(Map.values(levels), dropped, clip) | shown], "\n\n")
    end
  end

  @doc false
  # The runs `history/2` shows (a condensed history says a repeated request once), the
  # level each is shown at, the runs left out and what each part of what the user said
  # is cut to (nil for whole).
  def select(runs, max_chars) do
    runs = founding(runs)
    whole = Map.new(runs, &{&1.ordinal, :full})
    requests = Map.new(runs, &{&1.ordinal, :request})
    budget = max_chars - @note_chars
    once = repeats(runs)

    cond do
      # The last run has no blank line after it.
      cost(runs, whole, nil) - 2 <= max_chars ->
        %{runs: runs, levels: whole, dropped: [], clip: nil}

      # Whole only with room left for the newest run's last step: otherwise squeezing
      # them makes that room, and a bigger budget would show less of its work.
      cost(once, requests, nil) + last_step(List.last(once), :request) <= budget ->
        left = budget - cost(once, requests, nil)
        %{runs: once, levels: upgrade(once, requests, left), dropped: [], clip: nil}

      true ->
        squeezed(runs, budget)
    end
  end

  # What the user said does not fit whole, but the newest run's work is what the next
  # agent picks up: room for its last step, cut as short as is still worth reading, is
  # held back first, and given to its newest steps once the requests are squeezed. What
  # is held shrinks to nothing as the budget nears what the leanest squeeze takes, so
  # holding it never leaves out the first or the newest run.
  defp squeezed(runs, budget) do
    requests = Map.new(runs, &{&1.ordinal, :request})
    newest = List.last(runs)
    leanest = repeats(Enum.uniq([hd(runs), newest]))
    floor = cost(leanest, requests, %{agent: @min_agent, user: @min_request})
    least = last_step(newest, :request)
    held = max(0, min(least, budget - floor))
    %{runs: kept, levels: levels, clip: clip} = result = squeeze(runs, budget - held)

    case List.last(kept) do
      %{ordinal: ordinal} = newest when is_map_key(levels, ordinal) ->
        left = budget - cost(kept, levels, clip)
        {levels, _left} = newest_steps(newest, levels, left, left)
        %{result | levels: levels}

      _ ->
        result
    end
  end

  # The message that opened the thread is its task whoever sent it (a worker's brief
  # from the agent that delegated it), and gives way as what the user said does.
  defp founding([%{entries: [{:agent, text} | entries]} = run | runs]),
    do: [%{run | entries: [{:user, text} | entries]} | runs]

  defp founding(runs), do: runs

  # A request said word for word in an earlier run (a scheduled task's, say) is said
  # once: later runs name the run it was first said in.
  @repeat_chars 100
  defp repeats(runs) do
    {runs, _first} =
      Enum.map_reduce(runs, %{}, fn run, first ->
        {entries, first} =
          Enum.map_reduce(run.entries, first, fn
            {kind, text} = entry, first
            when kind in [:user, :agent] and byte_size(text) > @repeat_chars ->
              case first do
                %{^text => ordinal} ->
                  [label | _] = String.split(text, ": ", parts: 2)
                  {{kind, "#{label}: [the same message as in run #{ordinal}]"}, first}

                _ ->
                  {entry, Map.put(first, text, run.ordinal)}
              end

            entry, first ->
              {entry, first}
          end)

        {%{run | entries: entries}, first}
      end)

    runs
  end

  # What a run's level takes, with the blank line after it.
  defp cost(run, level, clip) when is_map(run), do: String.length(render(run, level, clip)) + 2

  defp cost(runs, levels, clip),
    do: Enum.sum_by(runs, &cost(&1, levels[&1.ordinal], clip))

  defp extra(run, from, to), do: cost(run, to, nil) - cost(run, from, nil)

  # What showing a run's last step, cut as short as is still worth reading, adds to
  # `from`; nothing when it took no steps.
  defp last_step(run, from) do
    if Enum.any?(run.entries, &(elem(&1, 0) in @steps)),
      do: extra(run, from, {:tail, 0, @min_step}),
      else: 0
  end

  defp upgrade(runs, levels, left) do
    [newest | older] = Enum.reverse(runs)
    # Half, but never less than its last step cut as short as is still worth reading.
    least = last_step(newest, levels[newest.ordinal])
    share = if older == [], do: left, else: min(left, max(div(left, 2), least))
    {levels, left} = newest_steps(newest, levels, left, share)
    {levels, left} = raise_each(older, levels, left, :outline)
    {levels, left} = raise_each(older, levels, left, :full)
    {levels, _left} = newest_steps(newest, levels, left, left)
    levels
  end

  # Each run brought up to `level` where what that adds fits, newest first.
  defp raise_each(runs, levels, left, level) do
    Enum.reduce(runs, {levels, left}, fn run, {levels, left} ->
      extra = extra(run, levels[run.ordinal], level)

      if extra <= left,
        do: {Map.put(levels, run.ordinal, level), left - extra},
        else: {levels, left}
    end)
  end

  # The newest run in full when that fits in `share`, else as many of its newest steps.
  defp newest_steps(run, levels, left, share) do
    current = levels[run.ordinal]

    level =
      cond do
        current == :full -> :full
        extra(run, current, :full) <= share -> :full
        true -> tail(run, current, share)
      end

    {Map.put(levels, run.ordinal, level), left - extra(run, current, level)}
  end

  # The most newest steps whose cost over `current` fits in `share`, and the step before
  # them cut to what is left, if that is enough to go on. Short of all of them, each step
  # takes more than its count's digits give back, so the cost grows with them; all of
  # them are tried first, as they say no step is left out, which can take less than the
  # line saying one is. Every step can be shown where the run in full does not fit: in
  # full, its notices and what other agents sent are whole.
  defp tail(run, current, share) do
    steps = Enum.filter(run.entries, &(elem(&1, 0) in @steps))
    from = with {:tail, shown, _cut} <- current, do: shown, else: (_ -> 0)
    fits? = &(extra(run, current, &1) <= share)
    all = {:tail, length(steps), nil}

    cond do
      steps == [] ->
        current

      fits?.(all) ->
        all

      shown = largest(from, length(steps) - 1, &fits?.({:tail, &1, nil})) ->
        # The longest cut that still cuts it: shorter than that, `clip/2` keeps it whole.
        most = String.length(text(Enum.at(steps, -shown - 1))) - 41
        {:tail, shown, largest(@min_step, most, &fits?.({:tail, shown, &1}))}

      true ->
        current
    end
  end

  # The requests alone do not fit, so they give way in this order: what other agents
  # sent is cut, each message to the same share; runs with none of the user's words are
  # left out, oldest first; what the user said is cut; the other runs are left out,
  # oldest first; and last, everything is cut below the shares a reader can go on. The
  # first and newest runs stay.
  defp squeeze(runs, budget) do
    requests = Map.new(runs, &{&1.ordinal, :request})
    fits? = &(cost(&1, requests, &2) <= budget)
    agents_cut = %{agent: @min_agent, user: nil}
    floors = %{agent: @min_agent, user: @min_request}
    [first | rest] = runs
    {users, agents} = rest |> Enum.drop(-1) |> Enum.split_with(&users_words?/1)
    order = agents ++ users

    without = fn count ->
      left_out = order |> Enum.take(count) |> MapSet.new(& &1.ordinal)
      repeats([first | Enum.reject(rest, &MapSet.member?(left_out, &1.ordinal))])
    end

    count =
      cond do
        fits?.(without.(0), agents_cut) ->
          0

        fits?.(without.(length(agents)), agents_cut) ->
          fewest(1, length(agents), &fits?.(without.(&1), agents_cut))

        true ->
          fewest(length(agents), length(order), &fits?.(without.(&1), floors))
      end

    kept = without.(count)
    dropped = order |> Enum.take(count) |> Enum.map(& &1.ordinal) |> Enum.sort()
    longest = fn kinds -> longest(kept, kinds) end

    clip =
      cond do
        fits?.(kept, nil) ->
          nil

        fits?.(kept, %{agent: @min_agent, user: nil}) ->
          %{
            agent:
              largest(@min_agent, longest.([:agent]), &fits?.(kept, %{agent: &1, user: nil})),
            user: nil
          }

        fits?.(kept, floors) ->
          %{
            agent: @min_agent,
            user:
              largest(
                @min_request,
                longest.([:user, :answer]),
                &fits?.(kept, %{agent: @min_agent, user: &1})
              )
          }

        true ->
          share =
            largest(0, longest.([:user, :agent, :answer]), &fits?.(kept, %{agent: &1, user: &1}))

          share && %{agent: share, user: share}
      end

    if clip == nil and not fits?.(kept, nil),
      do: %{runs: runs, levels: %{}, dropped: Enum.map(runs, & &1.ordinal), clip: nil},
      else: %{
        runs: kept,
        levels: Map.new(kept, &{&1.ordinal, :request}),
        dropped: dropped,
        clip: cuts(clip, longest.([:agent]), longest.([:user, :answer]))
      }
  end

  # A share no text is longer than cuts nothing (`clip/2` keeps what is within its mark's
  # length of fitting), so the note does not say it cut what it did not.
  defp cuts(nil, _agent, _user), do: nil

  defp cuts(clip, agent, user) do
    clip = %{
      agent: clip.agent && agent > clip.agent + 40 && clip.agent,
      user: clip.user && user > clip.user + 40 && clip.user
    }

    clip = Map.new(clip, fn {kind, chars} -> {kind, chars || nil} end)
    if clip == %{agent: nil, user: nil}, do: nil, else: clip
  end

  defp users_words?(run), do: Enum.any?(run.entries, &(elem(&1, 0) in [:user, :answer]))

  defp longest(runs, kinds) do
    for(
      run <- runs,
      {kind, _} = entry <- run.entries,
      kind in kinds,
      do: String.length(text(entry))
    )
    |> Enum.max(fn -> 0 end)
  end

  # The smallest of `low..high` for which `fits?` holds (`high` when none does), given
  # that it holds from some point on.
  defp fewest(low, high, _fits?) when low >= high, do: high

  defp fewest(low, high, fits?) do
    mid = div(low + high, 2)
    if fits?.(mid), do: fewest(low, mid, fits?), else: fewest(mid + 1, high, fits?)
  end

  # The largest of `low..high` for which `fits?` holds, nil for none, given that it
  # holds up to some point and not past it.
  defp largest(low, high, _fits?) when low > high, do: nil

  defp largest(low, high, fits?) do
    if fits?.(low), do: climb(low, high, fits?), else: nil
  end

  defp climb(low, high, _fits?) when low >= high, do: low

  defp climb(low, high, fits?) do
    mid = div(low + high + 1, 2)
    if fits?.(mid), do: climb(mid, high, fits?), else: climb(low, mid - 1, fits?)
  end

  defp render(run, level, clip) do
    # What another agent sent once the run was under way (a worker's report, say) is one
    # line, as a notice is; the request that opened the run is said as it was.
    opener = List.first(run.entries)

    said =
      for {kind, value} = entry <- run.entries, kind in [:user, :agent, :answer, :notice] do
        case kind do
          :notice -> value.line
          :agent when entry != opener -> "Sent by another agent: " <> command_line(strip(value))
          :agent -> clip(value, clip[:agent])
          _ -> clip(text(entry), clip[:user])
        end
      end

    steps = Enum.filter(run.entries, &(elem(&1, 0) in @steps))

    blocks =
      case level do
        # What was said is cut as at every level, so a run whole costs what it adds.
        :full ->
          Enum.map(run.entries, fn
            {:agent, value} -> clip(value, clip[:agent])
            {kind, _} = entry when kind in [:user, :answer] -> clip(text(entry), clip[:user])
            entry -> text(entry)
          end) ++ [files(run.files)]

        :request ->
          said

        :outline ->
          said ++ [merged(steps), outcomes(steps), final(steps), files(run.files)]

        {:tail, shown, cut} ->
          # Counted from the start: `-0` would keep every step.
          {before, kept} = Enum.split(steps, length(steps) - shown)
          {before, cut_step} = if cut, do: Enum.split(before, -1), else: {before, []}
          left_out = length(before)

          said ++
            [files(run.files), left_out > 0 && "[Its first #{left_out} steps are left out.]"] ++
            Enum.map(cut_step, &clip(text(&1), cut)) ++ Enum.map(kept, &text/1)
      end

    [heading(run, level) | blocks] |> Enum.filter(&is_binary/1) |> Enum.join("\n\n")
  end

  defp strip("Sent by another agent: " <> text), do: text

  defp text({kind, %{text: text}}) when kind in [:command, :notice], do: text
  defp text({_kind, text}), do: text

  defp heading(run, level) do
    about = Enum.filter([run.provider, run.status != "completed" && run.status], &is_binary/1)
    about = if about == [], do: "", else: " (#{Enum.join(about, ", ")})"

    shown =
      case level do
        :full -> ""
        {:tail, _shown, _cut} -> ": newest steps only"
        :outline -> ": condensed"
        :request -> ": request only"
      end

    "## Run #{run.ordinal}#{about}#{shown}"
  end

  defp merged(steps) do
    with {:merged, text} <- List.keyfind(steps, :merged, 0), do: clip(text, @final_chars)
  end

  # How each command a run ran last ended, the newest few.
  defp outcomes(steps) do
    commands =
      for({:command, command} <- steps, do: command)
      |> Enum.reverse()
      |> Enum.uniq_by(& &1.input)
      |> Enum.reverse()

    shown = Enum.take(commands, -@outcomes_shown)

    case commands do
      [] ->
        nil

      _ ->
        more = length(commands) - length(shown)
        lines = Enum.map(shown, &"- #{command_line(&1.input)}: #{&1.ended}")
        lines = if more > 0, do: ["- and #{more} earlier commands" | lines], else: lines
        Enum.join(["Commands, as each last ended:" | lines], "\n")
    end
  end

  defp command_line(input) do
    [first | rest] = String.split(String.trim(input), "\n", parts: 2)

    if rest != [] or String.length(first) > @command_line_chars,
      do: String.slice(first, 0, @command_line_chars) <> " ...",
      else: first
  end

  defp final(steps) do
    case for({:assistant, text} <- steps, do: text) do
      [] -> nil
      said -> clip(List.last(said), @final_chars)
    end
  end

  defp files([]), do: nil

  defp files(files) do
    shown = Enum.take(files, @files_shown)
    more = length(files) - length(shown)

    listed =
      Enum.map_join(shown, ", ", fn
        %{"reported" => true, "path" => name} ->
          name

        file ->
          kind = if file["kind"] in [nil, "modified"], do: "", else: " (#{file["kind"]})"
          "#{file["path"]}#{kind} +#{file["additions"] || 0} -#{file["deletions"] || 0}"
      end)

    "Files changed: " <> listed <> if(more > 0, do: " and #{more} more", else: "")
  end

  # `text` in at most `chars` characters and the mark where it was cut: its start and its
  # end. Text within the mark's length of fitting is left whole, so what is kept grows
  # with `chars`.
  defp clip(text, nil), do: text

  defp clip(text, chars) do
    length = String.length(text)

    if length <= chars + 40 do
      text
    else
      ending = div(chars, 4)

      String.slice(text, 0, chars - ending) <>
        "\n[... #{length - chars} characters cut here ...]\n" <>
        String.slice(text, length - ending, ending)
    end
  end

  defp note(levels, dropped, clip) do
    [
      "[This history is condensed to fit."
      | [
          Enum.any?(levels, &match?({:tail, _, _}, &1)) &&
            "A run marked newest steps only keeps what the user said, the files it changed and its newest steps.",
          :outline in levels &&
            "A run marked condensed keeps what the user said, what was merged into it (its start and end), how each of its commands last ended, the files it changed and the agent's final answer.",
          :request in levels && "A run marked request only keeps what the user said.",
          clip[:agent] != nil && "What other agents sent is cut where it is marked.",
          clip[:user] != nil && "What the user said is cut where it is marked.",
          left_out(dropped)
        ]
    ]
    |> Enum.filter(&is_binary/1)
    |> Enum.join(" ")
    |> Kernel.<>("]")
  end

  defp left_out([]), do: nil
  defp left_out([ordinal]), do: "Run #{ordinal} is left out."

  defp left_out(dropped),
    do:
      "#{length(dropped)} of the runs from run #{hd(dropped)} to run #{List.last(dropped)} are left out."

  # A fallback's whole-thread history comes after the handoffs already waiting
  # (`:merged_first`), which are older.
  defp wrap(history, merged, moved, legacy, restart, order \\ :history_first)

  defp wrap(nil, "", nil, nil, nil, _order), do: nil

  defp wrap(history, merged, moved, legacy, restart, order) do
    # A side chat hears what its parent did after the history it starts with.
    {moved, beside} =
      case moved do
        {:side_chat, moved, beside} -> {moved, beside}
        moved -> {moved, nil}
      end

    history =
      history &&
        "<conversation_history>\n#{@history_note}\n\n#{history}\n</conversation_history>"

    merged = merged != "" && merged_work(merged)

    [
      moved && "<moved>\n#{moved}\n</moved>",
      restart && "<server_restart>\n#{restart}\n</server_restart>",
      legacy && "<imported_history>\n#{legacy}\n</imported_history>"
    ]
    |> Kernel.++(if order == :merged_first, do: [merged, history], else: [history, merged])
    |> Kernel.++([beside])
    |> Enum.filter(&is_binary/1)
    |> Enum.join("\n\n")
  end

  defp merged_work(text),
    do:
      "<merged_work>\nWork done in a fork of this thread, merged back here:\n\n#{text}\n</merged_work>"

  @doc """
  Whether the thread has anything before run `ordinal` to hand a conversation that holds
  none of it: a transcript of its runs, or the history it was imported with.
  """
  def conversation?(state, ordinal) do
    {history, imported} = whole_thread(state, ordinal, @max_chars)
    history not in [nil, ""] or imported != nil
  end

  # The thread for a conversation that holds none of it, in `max_chars`: the transcript
  # of the runs before `ordinal`, and the imported history from before them.
  defp whole_thread(state, ordinal, max_chars) do
    history = transcript(state, ordinal, 0, max_chars)
    {history, imported(state, ordinal, history, max_chars)}
  end

  # What a version 1 import, or an agent session's, left outside any run, in what
  # `history` leaves of `max_chars`; nil when there is none, or none to hand over. It
  # is older than every run, so it is the first to give way.
  defp imported(state, ordinal, history, max_chars) do
    left = max_chars - String.length(history || "") - @imported_tag_chars

    if (thread(state) || %{})["historyOrigin"] == "v1_import" and left >= @min_imported and
         not cleared_before?(state, ordinal) do
      items = state |> StreamState.list("turn-item") |> Enum.filter(&(&1["runId"] == nil))

      case items |> Enum.sort_by(& &1["ordinal"]) |> legacy_sections(left) do
        [] -> nil
        sections -> legacy_text(sections)
      end
    end
  end

  # Whether a run before `ordinal` cleared the conversation (`cleared?/2`) or started a
  # fresh session, and left behind all that was imported.
  defp cleared_before?(state, ordinal) do
    runs =
      for run <- StreamState.list(state, "run"),
          run["ordinal"] < ordinal and cleared?(state, run),
          do: run["id"]

    fresh_from(state, ordinal) > 0 or
      (runs != [] and state |> StreamState.run_rows(runs) |> Enum.any?(&clear?/1))
  end

  defp legacy_changes(_state, nil, _ids, _at), do: []

  defp legacy_changes(state, text, ids, at) do
    transfer = %{"targetThreadId" => thread(state)["id"]}
    id = "context-handoff:legacy:#{ids.run}"
    [handoff(id, transfer, ids, {1, 1}, "manual_context", text, at)]
  end

  @doc """
  The imported history of a version 1 thread's turn items:
  a header, then the newest messages that fit in 32,000 characters. The newest one
  that does not fit whole keeps its words without what its references captured, or,
  when even they do not fit, their end, cut at a word and marked `... `.
  """
  def legacy_summary(items), do: items |> legacy_sections(@legacy_max_chars) |> legacy_text()

  defp legacy_text(sections), do: Enum.join([@legacy_header | sections], "\n\n")

  # The messages of `legacy_summary/1` that fit under its header in `max_chars`, and in
  # 32,000 characters whatever that is.
  defp legacy_sections(items, max_chars) do
    budget = min(max_chars, @legacy_max_chars) - String.length(@legacy_header) - 2

    {sections, _} =
      items
      |> Enum.reverse()
      |> Enum.reduce_while({[], budget}, fn
        _item, {sections, left} when left <= 0 ->
          {:halt, {sections, left}}

        item, {sections, left} ->
          case legacy_section(item, left) do
            nil -> {:cont, {sections, left}}
            section -> {:cont, {[section | sections], left - String.length(section) - 2}}
          end
      end)

    sections
  end

  # A message in at most `left` characters, or nil when none of it fits.
  defp legacy_section(%{"type" => type} = item, left)
       when type in ~w(user_message assistant_message) do
    label = if type == "user_message", do: "User:\n", else: "Assistant:\n"

    {words, captured} =
      if type == "user_message",
        do: referenced(item["text"] || "", item["context"]),
        else: {HalC2.ComposerContext.plain_citations(item["text"] || ""), ""}

    whole = label <> words <> captured
    marked = label <> "... "
    # A user message that does not fit keeps its own words and drops what its references
    # captured.
    unreferenced = label <> words <> "\n[Its references did not fit.]"

    cond do
      String.length(whole) <= left ->
        whole

      captured != "" and String.length(unreferenced) <= left ->
        unreferenced

      true ->
        case word_tail(words, left - String.length(marked)) do
          "" -> nil
          tail -> marked <> tail
        end
    end
  end

  defp legacy_section(_item, _left), do: nil

  # The last `chars` characters of `text`, without a word the cut splits.
  defp word_tail(_text, chars) when chars <= 0, do: ""

  defp word_tail(text, chars) do
    {before, tail} = String.split_at(text, -chars)

    tail =
      if before == "" or before =~ ~r/\s\z/u,
        do: tail,
        else: String.replace(tail, ~r/\A\S+(?=\s)/u, "")

    String.trim_leading(tail)
  end

  @doc """
  The turn as it goes on in a new native conversation, which its provider started
  because the one it was to resume (`native_thread_id`) is gone. What it was to be
  handed took for granted the provider held the rest, so it is sent the handoffs
  already waiting, then the whole thread, before its message (`fresh`, from the plan's
  `fallback`). A runtime marks its state `fresh_start: true` when it starts one, and
  `fresh_start/2` takes the mark off as the turn goes on, and puts it on the turn
  (`fresh_start: true`), which starts a new conversation however it was planned
  (`HalC2.Orchestration.TurnWriter.new_conversation?/1`), with `handed_history: true`
  when it was handed any of the thread.
  """
  def fresh_start(state, turn) do
    case Map.pop(state, :fresh_start, false) do
      {true, state} -> {state, turn |> afresh() |> Map.put(:fresh_start, true)}
      {false, state} -> {state, turn}
    end
  end

  # The turn as it opens a new provider conversation: the thread's history wrapped into
  # its text, after the plugins' context for the conversation, which goes first again as
  # it did when the conversation started (`HalC2.Orchestration.RunShape`). A turn with
  # nothing to carry is unchanged.
  defp afresh(%{fresh: %{} = fresh} = turn) do
    max_chars = Map.get_lazy(fresh, :max_chars, &max_chars/0)

    {history, imported} =
      HalC2.Streams.read(fresh.thread, &whole_thread(&1, fresh.ordinal, max_chars))

    context = wrap(history, fresh.merged, fresh.moved, imported, fresh.restart, :merged_first)
    :ok = started_afresh(turn, fresh, context, history, imported)

    ahead =
      case Enum.reject([Map.get(turn, :shape_context), context], &is_nil/1) do
        [] -> nil
        parts -> Enum.join(parts, "\n\n")
      end

    %{turn | text: fresh.text, fresh: nil}
    |> Map.delete(:history)
    |> Map.put(:handed_history, history not in [nil, ""] or imported != nil)
    |> ahead(ahead)
  end

  defp afresh(turn), do: turn

  @doc """
  The turn of a carried session (`carried: true`) its provider could not open, as it
  starts a new conversation handed the fork's `fallback` instead. The fork's
  `handed_history` says whether that holds any of the thread's history: it may be the note
  about a move or restart alone. A turn planned before an upgrade of the MC in place does
  not say, and counts as handed it.
  """
  def not_carried(%{fork: %{carried: true} = fork} = turn) do
    fallback = fork[:fallback]
    :ok = marked_whole(turn)
    handed? = Map.get(fork, :handed_history, fallback != nil)
    %{turn | fork: nil} |> Map.put(:handed_history, handed?) |> ahead(fallback)
  end

  # The timeline says that the run goes on from the thread's history (`handed_whole/6`).
  defp marked_whole(%{ids: %{thread: thread} = ids, run_ordinal: ordinal}) do
    HalC2.Streams.transact(thread, :thread, fn stream ->
      {history, imported} = whole_thread(stream, ordinal, max_chars())
      at = get_in(StreamState.get(stream, "run"), [ids.run, "requestedAt"])
      {handed_whole(stream, ids, ordinal, history, imported, at), :ok}
    end)
  end

  defp marked_whole(_turn), do: :ok

  # The new conversation holds only what this run hands it, which may be lost before
  # the provider confirms the run, so the run marks its provider thread as any
  # handoff does, with nothing known to be held before it (`plan/6`). The
  # conversation's runs begin here, and how full the old one was says nothing of it.
  # A start that outlived its caller's timeout may find the next run planned, and
  # marked, for the old conversation: that run goes on in this one, so this mark, which
  # stands for the whole thread, replaces its own, and the run after hands it over. A run
  # that was to fork its source's conversation goes on from the transcript instead.
  defp started_afresh(turn, fresh, context, history, imported) do
    HalC2.Streams.transact(fresh.thread, :thread, fn stream ->
      at = get_in(StreamState.get(stream, "run"), [turn.ids.run, "requestedAt"])

      forked =
        stream
        |> StreamState.list("context-transfer")
        |> Enum.filter(
          &(&1["type"] == "fork" and &1["targetRunId"] == turn.ids.run and
              get_in(&1, ["resolution", "strategy"]) == "native_fork")
        )
        |> Enum.flat_map(&from_transcript(stream, &1, turn.ids, fresh.ordinal, history, at))

      marked =
        if forked == [],
          do: handed_whole(stream, turn.ids, fresh.ordinal, history, imported, at),
          else: []

      changes = [
        Orchestration.upsert(
          stream,
          "provider-thread",
          turn.ids.provider_thread,
          &(&1 &&
              &1
              |> Map.merge(%{
                "unconfirmedRunId" => turn.ids.run,
                "unconfirmedSince" => 0,
                "lastRunOrdinal" => max(&1["lastRunOrdinal"] || 0, fresh.ordinal),
                "nativeSinceRunOrdinal" => fresh.ordinal
              })
              |> Map.delete("contextUsage"))
        ),
        Orchestration.upsert(
          stream,
          "run",
          turn.ids.run,
          &(&1 && Map.put(&1, "sentTokens", (&1["sentTokens"] || 0) + tokens(context)))
        )
        | forked ++ marked
      ]

      {Enum.filter(changes, &is_tuple/1), :ok}
    end)
  end

  # A run whose conversation turned out to be gone as it started: its handoff is the whole
  # thread now, whatever the plan was to add to that conversation, and the timeline marks
  # it. That mark names the models too, so the message has no mark of its own for them
  # (`HalC2.Orchestration.SelectionChange`).
  defp handed_whole(stream, ids, ordinal, history, imported, at) do
    summary = if history not in [nil, ""], do: [summary(stream, ids, ordinal, history, at)]
    handoffs = List.wrap(summary) ++ legacy_changes(stream, imported, ids, at)
    run = StreamState.get(stream, "run")[ids.run]
    mark = mark(stream, ids, handoffs, %{model: get_in(run, ["modelSelection", "model"])}, at)

    message =
      mark &&
        Orchestration.upsert(
          stream,
          "turn-item",
          "turn-item:user:#{ids[:message]}",
          &(&1 && Map.delete(&1, "selectionChange"))
        )

    Enum.reject([mark, message | handoffs], &is_nil/1)
  end

  @doc "The message a provider receives: the handed-off context, then the user's text."
  def prompt(nil, text), do: text
  def prompt(context, text), do: context <> "\n\n" <> text

  @doc """
  Whether the turn has nothing to say and its provider only goes on with the turn the
  user stopped (`resume`, a Resume). One handed any of the thread, as when the provider
  no longer had its conversation (`fresh_start/2`), is sent that as a message.
  """
  @spec bare_resume?(map) :: boolean
  def bare_resume?(turn), do: turn[:resume] == true and String.trim(turn.text) == ""

  @doc """
  The turn with `context` put ahead of its text, as `prompt/2` does. What the turn
  carries ahead of the user's text so far is kept apart as `history`, for a runtime
  that sends it in a block of its own: Claude runs a slash command only from the last
  block of a message, so history joined in front of one turns it into prose (#1342).
  """
  def ahead(turn, nil), do: turn

  def ahead(turn, context) do
    history = if held = turn[:history], do: prompt(context, held), else: context
    Map.merge(turn, %{text: prompt(context, turn.text), history: history})
  end
end
