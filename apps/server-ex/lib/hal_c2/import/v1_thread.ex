defmodule HalC2.Import.V1Thread do
  @moduledoc """
  Folds a thread's version 1 event log (the history an earlier install kept before
  orchestration v2) into v2 entities: the thread itself, and each user and
  assistant message with its turn item.

  Each event does what the earlier install's v1 projection does to the thread row and
  its messages. Plans, activities, sessions, checkpoints and request responses are
  not migrated, so they only move the thread's `updatedAt`. Turn start, interrupt,
  revert and session stop requests change nothing: their results are logged as
  later events.

  Details the earlier install could not read are migrated with its defaults, as its
  importer reads its projection: a blank title, a damaged model selection or pull
  request link, an unknown mode, a blank branch or worktree, damaged attachments, and
  context records it cannot read (the message keeps its text and the rest).

  `apply/4` returns the entities an event changed, `nil` for one it removed.
  `active_at/1` is when the thread was last worked on so far.
  """

  alias HalC2.Projection.PullRequests

  @prefix "migration:v1"
  @default_model_selection %{"instanceId" => "codex", "model" => "gpt-6-astra"}
  @touching ~w(thread.proposed-plan-upserted thread.activity-appended
    thread.approval-response-requested thread.user-input-response-requested
    thread.session-set thread.turn-diff-completed thread.reverted)

  @type change :: {String.t(), String.t(), map | nil}

  @spec new(String.t()) :: map
  def new(thread_id),
    do: %{
      id: thread_id,
      thread: nil,
      messages: %{},
      turns: %{},
      ordinal: 0,
      # The turn its session runs, and its last activity as `{ms, iso}`.
      running: nil,
      active: nil
    }

  @doc """
  The time of the thread's last user message or turn activity, or when it was created if
  it has none. Its other events (a rename, a session closed while idle) are not activity.
  """
  @spec active_at(map) :: String.t() | nil
  def active_at(%{active: {_ms, at}}), do: at
  def active_at(%{thread: thread}), do: thread["createdAt"]

  # A payload that is not an object (a damaged or hand-edited log) is skipped like any
  # other unreadable event.
  @spec apply(map, String.t(), term, String.t()) :: {map, [change]}
  def apply(state, _type, payload, _at) when not is_map(payload), do: {state, []}

  def apply(state, "thread.created", payload, _at) do
    removed = for id <- Map.keys(state.messages), change <- message_changes(id, nil), do: change
    thread = payload |> created() |> clean()

    {%{state | thread: thread, messages: %{}, turns: %{}, running: nil, active: nil},
     removed ++ [thread_change(thread)]}
  end

  def apply(%{thread: nil} = state, _type, _payload, _at), do: {state, []}

  def apply(state, "thread.message-sent", %{"role" => role} = payload, _at)
      when role in ["user", "assistant"] do
    id = payload["messageId"]
    {message, state} = sent(state, Map.get(state.messages, id), payload)

    # A reply's last words are its turn's; an edit of the user's message is not activity.
    state = active(state, payload[if(role == "user", do: "createdAt", else: "updatedAt")])
    {put_in(state.messages[id], message), message_changes(id, message, state.id)}
  end

  def apply(state, "thread.turn-diff-completed", payload, at) do
    state = put_in(state.turns[payload["turnId"]], payload["checkpointTurnCount"])
    state |> active(payload["completedAt"]) |> touch(at)
  end

  def apply(state, "thread.turn-start-requested", payload, _at),
    do: {active(state, payload["createdAt"]), []}

  # A session is set when a turn starts and when it ends, and also with no turn at all.
  def apply(state, "thread.session-set", %{"session" => %{} = session}, at) do
    running = if session["status"] == "running", do: session["activeTurnId"]

    state =
      if running == state.running,
        do: state,
        else: active(%{state | running: running}, session["updatedAt"])

    touch(state, at)
  end

  def apply(state, "thread.reverted", %{"turnCount" => count}, at) do
    turns = Map.filter(state.turns, fn {_, n} -> is_integer(n) and n <= count end)
    kept = retained(Map.values(state.messages), MapSet.new(Map.keys(turns)), count)
    dropped = Map.keys(state.messages) -- kept

    {state, changes} =
      touch(%{state | turns: turns, messages: Map.take(state.messages, kept)}, at)

    {state, Enum.flat_map(dropped, &message_changes(&1, nil)) ++ changes}
  end

  def apply(state, type, _payload, at) when type in @touching, do: touch(state, at)

  def apply(state, type, payload, _at) do
    case fields(type, payload, state.thread) do
      nil ->
        {state, []}

      fields ->
        thread = state.thread |> Map.merge(fields) |> clean()
        {%{state | thread: thread}, [thread_change(thread)]}
    end
  end

  defp touch(state, at) do
    thread = Map.put(state.thread, "updatedAt", at)
    {%{state | thread: thread}, [thread_change(thread)]}
  end

  defp active(state, at) do
    with true <- is_binary(at),
         {:ok, time, _} <- DateTime.from_iso8601(at),
         ms = DateTime.to_unix(time, :millisecond),
         true <- state.active == nil or ms > elem(state.active, 0) do
      %{state | active: {ms, at}}
    else
      _ -> state
    end
  end

  defp thread_change(thread), do: {"thread", thread["id"], thread}

  # The thread as the earlier install's importer reads it, with defaults for what it
  # could not.
  defp clean(t) do
    selection =
      case t["modelSelection"] do
        %{"instanceId" => i, "model" => m} = s when is_binary(i) and is_binary(m) -> s
        _ -> @default_model_selection
      end

    Map.merge(t, %{
      "title" => if(blank_nil(t["title"]), do: t["title"], else: "Untitled thread"),
      "modelSelection" => selection,
      "providerInstanceId" => selection["instanceId"],
      "runtimeMode" =>
        if(t["runtimeMode"] in ~w(approval-required auto-accept-edits auto full-access),
          do: t["runtimeMode"],
          else: "full-access"
        ),
      "interactionMode" => if(t["interactionMode"] == "plan", do: "plan", else: "default"),
      "branch" => blank_nil(t["branch"]),
      "worktreePath" => blank_nil(t["worktreePath"]),
      "activeOrderKey" => blank_nil(t["activeOrderKey"]),
      "pinOrderKey" => blank_nil(t["pinOrderKey"]),
      "linkedPullRequest" => linked(t["linkedPullRequest"]),
      "branchPullRequest" => linked(t["branchPullRequest"])
    })
  end

  # A `ThreadLinkedPullRequest`, or nil for one that is damaged.
  defp linked(%{"repository" => r, "url" => u, "number" => n} = link)
       when is_binary(r) and is_binary(u) and is_integer(n) and n > 0,
       do: if(blank_nil(r) && blank_nil(u), do: link)

  defp linked(_), do: nil

  defp created(p) do
    id = p["threadId"]

    %{
      "createdBy" => "system",
      "creationSource" => "server",
      "id" => id,
      "projectId" => p["projectId"],
      "title" => p["title"],
      "modelSelection" => p["modelSelection"],
      "runtimeMode" => p["runtimeMode"],
      "interactionMode" => p["interactionMode"],
      "branch" => p["branch"],
      "worktreePath" => p["worktreePath"],
      "linkedPullRequest" => nil,
      "pullRequests" => [],
      "branchPullRequest" => nil,
      "activeOrderKey" => nil,
      "activeProviderThreadId" => nil,
      "historyOrigin" => "v1_import",
      "lineage" => %{"parentThreadId" => nil, "relationshipToParent" => nil, "rootThreadId" => id},
      "forkedFrom" => nil,
      "createdAt" => p["createdAt"],
      "updatedAt" => p["updatedAt"],
      "archivedAt" => nil,
      "settledOverride" => nil,
      "settledAt" => nil,
      "unsettledAt" => nil,
      "snoozedUntil" => nil,
      "snoozedAt" => nil,
      "pinnedAt" => nil,
      "pinOrderKey" => nil,
      "lastVisitedAt" => nil,
      "deletedAt" => nil
    }
  end

  defp blank_nil(value) when is_binary(value),
    do: if(String.trim(value) == "", do: nil, else: value)

  defp blank_nil(_), do: nil

  # The thread fields each v1 event sets, as the v1 projection sets them.
  defp fields("thread.deleted", p, _),
    do: %{"deletedAt" => p["deletedAt"], "updatedAt" => p["deletedAt"], "pullRequests" => []}

  defp fields("thread.archived", p, _),
    do: %{"archivedAt" => p["archivedAt"], "updatedAt" => p["updatedAt"]}

  defp fields("thread.unarchived", p, _),
    do: %{"archivedAt" => nil, "updatedAt" => p["updatedAt"]}

  defp fields("thread.settled", p, _),
    do: %{
      "settledOverride" => "settled",
      "settledAt" => p["settledAt"],
      "unsettledAt" => nil,
      "activeOrderKey" => nil,
      "updatedAt" => p["updatedAt"]
    }

  # A thread already pinned active keeps its re-entry stamp.
  defp fields("thread.unsettled", p, thread),
    do: %{
      "settledOverride" => if(p["reason"] == "user", do: "active"),
      "settledAt" => nil,
      "unsettledAt" =>
        if(thread["settledOverride"] == "active", do: thread["unsettledAt"], else: p["updatedAt"]),
      "updatedAt" => p["updatedAt"]
    }

  defp fields("thread.snoozed", p, _),
    do: %{
      "snoozedUntil" => p["snoozedUntil"],
      "snoozedAt" => p["snoozedAt"],
      "updatedAt" => p["updatedAt"]
    }

  defp fields("thread.unsnoozed", p, _),
    do: %{"snoozedUntil" => nil, "snoozedAt" => nil, "updatedAt" => p["updatedAt"]}

  defp fields("thread.pinned", p, _),
    do:
      Map.merge(
        %{"pinnedAt" => p["pinnedAt"], "updatedAt" => p["updatedAt"]},
        Map.take(p, ["pinOrderKey"])
      )

  defp fields("thread.unpinned", p, _),
    do: %{"pinnedAt" => nil, "pinOrderKey" => nil, "updatedAt" => p["updatedAt"]}

  defp fields("thread.pin-reordered", p, _),
    do: %{"pinOrderKey" => p["orderKey"], "updatedAt" => p["updatedAt"]}

  defp fields("thread.auto-settle-set", p, _),
    do: %{"autoSettleDisabledAt" => p["autoSettleDisabledAt"], "updatedAt" => p["updatedAt"]}

  defp fields("thread.runtime-mode-set", p, _),
    do: %{"runtimeMode" => p["runtimeMode"], "updatedAt" => p["updatedAt"]}

  defp fields("thread.interaction-mode-set", p, _),
    do: %{"interactionMode" => p["interactionMode"], "updatedAt" => p["updatedAt"]}

  # The legacy single link owns only the manual links.
  defp fields("thread.meta-updated", p, thread) do
    # An update whose model selection is damaged keeps the one the thread has.
    selection =
      case p["modelSelection"] do
        %{"instanceId" => i, "model" => m} = s when is_binary(i) and is_binary(m) ->
          %{"modelSelection" => s}

        _ ->
          %{}
      end

    linked =
      case Map.fetch(p, "linkedPullRequest") do
        {:ok, linked} ->
          linked = linked(linked)
          kept = Enum.reject(PullRequests.of(thread), &(&1["source"] == "manual"))

          added =
            if linked,
              do: [manual_link(linked, p["updatedAt"])],
              else: []

          %{
            "linkedPullRequest" => linked,
            "pullRequests" => PullRequests.store(thread, upsert_links(kept, added))
          }

        :error ->
          %{}
      end

    p
    |> Map.take(~w(title branch worktreePath activeOrderKey branchPullRequest))
    |> Map.merge(selection)
    |> Map.merge(linked)
    |> Map.put("updatedAt", p["updatedAt"])
  end

  # A link no reader can read (`PullRequests.link?/1`) is a damaged event: the import
  # skips it. The thread's own unreadable records stay (`PullRequests.store/2`).
  defp fields("thread.pull-request-linked", %{"link" => link} = p, thread) do
    if PullRequests.link?(link) do
      %{
        "pullRequests" =>
          PullRequests.store(thread, upsert_links(PullRequests.of(thread), [link])),
        "updatedAt" => p["updatedAt"]
      }
    end
  end

  # An unlink or sync that names no link a reader can read is damaged too: skipped.
  defp fields("thread.pull-request-unlinked", p, thread) do
    if PullRequests.link?(p) do
      %{
        "pullRequests" =>
          PullRequests.store(thread, Enum.reject(PullRequests.of(thread), &same_link?(&1, p))),
        "updatedAt" => p["updatedAt"]
      }
    end
  end

  # A sync for a link removed in the meantime is stale.
  defp fields("thread.pull-request-synced", p, thread) do
    links = PullRequests.of(thread)

    if PullRequests.link?(p) and Enum.any?(links, &same_link?(&1, p)) do
      %{
        "pullRequests" =>
          PullRequests.store(
            thread,
            Enum.map(
              links,
              &if(same_link?(&1, p),
                do: Map.merge(&1, %{"snapshot" => p["snapshot"], "stack" => p["stack"]}),
                else: &1
              )
            )
          ),
        "updatedAt" => p["updatedAt"]
      }
    end
  end

  defp fields(_type, _payload, _thread), do: nil

  defp same_link?(a, b), do: PullRequests.key(a) == PullRequests.key(b)

  defp upsert_links(links, added) do
    Enum.reduce(added, links, fn link, links ->
      if Enum.any?(links, &same_link?(&1, link)),
        do: Enum.map(links, &if(same_link?(&1, link), do: link, else: &1)),
        else: links ++ [link]
    end)
  end

  defp manual_link(linked, at),
    do:
      linked
      |> PullRequests.legacy_key()
      |> Map.merge(%{
        "url" => linked["url"],
        "source" => "manual",
        "linkedAt" => at,
        "snapshot" => nil,
        "stack" => nil
      })

  # Streaming chunks append; a final message with empty text keeps what streamed.
  defp sent(state, existing, p) do
    p =
      Map.new(p, fn
        {"attachments", list} -> {"attachments", attachments(list)}
        {"context", context} -> {"context", context(context)}
        pair -> pair
      end)

    sent_clean(state, existing, p)
  end

  # Attachments the earlier install could not read leave the message without any.
  defp attachments(list) when is_list(list) do
    if Enum.all?(
         list,
         &match?(
           %{"type" => t, "id" => i, "name" => n}
           when is_binary(t) and is_binary(i) and is_binary(n),
           &1
         )
       ),
       do: list,
       else: []
  end

  defp attachments(_), do: []

  # A context's records the earlier install could not read are dropped; one it could
  # not read at all goes.
  defp context(%{"version" => 1, "records" => records} = context) when is_list(records) do
    kept =
      records
      |> Enum.filter(&readable_record?/1)
      |> Enum.uniq_by(& &1["contextId"])

    %{context | "records" => kept}
  end

  defp context(_), do: nil

  defp readable_record?(%{"version" => 1, "contextId" => id, "label" => l, "kind" => k})
       when is_binary(id) and is_binary(l) and is_binary(k),
       do: blank_nil(id) != nil and blank_nil(k) != nil

  defp readable_record?(_), do: false

  defp sent_clean(state, nil, p) do
    ordinal = state.ordinal + 1

    message =
      p
      |> Map.take(
        ~w(messageId role text attachments context turnId streaming createdAt updatedAt)
      )
      |> Map.put("ordinal", ordinal)

    {message, %{state | ordinal: ordinal}}
  end

  defp sent_clean(state, existing, p) do
    text =
      cond do
        p["streaming"] -> existing["text"] <> p["text"]
        p["text"] == "" -> existing["text"]
        true -> p["text"]
      end

    message =
      existing
      |> Map.merge(Map.take(p, ~w(attachments context turnId streaming updatedAt)))
      |> Map.put("text", text)

    {message, state}
  end

  defp message_changes(id, nil),
    do: [{"message", id, nil}, {"turn-item", "#{@prefix}:turn-item:#{id}", nil}]

  defp message_changes(id, m, thread_id) do
    context = if m["context"], do: %{"context" => m["context"]}, else: %{}
    attachments = m["attachments"] || []
    user? = m["role"] == "user"

    message =
      Map.merge(
        %{
          "createdBy" => if(user?, do: "user", else: "agent"),
          "creationSource" => "server",
          "id" => id,
          "threadId" => thread_id,
          "runId" => nil,
          "nodeId" => nil,
          "role" => m["role"],
          "text" => m["text"],
          "attachments" => attachments,
          "streaming" => false,
          "createdAt" => m["createdAt"],
          "updatedAt" => m["updatedAt"]
        },
        context
      )

    item_id = "#{@prefix}:turn-item:#{id}"

    base = %{
      "id" => item_id,
      "threadId" => thread_id,
      "runId" => nil,
      "nodeId" => nil,
      "providerThreadId" => nil,
      "providerTurnId" => nil,
      "nativeItemRef" => nil,
      "parentItemId" => nil,
      "ordinal" => m["ordinal"],
      "status" => if(m["streaming"], do: "interrupted", else: "completed"),
      "title" => nil,
      "startedAt" => m["createdAt"],
      "completedAt" => m["updatedAt"],
      "updatedAt" => m["updatedAt"],
      "messageId" => id,
      "text" => m["text"]
    }

    item =
      if user?,
        do:
          Map.merge(base, %{
            "createdBy" => "user",
            "creationSource" => "server",
            "type" => "user_message",
            "inputIntent" => "turn_start",
            "attachments" => attachments
          }),
        else: Map.merge(base, %{"type" => "assistant_message", "streaming" => false})

    [{"message", id, message}, {"turn-item", item_id, Map.merge(item, context)}]
  end

  # The messages a revert to `count` turns keeps (`retainThreadMessagesAfterRevert`):
  # those of kept turns, topped up with the earliest turnless user and assistant ones.
  defp retained(messages, turns, count) do
    kept = for m <- messages, m["turnId"] != nil and MapSet.member?(turns, m["turnId"]), do: m

    fill = fn kept, role ->
      missing = count - Enum.count(kept, &(&1["role"] == role))

      fallback =
        messages
        |> Enum.filter(
          &(&1["role"] == role and &1 not in kept and
              (&1["turnId"] == nil or MapSet.member?(turns, &1["turnId"])))
        )
        |> Enum.sort_by(&{&1["createdAt"], &1["messageId"]})
        |> Enum.take(max(missing, 0))

      kept ++ fallback
    end

    kept |> fill.("user") |> fill.("assistant") |> Enum.map(& &1["messageId"])
  end
end
