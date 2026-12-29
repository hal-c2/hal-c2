defmodule HalC2.ImportV1ThreadPropTest do
  @moduledoc """
  Properties of the version 1 fold (`HalC2.Import.V1Thread`) over any order of the
  events an earlier install logged for a thread, with damaged details mixed in.

  The promises: the changes it returns rebuild exactly the thread and messages it
  holds; the thread always has what a client can read (a title, a known model, mode and
  permission, no blank branch, worktree or order key, a pull request link only when it
  is whole, each pull request once); its last activity (`V1Thread.active_at/1`) only moves
  forward, never for an event that is no work on it, and is no earlier than any message
  the user sent; every message is a user or assistant one with a
  list of attachments and only context records that can be read; and a deleted thread
  stays deleted until it is created again.
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.Import.V1Thread
  alias HalC2.Projection.PullRequests

  @moduletag timeout: :infinity
  @id "v1"

  property "the fold's changes rebuild it, and what it holds is always readable",
    numtests: HalC2.Prop.numtests(300) do
    forall events <- resize(40, list(event())) do
      events = [created(%{}) | events]
      check(events)
    end
  end

  defp check(events) do
    {state, entities, deleted?, activity?} =
      events
      |> Enum.with_index()
      |> Enum.reduce({V1Thread.new(@id), %{}, false, true}, fn {{type, payload}, n},
                                                               {before, entities, deleted?,
                                                                activity?} ->
        {state, changes} = V1Thread.apply(before, type, payload, at(n))
        activity? = activity? and activity_kept?(before, state, type, payload)

        entities =
          Enum.reduce(changes, entities, fn
            {kind, id, nil}, acc -> Map.delete(acc, {kind, id})
            {kind, id, entity}, acc -> Map.put(acc, {kind, id}, entity)
          end)

        deleted? =
          case {is_map(payload), type} do
            {true, "thread.deleted"} -> true
            {true, "thread.created"} -> false
            _ -> deleted?
          end

        {state, entities, deleted?, activity?}
      end)

    thread = state.thread
    messages = for {{"message", _}, m} <- entities, do: m

    checks = [
      rebuilt: entities[{"thread", @id}] == thread,
      messages: Enum.sort(Enum.map(messages, & &1["id"])) == Enum.sort(Map.keys(state.messages)),
      thread: readable_thread?(thread),
      message: Enum.all?(messages, &readable_message?/1),
      deleted: not deleted? or thread["deletedAt"] != nil,
      activity: activity?
    ]

    failed = for {name, false} <- checks, do: name

    (failed == [])
    |> when_fail(IO.inspect({failed, List.last(events), thread}, label: "fold"))
  end

  # `created` starts the thread again. The generators' times are all alike in form, so
  # they compare as text.
  @work ~w(thread.message-sent thread.turn-start-requested thread.turn-diff-completed
    thread.session-set)
  defp activity_kept?(_before, state, "thread.created", payload) when is_map(payload),
    do: V1Thread.active_at(state) == payload["createdAt"]

  defp activity_kept?(before, state, type, payload) do
    {was, now} = {V1Thread.active_at(before), V1Thread.active_at(state)}

    now >= was and (now == was or type in @work) and
      (type != "thread.message-sent" or not is_map(payload) or payload["role"] != "user" or
         now >= payload["createdAt"])
  end

  defp readable_thread?(t) do
    blank? = &(is_binary(&1) and String.trim(&1) == "")

    links = t["pullRequests"]
    keys = for link <- links, is_map(link), do: PullRequests.key(link)

    Enum.all?(links, &is_map/1) and String.trim(t["title"]) != "" and
      match?(
        %{"instanceId" => i, "model" => m} when is_binary(i) and is_binary(m),
        t["modelSelection"]
      ) and
      t["providerInstanceId"] == t["modelSelection"]["instanceId"] and
      t["runtimeMode"] in ~w(approval-required auto-accept-edits auto full-access) and
      t["interactionMode"] in ~w(plan default) and
      not Enum.any?(~w(branch worktreePath activeOrderKey pinOrderKey), &blank?.(t[&1])) and
      Enum.all?(~w(linkedPullRequest branchPullRequest), &(t[&1] == nil or whole_link?(t[&1]))) and
      length(keys) == length(Enum.uniq(keys))
  end

  defp whole_link?(%{"repository" => r, "url" => u, "number" => n}),
    do: is_binary(r) and is_binary(u) and is_integer(n) and n > 0

  defp whole_link?(_), do: false

  defp readable_message?(m) do
    m["role"] in ["user", "assistant"] and is_list(m["attachments"]) and
      case m["context"] do
        nil -> true
        %{"records" => records} -> Enum.all?(records, &is_binary(&1["contextId"]))
      end
  end

  # --- generators ---------------------------------------------------------------------

  defp event do
    frequency([
      {1, let(fields <- thread_fields(), do: created(fields))},
      {4, message()},
      {2, let(fields <- thread_fields(), do: {"thread.meta-updated", fields})},
      {1, let(mode <- mode(), do: {"thread.runtime-mode-set", %{"runtimeMode" => mode}})},
      {1,
       let(
         mode <- oneof(["plan", "default", "chat", nil]),
         do: {"thread.interaction-mode-set", %{"interactionMode" => mode}}
       )},
      {1,
       let(
         link <- oneof([pr_link(), pr_link(), "broken", nil]),
         do: {"thread.pull-request-linked", %{"link" => link}}
       )},
      {1,
       let(link <- oneof([pr_link(), damaged_link()]), do: {"thread.pull-request-unlinked", link})},
      {1,
       let(
         [link <- oneof([pr_link(), damaged_link()]), state <- oneof(["open", "merged"])],
         do:
           {"thread.pull-request-synced",
            Map.merge(link, %{"snapshot" => %{"state" => state}, "stack" => nil})}
       )},
      {1, non_object()},
      {2, session()},
      {1, let(n <- integer(1, 9), do: {"thread.turn-start-requested", %{"createdAt" => at(n)}})},
      {1, exactly({"thread.deleted", %{"deletedAt" => "2026-09-01T00:00:00Z"}})},
      {1,
       exactly({"thread.pinned", %{"pinnedAt" => "2026-09-01T00:00:00Z", "pinOrderKey" => " "}})},
      {1, exactly({"thread.unsettled", %{"reason" => "user"}})}
    ])
  end

  defp session do
    let [
      status <- oneof(["starting", "running", "ready", "stopped", nil]),
      turn <- oneof(["turn-1", "turn-2", nil]),
      n <- integer(1, 9),
      damaged <- frequency([{5, false}, {1, true}])
    ] do
      session = %{"status" => status, "activeTurnId" => turn, "updatedAt" => at(n)}

      {"thread.session-set",
       if(damaged, do: %{"session" => "gone"}, else: %{"session" => session})}
    end
  end

  # hal-c2#2820: an event whose payload is not an object changes nothing.
  defp non_object do
    let [
          type <-
            oneof(~w(thread.created thread.deleted thread.archived thread.message-sent
          thread.meta-updated thread.reverted thread.turn-diff-completed thread.session-set)),
          payload <- oneof(["x", 7, [], [1], nil, true])
        ],
        do: {type, payload}
  end

  defp created(fields),
    do:
      {"thread.created",
       Map.merge(%{"threadId" => @id, "projectId" => "p", "createdAt" => at(0)}, fields)}

  defp thread_fields do
    let [
      title <- oneof(["Work", "", "  ", nil]),
      selection <-
        oneof([nil, 5, %{"instanceId" => "claudeAgent", "model" => "opus"}, %{"instanceId" => 1}]),
      branch <- oneof(["main", " ", ""]),
      order <- oneof(["a0", "", nil]),
      linked <-
        oneof([
          nil,
          legacy_link(7),
          legacy_link(8),
          Map.delete(legacy_link(7), "repository"),
          %{"url" => "nope"},
          "broken"
        ])
    ] do
      %{
        "title" => title,
        "modelSelection" => selection,
        "branch" => branch,
        "worktreePath" => branch,
        "activeOrderKey" => order,
        "linkedPullRequest" => linked
      }
    end
  end

  defp mode, do: oneof(["approval-required", "full-access", "yolo", nil])

  defp message do
    let [
      n <- integer(1, 4),
      role <- oneof(["user", "assistant", "system", "tool"]),
      streaming <- boolean(),
      attachments <-
        oneof([
          [],
          [%{"type" => "image", "id" => "i", "name" => "a.png"}],
          [%{"type" => "image"}],
          "x"
        ]),
      context <-
        oneof([:none, nil, "bad", %{"version" => 1, "records" => [record(), %{"kind" => 7}]}])
    ] do
      payload = %{
        "messageId" => "m#{n}",
        "role" => role,
        "text" => "text#{n}",
        "attachments" => attachments,
        "streaming" => streaming,
        "turnId" => nil,
        "createdAt" => at(n),
        "updatedAt" => at(n)
      }

      payload = if context == :none, do: payload, else: Map.put(payload, "context", context)
      {"thread.message-sent", payload}
    end
  end

  defp record,
    do: %{"version" => 1, "contextId" => "c1", "label" => "cart.ts", "kind" => "mention"}

  defp legacy_link(n),
    do: %{
      "projectId" => "p",
      "repository" => "acme/shop",
      "number" => n,
      "url" => "https://github.com/acme/shop/pull/#{n}"
    }

  defp pr_link do
    let n <- oneof([7, 8]) do
      %{
        "host" => "github.com",
        "repository" => "acme/shop",
        "number" => n,
        "url" => "https://github.com/acme/shop/pull/#{n}",
        "source" => "agent",
        "linkedAt" => at(0),
        "snapshot" => nil,
        "stack" => nil
      }
    end
  end

  # hal-c2#2795: an earlier install's event for a link with no repository.
  defp damaged_link do
    let [link <- pr_link(), how <- oneof([:missing, nil, 7])] do
      if how == :missing,
        do: Map.delete(link, "repository"),
        else: Map.put(link, "repository", how)
    end
  end

  defp at(n),
    do: DateTime.from_unix!(1_788_220_800 + n) |> DateTime.to_iso8601()
end
