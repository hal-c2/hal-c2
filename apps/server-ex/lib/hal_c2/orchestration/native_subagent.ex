defmodule HalC2.Orchestration.NativeSubagent do
  @moduledoc """
  A subagent the provider started itself (Grok's `task` tool, say), projected by the
  provider adapters.

  The parent thread gets a `provider_native` subagent entity with its node (under the
  run's root node) and turn item. Its work goes to a child thread, a subagent of the
  parent forked from that node: the task prompt as a user message, then the
  subagent's answer as an assistant message, with the work it reports in between
  (`item/5`). The provider runs the child, so the child thread has no run of its own.
  """

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Orchestration.{Entities, FileDiff, TurnWriter}

  @terminal ~w(completed failed interrupted cancelled)
  # Work open in a child thread; pending is a workflow's agent still to start.
  @open ~w(pending running)
  # What the subagent says and thinks is no tool call of its, for plugins that hear turns.
  @unheard ~w(assistant_message reasoning)

  @doc """
  Records a subagent the provider started as `native` (its tool call id) in the turn
  `ids`; `task` has `prompt`, `title`, `model`, and `reasoningEffort` from a provider
  that reports a subagent's effort (nil when it named none; Claude's is its `effort`
  option, under that name), and `id`, the name its
  provider resumes the subagent by, from one that knows it at the start. One still to
  start has the `status` `"pending"` and gets its `startedAt` from `show/3`; one that
  started a while ago has its `startedAt`. Returns the handle `append/2` and `finish/3`
  take.
  """
  def start(ids, native, task) do
    driver = Entities.driver(ids)
    instance = Entities.instance(ids)
    at = Entities.now()
    status = task["status"] || "running"
    started = if status == "running", do: task["startedAt"] || at
    id = "node:subagent:#{driver}:#{native}"
    child_id = HalC2.Environment.uuid4()
    child_root = "node:subagent-root:#{driver}:#{native}"
    item_id = "turn-item:subagent:#{id}"
    ref = Entities.provider_ref(native, driver)
    prompt = task["prompt"] || ""
    parent_state = stream(ids.thread)
    parent = parent_state |> StreamState.get("thread") |> Map.get(ids.thread, %{})
    run = StreamState.get(parent_state, "run")[ids.run]
    ordinal = length(StreamState.list(parent_state, "subagent")) + 1

    HalC2.Streams.transact(ids.thread, :thread, fn state ->
      item =
        Entities.turn_item(
          Map.put(ids, :node, id),
          item_id,
          "subagent",
          Orchestration.next_ordinal(state),
          status,
          at,
          %{
            "startedAt" => started,
            "title" => task["title"],
            "nodeId" => id,
            "subagentId" => id,
            "origin" => "provider_native",
            "driver" => driver,
            "providerInstanceId" => instance,
            "childThreadId" => child_id,
            "prompt" => prompt,
            "result" => nil,
            "nativeItemRef" => ref
          }
        )

      {[
         Orchestration.create("subagent", id, %{
           "id" => id,
           "threadId" => ids.thread,
           "runId" => ids.run,
           "parentNodeId" => ids.root_node,
           "origin" => "provider_native",
           "createdBy" => "agent",
           "driver" => driver,
           "providerInstanceId" => instance,
           "providerThreadId" => nil,
           "childThreadId" => child_id,
           "nativeTaskRef" => ref,
           "nativeTaskId" => task["id"],
           "prompt" => prompt,
           "title" => task["title"],
           "model" => task["model"],
           "status" => status,
           "result" => nil,
           "startedAt" => started,
           "completedAt" => nil,
           "updatedAt" => at
         }),
         Orchestration.create(
           "node",
           id,
           Entities.node(ids, id, "subagent", status, started, %{
             "countsForRun" => false,
             "nativeItemRef" => ref
           })
         ),
         Orchestration.create("turn-item", item_id, item)
       ], item}
    end)
    |> observe_started(ids, parent["projectId"])

    child =
      Entities.thread(
        %{
          "threadId" => child_id,
          "projectId" => parent["projectId"],
          "title" => title(parent["title"] || "", task["title"], prompt, ordinal),
          "modelSelection" => child_selection(parent["modelSelection"], task),
          "runtimeMode" => parent["runtimeMode"],
          "interactionMode" => Entities.in_run(parent, run)["interactionMode"],
          "createdBy" => "agent",
          "creationSource" => "provider"
        },
        at
      )
      |> Map.merge(%{
        # A subagent starts awake, whatever state its parent is in.
        "archivedAt" => nil,
        "settledOverride" => nil,
        "settledAt" => nil,
        "snoozedUntil" => nil,
        "snoozedAt" => nil,
        "lastVisitedAt" => nil,
        "deletedAt" => nil,
        "worktreePath" => parent["worktreePath"],
        "branch" => parent["branch"],
        "lineage" => %{
          "parentThreadId" => ids.thread,
          "relationshipToParent" => "subagent",
          "rootThreadId" => get_in(parent, ["lineage", "rootThreadId"]) || ids.thread
        },
        "forkedFrom" => %{"type" => "node", "nodeId" => id}
      })

    sub = %{
      id: id,
      item: item_id,
      thread: ids.thread,
      run: ids.run,
      child: child_id,
      root: child_root,
      native: native,
      driver: driver,
      sender: ids.thread,
      project: parent["projectId"],
      text: ""
    }

    HalC2.Streams.transact(child_id, :thread, fn state ->
      changes =
        Enum.map(conversation(state, sub, :user, prompt, at), fn {kind, id, entity} ->
          Orchestration.create(kind, id, entity)
        end)

      {[Orchestration.create("thread", child_id, child) | changes], :ok}
    end)

    sub
  end

  # Plugins that hear turns hear the agent start the subagent, a call of its turn's
  # that the turn writer never sees (`HalC2.Plugins.observe/1`).
  defp observe_started(item, ids, project) do
    if HalC2.Plugins.observing?() do
      item
      |> TurnWriter.observed_item()
      |> Map.merge(%{
        "type" => "turn.item",
        "threadId" => ids.thread,
        "runId" => ids.run,
        "provider" => Entities.driver(ids),
        "projectId" => project
      })
      |> HalC2.Plugins.observe()
    end
  end

  @doc """
  Reopens a subagent the provider resumed with `message` (Claude's SendMessage to a
  subagent it started earlier): the subagent `entity` runs again, and the message is
  the next thing its child thread says, where the answer to it will follow. A subagent
  the provider resumed by itself has no message (nil), and its thread gets none. Works from
  the thread's record alone, so a runtime that has forgotten the subagent can resume
  it. It keeps the run that started it, and records the run that resumed it
  (`"resumedRunId"`), whose runtime drives it now (`TurnWriter.abandon/5`'s `lost:`).
  Returns the handle `append/2` and `finish/3` take.
  """
  def resume(ids, %{"id" => id, "childThreadId" => child} = entity, message) do
    driver = Entities.driver(ids)
    native = get_in(entity, ["nativeTaskRef", "nativeId"])
    at = Entities.now()

    {said, project} =
      HalC2.Streams.read(child, fn state ->
        {state |> StreamState.all("message") |> Enum.count(),
         (StreamState.get(state, "thread")[child] || %{})["projectId"]}
      end)

    sub = %{
      id: id,
      item: "turn-item:subagent:#{id}",
      thread: entity["threadId"],
      run: ids.run,
      child: child,
      root: "node:subagent-root:#{driver}:#{native}",
      # Its own messages, after those the child thread already has.
      native: "#{native}:resume:#{said}",
      ordinal: 100 + 2 * said,
      driver: driver,
      sender: entity["threadId"],
      project: project,
      text: ""
    }

    # Running again, so no longer what a restart cut off (`Recovery.cut_off?/1`).
    open =
      &Map.merge(&1, %{
        "status" => "running",
        "completedAt" => nil,
        "result" => nil,
        "statusDetail" => nil,
        "updatedAt" => at
      })

    # A subagent that had stopped keeps the span it worked, and works again from now,
    # so the turns between are none of its (`HalC2.Plugins.Host.history/3`).
    reopen = fn
      %{"completedAt" => stopped} = task when is_binary(stopped) ->
        task
        |> Map.put(
          "workedSpans",
          (task["workedSpans"] || []) ++
            [%{"from" => task["resumedAt"] || task["startedAt"], "to" => stopped}]
        )
        |> Map.put("resumedAt", at)
        |> open.()

      task ->
        open.(task)
    end

    resumed = if is_binary(ids[:run]), do: &Map.put(&1, "resumedRunId", ids.run), else: & &1

    HalC2.Streams.transact(sub.thread, :thread, fn state ->
      {[
         Orchestration.upsert(state, "subagent", id, &(&1 |> reopen.() |> resumed.())),
         Orchestration.upsert(
           state,
           "node",
           id,
           &Map.merge(&1, %{"status" => "running", "completedAt" => nil})
         ),
         Orchestration.upsert(state, "turn-item", sub.item, open)
       ]
       |> Enum.filter(&is_tuple/1), :ok}
    end)

    # A resume the store dropped takes what the subagent does next with it: recorded, that
    # work would read as an earlier run's, whose end would end it (#1465).
    HalC2.Streams.unrecorded_with(child, sub.thread)

    if message do
      HalC2.Streams.transact(child, :thread, fn state ->
        {Enum.map(conversation(state, sub, :user, message, at), fn {kind, id, entity} ->
           Orchestration.create(kind, id, entity)
         end), :ok}
      end)
    end

    sub
  end

  @doc """
  The run whose runtime drives provider subagent `entity` now: the run that last
  resumed it (`resume/3`), else the one that started it. A run's cleanup takes a
  subagent, with its node and item (`keys/1`), only as this run's.
  """
  def run(entity), do: entity["resumedRunId"] || entity["runId"]

  @doc "Whether the provider ran a subagent of its own in run `run` of thread `state`."
  def ran?(state, run) do
    state
    |> StreamState.list("subagent")
    |> Enum.any?(&(&1["origin"] == "provider_native" and run(&1) == run))
  end

  @doc "The `{kind, id}`s of provider subagent `id` in its parent thread: it, its node and item."
  def keys(id), do: [{"subagent", id}, {"node", id}, {"turn-item", "turn-item:subagent:#{id}"}]

  @doc """
  The run that drives each provider subagent of thread `state` now (`run/1`), by each
  of its `keys/1`: where a run's cleanup reads which run records are of, these read
  as of that run, whatever run started them.
  """
  def driven(state) do
    for {id, %{"origin" => "provider_native"} = entity} <- StreamState.get(state, "subagent"),
        key <- keys(id),
        into: %{},
        do: {key, run(entity)}
  end

  @doc "Appends streamed answer text to the subagent's child thread."
  def append(sub, ""), do: sub

  def append(sub, text) do
    sub = %{sub | text: sub.text <> text}
    at = Entities.now()

    HalC2.Streams.transact(sub.child, :thread, fn state ->
      changes =
        Enum.map(conversation(state, sub, :assistant, sub.text, at), fn {kind, id, entity} ->
          if StreamState.fetch(state, kind, id),
            do:
              Orchestration.upsert(
                state,
                kind,
                id,
                &Map.merge(&1, Map.drop(entity, ["createdAt", "startedAt", "ordinal"]))
              ),
            else: Orchestration.create(kind, id, entity)
        end)

      {Enum.filter(changes, &is_tuple/1), :ok}
    end)

    sub
  end

  @doc """
  Sets the subagent's task after it started: its entity and turn item, and the
  user message its child thread opened with, and with `title` the title of all
  three. For a provider that names the task only after the subagent is already
  running.
  """
  def prompt(sub, text, title \\ nil) do
    at = Entities.now()
    named = if title, do: %{"title" => title}, else: %{}
    put = &Map.merge(&1, Map.merge(named, %{"prompt" => text, "updatedAt" => at}))

    HalC2.Streams.transact(sub.thread, :thread, fn state ->
      {[
         Orchestration.upsert(state, "subagent", sub.id, put),
         Orchestration.upsert(state, "turn-item", sub.item, put)
       ]
       |> Enum.filter(&is_tuple/1), :ok}
    end)

    HalC2.Streams.transact(sub.child, :thread, fn state ->
      thread =
        if title,
          do: [Orchestration.upsert(state, "thread", sub.child, &Map.merge(&1, named))],
          else: []

      changes =
        Enum.map(conversation(state, sub, :user, text, at), fn {kind, id, entity} ->
          if StreamState.fetch(state, kind, id),
            do:
              Orchestration.upsert(
                state,
                kind,
                id,
                &Map.merge(&1, Map.drop(entity, ["createdAt", "startedAt", "ordinal"]))
              ),
            else: Orchestration.create(kind, id, entity)
        end)

      {Enum.filter(thread ++ changes, &is_tuple/1), :ok}
    end)

    sub
  end

  @doc """
  Shows the subagent as `status` while it runs: its entity, node and turn item. One that
  was pending until now started at `started`, or now.
  """
  def show(sub, status, started \\ nil) do
    at = Entities.now()

    put = fn entity ->
      begun = entity["startedAt"] || if(status == "running", do: started || at)
      Map.merge(entity, %{"status" => status, "startedAt" => begun, "updatedAt" => at})
    end

    HalC2.Streams.transact(sub.thread, :thread, fn state ->
      {[
         Orchestration.upsert(state, "subagent", sub.id, put),
         Orchestration.upsert(state, "node", sub.id, put),
         Orchestration.upsert(state, "turn-item", sub.item, put)
       ]
       |> Enum.filter(&is_tuple/1), :ok}
    end)

    sub
  end

  @doc """
  Records on the subagent the workflow it runs (`OrchestrationV2SubagentWorkflow`): its
  phases and agents, whatever threads those have.
  """
  def workflow(sub, workflow) do
    put = &(&1 && Map.merge(&1, %{"workflow" => workflow, "updatedAt" => Entities.now()}))

    HalC2.Streams.transact(sub.thread, :thread, fn state ->
      {[Orchestration.upsert(state, "subagent", sub.id, put)] |> Enum.filter(&is_tuple/1), :ok}
    end)
  end

  @doc """
  `subagent`, which ended as `status` at `at`, with the agents of the workflow it ran, if
  it did, ended too: for an end written from the record, by whoever has no runtime to
  tell it how each of them did.
  """
  def end_agents(%{"workflow" => %{"agents" => agents} = workflow} = subagent, status, at) do
    {:ok, at, _} = DateTime.from_iso8601(at)
    ended = %{"state" => status, "completedAt" => DateTime.to_unix(at, :millisecond)}

    agents =
      for agent <- agents,
          do: if(agent["state"] in ~w(queued running), do: Map.merge(agent, ended), else: agent)

    Map.put(subagent, "workflow", %{workflow | "agents" => agents})
  end

  def end_agents(subagent, _status, _at), do: subagent

  @doc """
  Shows what the running subagent is doing now, on its entity and its turn item. A command
  can hold a call of `request_secret`: its value stays out (`HalC2.SecretInput`).
  """
  def progress(sub, text, opts \\ []) do
    at = Entities.now()
    text = HalC2.SecretInput.hide_text(text)
    put = &Map.merge(&1, %{"progress" => text, "updatedAt" => at})

    HalC2.Streams.transact(sub.thread, :thread, fn state ->
      {[
         Orchestration.upsert(state, "subagent", sub.id, put),
         Orchestration.upsert(state, "turn-item", sub.item, put)
       ]
       |> Enum.filter(&is_tuple/1), :ok}
    end)

    # `thinking: true` also shows it in the child thread, as one thinking item that
    # holds the latest progress and ends with the subagent.
    if opts[:thinking],
      do:
        item(sub, "#{sub.native}:progress", "reasoning", "running", %{
          "title" => "Subagent progress",
          "text" => text,
          "streaming" => true
        }),
      else: sub
  end

  @doc """
  A provider subagent, or its turn item, `entity` as it stands once it ended: without the
  command it was running, which is what a Codex subagent's `progress/3` holds. Another
  provider's sums up the work, and stays with one that ended without an answer.
  """
  def drop_command(%{"origin" => "provider_native", "driver" => "codex"} = entity),
    do: Map.delete(entity, "progress")

  def drop_command(entity), do: entity

  @doc """
  Writes the subagent's own work into its child thread, for a provider that reports
  it (Claude's messages under the subagent's tool call): a turn item of `type` for its
  `native` id, created the first time and updated with `status` and `fields` after
  that. An `"assistant_message"` (its `text` in `fields`) is something the subagent
  said; the latest is its answer unless the provider reports another.
  """
  def item(sub, native, type, status, fields) do
    # What was held is older than this: it goes first, or is what this replaces.
    sub = sub |> drop_held(native) |> write_held()
    at = Entities.now()
    ids = child_ids(sub)
    item_id = "turn-item:#{sub.driver}:#{native}"
    message_id = if type == "assistant_message", do: "message:#{sub.driver}:#{native}"

    fields =
      if message_id,
        do: Map.merge(%{"messageId" => message_id, "streaming" => false}, fields),
        else: fields

    put =
      Map.merge(fields, %{"status" => status, "updatedAt" => at})
      |> then(&if(status in @terminal, do: Map.put(&1, "completedAt", at), else: &1))

    HalC2.Streams.transact(sub.child, :thread, fn state ->
      # An item can become a message after it was created as something else (a block
      # Claude reported under another's id), so the message is created when missing.
      message =
        cond do
          message_id == nil ->
            nil

          StreamState.fetch(state, "message", message_id) ->
            Orchestration.upsert(
              state,
              "message",
              message_id,
              &Map.merge(&1, %{"text" => fields["text"], "updatedAt" => at})
            )

          true ->
            Orchestration.create(
              "message",
              message_id,
              Entities.message(ids, message_id, "assistant", fields["text"] || "", false, at, %{
                "createdBy" => "agent",
                "creationSource" => "provider"
              })
            )
        end

      {changes, stored} =
        case StreamState.fetch(state, "turn-item", item_id) do
          nil ->
            item =
              Entities.turn_item(
                ids,
                item_id,
                type,
                Orchestration.next_ordinal(state),
                status,
                at,
                fields
              )
              |> Map.put("nativeItemRef", Entities.provider_ref(native, sub.driver))

            {[message, Orchestration.create("turn-item", item_id, item)], item}

          # An item that had ended (`finish/4` cut it short) is heard of no more.
          %{"status" => was} when was in @terminal ->
            {[Orchestration.upsert(state, "turn-item", item_id, &FileDiff.put(&1, put)), message],
             nil}

          stored ->
            {[Orchestration.upsert(state, "turn-item", item_id, &FileDiff.put(&1, put)), message],
             FileDiff.put(stored, put)}
        end

      {Enum.filter(changes, &is_tuple/1), stored}
    end)
    # Heard once, as it first ends (`TurnWriter`'s `heard_end/3`).
    |> then(&if(&1 != nil and status in @terminal and type not in @unheard, do: observe(sub, &1)))

    if message_id, do: Map.put(sub, :said, fields["text"]), else: sub
  end

  @doc """
  Whether the item `native` of the subagent's own work was cut short by a stop. What its
  provider says of it afterwards can add output, and does not run it again (upstream #32411).
  """
  def cut_short?(sub, native) do
    HalC2.Streams.read(sub.child, fn state ->
      match?(
        %{"status" => "interrupted"},
        StreamState.fetch(state, "turn-item", "turn-item:#{sub.driver}:#{native}")
      )
    end)
  end

  @doc """
  Holds the `text` so far of a message `native` that `item/5` has started and that still
  streams, for `write_held/1` to write once in place of every chunk. The runtime calls that
  on its flush timer (`TurnWriter.flush_soon/1`); `item/5` and `finish/4` do so by themselves.
  """
  def hold(sub, native, text) do
    held = sub |> Map.get(:held, %{}) |> Map.put(native, text)
    Map.merge(sub, %{held: held, said: text})
  end

  @doc "Writes the subagent's thinking so far, `text`, as its item `native`."
  def thought(sub, native, text),
    do: item(sub, native, "reasoning", "completed", %{"text" => text, "streaming" => false})

  @doc "`hold/3` for a thought `thought/3` has started, which is nothing the subagent said."
  def hold_thought(sub, native, text) do
    held = sub |> Map.get(:held, %{}) |> Map.put(native, {:thought, text})
    Map.put(sub, :held, held)
  end

  @doc "Writes the text `hold/3` and `hold_thought/3` held; the handle holds none after it."
  def write_held(%{held: held} = sub) do
    said = Map.get(sub, :said)

    held
    |> Enum.reduce(Map.delete(sub, :held), fn
      {native, {:thought, text}}, sub ->
        thought(sub, native, text)

      {native, text}, sub ->
        item(sub, native, "assistant_message", "completed", %{"text" => text})
    end)
    |> then(&if(said, do: Map.put(&1, :said, said), else: &1))
  end

  def write_held(sub), do: sub

  defp drop_held(%{held: held} = sub, native), do: %{sub | held: Map.delete(held, native)}
  defp drop_held(sub, _native), do: sub

  @doc """
  Plugins that hear turns hear `item`, a turn item of the subagent's work that ended,
  as their parent turn's, marked `"subagent"` (`HalC2.Plugins.observe/1`): the agent
  used the tool, though not in its own turn. `item/5` hears what it writes; this is
  for work a provider reports that the child thread does not show.
  """
  def observe(sub, item) do
    if HalC2.Plugins.observing?() and is_map(item) do
      item
      |> TurnWriter.observed_item()
      |> Map.merge(%{
        "type" => "turn.item",
        "threadId" => sub.thread,
        "runId" => Map.get(sub, :run),
        # The provider of the run that started it, though the thread went on in another.
        "provider" => sub.driver,
        "projectId" => Map.get(sub, :project) || parent_project(sub.thread),
        "subagent" => true
      })
      |> HalC2.Plugins.observe()
    end

    :ok
  end

  # A handle from before it kept the project (one an upgrade in place left running)
  # finds it on the parent thread.
  defp parent_project(thread_id) do
    HalC2.Streams.read(thread_id, fn state ->
      (StreamState.get(state, "thread")[thread_id] || %{})["projectId"]
    end)
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  @doc """
  Records what the provider says the subagent ran on only once it has: its `"model"`, or
  the `"effort"` its launch did not name, when `offers?` says its model has one. Its
  thread's selection takes either; one its launch did name stays. An effort known of it
  stays its own whatever the model is called.
  """
  def reported(sub, said, offers? \\ fn _model -> true end) do
    if model = said["model"] do
      HalC2.Streams.transact(sub.thread, :thread, fn state ->
        named = &Map.update!(&1, "model", fn known -> known || model end)
        known? = StreamState.fetch(state, "subagent", sub.id) != nil
        change = if known?, do: Orchestration.upsert(state, "subagent", sub.id, named)
        {Enum.filter([change], &is_tuple/1), :ok}
      end)
    end

    HalC2.Streams.transact(sub.child, :thread, fn state ->
      thread = StreamState.fetch(state, "thread", sub.child)

      change =
        if thread, do: Orchestration.upsert(state, "thread", sub.child, &ran(&1, said, offers?))

      {Enum.filter([change], &is_tuple/1), :ok}
    end)

    :ok
  end

  @doc """
  Records `model`, the first the provider names for the subagent, unless its record has one:
  the runtime that asks may not know what the launch named, as over an update of the MC.
  """
  def name_model(sub, model) do
    record = HalC2.Streams.read(sub.thread, &StreamState.fetch(&1, "subagent", sub.id))
    if record["model"] == nil, do: reported(sub, %{"model" => model}), else: :ok
  end

  defp ran(thread, said, offers?) do
    was = thread["modelSelection"] || %{}
    selection = subagent_selection(was, said["model"])

    known =
      for %{"id" => id, "value" => effort} <- was["options"] || [],
          id in ["reasoningEffort", "effort"],
          do: {id, effort}

    heard =
      if said["effort"] && offers?.(selection["model"]),
        do: [{"effort", said["effort"]}],
        else: []

    selection =
      Enum.reduce(known ++ heard, selection, fn {id, effort}, selection ->
        with_effort(selection, id, effort)
      end)

    Map.put(thread, "modelSelection", selection)
  end

  @doc "Whether the subagent's item `native` (`item/5`) ended in its thread."
  def ended?(sub, native) do
    id = "turn-item:#{sub.driver}:#{native}"
    item = HalC2.Streams.read(sub.child, &StreamState.fetch(&1, "turn-item", id))
    match?(%{"status" => status} when status in @terminal, item)
  end

  @doc "What the subagent said so far, or nil."
  def said(sub), do: nilify(Map.get(sub, :said) || sub.text)

  @doc """
  Settles the subagent as `status` with its `result` (the answer it streamed when the
  provider reports none). With `summary: true` the result only sums up its work (a
  background task's end), so it is the answer only when the subagent said nothing. With
  `cut_off: true` it went with the process that ran it (`Recovery.cut_off/1`). It ended
  now, or `at:` the time its provider gives. Subagents of its own still at work end with
  it, but for the handles in `running:`, which are to be finished themselves.
  """
  def finish(sub, status, result, opts \\ []) do
    status = if status in @terminal, do: status, else: "completed"
    sub = write_held(sub)
    said = Map.get(sub, :said)
    result = if result in [nil, ""], do: nilify(said || sub.text), else: result

    sub =
      cond do
        # What the subagent said (`item/5`) is in its thread, the latest its answer,
        # which the provider's result repeats with more around it (Claude adds the
        # agent's id and usage); a result that does not repeat it follows as its answer.
        # A summary that only repeats the end of what was said (a message per message
        # id keeps all of it in one) is already in the thread.
        said != nil and result != nil and not Keyword.get(opts, :summary, false) and
          not String.contains?(result, String.trim(said)) and
            not String.contains?(said, String.trim(result)) ->
          item(sub, "#{sub.native}:message:result", "assistant_message", "completed", %{
            "text" => result
          })

        said == nil and sub.text == "" and result != nil ->
          append(sub, result)

        true ->
          sub
      end

    at = Entities.now()
    ended = opts[:at] || at
    done = &Map.merge(&1, %{"status" => status, "completedAt" => ended})

    # The calls it left running end with it, heard as they end, before its parent's
    # turn can: a call cut short is still a use.
    for item <- settle_child(sub, status, at, nil, Enum.map(opts[:running] || [], & &1.item)),
        item["type"] not in @unheard,
        do: observe(sub, item)

    HalC2.Streams.transact(sub.thread, :thread, fn state ->
      {[
         Orchestration.upsert(state, "subagent", sub.id, fn task ->
           Map.merge(drop_command(task), %{
             "status" => status,
             "result" => result,
             "completedAt" => ended,
             "updatedAt" => at
           })
         end),
         Orchestration.upsert(state, "node", sub.id, done),
         Orchestration.upsert(state, "turn-item", sub.item, fn item ->
           item = if opts[:cut_off], do: Orchestration.Recovery.cut_off(item), else: item

           Map.merge(drop_command(item), %{
             "status" => status,
             "result" => result,
             "completedAt" => ended,
             "updatedAt" => at
           })
         end)
       ]
       |> Enum.filter(&is_tuple/1), :ok}
    end)

    sub
  end

  @doc """
  Ends the still-running work in the child threads of `thread_id`'s provider
  subagents as `status`, from the thread's record alone: for an end no runtime
  reports (the thread was deleted), where no handle survives to `finish/3`.
  """
  def settle_children(thread_id, status) do
    at = Entities.now()

    for subagent <- StreamState.list(stream(thread_id), "subagent"),
        subagent["origin"] == "provider_native",
        is_binary(subagent["childThreadId"]) do
      settle_child(%{child: subagent["childThreadId"]}, status, at)
    end

    :ok
  end

  @doc """
  Ends the still-running work in the child threads of the provider subagents of
  `thread_id`'s run `run_id`, each as its subagent ended or as `status`: for a run
  ended from the thread's record (`TurnWriter.abandon/5`), whose runtime's own end of
  them the store refused or that crashed before it. The run's subagents are those it
  drives now (`run/1`): one a later run resumed is that run's. With `ended`, the
  `{kind, id}`s that runtime ended, less any a later run drives now, the subagents it
  ended are settled whichever run they are of (one it resumed), and the run's it keeps
  running are left to it, unless `keep?` is false (the runtime went, and its
  app-server with them). A child thread the store refuses raises.

  A later run can resume a subagent as this settles it, and start work in its thread.
  What runs in the thread is read before which run drives the subagent, and only that
  ends: a resume records its run (`resume/3`) before the work it starts, so the work
  of a run whose resume this does not see is not among it.
  """
  def settle_run_children(thread_id, run_id, status, at, ended \\ nil, keep? \\ true) do
    for %{"id" => id, "origin" => "provider_native", "childThreadId" => child} = subagent <-
          StreamState.list(stream(thread_id), "subagent"),
        is_binary(child),
        # Only the run's own or the ones its runtime ended can settle: a subagent passes
        # from a run only to a later one, so no other's thread is read.
        run(subagent) == run_id or (ended != nil and {"subagent", id} in ended),
        # Its thread's work, then the subagent as it stands after it.
        open = running(child),
        parent = stream(thread_id),
        subagent = StreamState.get(parent, "subagent")[id],
        settles?(parent, subagent, run_id, ended, keep?) do
      ended = if subagent["status"] in @terminal, do: subagent["status"], else: status
      settle_child(%{child: child}, ended, at, open)
    end

    :ok
  end

  defp running(child),
    do:
      HalC2.Streams.read(child, fn state ->
        for item <- StreamState.list(state, "turn-item"),
            item["status"] in @open,
            into: MapSet.new(),
            do: item["id"]
      end)

  defp settles?(_state, nil, _run_id, _ended, _keep?), do: false
  defp settles?(_state, subagent, run_id, nil, _keep?), do: run(subagent) == run_id

  # What the runtime ended is settled whichever run it is of, but not once a later run
  # drives it (`TurnWriter`'s `unless_later/3`, as the subagent stands now).
  defp settles?(state, %{"id" => id} = subagent, run_id, ended, keep?),
    do:
      ({"subagent", id} in ended and not later?(state, run(subagent), run_id)) or
        (run(subagent) == run_id and (not keep? or subagent["status"] in @terminal))

  defp later?(state, run, than) do
    runs = StreamState.get(state, "run")

    case {(runs[run] || %{})["ordinal"], (runs[than] || %{})["ordinal"]} do
      {ordinal, other} when is_integer(ordinal) and is_integer(other) -> ordinal > other
      _ -> false
    end
  end

  # Work still open in the child thread (a tool call, the progress) ends with it: of
  # `only`, the ids of the work to end, what still runs, and none of `keep`. A subagent the
  # child had (a workflow's agent) ends whole, its own thread too. Returns the items it
  # ended, those of such threads after the child's own, as they are now.
  defp settle_child(sub, status, at, only \\ nil, keep \\ []) do
    HalC2.Streams.transact(sub.child, :thread, fn state ->
      ended =
        for item <- StreamState.list(state, "turn-item"),
            item["status"] in @open and (only == nil or item["id"] in only),
            item["id"] not in keep do
          item
          |> drop_command()
          |> Map.merge(%{"status" => status, "completedAt" => at, "updatedAt" => at})
          |> then(
            &if(Map.has_key?(&1, "streaming"), do: Map.put(&1, "streaming", false), else: &1)
          )
        end

      end_now = &Map.merge(&1, %{"status" => status, "completedAt" => at})

      subagents =
        for %{"subagentId" => id} <- ended,
            kind <- ["subagent", "node"],
            StreamState.fetch(state, kind, id),
            do:
              Orchestration.upsert(
                state,
                kind,
                id,
                &(&1 |> drop_command() |> end_now.() |> end_agents(status, at))
              )

      {ended
       |> Enum.map(fn item ->
         Orchestration.upsert(state, "turn-item", item["id"], fn _ -> item end)
       end)
       |> Enum.concat(subagents)
       |> Enum.filter(&is_tuple/1), ended}
    end)
    |> then(fn ended ->
      nested =
        for %{"type" => "subagent", "childThreadId" => child} when is_binary(child) <- ended,
            item <- settle_child(%{child: child}, status, at),
            do: item

      ended ++ nested
    end)
  end

  defp child_ids(sub),
    do: %{thread: sub.child, run: nil, root_node: sub.root, provider_thread: nil}

  # The child's message and its turn item (`makeSubagentConversationArtifacts`), after
  # whatever the child thread already shows.
  defp conversation(state, sub, role, text, at) do
    native = "#{sub.native}:#{if role == :user, do: "prompt", else: "message:result"}"
    message_id = "message:#{sub.driver}:#{native}"
    item_id = "turn-item:#{sub.driver}:#{native}"
    ids = child_ids(sub)
    sender = if role == :user, do: %{"senderThreadId" => sub.sender}, else: %{}

    message =
      Entities.message(ids, message_id, Atom.to_string(role), text, false, at, %{
        "createdBy" => "agent",
        "creationSource" => "provider"
      })
      |> Map.merge(sender)

    fields =
      if role == :user,
        do:
          Map.merge(sender, %{
            "createdBy" => "agent",
            "creationSource" => "provider",
            "inputIntent" => "turn_start",
            "attachments" => []
          }),
        else: %{"streaming" => false}

    item =
      Entities.turn_item(
        ids,
        item_id,
        "#{role}_message",
        max(
          Orchestration.next_ordinal(state),
          Map.get(sub, :ordinal, 100) + if(role == :user, do: 0, else: 1)
        ),
        "completed",
        at,
        Map.merge(fields, %{"messageId" => message_id, "text" => text})
      )
      |> Map.put("nativeItemRef", %{
        "driver" => sub.driver,
        "nativeId" => native,
        "strength" => "weak"
      })

    [{"message", message_id, message}, {"turn-item", item_id, item}]
  end

  # A subagent on its own model keeps the parent's instance but not its options:
  # the parent's reasoning effort belongs to the parent's model.
  defp subagent_selection(parent, nil), do: parent

  defp subagent_selection(parent, model) do
    parent = parent || %{}

    if parent["model"] in [nil, model],
      do: Map.put(parent, "model", model),
      else: parent |> Map.put("model", model) |> Map.delete("options")
  end

  # The child's title (upstream `subagentThreadTitle`): its given title, else its
  # prompt, cut to 72 characters; with neither, it is named after its parent. The
  # cut counts UTF-16 units as upstream's did, and never falls through a character
  # (an emoji's surrogate pair), which clients would show as a replacement glyph.
  defp title(parent_title, given, prompt, ordinal) do
    case trimmed(given) || trimmed(prompt) do
      nil -> "#{parent_title} subagent #{ordinal}"
      detail -> cut(detail, 72, 69)
    end
  end

  defp cut(text, limit, keep) do
    if utf16_length(text) > limit, do: grapheme_prefix(text, keep) <> "...", else: text
  end

  # The longest prefix of `text` within `budget` UTF-16 units that ends on a
  # grapheme boundary, so the cut never falls through a surrogate pair, a
  # joined sequence, a flag, or a variation selector.
  defp grapheme_prefix(text, budget) do
    text
    |> String.graphemes()
    |> Enum.reduce_while({0, []}, fn grapheme, {used, kept} ->
      length = utf16_length(grapheme)

      if used + length <= budget,
        do: {:cont, {used + length, [grapheme | kept]}},
        else: {:halt, {used, kept}}
    end)
    |> elem(1)
    |> Enum.reverse()
    |> Enum.join()
  end

  defp utf16_length(text),
    do: text |> :unicode.characters_to_binary(:utf8, :utf16) |> byte_size() |> div(2)

  defp trimmed(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      text -> text
    end
  end

  defp trimmed(_value), do: nil

  defp nilify(""), do: nil
  defp nilify(text), do: text

  defp stream(thread_id), do: HalC2.Streams.state(thread_id)

  # The child runs on the model the provider names, else the parent's. A provider
  # that reports a subagent's effort gives the child that effort, and one that named
  # none leaves it unset rather than copying the parent's (pingdotgg/t3code#24467).
  defp child_selection(%{} = selection, task) do
    selection = subagent_selection(selection, task["model"])

    Enum.reduce(["reasoningEffort", "effort"], selection, fn option, selection ->
      case task do
        %{^option => effort} -> with_effort(selection, option, effort)
        _ -> selection
      end
    end)
  end

  defp child_selection(selection, %{"model" => model}),
    do: subagent_selection(selection, model)

  defp child_selection(selection, _task), do: selection

  # `selection` with the effort option `id` as `effort`, or without one when that is nil.
  defp with_effort(selection, id, effort) do
    options = Enum.reject(selection["options"] || [], &(&1["id"] == id))
    named = if is_binary(effort), do: [%{"id" => id, "value" => effort}], else: []
    Map.put(selection, "options", options ++ named)
  end
end
