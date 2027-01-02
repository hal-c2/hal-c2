defmodule HalC2.Orchestration.TurnWriter do
  @moduledoc """
  Writes a provider turn into its thread's log; shared by the provider runtimes.

  A runtime keeps a state map with `:thread_id`, `:turn` (holding the run's
  `ids`), `:items` (native item id to its turn item, node, and message),
  `:buffer`, and `:flush_timer`. Streamed text and output are buffered for
  `@flush_ms` and written as appends; the runtime forwards its `:flush` message to
  `flush/1`.
  """

  alias HalC2.Orchestration

  alias HalC2.Orchestration.{
    CommandOutput,
    CommandTail,
    Compact,
    ContinuationRetry,
    Entities,
    NativeSubagent,
    Recovery,
    SecretRequests,
    SideChat,
    TurnWatch,
    Unrecorded,
    UserFacingErrors
  }

  alias HalC2.PullRequests.{Opened, ShellMerge}
  alias HalC2.StreamState

  @flush_ms 50
  @active_runs ~w(preparing starting running waiting)
  @open ~w(pending running waiting)
  # What a provider may keep running after its turn ends (`HalC2.Projection.BackgroundWork`).
  @background_work ~w(command_execution dynamic_tool subagent)
  @text_ms 400

  @doc """
  Why a turn could not start, for its failed run: the provider (`label`) exited
  (`:closed`), or refused with `reason`.
  """
  def start_failure(_label, :closed), do: "The provider stopped while starting the turn."

  # A refusal the MC knows the cause of (`UserFacingErrors.turn_failure/1`).
  def start_failure(_label, {:refused, cause}), do: UserFacingErrors.turn_failure(cause)

  # A step of starting the turn failed: the provider's own words where it gave
  # any, and what the step's failure means otherwise.
  def start_failure(label, {step, reason})
      when step in [:open_session, :resume_thread, :turn_start] do
    case explanation(reason) do
      nil -> UserFacingErrors.turn_failure(step)
      text -> "#{label} could not start: #{text}"
    end
  end

  def start_failure(label, reason) when is_binary(reason),
    do: "#{label} could not start: #{reason}"

  def start_failure(label, reason),
    do: "#{label} could not start: #{HalC2.ProviderEnding.words(reason)}"

  defp explanation(%{"message" => message}), do: explanation(message)

  defp explanation(message) when is_binary(message) do
    if String.trim(message) == "", do: nil, else: message
  end

  defp explanation(_reason), do: nil

  # A failed turn the provider gave no reason for still says it failed.
  defp unexplained("failed", failure) do
    if explanation(failure) == nil and not is_map(failure),
      do: UserFacingErrors.turn_failure(:internal),
      else: failure
  end

  defp unexplained(_status, failure), do: failure

  @doc "The turn item id for a provider's native item."
  def item_id(ids, native), do: "turn-item:#{Entities.driver(ids)}:#{native}"

  # Drivers whose runtime confirms a run when the provider says it started the turn
  # (`confirmed/2`).
  @acknowledging ~w(codex claudeAgent muse)

  @doc """
  Creates the turn item (and its node) for a native item the first time it is seen.
  `kind` is `:assistant`, `:reasoning`, `:command`, `:file`, `:search`, `:web`, `:tool`,
  `:image` (a tool call that generates one), `:compaction`, `:notice` (a message the provider itself announced), or `:error`
  (a provider failure, such as a retry);
  `fields` are the item type's own fields. An item confirms the run reached its provider
  (`confirmed/2`) unless the runtime still holds its prompt (`prompt_held`, as Pi's does
  while it compacts), replays work the provider did before the turn (`replaying`, as
  Pi's does taking over a wake), has sent the prompt to follow work the provider is
  still at and not seen the provider deliver it (`follow_up: :sent`, or `:queued` once
  Pi answered that it queued it, on the turn), or the item is no answer to the
  prompt (`confirms: false`: one the runtime kept from before the turn, or a Pi
  compaction, which may have begun before the prompt and still turn it back): none
  is the provider answering the prompt.
  """
  def ensure_item(state, native, kind, fields \\ %{}, opts \\ []) do
    if Map.has_key?(state.items, native) do
      state
    else
      # The provider's own name for the tool (`:native_name`), for plugins that hear
      # turns or read their history: `providerToolName` on the item.
      {native_name, fields} = Map.pop(fields, :native_name)

      fields =
        if is_binary(native_name),
          do: Map.put(fields, "providerToolName", native_name),
          else: fields

      ids = state.turn.ids
      driver = Entities.driver(ids)
      at = Entities.now()
      node_id = Entities.new_id("node")
      item_id = item_id(ids, native)
      message_id = if kind == :assistant, do: "message:#{driver}:#{native}"
      plan_id = if kind == :plan, do: "plan:#{driver}:#{native}"
      item_ids = Map.put(ids, :node, node_id)

      confirms? =
        driver not in @acknowledging and Keyword.get(opts, :confirms, true) and
          Map.get(state, :prompt_held, false) == false and
          Map.get(state, :replaying, false) == false and
          Map.get(state.turn, :follow_up) not in [:sent, :queued]

      {node_kind, type, item_fields} = shape(kind, message_id, fields)
      item_fields = if plan_id, do: Map.put(item_fields, "planId", plan_id), else: item_fields

      commit(state, fn stream ->
        [
          Orchestration.create(
            "node",
            node_id,
            Entities.node(ids, node_id, node_kind, "running", at, %{
              "nativeItemRef" => Entities.provider_ref(native, driver)
            })
          ),
          Orchestration.create(
            "turn-item",
            item_id,
            Entities.turn_item(
              item_ids,
              item_id,
              type,
              Orchestration.next_ordinal(stream),
              "running",
              at,
              item_fields
            )
            |> Map.put("nativeItemRef", Entities.provider_ref(native, driver))
          ),
          message_id &&
            Orchestration.create(
              "message",
              message_id,
              Entities.message(item_ids, message_id, "assistant", "", true, at, %{
                "nodeId" => node_id
              })
            ),
          plan_id &&
            Orchestration.create(
              "plan",
              plan_id,
              plan(ids, plan_id, node_id, "proposed_plan", "draft", %{"markdown" => ""})
            )
          # A provider that says when it starts the turn confirms the run then; an item
          # can be something left over from before it, such as background work's.
          | if(confirms?, do: confirmed(stream, ids), else: [])
        ]
      end)

      item = %{id: item_id, node: node_id, message: message_id, plan: plan_id, kind: kind}
      recovered(%{state | items: Map.put(state.items, native, item)}, kind, opts)
    end
  end

  defp shape(:assistant, message_id, _),
    do:
      {"assistant_message", "assistant_message",
       %{"messageId" => message_id, "text" => "", "streaming" => true}}

  defp shape(:reasoning, _, _),
    do: {"reasoning", "reasoning", %{"text" => "", "streaming" => true}}

  defp shape(:command, _, fields), do: {"tool_call", "command_execution", fields}
  defp shape(:file, _, fields), do: {"tool_call", "file_change", fields}
  defp shape(:search, _, fields), do: {"tool_call", "file_search", fields}
  defp shape(:web, _, fields), do: {"tool_call", "web_search", fields}

  defp shape(kind, _, fields) when kind in [:tool, :image],
    do: {"tool_call", "dynamic_tool", fields}

  defp shape(:subagent, _, fields), do: {"subagent", "subagent", fields}
  defp shape(:plan, _, _), do: {"plan", "proposed_plan", %{"markdown" => "", "streaming" => true}}
  defp shape(:compaction, _, fields), do: {"system", "compaction", fields}
  defp shape(:notice, _, fields), do: {"system", "system_notice", fields}
  defp shape(:error, _, fields), do: {"system", "error", fields}

  defp plan(ids, plan_id, node_id, kind, status, fields) do
    Map.merge(
      %{
        "id" => plan_id,
        "threadId" => ids.thread,
        "runId" => ids.run,
        "nodeId" => node_id,
        "kind" => kind,
        "status" => status
      },
      fields
    )
  end

  @doc """
  Completes a proposed plan (an item of kind `:plan`, whose text streamed into its
  turn item): the final `markdown` goes to the item and the plan, which becomes
  `active`, ready for the user to implement.
  """
  def finish_plan(state, native, markdown) do
    %{plan: plan_id} = Map.fetch!(state.items, native)

    state
    |> finish_item(native, "completed", fn entity ->
      Map.merge(entity, %{
        "markdown" => markdown || entity["markdown"] || "",
        "streaming" => false
      })
    end)
    |> tap(fn state ->
      commit(state, fn stream ->
        [
          Orchestration.upsert(stream, "plan", plan_id, fn plan ->
            Map.merge(plan, %{
              "status" => "active",
              "markdown" =>
                markdown ||
                  get_in(stream.entities, [
                    "turn-item",
                    item_id(state.turn.ids, native),
                    "markdown"
                  ]) || ""
            })
          end)
        ]
      end)
    end)
  end

  @doc """
  Writes a todo list (`OrchestrationV2PlanStep`s) as a plan with its turn item and
  node, creating them the first time and replacing the steps after that. The plan
  is complete once every step is.
  """
  def write_todo(state, native, steps, explanation \\ nil) do
    ids = state.turn.ids
    driver = Entities.driver(ids)
    at = Entities.now()
    plan_id = "plan:#{driver}:#{native}"
    item_id = item_id(ids, native)
    node_id = "node:todo:#{driver}:#{native}"
    # An empty list is a list whose items all went away (each one cancelled):
    # finished, not forever active.
    done = Enum.all?(steps, &(&1["status"] == "completed"))

    # The item is a snapshot of the list; the plan's status tracks its progress.
    item_status = "completed"

    commit(state, fn stream ->
      before = (stream.entities["plan"][plan_id] || %{})["steps"] || []

      fields =
        %{"steps" => timed_steps(before, steps, at)}
        |> then(&if(explanation, do: Map.put(&1, "explanation", explanation), else: &1))

      if stream.entities["plan"][plan_id] do
        [
          Orchestration.upsert(
            stream,
            "plan",
            plan_id,
            &Map.merge(&1, Map.put(fields, "status", if(done, do: "completed", else: "active")))
          ),
          Orchestration.upsert(
            stream,
            "turn-item",
            item_id,
            &Map.merge(&1, Map.merge(fields, %{"status" => item_status, "updatedAt" => at}))
          )
        ]
      else
        item_ids = Map.put(ids, :node, node_id)

        # A newer list replaces the thread's unfinished one; a completed list
        # stays completed.
        superseded =
          for {id, plan} <- stream.entities["plan"] || %{},
              plan["kind"] == "todo_list" and plan["status"] == "active",
              do: Orchestration.upsert(stream, "plan", id, &Map.put(&1, "status", "superseded"))

        superseded ++
          [
            Orchestration.create(
              "node",
              node_id,
              Entities.node(ids, node_id, "todo_list", "completed", at, %{
                "nativeItemRef" => Entities.provider_ref(native, driver)
              })
            ),
            Orchestration.create(
              "plan",
              plan_id,
              plan(
                ids,
                plan_id,
                node_id,
                "todo_list",
                if(done, do: "completed", else: "active"),
                fields
              )
            ),
            Orchestration.create(
              "turn-item",
              item_id,
              Entities.turn_item(
                item_ids,
                item_id,
                "todo_list",
                Orchestration.next_ordinal(stream),
                item_status,
                at,
                Map.put(fields, "planId", plan_id)
              )
            )
          ]
      end
    end)

    state
  end

  # A step is timed from when it started running (`durationAnchorAt`) until it is done
  # (`durationMs`). A step is the same one while its id and wording are: one reworded
  # since starts its time again.
  defp timed_steps(before, steps, at) do
    for step <- steps do
      was = Enum.find(before, &(&1["id"] == step["id"] and &1["text"] == step["text"]))
      anchor = was && was["status"] in ~w(running completed) && was["durationAnchorAt"]

      case step["status"] do
        "running" ->
          Map.put(step, "durationAnchorAt", (was["status"] == "running" && anchor) || at)

        "completed" when is_binary(anchor) ->
          step
          |> Map.put("durationAnchorAt", anchor)
          |> Map.put("durationMs", was["durationMs"] || elapsed_ms(anchor, at))

        _ ->
          step
      end
    end
  end

  @doc """
  The changes that end the plans of Codex's turn (or, in a run it retried, turns) in run
  `ids.run`, which ended with `status`. Codex keeps a plan for one turn only and sends no
  last update of it, so a step it was on would read as running for good (upstream
  #22617). A completed turn completes the plan and the step it was on; any other end
  leaves the plan open and that step not done. Steps it never started stay pending.
  """
  def plans_ended(stream, %{run: run}, status, at) do
    for {"plan:codex:turn-plan:" <> _ = id, %{"runId" => ^run, "status" => "active"} = plan} <-
          StreamState.get(stream, "plan"),
        change <- plan_ended(stream, id, plan["steps"] || [], status, at),
        do: change
  end

  defp plan_ended(stream, id, before, status, at) do
    now = if status == "completed", do: "completed", else: "pending"

    steps =
      for step <- before do
        if step["status"] == "running",
          do: step |> Map.delete("durationAnchorAt") |> Map.put("status", now),
          else: step
      end

    fields = %{"steps" => timed_steps(before, steps, at)}
    done = if status == "completed", do: %{"status" => "completed"}, else: %{}

    items =
      for {item_id, %{"type" => "todo_list", "planId" => ^id}} <-
            StreamState.get(stream, "turn-item"),
          do:
            Orchestration.upsert(
              stream,
              "turn-item",
              item_id,
              &Map.merge(&1, Map.put(fields, "updatedAt", at))
            )

    [
      Orchestration.upsert(stream, "plan", id, &(&1 |> Map.merge(fields) |> Map.merge(done)))
      | items
    ]
  end

  defp elapsed_ms(from, to) do
    {:ok, from, _} = DateTime.from_iso8601(from)
    {:ok, to, _} = DateTime.from_iso8601(to)
    max(DateTime.diff(to, from, :millisecond), 0)
  end

  @doc """
  Finishes an item with `status`, applying `fun` to its turn item (and message). A
  command that printed the pull request it created links it to the thread
  (`HalC2.PullRequests.Opened`), and one that may have merged one has it read again
  (`HalC2.PullRequests.ShellMerge`). Plugins that hear turns hear the item with `heard`
  over it: what the thread does not keep of the call, such as a web call's result.
  They hear it the first time it ends only, not again when it is finished again.
  """
  def finish_item(state, native, status, fun, heard \\ %{}) do
    state = close_retry_window(state, native)
    %{id: item_id, node: node_id, message: message_id} = item = Map.fetch!(state.items, native)
    at = Entities.now()
    tail = item[:kind] == :command && CommandTail.get(state.thread_id, item_id)
    fun = if item[:kind] == :command, do: &keep_output(fun.(&1), tail || ""), else: fun

    observing = HalC2.Plugins.observing?()

    {opened, input, current} =
      HalC2.Streams.transact(state.thread_id, :thread, fn stream ->
        done = %{"status" => status, "completedAt" => at, "updatedAt" => at}
        {before, ended} = ending(stream, item_id, fun, done)
        ended = ended && output_failure(ended, item[:kind])

        changes = [
          ended && Orchestration.upsert(stream, "turn-item", item_id, fn _ -> ended end),
          Orchestration.upsert(
            stream,
            "node",
            node_id,
            &Map.merge(&1, %{"status" => status, "completedAt" => at})
          ),
          message_id &&
            Orchestration.upsert(
              stream,
              "message",
              message_id,
              &(fun.(&1) |> Map.put("updatedAt", at))
            ),
          item[:kind] == :command && Opened.pushed(stream, state.thread_id, ended["input"], at)
        ]

        opened = if item[:kind] == :command, do: opened(ended), else: []
        current = observing && heard_end(before, ended, heard)
        input = if item[:kind] == :command and ended != nil, do: ended["input"]
        {Enum.filter(changes, &is_tuple/1), {opened, input, current}}
      end)

    if opened != [], do: Opened.link(state.thread_id, opened)
    ShellMerge.ended(state.thread_id, input)
    if item[:kind] == :command, do: CommandTail.delete(state.thread_id, item_id)
    if current, do: observed_item_event(state, status, current)
    state
  end

  @doc """
  Shows the finished thought `native` (an item of kind `:reasoning`) as the provider's
  answer, in its place: what a provider sent as thinking turned out to be written for
  the user. Plugins that hear turns hear the answer too, as they heard only a thought.
  The item keeps the text as `:promoted`, which tells it from an answer the provider
  gave as one.
  """
  def say_thought(state, native) do
    %{id: item_id, node: node_id, kind: :reasoning} = item = Map.fetch!(state.items, native)
    message_id = "message:#{Entities.driver(state.turn.ids)}:#{native}"
    at = Entities.now()

    said =
      HalC2.Streams.transact(state.thread_id, :thread, fn stream ->
        said =
          stream
          |> StreamState.fetch("turn-item", item_id)
          |> Map.merge(%{
            "type" => "assistant_message",
            "messageId" => message_id,
            "updatedAt" => at
          })

        ids = Map.put(state.turn.ids, :node, node_id)
        extra = %{"nodeId" => node_id}
        message = Entities.message(ids, message_id, "assistant", said["text"], false, at, extra)

        {[
           Orchestration.upsert(stream, "turn-item", item_id, fn _ -> said end),
           Orchestration.upsert(
             stream,
             "node",
             node_id,
             &Map.put(&1, "kind", "assistant_message")
           ),
           Orchestration.create("message", message_id, message)
         ], said}
      end)

    observe_item(state, "completed", said)
    item = %{item | kind: :assistant, message: message_id}
    put_in(state.items[native], Map.put(item, :promoted, said["text"]))
  end

  @doc """
  Ends an item its turn no longer holds, such as a command left running in the
  background after its turn: turn item `item_id` and its node `node_id` take `status`,
  with `fun` applied to the item. A command is read for pull requests as `finish_item/5`
  reads one. Plugins that hear turns hear it, in the run it ran in, unless it had ended
  already.
  """
  def end_item(state, item_id, node_id, status, fun \\ & &1) do
    at = Entities.now()
    done = %{"status" => status, "completedAt" => at}
    observing = HalC2.Plugins.observing?()

    {opened, input, current} =
      HalC2.Streams.transact(state.thread_id, :thread, fn stream ->
        {before, ended} = ending(stream, item_id, fun, Map.put(done, "updatedAt", at))

        changes = [
          ended && Orchestration.upsert(stream, "turn-item", item_id, fn _ -> ended end),
          Orchestration.upsert(stream, "node", node_id, &Map.merge(&1, done)),
          ended["type"] == "command_execution" &&
            Opened.pushed(stream, state.thread_id, ended["input"], at)
        ]

        # Its turn may have gone: its node names its provider, its thread its project.
        provider =
          get_in(StreamState.fetch(stream, "node", node_id) || %{}, ["nativeItemRef", "driver"])

        project = (StreamState.get(stream, "thread")[state.thread_id] || %{})["projectId"]
        heard = observing && heard_end(before, ended, %{})
        command? = ended["type"] == "command_execution"
        opened = if command?, do: opened(ended), else: []
        input = if command?, do: ended["input"]

        {Enum.filter(changes, &is_tuple/1), {opened, input, heard && {heard, provider, project}}}
      end)

    if opened != [], do: Opened.link(state.thread_id, opened)
    ShellMerge.ended(state.thread_id, input)

    with {item, provider, project} <- current,
         do: observed_item_event(state, status, item, provider, project)

    state
  end

  # The pull requests a command item that ends printed as it created them.
  defp opened(ended), do: Opened.urls(ended["input"], ended["output"])

  # The turn item `item_id` as it was, and as it ends: `fun` applied to it once, for
  # the thread and for plugins alike, with `done` over it. Nils for an item not there.
  defp ending(stream, item_id, fun, done) do
    case StreamState.fetch(stream, "turn-item", item_id) do
      %{} = before -> {before, before |> fun.() |> Map.merge(done)}
      _ -> {nil, nil}
    end
  end

  # What plugins that hear turns get of an item that ends, as the thread now has it, with
  # `heard` over it: once, as it ends, never again for an item that had already ended.
  defp heard_end(%{"status" => open}, %{} = ended, heard) when open in @open,
    do: Map.merge(ended, heard)

  defp heard_end(_before, _ended, _heard), do: nil

  @doc """
  Tells plugins that hear turns (`HalC2.Plugins.observe/1`) that `item`, as the thread
  now has it, ended with `status` in `state`'s turn. `finish_item/5` does; a runtime that
  writes an item already ended calls it once it has.
  """
  def observe_item(state, status, item) do
    if HalC2.Plugins.observing?(), do: observed_item_event(state, status, item)
    :ok
  end

  defp observed_item_event(state, status, current, provider \\ nil, project \\ nil) do
    HalC2.Plugins.observe(
      current
      |> observed_item()
      |> Map.merge(%{
        "type" => "turn.item",
        "threadId" => state.thread_id,
        # The run it ran in: a background command can end after its turn did.
        "runId" => current["runId"] || state.turn.ids.run,
        "provider" => provider || (state.turn && Entities.driver(state.turn.ids)),
        "projectId" => project || (state.turn && Map.get(state.turn, :project_id)),
        "status" => heard_status(status)
      })
    )
  end

  @observed_chars 4_000

  @doc """
  What a plugin hears or reads of a turn item (`HalC2.Plugins.Extension`'s `observe/2`,
  `HalC2.Plugins.Host.history/2`): `"itemId", "itemType", "tool"` (the provider's own
  name for the tool, where it has one), `"title", "status"` (`"completed"`, `"failed"`,
  `"interrupted"` or `"cancelled"` once it ended), `"input", "output", "text"` (an
  assistant message's), `"exitCode", "path"`, `"ordinal"` (its place in the thread,
  given as it started), and `"inputCut"`, whether the input was cut. A value that is
  not text is heard as its JSON. The output and text are cut to their last
  #{@observed_chars} characters, and so is an input that is text, such as a command. A
  structured input stays JSON a plugin can parse, of at most #{@observed_chars}
  characters: one longer keeps every key and every value that is not text, and cuts its
  strings to the same most characters that fits, each cut one ending in `…`, so short
  values stay whole and long ones keep their start. Only one whose keys and other values
  alone pass that is heard as its JSON's first #{@observed_chars} characters, which do not
  parse. A file edit's output is its diff (`diffStr`) where the agent told what it
  changed, else what the tool said, an error (`failure`) included. A web call's input is
  what it searched for or fetched (`patterns`); its result is heard as the call ends
  (`finish_item/5`), and not kept for history.
  """
  def observed_item(item) do
    item = HalC2.SecretInput.hide(item)
    {input, input_cut} = observed_input(item["input"] || nonempty(item["patterns"]))

    %{
      "itemId" => item["id"],
      "itemType" => heard_type(item),
      "tool" => item["providerToolName"] || item["toolName"],
      "title" => item["title"],
      "status" => heard_status(item["status"]),
      "input" => input,
      "inputCut" => input_cut,
      "output" => observed(observed_output(item)),
      "text" => if(item["type"] == "assistant_message", do: observed(item["text"])),
      "exitCode" => item["exitCode"],
      "path" => item["fileName"],
      "ordinal" => item["ordinal"]
    }
  end

  defp observed_output(%{"type" => "file_change"} = item),
    do: item["failure"] || nonempty(item["diffStr"]) || item["output"]

  defp observed_output(item), do: item["output"]

  # Codex's image tool is a kind of its own to plugins, though the thread shows its call
  # as any other tool's.
  defp heard_type(%{"toolName" => "image_generation"}), do: "image_generation"
  defp heard_type(item), do: item["type"]

  # An Antigravity subagent batch its completed turn left open ends "idle" on the
  # thread; plugins hear it completed, as every other call that finished.
  defp heard_status("idle"), do: "completed"
  defp heard_status(status), do: status

  defp nonempty(value) when value in [nil, "", []], do: nil
  defp nonempty(value), do: value

  defp observed(nil), do: nil
  defp observed(text) when is_binary(text), do: cut_text(text)
  defp observed(value), do: value |> JSON.encode!() |> cut_text()

  defp cut_text(text) do
    if String.length(text) > @observed_chars,
      do: String.slice(text, -@observed_chars, @observed_chars),
      else: text
  end

  # The input as `observed_item/1` gives it, and whether it was cut. The bound is the
  # text's: an input crosses to every plugin that hears turns on each tool call, and
  # history pages carry one per item.
  defp observed_input(nil), do: {nil, false}

  defp observed_input(text) when is_binary(text),
    do: {cut_text(text), String.length(text) > @observed_chars}

  defp observed_input(value) do
    json = JSON.encode!(value)
    if fits?(json), do: {json, false}, else: {shortened(value, json), true}
  end

  defp shortened(value, json) do
    # No string needs more than the bound, so each is cut to it once before the search.
    value = shorten(value, @observed_chars)

    if fits?(value |> shorten(0) |> JSON.encode!()),
      do: value |> shorten(widest(value, 0, @observed_chars)) |> JSON.encode!(),
      else: String.slice(json, 0, @observed_chars)
  end

  defp fits?(json), do: String.length(json) <= @observed_chars

  # The most characters every string of `value` can keep with its JSON in the bound,
  # given that `low` can.
  defp widest(_value, low, high) when low >= high, do: low

  defp widest(value, low, high) do
    mid = div(low + high + 1, 2)

    if fits?(value |> shorten(mid) |> JSON.encode!()),
      do: widest(value, mid, high),
      else: widest(value, low, mid - 1)
  end

  defp shorten(text, most) when is_binary(text) do
    if byte_size(text) > most and String.length(text) > most,
      do: String.slice(text, 0, most) <> "…",
      else: text
  end

  defp shorten(list, most) when is_list(list), do: Enum.map(list, &shorten(&1, most))

  defp shorten(%{} = map, most) when not is_struct(map),
    do: Map.new(map, fn {key, value} -> {key, shorten(value, most)} end)

  defp shorten(value, _most), do: value

  # What the thread keeps of a command's output: the provider's own account of it, or
  # what was printed while it ran, cut to the last `CommandTail.kept/0` bytes.
  defp keep_output(%{"output" => output} = item, tail) when is_binary(output) do
    output = if output == "", do: tail, else: output
    %{item | "output" => CommandTail.cut(output, CommandTail.kept())}
  end

  defp keep_output(item, _tail), do: item

  # A command the provider says completed whose output says otherwise. A
  # reported exit code of 0 settles it, whatever the text says, and clears what an
  # earlier completion without one marked.
  defp output_failure(%{"status" => "completed", "output" => output} = item, :command) do
    cond do
      item["exitCode"] == 0 -> Map.delete(item, "outputIndicatesFailure")
      CommandOutput.failed?(output) -> Map.put(item, "outputIndicatesFailure", true)
      true -> item
    end
  end

  defp output_failure(item, _kind), do: item

  @doc """
  Opens an approval prompt: a pending runtime request, the waiting approval item,
  and its node. `request_kind` is a `ProviderRequestKind` ("command", "file-change",
  "file-read", "permission"). Returns `{state, request_id}`; the runtime keeps what
  it needs to answer the provider under that id. `fields` go on the approval item
  as it is created, such as the provider's reason for asking.
  """
  def open_request(state, native, request_kind, prompt, options \\ nil, fields \\ %{}),
    do: open(state, native, {:approval, request_kind, prompt, options, fields})

  @doc """
  Opens questions for the user (`OrchestrationV2UserInputQuestion`s): a pending
  `user_input` request and its waiting `user_input_request` item. Answers arrive
  through `resolve_request/4` like approvals. Returns `{state, request_id}`.

  In a thread launched with nobody to answer (`HalC2.Plugins.Host.launch_thread/4`'s
  `:unattended`) the question is dismissed at once, and the provider gets the reason
  where its protocol has room for one.
  """
  def open_question(state, native, questions), do: open(state, native, {:questions, questions})

  @doc """
  Opens questions the provider asked without waiting (Codex's async questions): the
  request is answered with a user message (`responseCapability` `message`), so its
  node does not hold the run and it stays pending after the turn, the provider or
  the MC ends. Returns `{state, request_id}`.
  """
  def open_async_question(state, native, questions),
    do: open(state, native, {:async_questions, questions})

  @doc "Whether a runtime request is answered with a message rather than to a live provider."
  def message_request?(request), do: get_in(request, ["responseCapability", "type"]) == "message"

  defp open(state, native, what) do
    ids = state.turn.ids
    driver = Entities.driver(ids)
    at = Entities.now()
    request_id = "runtime-request:#{driver}:#{native}"
    node_id = "node:approval:#{native}"
    item_id = "turn-item:approval:#{native}"
    item_ids = Map.put(ids, :node, node_id)

    {node_kind, request_kind, item_fields} =
      case what do
        {:approval, kind, prompt, options, extra} ->
          fields = Map.merge(extra, %{"requestId" => request_id, "requestKind" => kind})

          fields =
            if(is_binary(prompt) and prompt != "",
              do: Map.put(fields, "prompt", prompt),
              else: fields
            )

          {"approval_request", kind,
           if(is_list(options), do: Map.put(fields, "options", options), else: fields)}

        {tag, questions} when tag in [:questions, :async_questions] ->
          {"user_input_request", "user_input",
           %{"requestId" => request_id, "questions" => questions}}
      end

    async? = match?({:async_questions, _}, what)
    refusal = refusal(state, what)

    commit(state, fn stream ->
      [
        if(refusal == nil, do: woken_by_request(stream, state.thread_id, at)),
        Orchestration.create(
          "node",
          node_id,
          Entities.node(
            ids,
            node_id,
            node_kind,
            if(async?, do: "completed", else: "waiting"),
            at,
            %{
              "runtimeRequestId" => request_id
            }
          )
          |> then(&if(async?, do: Map.put(&1, "completedAt", at), else: &1))
        ),
        Orchestration.create("runtime-request", request_id, %{
          "id" => request_id,
          "nodeId" => node_id,
          "providerTurnId" => Map.get(ids, :provider_turn),
          "nativeRequestRef" => Entities.provider_ref(native, driver),
          "kind" => request_kind,
          "status" => "pending",
          "responseCapability" =>
            if(async?,
              do: %{"type" => "message"},
              else: %{
                "type" => "live",
                "providerSessionId" => session_id(stream, ids)
              }
            ),
          "createdAt" => at,
          "resolvedAt" => nil
        }),
        Orchestration.create(
          "turn-item",
          item_id,
          Entities.turn_item(
            item_ids,
            item_id,
            node_kind,
            Orchestration.next_ordinal(stream),
            "waiting",
            at,
            item_fields
          )
        )
      ]
    end)

    # A worker's request goes to the agent that delegated it too, which answers for it
    # (`Delegation.request_opened/2`), apart from this process so it cannot stall it.
    # Questions nobody could answer, or nobody is there to answer, would never be
    # closed: they are dismissed at once instead, which tells the provider no and
    # settles the request, apart from this process, whose runtime takes the dismissal.
    thread_id = state.thread_id

    if refusal do
      Task.start(fn ->
        Orchestration.dispatch(
          Map.merge(refusal, %{
            "type" => "thread.user-input.dismiss",
            "threadId" => thread_id,
            "requestId" => request_id
          })
        )
      end)
    else
      Task.start(fn -> HalC2.Orchestration.Delegation.request_opened(thread_id, request_id) end)
    end

    {state, request_id}
  end

  @doc """
  The change that brings a settled thread back for a request, or nil. A request waits on
  the user, so it never stays hidden in a settled thread: the thread comes back as a
  message brings it back, free to settle again. A snooze is left alone: snoozing never
  pauses the agent, so its asking is not the user's return. A question nobody could answer
  is dismissed unseen, so it wakes nothing.
  """
  def woken_by_request(stream, thread_id, at) do
    if match?(%{"settledOverride" => "settled"}, StreamState.get(stream, "thread")[thread_id]),
      do:
        Orchestration.upsert(
          stream,
          "thread",
          thread_id,
          &Map.merge(&1, %{"settledOverride" => nil, "settledAt" => nil, "unsettledAt" => at})
        )
  end

  @doc """
  Whether a user could answer a question: it offers options, or takes an answer of
  the user's own (`allowCustomAnswer`, true unless the provider says otherwise). The
  clients drop a question that is neither, and a request left with none.
  """
  def answerable_question?(question) when is_map(question),
    do: match?([_ | _], question["options"]) or question["allowCustomAnswer"] != false

  def answerable_question?(_question), do: false

  # What dismisses a request as it opens, or nil for one the user is asked: questions
  # with no answer to give, and any question of a run nobody watches, whose `"reason"`
  # tells the agent what to do instead. A run the user wrote into, starting or steering
  # it, asks them like any other. Approvals follow the thread's access mode.
  defp refusal(state, {tag, questions}) when tag in [:questions, :async_questions] do
    cond do
      not Enum.any?(List.wrap(questions), &answerable_question?/1) -> %{}
      instead = unattended(state) -> %{"reason" => "Nobody is here to answer. " <> instead}
      true -> nil
    end
  end

  defp refusal(_state, _what), do: nil

  defp by_user?(message), do: message["role"] == "user" and message["createdBy"] == "user"

  defp unattended(%{thread_id: thread_id, turn: %{ids: ids}}) do
    HalC2.Streams.read(thread_id, fn stream ->
      with %{"plugin" => %{"unattended" => instead}} when is_binary(instead) <-
             StreamState.get(stream, "thread")[thread_id],
           messages = StreamState.list(stream, "message"),
           false <- Enum.any?(messages, &(&1["runId"] == ids.run and by_user?(&1))) do
        instead
      else
        _ -> nil
      end
    end)
  end

  @doc """
  Closes the requests a runtime still holds as its provider session ends, before the
  runtime ends its turn or its work: nobody can answer them any more, and each says why
  (`close_requests/3`). A turn the user stopped is left to end them as stopped.
  """
  def session_ended(%{turn: turn, interrupted: true}, :failed) when turn != nil, do: :ok

  def session_ended(state, ending),
    do: close_requests(state.thread_id, Map.keys(state.requests), ending)

  @doc "As `session_ended/2`, for a runtime stopping with `reason`."
  def session_stopped(state, reason) do
    closed? = reason in [:normal, :shutdown] or match?({:shutdown, _}, reason)
    session_ended(state, if(closed?, do: :closed, else: :failed))
  end

  @doc """
  Closes the pending requests `ids` of `thread_id` (`:all` of them) that only a live
  provider session could take an answer to: `:failed` says it failed, `:closed` that it was
  stopped. A question answered with a message stays, and a secret card closes with its run
  (`HalC2.Orchestration.SecretRequests`). An MC on its way down leaves them to recovery.
  """
  def close_requests(_thread_id, [], _ending), do: :ok

  def close_requests(thread_id, ids, ending) do
    if Recovery.stopping?(),
      do: :ok,
      else:
        HalC2.Streams.transact(thread_id, :thread, fn stream ->
          changes =
            for {id, request} <- StreamState.get(stream, "runtime-request"),
                ids == :all or id in ids,
                live_request?(request),
                change <- request_closed(stream, request, ending),
                is_tuple(change),
                do: change

          {changes, :ok}
        end)
  end

  defp request_closed(stream, %{"id" => id, "nodeId" => node_id}, ending) do
    at = Entities.now()
    ended = %{"completedAt" => at}
    item = Map.merge(ended, %{"status" => "cancelled", "updatedAt" => at})

    [
      Orchestration.upsert(stream, "runtime-request", id, &Map.merge(&1, unanswered(ending, at))),
      Orchestration.upsert(
        stream,
        "turn-item",
        request_item(node_id),
        &(&1 && Map.merge(&1, item))
      ),
      Orchestration.upsert(
        stream,
        "node",
        node_id,
        &(&1 && Map.merge(&1, Map.put(ended, "status", "completed")))
      )
    ]
  end

  # Pending, and answered to the provider session that asked.
  defp live_request?(request),
    do:
      request["status"] == "pending" and not message_request?(request) and
        not Map.has_key?(request, "secret")

  defp request_item(node_id), do: String.replace_prefix(node_id, "node:", "turn-item:")

  defp unanswered(ending, at) do
    {status, how} =
      if ending == :failed, do: {"expired", "failed"}, else: {"cancelled", "was closed"}

    %{
      "status" => status,
      "resolvedAt" => at,
      "responseCapability" => %{
        "type" => "not_resumable",
        "reason" => "Provider session #{how} before this runtime request was resolved."
      }
    }
  end

  @doc """
  Records the decision on a prompt and closes its item and node. One that closed with its
  provider session (`session_ended/2`) keeps that end when no decision comes with this one.
  """
  def resolve_request(state, request_id, decision, status \\ "resolved") do
    ended? =
      decision == nil and
        match?(
          %{"responseCapability" => %{"type" => "not_resumable"}},
          HalC2.Streams.get(state.thread_id, "runtime-request", request_id)
        )

    if ended?, do: state, else: record_resolution(state, request_id, decision, status)
  end

  defp record_resolution(state, request_id, decision, status) do
    at = Entities.now()

    native =
      String.replace_prefix(request_id, "runtime-request:#{Entities.driver(state.turn.ids)}:", "")

    item_status = if status == "resolved", do: "completed", else: "cancelled"

    commit(state, fn stream ->
      [
        Orchestration.upsert(
          stream,
          "runtime-request",
          request_id,
          # Claude reuses an answered request's id, so an earlier answer's feedback goes.
          &(&1
            |> Map.delete("feedback")
            |> Map.merge(%{"status" => status, "resolvedAt" => at})
            |> Map.merge(response_fields(decision)))
        ),
        Orchestration.upsert(
          stream,
          "turn-item",
          "turn-item:approval:#{native}",
          &(&1
            |> Map.delete("feedback")
            |> Map.merge(%{"status" => item_status, "completedAt" => at, "updatedAt" => at})
            |> Map.merge(question_answer(decision)))
        ),
        Orchestration.upsert(
          stream,
          "node",
          "node:approval:#{native}",
          &Map.merge(&1, %{"status" => "completed", "completedAt" => at})
        )
      ]
    end)

    state
  end

  # What the user answered a question with, attachments included, for the question item;
  # the feedback they declined an approval with, for the approval item.
  defp question_answer(%{"questionAnswer" => answer}), do: %{"questionAnswer" => answer}
  defp question_answer(%{"feedback" => feedback}), do: %{"feedback" => feedback}
  defp question_answer(_decision), do: %{}

  # A decision string, or a response's `decision`/`answers`.
  defp response_fields(nil), do: %{}
  defp response_fields(decision) when is_binary(decision), do: %{"decision" => decision}

  defp response_fields(%{} = response),
    do: Map.take(response, ["decision", "answers", "feedback"])

  @doc """
  Closes this turn's items that are still running (their node too) with `status`, and
  tells plugins that hear turns how each ended. A web search or fetch still open, or an
  image still generating, was never reported to finish, which a completed turn does not
  show either: it ends `"cancelled"` with a completed turn, whatever the provider, and as
  any other item with a failed or interrupted one. An `:image` is not told here: its
  runtime tells plugins of it itself, as it ends the turn.
  """
  def close_open_items(state, status) do
    {status, _} = retry_ending(state, status, nil)
    at = Entities.now()

    ending = fn item ->
      if status == "completed" and item.kind in [:web, :image], do: "cancelled", else: status
    end

    closed =
      HalC2.Streams.transact(state.thread_id, :thread, fn stream ->
        open =
          for {_native, %{id: item_id} = item} <- state.items,
              stream.entities["turn-item"][item_id]["status"] == "running",
              do: item

        {open
         |> Enum.flat_map(&close_item(stream, state, &1, ending.(&1), at))
         |> Enum.filter(&is_tuple/1),
         for(item <- open, item.kind != :image, do: {item.id, ending.(item)})}
      end)

    for {_native, %{kind: :command, id: item_id}} <- state.items,
        do: CommandTail.delete(state.thread_id, item_id)

    observe_closed(state, closed)
    state
  end

  defp close_item(stream, state, %{id: item_id, node: node_id} = item, status, at) do
    [
      Orchestration.upsert(
        stream,
        "turn-item",
        item_id,
        &(Map.merge(&1, %{
            "status" => status,
            "streaming" => false,
            "completedAt" => at,
            "updatedAt" => at
          })
          |> retry_title(status)
          |> stopped_output(item, state.thread_id))
      ),
      Orchestration.upsert(
        stream,
        "node",
        node_id,
        &Map.merge(&1, %{"status" => status, "completedAt" => at})
      ),
      # An assistant item's message stops streaming with it.
      item[:message] &&
        Orchestration.upsert(
          stream,
          "message",
          item.message,
          &Map.merge(&1, %{"streaming" => false, "updatedAt" => at})
        )
    ]
  end

  # Tells plugins that hear turns how the items a turn's end closed ended, as the thread
  # now has them, before they hear the turn end: the items `item_ids`, all `status`, or
  # `closed`, each item's id with the status it ended with.
  defp observe_closed(state, item_ids, status),
    do: observe_closed(state, Enum.map(item_ids, &{&1, status}))

  defp observe_closed(state, closed) do
    if closed != [] and Map.get(state, :turn) != nil and HalC2.Plugins.observing?() do
      items = state.thread_id |> HalC2.Streams.state() |> StreamState.get("turn-item")

      for {item, status} <-
            closed
            |> Enum.map(fn {id, status} -> {items[id], status} end)
            |> Enum.reject(&is_nil(elem(&1, 0)))
            |> Enum.sort_by(&elem(&1, 0)["ordinal"]),
          do: observed_item_event(state, status, item)
    end

    :ok
  end

  # A retry still open when its turn ends says how it ended; a usage-limit end is
  # retitled again by the failure item `finish/3` writes over it.
  defp retry_title(%{"retry" => %{}} = item, status) do
    title =
      case status do
        "completed" -> "Provider recovered"
        "failed" -> "Provider error"
        _ -> "Provider retry stopped"
      end

    Map.put(item, "title", title)
  end

  defp retry_title(item, _status), do: item

  # A command stopped mid-run keeps what it had printed.
  defp stopped_output(%{"output" => ""} = item, %{kind: :command, id: id}, thread_id) do
    case CommandTail.get(thread_id, id) do
      nil -> item
      tail -> %{item | "output" => tail}
    end
  end

  defp stopped_output(item, _meta, _thread_id), do: item

  @doc """
  Marks the turn as running: its provider turn (`ids.provider_turn`), attempt, run,
  root node, and provider thread, which becomes the thread's active one. The calling
  process drives the turn from here: if it crashes before `finish/3`, the turn ends
  as failed (`HalC2.Orchestration.TurnWatch`). Returns `:ended`, writing nothing, if
  the run ended while the turn started (the thread was deleted, or the start gave up
  waiting); the caller then has no turn to drive. A run the user asked to stop while
  it started (`stop_requested?/1`) ends here as interrupted, and is `:ended` too: its
  prompt never reaches the provider (#1737).
  """
  def started(state) do
    if stop_requested?(state) do
      finish(state, "interrupted", nil)
      :ended
    else
      mark_started(state)
    end
  end

  @doc """
  Whether a stop was recorded for `state`'s run (its `run_interrupt_request`). A runtime
  checks it where the turn's prompt would go out, as `started/1` does: a stop that came
  while the session opened waits behind that opening, and must keep the prompt back.
  """
  def stop_requested?(%{thread_id: thread_id, turn: %{ids: %{run: run}}}) do
    request = "turn-item:run:#{run}:signal:interrupt-request"
    StreamState.get(HalC2.Streams.state(thread_id), "turn-item")[request] != nil
  end

  @doc """
  Whether `state`'s run is no longer active: its thread was deleted, say, while the
  runtime opened its session (#612). A runtime that sends its prompt before it marks
  the turn started (`started/1`) checks it there, and sends nothing for an ended run.
  """
  def run_ended?(%{thread_id: thread_id, turn: %{ids: %{run: run}}}),
    do: not active?(HalC2.Streams.state(thread_id), run)

  @doc """
  The `startedAt` of run `run_id` starting `at`: a steer that restarted the turn goes on
  with the clock of the run it cut off, so the turn's elapsed time counts from when it
  first started (Upstream #31640). The runtimes that mark their own runs started use it.
  """
  def run_clock(stream, run_id, at) do
    Enum.find_value(StreamState.list(stream, "run"), at, fn run ->
      run["steeredByRunId"] == run_id && run["startedAt"]
    end)
  end

  defp mark_started(state) do
    %{turn: turn} = state
    ids = turn.ids
    at = Entities.now()
    TurnWatch.claim(state.thread_id, ids.run)

    state
    |> commit_active(ids.run, fn stream ->
      [
        Orchestration.create(
          "provider-turn",
          ids.provider_turn,
          ids
          |> Entities.provider_turn(nil, turn.run_ordinal, at)
          |> Map.merge(conversation_load(turn))
        ),
        Orchestration.upsert(
          stream,
          "run-attempt",
          ids.attempt,
          &Map.merge(&1, %{
            "status" => "running",
            "providerTurnId" => ids.provider_turn,
            "startedAt" => at
          })
        ),
        Orchestration.upsert(
          stream,
          "run",
          ids.run,
          &Map.merge(&1, %{"status" => "running", "startedAt" => run_clock(stream, ids.run, at)})
        ),
        Orchestration.upsert(
          stream,
          "node",
          ids.root_node,
          &Map.merge(&1, %{"status" => "running", "providerTurnId" => ids.provider_turn})
        ),
        Orchestration.upsert(
          stream,
          "provider-thread",
          ids.provider_thread,
          &Map.merge(&1, %{"status" => "active", "updatedAt" => at})
        ),
        Orchestration.upsert(
          stream,
          "thread",
          ids.thread,
          &Map.put(&1, "activeProviderThreadId", ids.provider_thread)
        ),
        launched_trusted(stream, state)
      ] ++ Orchestration.run_taken(stream, ids.run)
    end)
    |> tap(&if(&1 == :ok, do: observe_started(state)))
  end

  # What the turn's conversation holds with its prompt, where its runtime counts that
  # (Claude's).
  defp conversation_load(%{load: load}),
    do: %{"conversationLoad" => HalC2.Claude.ConversationLoad.total(load)}

  defp conversation_load(_turn), do: %{}

  # The trust the process that takes the turn started under, where its runtime keeps it
  # (Claude's), for `HalC2.Orchestration.Handoff.restart_busy/3`.
  defp launched_trusted(stream, %{launch: %{trusted: trusted}, turn: %{ids: ids}}) do
    id = session_id(stream, ids)

    if StreamState.get(stream, "provider-session")[id],
      do:
        Orchestration.upsert(
          stream,
          "provider-session",
          id,
          &Map.put(&1, "launchedTrusted", trusted)
        )
  end

  defp launched_trusted(_stream, _state), do: nil

  @doc """
  Tells plugins that hear turns (`HalC2.Plugins.observe/1`) that `state`'s turn has
  started. `started/1` does; a runtime that marks its turns running itself calls it
  once it has.
  """
  def observe_started(%{turn: turn} = state) do
    if HalC2.Plugins.observing?() do
      HalC2.Plugins.observe(%{
        "type" => "turn.started",
        "threadId" => state.thread_id,
        "runId" => turn.ids.run,
        "projectId" => Map.get(turn, :project_id),
        "instanceId" => Entities.instance(turn.ids),
        "provider" => Entities.driver(turn.ids),
        "model" => Map.get(turn, :model),
        "newConversation" => new_conversation?(turn),
        # A turn planned before an upgrade of the MC in place does not say.
        "handedHistory" => Map.get(turn, :handed_history, new_conversation?(turn))
      })
    end
  end

  @doc """
  Whether `turn` starts a new provider conversation, rather than resuming one, forking
  one or waking one the provider started by itself. One its provider started afresh,
  because the conversation to resume was gone (`HalC2.Orchestration.Handoff.fresh_start/2`),
  does.
  """
  def new_conversation?(turn),
    do:
      Map.get(turn, :fresh_start) == true or
        (Map.get(turn, :native_thread_id) == nil and Map.get(turn, :fork) == nil and
           Map.get(turn, :wake) != true)

  @doc """
  Ends the run: provider turn, attempt, run, root node, and provider thread.
  `failure` is the provider's message, or a structured failure map that also becomes
  the run's error item. A completed run also captures its workspace checkpoint
  (`HalC2.Checkpoint`). The thread's next queued message then starts
  (`HalC2.Orchestration.start_next/1`), unless the thread was archived.
  """
  def finish(state, status, failure) do
    {status, failure} = retry_ending(state, status, failure)
    at = Entities.now()
    failure = status |> unexplained(failure) |> UserFacingErrors.sanitize_failure()

    # Ending a run is at-least-once (a restart can ask again): a run that has
    # already ended keeps the checkpoint its first ending captured, so the
    # repeat must not capture over it.
    run_id = state.turn && get_in(state.turn, [Access.key(:ids), Access.key(:run)])

    cond do
      # A turn whose events the store could not record fails, recorded apart, with
      # how its provider turn ended (`HalC2.Orchestration.Unrecorded`).
      (unrecorded = unrecorded(state, run_id)) != nil ->
        # A provider turn the runtime could not stop is still running (`"running"`).
        provider_turn =
          if unrecorded.provider_turn == :pending, do: status, else: unrecorded.provider_turn

        # TurnWatch watches the runtime until the end records: one that goes first
        # takes its app-server, and the work it kept running, with it.
        Unrecorded.hand_over(
          state.thread_id,
          run_id,
          Map.put(unrecorded, :provider_turn, provider_turn)
        )

        :ok

      run_id && not active?(HalC2.Streams.state(state.thread_id), run_id) ->
        TurnWatch.release(run_id)
        :ok

      true ->
        finish_active(state, status, failure, at)
    end
  end

  # The marker is its turn's alone: one an earlier turn left behind is not this run's.
  defp unrecorded(%{unrecorded: %{run: run} = unrecorded}, run) when is_binary(run),
    do: unrecorded

  defp unrecorded(_state, _run), do: nil

  defp finish_active(state, status, failure, at) do
    # A run the user or its agent stopped, or one whose provider turn failed, keeps what
    # it changed, as a stopped one nothing drove does (`stopped_checkpoint/4`): its
    # checkpoint and baselines are its own, captured before the run ends and so before the
    # next run can start. It is no turn, but the next turn's own diff starts from it.
    checkpoint =
      if status in ["completed", "interrupted", "cancelled", "failed"],
        do:
          HalC2.Traces.span("checkpoint.capture", trace_attributes(state), fn ->
            capture_checkpoint(state.turn, at)
          end)

    baselines = if checkpoint, do: baselines(state.turn, at), else: []

    # The turn may have pushed or changed its repository's pull requests; forgotten
    # before the run ends, so whoever sees it end reads them fresh.
    if cwd = state.turn.cwd, do: HalC2.PullRequests.turn_finished(cwd)

    ended =
      HalC2.Streams.transact(state.thread_id, :thread, fn stream ->
        if active?(stream, state.turn.ids.run) do
          changes =
            baseline_changes(stream, baselines) ++
              checkpoint_changes(stream, state.turn, checkpoint, at) ++
              ended(stream, state.turn.ids, status, failure, checkpoint, at,
                stop_reason: Map.get(state.turn, :stop_reason),
                unsent: Map.get(state.turn, :unsent)
              ) ++ SecretRequests.ended(stream, state.turn.ids.run)

          {Enum.filter(changes, &is_tuple/1), {:ended, queue_starts?(stream, state.thread_id)}}
        else
          {[], {:already, recorded?(stream, checkpoint)}}
        end
      end)

    case ended do
      {:ended, queue?} ->
        finished(state, status, failure, queue?, armed: turn_triggers(), finished_at: at)

      # Deleted, or abandoned, before the provider's turn ended: that end stands.
      {:already, recorded?} ->
        unless recorded?, do: drop_capture(state.turn.cwd, checkpoint)
        TurnWatch.release(state.turn.ids.run)
        :ok
    end
  end

  # Whether the thread recorded `checkpoint` (captured before a transaction that found
  # its run already ended): the run's ref is the end that won's, else nobody's.
  defp recorded?(_stream, nil), do: true

  defp recorded?(stream, checkpoint),
    do: StreamState.get(stream, "checkpoint")[checkpoint["id"]] != nil

  # A capture for a run another end settled without one: its ref would point at a
  # checkpoint the thread never recorded.
  defp drop_capture(cwd, %{"ref" => ref}) when is_binary(cwd),
    do: HalC2.Checkpoint.delete_ref(cwd, ref)

  defp drop_capture(_cwd, _checkpoint), do: :ok

  @doc """
  Whether a checkout on `branch` is still the thread's own once its run `run_id` ended:
  the thread works on `branch`, and no newer turn of it runs. A turn's end looks the
  pull request up only then (`HalC2.Vcs.Watch.turn_ended/2`).
  """
  def own_branch?(thread_id, run_id, branch) do
    # Active runs are hot, so in memory with the thread.
    stream = HalC2.Streams.state(thread_id)

    (StreamState.get(stream, "thread")[thread_id] || %{})["branch"] == branch and
      not Enum.any?(StreamState.get(stream, "run"), fn {id, run} ->
        id != run_id and run["status"] in @active_runs
      end)
  end

  # Whether a run that ended with `status` had its prompt (`confirmed/2`).
  defp confirms_end?(status, ids),
    do: status == "completed" and Map.get(ids, :prompt, true)

  defp active?(stream, run_id),
    do: (StreamState.get(stream, "run")[run_id] || %{})["status"] in @active_runs

  # Whether the thread's queue starts once the run has ended, decided with the end: a
  # turn that ends while its thread is archived leaves the queue to the user, so an
  # unarchive that lands before the start does not start it either.
  defp queue_starts?(stream, thread_id),
    do: (StreamState.get(stream, "thread")[thread_id] || %{})["archivedAt"] == nil

  # The changes that end the run. `provider_turn:`, when given, is how the provider turn
  # ended apart from the run (a run the store failed): `"running"` leaves it running. One
  # already recorded as ended keeps how it ended, as boot recovery leaves it (a Codex
  # goal's turn, completed while its run went on). `stop_reason:` is why the provider
  # stopped an interrupted run itself (a Codex hook's reason), shown when nobody else
  # asked it to stop. `unsent:` is what its runtime says of a prompt it never sent
  # (`ContinuationRetry`); a run that failed or was interrupted keeps it, for the next run
  # to be handed its message (`Handoff`). The delegated results an interrupted one brought
  # are owed again (`Delegation.unheard/2`); a failed one's go along with its message, as
  # sending them again at once would only fail again.
  defp ended(stream, ids, status, failure, checkpoint, at, opts \\ []) do
    provider_turn = opts[:provider_turn]

    failure =
      stream
      |> queued_start_failure(ids, status, failure)
      |> kept_reset(stream, ids)
      |> retry_hint(stream, status)

    retry = ContinuationRetry.wait(stream, ids, status, failure, at, opts[:unsent])
    failure = ContinuationRetry.announced(failure, retry)

    done = %{"status" => status, "completedAt" => at}
    run_done = if checkpoint, do: Map.put(done, "checkpointId", checkpoint["id"]), else: done

    run = StreamState.get(stream, "run")[ids.run]
    unsent? = status in ["interrupted", "failed"] and unsent?(run, ids, opts[:unsent])
    run_done = if unsent?, do: Map.put(run_done, "unsent", true), else: run_done

    # The run keeps its own failure text: the provider session's `lastError` outlives it.
    text = status == "failed" && failure_message(failure)

    run_done =
      if is_binary(text) and text != "",
        do: Map.put(run_done, "failure", text),
        else: run_done

    # A turn that failed while starting has not created all of these yet.
    settle = fn kind, id, changes ->
      StreamState.get(stream, kind)[id] &&
        Orchestration.upsert(stream, kind, id, &Map.merge(&1, changes))
    end

    [
      Map.has_key?(ids, :provider_turn) && provider_turn != "running" &&
        provider_turn_running?(stream, ids.provider_turn) &&
        settle.("provider-turn", ids.provider_turn, %{done | "status" => provider_turn || status}),
      settle.("run-attempt", ids.attempt, done),
      settle.("run", ids.run, run_done),
      settle.("node", ids.root_node, done),
      StreamState.get(stream, "provider-thread")[ids.provider_thread] &&
        Orchestration.upsert(
          stream,
          "provider-thread",
          ids.provider_thread,
          &(&1
            |> Map.merge(%{"status" => "idle", "updatedAt" => at})
            |> then(fn thread ->
              if confirms_end?(status, ids), do: unmark(thread, ids), else: thread
            end))
        ),
      confirms_end?(status, ids) && note_heard(stream, ids),
      status == "interrupted" && interrupt_result(stream, ids, at, opts[:stop_reason]),
      failure && status == "failed" &&
        settle.(
          "provider-session",
          session_id(stream, ids),
          %{"lastError" => failure_message(failure), "updatedAt" => at}
        ),
      is_map(failure) && status == "failed" && failure_item(stream, ids, failure, at),
      retry &&
        Orchestration.upsert(
          stream,
          "thread",
          ids.thread,
          &Map.put(&1, "continuationRetry", retry)
        )
    ] ++
      if(unsent? and status == "interrupted",
        do: HalC2.Orchestration.Delegation.unheard(stream, run),
        else: []
      ) ++
      plans_ended(stream, ids, status, at) ++
      held_queue(stream, status, failure) ++
      stopped_limit(stream, ids, status, failure) ++
      Orchestration.requested_settle(stream, ids.thread, ids.run, status, at)
  end

  # Whether the prompt of a run ending unfinished surely never reached its provider.
  defp unsent?(_run, _ids, said) when said in [true, :refused], do: true
  defp unsent?(%{"status" => "preparing"}, _ids, _said), do: true

  defp unsent?(run, ids, _said),
    do:
      is_map(run) and run["startedAt"] == nil and
        ContinuationRetry.records_first?(Entities.instance(ids))

  defp provider_turn_running?(stream, id),
    do: match?(%{"status" => "running"}, StreamState.get(stream, "provider-turn")[id])

  @doc """
  The thread's `limitRecovery` for run `ids.run` ending `status` with `failure`, as a
  change list: a limit that ended a run the user (or a parent agent) had asked to stop
  is not resumed on its own; the stop leaves the choice to resume at the reset with
  the user. Empty for any other end, and for a limit with no reset yet.
  """
  def stopped_limit(stream, ids, "failed", %{"class" => "usage_limit"} = failure) do
    request = "turn-item:run:#{ids.run}:signal:interrupt-request"

    if StreamState.get(stream, "turn-item")[request] != nil and failure["resetAt"] != nil,
      do: [unresumed(stream, ids, failure["resetAt"])],
      else: []
  end

  def stopped_limit(_stream, _ids, _status, _failure), do: []

  # Leaves the choice to resume run `ids.run` at `reset` with the user.
  defp unresumed(stream, ids, reset) do
    Orchestration.upsert(
      stream,
      "thread",
      ids.thread,
      &Map.put(&1, "limitRecovery", %{
        "runId" => ids.run,
        "resetAt" => reset,
        "autoResume" => false,
        "snooze" => false
      })
    )
  end

  # An automatic resume the provider rejects with a limit that names no reset leaves the
  # reset time of the stop it continued, so the thread still says when the limit lifts.
  # The resume's message names that stop, or, when the resume restarted a held queue, the
  # run it started does.
  defp kept_reset(%{"class" => "usage_limit", "resetAt" => nil} = failure, stream, ids) do
    run = StreamState.get(stream, "run")[ids.run] || %{}
    message = StreamState.get(stream, "message")[run["userMessageId"]] || %{}

    continued =
      StreamState.get(stream, "run")[
        run["usageLimitContinuationOfRunId"] || message["usageLimitContinuationOfRunId"]
      ]

    reset =
      continued &&
        HalC2.Projection.ThreadError.latest_root_provider_failure(
          continued,
          StreamState.list(stream, "turn-item")
        )

    if reset && reset["class"] == "usage_limit" && reset["resetAt"],
      do: Map.put(failure, "resetAt", reset["resetAt"]),
      else: failure
  end

  defp kept_reset(failure, _stream, _ids), do: failure

  @doc """
  The changes that confirm run `ids.run` reached its provider: the prompt, and with it
  the history the run handed over (`unconfirmedRunId`, which
  `HalC2.Orchestration.Handoff.plan/6` reads) and the note about ended background work
  it carried (the thread's `restartNote`, which the thread then drops). The provider
  saying it started the turn confirms it (a Codex `turn/start` answer, Claude starting
  the prompt's command, Muse's `turn/started`); so does anything it says in the turn, or
  the turn completing, for a provider that does not say so. Only the run's own mark and
  note come off: a confirmation that arrives after a newer run marked its handoff leaves
  that mark. A run whose `ids` say `prompt: false` sent the provider none (a Codex `/goal`
  that only looks at the goal), so nothing it does confirms one, and the next run brings
  what it owed.
  """
  def confirmed(_stream, %{prompt: false}), do: []

  def confirmed(stream, ids) do
    mark =
      case StreamState.get(stream, "provider-thread")[ids.provider_thread] do
        %{"unconfirmedRunId" => run} when run == ids.run ->
          Orchestration.upsert(stream, "provider-thread", ids.provider_thread, &unmark(&1, ids))

        _ ->
          nil
      end

    Enum.reject([mark, note_heard(stream, ids)], &is_nil/1)
  end

  defp note_heard(stream, ids) do
    case StreamState.get(stream, "thread")[ids.thread] do
      %{"restartNoteRunId" => run} when run == ids.run ->
        Orchestration.upsert(
          stream,
          "thread",
          ids.thread,
          &Map.drop(&1, ["restartNote", "restartNoteRunId"])
        )

      _ ->
        nil
    end
  end

  defp unmark(%{"unconfirmedRunId" => run} = thread, %{run: run}),
    do: Map.drop(thread, ["unconfirmedRunId", "unconfirmedSince"])

  defp unmark(thread, _ids), do: thread

  # A run that failed before its provider turn began (the runtime's `start_failure/2`,
  # or a runtime that went while starting it): the timeline says the turn failed to
  # start, or for a run that left the queue, that the queued message's provider could
  # not start.
  # A run that has had a provider turn began, though its runtime no longer names one (a
  # Codex run waiting for its next: a goal's, or a retry after Codex was overloaded).
  defp queued_start_failure(stream, ids, "failed", failure) when is_binary(failure) do
    attempt = Map.get(ids, :attempt)

    began =
      StreamState.get(stream, "provider-turn")[Map.get(ids, :provider_turn)] != nil or
        (attempt != nil and
           Enum.any?(StreamState.list(stream, "provider-turn"), &(&1["runAttemptId"] == attempt)))

    starting = (StreamState.get(stream, "run")[ids.run] || %{})["status"] == "starting"
    message = Map.get(ids, :message)
    item = message && StreamState.get(stream, "turn-item")["turn-item:user:#{message}"]

    cond do
      began ->
        failure

      is_map(item) and item["inputIntent"] == "queued_turn" ->
        %{
          "class" => "provider_error",
          "code" => "queued_start_failed",
          "message" => failure,
          "retryable" => false
        }

      starting ->
        %{
          "class" => "provider_error",
          "code" => "turn_start_failed",
          "message" => failure,
          "retryable" => true
        }

      true ->
        failure
    end
  end

  defp queued_start_failure(_stream, _ids, _status, failure), do: failure

  # A worktree that could not be made again says how to retry: by sending again, or,
  # when the run holds messages queued behind it (`held_queue/3`), where a new message
  # would only wait too, by resuming the queue.
  defp retry_hint(%{"code" => "worktree_unavailable"} = failure, stream, "failed") do
    hint =
      if Enum.any?(StreamState.list(stream, "run"), &(&1["status"] == "queued")),
        do: "Resume the queue to retry.",
        else: "Send the message again to retry."

    Map.update!(failure, "message", &"#{&1} #{hint}")
  end

  defp retry_hint(failure, _stream, _status), do: failure

  # A run stopped by a usage limit, or by a worktree that could not be made again,
  # leaves the queue as it is: the messages behind it would only fail the same way, so
  # they wait, in order, until the user resumes the queue (`queue.resume`), as they do
  # after a restart.
  defp held_queue(stream, "failed", %{} = failure) do
    if failure["class"] == "usage_limit" or failure["code"] == "worktree_unavailable" do
      for %{"status" => "queued"} = run <- StreamState.list(stream, "run"),
          run["queueHeld"] != true,
          do: Orchestration.upsert(stream, "run", run["id"], &Map.put(&1, "queueHeld", true))
    else
      []
    end
  end

  defp held_queue(_stream, _status, _failure), do: []

  # What follows a run ending, once it has.
  defp finished(state, status, failure, queue?, opts) do
    ids = state.turn.ids
    # A compaction the MC started is no turn of the thread's to tell of, unless it failed.
    quiet? = status != "failed" and Compact.idle?(ids[:message])
    TurnWatch.release(ids.run)
    # A command the run left running has no more output to show, unless it is Claude's
    # background work.
    background = for {_, %{item: %{id: id}}} <- Map.get(state, :work, %{}), do: id
    CommandTail.drop_thread(state.thread_id, background)

    # The turn may have changed the checkout; clients watching it see the result.
    if cwd = state.turn.cwd do
      {thread_id, run_id} = {state.thread_id, ids.run}
      HalC2.Vcs.Watch.turn_ended(cwd, &own_branch?(thread_id, run_id, &1))
      HalC2.Workspace.invalidate(cwd)

      # It may have given the project its first remote.
      if project_id = state.turn[:project_id],
        do: HalC2.Streams.Tasks.start(fn -> HalC2.Projects.identify_repository(project_id) end)
    end

    # The thread is idle now: its next queued message can start. Off this process,
    # since starting a turn calls back into the runtime that is finishing this one.
    thread_id = state.thread_id
    # A turn with no known start (abandoned, with nothing persisted saying when it
    # began) is left out of the turn metric rather than counted as taking no time.
    if started_ms = state.turn[:started_ms],
      do: HalC2.Metrics.turn(Entities.driver(ids), state.turn[:model], status, started_ms)

    started_ms = state.turn[:started_ms] || System.system_time(:millisecond)

    HalC2.Traces.finished(
      "provider.turn",
      Map.put(trace_attributes(state), "turn.status", status),
      started_ms,
      if(status == "failed",
        do: %{"_tag" => "Failure", "cause" => failure_cause(failure)},
        else: %{"_tag" => "Success"}
      )
    )

    observe_finished(state, status)
    note_usage(Entities.instance(ids), state.turn[:model], status, failure)
    ask_hub_reset(state, status, failure)

    # Either way, a session whose secrets changed during the turn stops now, as an
    # archived thread's does (`HalC2.Orchestration.release_marked/1`).
    HalC2.Streams.Tasks.start(fn ->
      if queue?,
        do: Orchestration.start_next(thread_id),
        else: Orchestration.release_marked(thread_id)

      # Notification channels hear about turns nobody was watching end.
      unless quiet?, do: HalC2.Plugins.turn_finished(thread_id, status, failure)
    end)

    HalC2.Space.Presence.agent_done(thread_id)

    # An agent that asked to settle its thread has it settled by now.
    if at = opts[:finished_at],
      do: HalC2.Streams.Tasks.start(fn -> Orchestration.thread_settled(thread_id, at) end)

    # A delegated task reports back to the thread that asked for it, apart from the
    # rest so their failures cannot lose the report.
    HalC2.Streams.Tasks.start(fn ->
      HalC2.Orchestration.Delegation.report(thread_id, ids.run, status)
    end)

    # A scheduled task hears its prompt's run did not complete.
    if status != "completed",
      do: HalC2.Streams.Tasks.start(fn -> HalC2.ScheduledTasks.run_ended(thread_id, ids.run) end)

    # So does an agent asked from a page, to the page.
    HalC2.Streams.Tasks.start(fn -> HalC2.Space.PageAgent.report(thread_id) end)

    # Flows watching turns hear this one end, whether or not any plugin is observing.
    # Only the turn triggers armed as the end committed (`turn_triggers/0`) hear it.
    armed = if quiet?, do: [], else: Keyword.get_lazy(opts, :armed, &turn_triggers/0)
    _heard = notify_flows(thread_id, ids.run, status, armed, Keyword.get(opts, :finished_at))
    :ok
  end

  # What a run's end says of its provider's usage: used up when it stopped at the limit.
  defp note_usage(instance, model, "failed", %{"class" => "usage_limit"} = failure),
    do: HalC2.ProviderUsageLimits.limit_reached(instance, model, failure["resetAt"])

  defp note_usage(instance, model, "completed", _failure),
    do: HalC2.ProviderUsageLimits.turn_completed(instance, model)

  defp note_usage(_instance, _model, _status, _failure), do: :ok

  # A limit whose reset the provider did not name may be a hub's, which knows when the
  # first of its accounts is back (`HalC2.UsageLimitSources.limit_reset/3`). The run has
  # ended by now, so a delegated child's caller has been told, as in `learned_reset/4`.
  # A limit on using the plan in other apps has no reset, whatever its windows say.
  defp ask_hub_reset(state, "failed", %{"class" => "usage_limit", "resetAt" => nil} = failure) do
    if HalC2.Codex.SharingLimit.code(failure) == nil, do: learn_hub_reset(state)
  end

  defp ask_hub_reset(_state, _status, _failure), do: :ok

  defp learn_hub_reset(state) do
    {ids, model, thread} = {state.turn.ids, state.turn[:model], Map.take(state, [:thread_id])}
    reported? = HalC2.Orchestration.Delegation.open_child?(state.thread_id)

    HalC2.Streams.Tasks.start(fn ->
      reset =
        HalC2.UsageLimitSources.limit_reset(Entities.driver(ids), Entities.instance(ids), model)

      if reset,
        do:
          commit(thread, fn stream ->
            # The provider may have named it since.
            case StreamState.get(stream, "turn-item")[failure_item_id(ids)] do
              %{"failure" => %{"resetAt" => at}} when at != nil -> []
              _ -> learned_reset(stream, ids, %{"resetAt" => reset}, reported?)
            end
          end)
    end)
  end

  # Flows' turn triggers `armed` as a run's end committed hear it end, off this process.
  # `:stopped` while `HalC2.Streams.Tasks` is down: nothing heard it.
  defp notify_flows(_thread_id, _run_id, _status, [], _finished_at), do: :ok

  defp notify_flows(thread_id, run_id, status, armed, finished_at) do
    flow_opts = [armed: armed, finished_at: finished_at]

    case HalC2.Streams.Tasks.start(fn ->
           HalC2.Flows.turn_finished(thread_id, run_id, status, flow_opts)
         end) do
      {:ok, _pid} -> :ok
      _stopped -> :stopped
    end
  end

  # The turn triggers armed now; read straight after a run's end commits, the ones
  # that end may start (`HalC2.Flows.turn_finished/4`).
  defp turn_triggers, do: HalC2.Flows.Live.activations(:turn)

  # Plugins that hear turns hear this one end, from the process that drove it, after
  # its items, with the run's place in its thread (`Host.history/3`'s ordinals). The
  # usage is the provider's last report of the conversation's context during the run's
  # last provider turn, which keeps it as it arrives: a Codex goal's run that ends
  # between Codex's turns has settled that turn already, and names it on its attempt.
  defp observe_finished(state, status) do
    if HalC2.Plugins.observing?() do
      ids = state.turn.ids
      stream = HalC2.Streams.state(state.thread_id)

      last =
        ids[:provider_turn] ||
          (StreamState.get(stream, "run-attempt")[ids[:attempt]] || %{})["providerTurnId"]

      provider_turn = StreamState.get(stream, "provider-turn")[last] || %{}

      HalC2.Plugins.observe(%{
        "type" => "turn.finished",
        "threadId" => state.thread_id,
        "runId" => ids.run,
        "ordinal" => Map.get(state.turn, :run_ordinal),
        "status" => status,
        "tokenUsage" => provider_turn["tokenUsage"]
      })
    end
  end

  @doc """
  Ends run `run_id` of `thread_id` with `status` when nothing drives it any more: its
  runtime crashed, or stopped without ending it. What the run left open ends with it,
  from what the thread recorded, in the same transaction as the run, so of two
  callers racing (a crash and a stop) only the first ends it. They end it one at a
  time: the work in its subagents' threads, which ends first, ends as the run does,
  and an end the store refused partway stands for the ends after it until one records
  (`TurnWatch.ending/2`), whatever `status` they ask for. `at:` is when it ended
  (now if omitted), and `provider_turn:` how its provider turn did, if not as the run.

  `ended:`, the `{kind, id}`s of the work a runtime that drove the turn to its end
  ended without recording it (`HalC2.Orchestration.Unrecorded`), ends that work, of
  whichever run (a subagent it resumed, background work an earlier turn left), and
  leaves the run's background work it did not end (`@background_work`) running, as
  its recorded end would have. Without it, or with `lost: true` (the runtime went
  before the end recorded, its app-server with it), everything the run left open ends.
  With `lost: true`, so does the work the runtime kept running from the earlier runs
  of its provider instance (`held/2`), and of a run already ended, everything it left
  open and a provider turn still read as running (a runtime that went as the run's end
  recorded).

  `leftover:`, `{id, status}`, is how a provider turn an earlier run left running
  ended, which the runtime heard and the store refused (`provider_turn_ended/3`).

  `unsent: true` says that the run's prompt never reached its provider, where the run
  alone does not show it (`HalC2.Orchestration.ContinuationRetry`).

  `unstarted: true` ends the run only if it has not started (`Recovery.unstarted?/2`), for
  a start lost before a runtime took it (`TurnWatch.starting/2`): the runtime may have
  started it meanwhile, and the turn then goes on untouched. A run the user had asked to
  stop ends interrupted, as that stop would have ended it.

  `item:`, `{native, type, fields}`, is a completed turn item the run ends with: what
  the MC did in its provider's place (a bare `/logout`, `HalC2.Orchestration`).
  """
  def abandon(thread_id, run_id, status, failure, opts \\ []) do
    lock = {{__MODULE__, :abandon, run_id}, self()}
    nodes = [node()]

    unless :global.set_lock(lock, nodes, 0) do
      waiting(run_id)
      :global.set_lock(lock, nodes)
    end

    try do
      at = opts[:at] || Entities.now()
      ending = {status, failure, at}

      # An end that may change nothing must not stand for the run's own.
      if opts[:unstarted] == true do
        {status, failure, at} = lost_start(thread_id, run_id, ending)
        abandon_now(thread_id, run_id, status, failure, Keyword.put(opts, :at, at))
      else
        {status, failure, at} = TurnWatch.ending(run_id, ending)
        :ok = abandon_now(thread_id, run_id, status, failure, Keyword.put(opts, :at, at))
        TurnWatch.ended(run_id)
      end
    after
      :global.del_lock(lock, nodes)
    end
  end

  defp lost_start(thread_id, run_id, {_status, _failure, at} = ending) do
    if stop_requested?(%{thread_id: thread_id, turn: %{ids: %{run: run_id}}}),
      do: {"interrupted", nil, at},
      else: ending
  end

  # Tests see an ending wait for another of the same run: `{module, function, args}`,
  # called with the run's id.
  defp waiting(run_id) do
    case Application.get_env(:hal_c2, :abandon_hook) do
      {m, f, a} -> apply(m, f, a ++ [run_id])
      nil -> :ok
    end
  end

  defp abandon_now(thread_id, run_id, status, failure, opts) do
    at = opts[:at]
    failure = UserFacingErrors.sanitize_failure(failure)
    keep? = opts[:lost] != true
    stream = HalC2.Streams.state(thread_id)

    ended =
      if keep?,
        do: opts[:ended],
        else: MapSet.union(MapSet.new(opts[:ended] || []), held(stream, run_id))

    ended = unless_later(ended, stream, run_id)

    # First, so a child thread the store refuses leaves the run to be tried again. A run
    # that has not started has none.
    if opts[:unstarted] != true and (active?(stream, run_id) or not keep?),
      do: NativeSubagent.settle_run_children(thread_id, run_id, status, at, ended, keep?)

    {scope_id, checkpoint, cwd} = stopped_checkpoint(thread_id, run_id, status, at)

    abandoned =
      HalC2.Streams.transact(thread_id, :thread, fn stream ->
        run = StreamState.get(stream, "run")[run_id]
        begun? = opts[:unstarted] == true and not Recovery.unstarted?(stream, run)

        case run do
          _ when begun? ->
            {[], {:already, recorded?(stream, checkpoint)}}

          %{"status" => active} = run when active in @active_runs ->
            state = abandoned_turn(stream, thread_id, run)
            turn = Map.put(state.turn, :scope_id, scope_id)
            baselines = if checkpoint, do: baselines(turn, at), else: []

            open = left_open(stream, run, status, at, ended, keep?)

            changes =
              baseline_changes(stream, baselines) ++
                checkpoint_changes(stream, turn, checkpoint, at) ++
                open ++
                ending_item(stream, state.turn.ids, opts[:item], at) ++
                leftover_ended(stream, opts[:leftover], at) ++
                HalC2.Orchestration.Delegation.returned(stream, run, failure) ++
                ended(
                  stream,
                  state.turn.ids,
                  status,
                  failure,
                  checkpoint,
                  at,
                  provider_turn: opts[:provider_turn],
                  unsent: opts[:unsent]
                )

            {Enum.filter(changes, &is_tuple/1),
             {state, queue_starts?(stream, thread_id), closed_items(open)}}

          # Its runtime went as its end recorded: what it kept running went with it.
          %{} = run when not keep? ->
            ids = abandoned_turn(stream, thread_id, run).turn.ids
            turn = opts[:provider_turn] || run["status"]

            changes =
              left_open(stream, run, status, at, ended, false) ++
                if(turn != "running",
                  do: leftover_ended(stream, {ids[:provider_turn], turn}, at),
                  else: []
                )

            {Enum.filter(changes, &is_tuple/1), {:already, recorded?(stream, checkpoint)}}

          _ ->
            {[], {:already, recorded?(stream, checkpoint)}}
        end
      end)

    case abandoned do
      # Its checkpoint was captured before another end won the run.
      {:already, recorded?} ->
        unless recorded?, do: drop_capture(cwd, checkpoint)
        :ok

      {state, queue?, closed} ->
        # Heard first, by the turn triggers armed as the end committed: cancelling the
        # start below can fail, and a retried abandon ends nothing. Submitted again
        # once the start is cancelled, whether or not that first notice started: its
        # worker can still go before it reaches a flow, and a flow hears a run's end
        # once (its trigger's key, `HalC2.Flows.turn_finished/4`).
        armed = turn_triggers()
        _heard = notify_flows(thread_id, run_id, status, armed, at)
        # A start still in flight for the run (its runtime stopped answering)
        # must not hold the thread's work behind it.
        HalC2.Orchestration.Effects.cancel_pending(thread_id, "provider-turn.start", run_id)
        TurnWatch.start_answered(run_id)
        observe_closed(state, closed, status)
        finished(state, status, failure, queue?, armed: armed, finished_at: at)
    end
  end

  # What the MC itself did for a run that never reached its provider (`item:`).
  defp ending_item(stream, ids, {native, type, fields}, at) do
    id = item_id(ids, native)

    [
      Orchestration.create(
        "turn-item",
        id,
        Entities.turn_item(
          ids,
          id,
          type,
          Orchestration.next_ordinal(stream),
          "completed",
          at,
          fields
        )
      )
    ]
  end

  defp ending_item(_stream, _ids, nil, _at), do: []

  defp leftover_ended(stream, {id, status}, at) when is_binary(id) do
    if provider_turn_running?(stream, id) do
      done = %{"status" => status, "completedAt" => at}
      [Orchestration.upsert(stream, "provider-turn", id, &Map.merge(&1, done))]
    else
      []
    end
  end

  defp leftover_ended(_stream, _leftover, _at), do: []

  # The work a runtime keeps running across its runs, kept by any run of `run_id`'s
  # provider instance up to it (one runtime drives them), as `{kind, id}`s: pending
  # requests and open provider subagents, each with its node and item
  # (`NativeSubagent.start/3`'s ids; an earlier run's may be cold), and background items in
  # memory with their nodes. A later
  # run's is a later runtime's: the run's first end can start the next before a try
  # after it ends what its own runtime took. So is a subagent a later run resumed
  # (`NativeSubagent.run/1`), whatever run started it.
  defp held(stream, run_id) do
    runs = StreamState.get(stream, "run")
    own = runs[run_id] || %{}
    instance = own["providerInstanceId"]

    of_instance =
      for {id, %{"providerInstanceId" => ^instance} = other} <- runs,
          instance != nil and not later?(other["ordinal"], own["ordinal"]),
          into: MapSet.new(),
          do: id

    # A task delegated through HAL-C2 runs in its own thread, not in the runtime, and a
    # subagent runs in the runtime of the run that last resumed it, if one did.
    {own_subagents, elsewhere} =
      StreamState.get(stream, "subagent")
      |> Enum.split_with(fn {_id, sub} ->
        sub["origin"] == "provider_native" and NativeSubagent.run(sub) in of_instance
      end)

    subagents =
      for {id, %{"status" => status}} <- own_subagents,
          status in @open,
          key <- NativeSubagent.keys(id),
          do: key

    elsewhere = MapSet.new(elsewhere, &elem(&1, 0))

    items =
      for {id, %{"type" => type, "status" => status, "runId" => run} = item} <-
            StreamState.get(stream, "turn-item"),
          type in @background_work and status in @open and run in of_instance and
            item["nodeId"] not in elsewhere,
          key <- [{"turn-item", id}, {"node", item["nodeId"]}],
          do: key

    # What a subagent of an earlier run still asked the user went with the runtime too.
    asked =
      for {id, %{"nodeId" => node_id} = request} <- StreamState.get(stream, "runtime-request"),
          live_request?(request),
          into: %{},
          do: {{"node", node_id}, id}

    requests =
      for {{"node", node_id} = key, %{"runId" => run}} <-
            StreamState.lookup(stream, Map.keys(asked)),
          run in of_instance,
          key <- [key, {"turn-item", request_item(node_id)}, {"runtime-request", asked[key]}],
          do: key

    MapSet.new(subagents ++ items ++ requests)
  end

  defp later?(ordinal, than) when is_integer(ordinal) and is_integer(than), do: ordinal > than
  defp later?(_ordinal, _than), do: false

  # The work among `keys`, the `{kind, id}`s a runtime of run `run_id` ended, that no
  # later run drives now: a subagent a later run resumed is that run's runtime's
  # (`NativeSubagent.run/1`), whatever an end of this run kept for it.
  defp unless_later(nil, _stream, _run_id), do: nil

  defp unless_later(keys, stream, run_id) do
    runs = StreamState.get(stream, "run")
    own = (runs[run_id] || %{})["ordinal"]
    driven = NativeSubagent.driven(stream)

    for key <- keys,
        not later?((runs[driven[key]] || %{})["ordinal"], own),
        into: MapSet.new(),
        do: key
  end

  @doc """
  Records how provider turn `id` of `thread_id` ended after its run did: one the
  provider kept running when asked to stop (still `"running"` here), and that it stopped
  or ended later. One already settled keeps how it ended.
  """
  def provider_turn_ended(thread_id, id, status) do
    HalC2.Streams.transact(thread_id, :thread, fn stream ->
      {leftover_ended(stream, {id, status}, Entities.now()), :ok}
    end)
  end

  @doc """
  Completes run `run_id` of `thread_id` with the checkpoint a capture replayed after a
  restart took (`args` are the capture's): the MC stopped after its provider turn ended
  and before the capture did, so the restart left the run to it.
  """
  def checkpointed(thread_id, run_id, args, checkpoint) do
    at = Entities.now()

    completed =
      HalC2.Streams.transact(thread_id, :thread, fn stream ->
        case StreamState.get(stream, "run")[run_id] do
          %{"status" => active} = run when active in @active_runs ->
            state = abandoned_turn(stream, thread_id, run)
            turn = Map.put(state.turn, :scope_id, args["scopeId"])
            # Recorded as of when the capture was asked for, as its checkpoint is.
            baselines =
              if checkpoint,
                do: baselines(%{turn | cwd: args["cwd"]}, args["at"] || at),
                else: []

            open = left_open(stream, run, "completed", at)

            changes =
              baseline_changes(stream, baselines) ++
                checkpoint_changes(stream, turn, checkpoint, at) ++
                open ++ ended(stream, turn.ids, "completed", nil, checkpoint, at)

            {Enum.filter(changes, &is_tuple/1),
             {state, queue_starts?(stream, thread_id), closed_items(open)}}

          _ ->
            {[], nil}
        end
      end)

    case completed do
      {state, queue?, closed} ->
        armed = turn_triggers()
        observe_closed(state, closed, "completed")
        finished(state, "completed", nil, queue?, armed: armed, finished_at: at)

      nil ->
        :ok
    end
  end

  # A run the user stopped that nothing drove keeps what it changed: its checkpoint is
  # captured from the folder it worked in, as a completed run's is. A run abandoned as
  # failed mostly never started (its provider off or refusing); whatever one that did
  # left is in the next run's start baseline, so the next turn's diff leaves it out.
  defp stopped_checkpoint(thread_id, run_id, "interrupted", at) do
    stream = HalC2.Streams.state(thread_id)
    scope_id = HalC2.Checkpoint.scope_id(thread_id)

    case StreamState.get(stream, "run")[run_id] do
      %{"status" => active} = run when active in @active_runs ->
        turn = Map.put(abandoned_turn(stream, thread_id, run).turn, :scope_id, scope_id)
        checkpoint = if turn.cwd && File.dir?(turn.cwd), do: capture_checkpoint(turn, at)
        {scope_id, checkpoint, turn.cwd}

      _ ->
        {scope_id, nil, nil}
    end
  end

  defp stopped_checkpoint(thread_id, _run_id, _status, _at),
    do: {HalC2.Checkpoint.scope_id(thread_id), nil, nil}

  # The runtime state `finish/3` needs, rebuilt from the run.
  defp abandoned_turn(stream, thread_id, run) do
    instance = run["providerInstanceId"]
    driver = Orchestration.driver_for(instance)
    attempt = StreamState.get(stream, "run-attempt")[run["activeAttemptId"]] || %{}

    ids =
      %{
        thread: thread_id,
        run: run["id"],
        attempt: run["activeAttemptId"],
        root_node: run["rootNodeId"],
        provider_thread: run["providerThreadId"],
        driver: driver,
        instance: instance
      }
      |> then(
        &if(turn = attempt["providerTurnId"], do: Map.put(&1, :provider_turn, turn), else: &1)
      )

    cwd = (StreamState.get(stream, "provider-session")[session_id(stream, ids)] || %{})["cwd"]
    thread = StreamState.get(stream, "thread")[thread_id] || %{}

    sandbox =
      get_in(thread, ["plugin", "sandboxed"]) == true and
        get_in(thread, ["plugin", "sandboxBackend"]) != "agent"

    review_sandbox =
      get_in(thread, ["plugin", "sandboxed"]) == true and
        get_in(thread, ["plugin", "sandboxBackend"]) == "agent"

    %{
      thread_id: thread_id,
      turn: %{
        ids: ids,
        cwd: cwd,
        run_ordinal: run["ordinal"],
        sandbox: sandbox,
        review_sandbox: review_sandbox,
        side_chat: SideChat.side_chat?(thread),
        started_ms: started_ms(attempt["startedAt"] || run["startedAt"]),
        model: get_in(run, ["modelSelection", "model"])
      }
    }
  end

  # When an abandoned turn began, as its attempt (or run) recorded it.
  defp started_ms(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, at, _offset} -> DateTime.to_unix(at, :millisecond)
      {:error, _} -> nil
    end
  end

  defp started_ms(_at), do: nil

  # The session a run ran in, as its provider thread names it: one made before instances
  # had their own is under the driver's id.
  defp session_id(stream, ids) do
    (StreamState.get(stream, "provider-thread")[ids.provider_thread] || %{})["providerSessionId"] ||
      Entities.provider_session_id(Entities.instance(ids), ids.thread)
  end

  # The turn items `left_open/4` closes.
  defp closed_items(changes), do: for({"turn-item", id, _patch} <- changes, do: id)

  # The items, nodes, provider subagents and prompts a run left open, and its message
  # still streaming. Its root node ends with the run. A task it delegated runs on in its
  # own thread and settles when that ends (`Delegation.finished/3`). A provider
  # subagent, its node and item are of the run that drives it now
  # (`NativeSubagent.run/1`): one a later run resumed is left to that run, and one this
  # run resumed is its, though an earlier run's item and node may be cold.
  defp left_open(
         stream,
         %{"id" => run_id} = run,
         status,
         at,
         ended \\ nil,
         keep? \\ true
       ) do
    root = run["rootNodeId"]
    ended = unless_later(ended, stream, run_id)
    driven = NativeSubagent.driven(stream)
    taken = StreamState.lookup(stream, for({key, ^run_id} <- driven, do: key))

    of_run =
      Map.new(~w(turn-item node subagent message), fn kind ->
        entities =
          for {{^kind, id}, entity} <- taken,
              into: StreamState.get(stream, kind),
              do: {id, entity}

        own =
          for {id, entity} <- entities,
              Map.get(driven, {kind, id}, entity["runId"]) == run_id,
              into: %{},
              do: {id, entity}

        {kind, own}
      end)

    kept = if keep?, do: kept(of_run, ended), else: MapSet.new()
    nodes = of_run["node"] |> Map.keys() |> MapSet.new()

    delegated =
      for {id, %{"runId" => ^run_id, "origin" => "app_owned"}} <-
            StreamState.get(stream, "subagent"),
          into: MapSet.new(),
          do: id

    # Questions answered with a message outlive the run that asked them.
    asked =
      for {id, request} <- StreamState.get(stream, "runtime-request"),
          message_request?(request) and request["status"] == "pending",
          into: MapSet.new(),
          do: id

    specs = [
      {"turn-item", of_run["turn-item"],
       &(&1["nodeId"] not in delegated and &1["status"] in @open and
           &1["requestId"] not in asked),
       %{"status" => status, "streaming" => false, "completedAt" => at, "updatedAt" => at}},
      {"node", of_run["node"],
       &(&1["id"] != root and &1["id"] not in delegated and &1["status"] in @open),
       %{"status" => status, "completedAt" => at}},
      {"subagent", of_run["subagent"],
       &(&1["origin"] == "provider_native" and &1["status"] in @open),
       %{"status" => status, "completedAt" => at, "updatedAt" => at}},
      {"message", of_run["message"], &(&1["streaming"] == true),
       %{"streaming" => false, "updatedAt" => at}},
      {"runtime-request", StreamState.get(stream, "runtime-request"),
       &(&1["nodeId"] in nodes and &1["status"] == "pending" and not message_request?(&1)),
       if(keep?,
         do: %{"status" => "cancelled", "resolvedAt" => at},
         else: unanswered(if(status == "failed", do: :failed, else: :closed), at)
       )}
    ]

    open =
      for {kind, entities, open?, changes} <- specs,
          {id, entity} <- entities,
          open?.(entity) and id not in kept,
          into: %{},
          do: {{kind, id}, changes}

    # The work the runtime ended, of whichever run: an earlier run's item and node may
    # be in cold storage, which `StreamState.get/2` does not read.
    changes = Map.new(specs, fn {kind, _entities, _open?, changes} -> {kind, changes} end)

    ended =
      for {{kind, _id} = key, entity} <- StreamState.lookup(stream, ended || []),
          entity["status"] in @open,
          into: %{},
          do: {key, changes[kind]}

    # A retry entry left open reads as the run ended, as at a turn's own end (#2935).
    for {{kind, id}, changes} <- Map.merge(open, ended),
        change =
          Orchestration.upsert(stream, kind, id, fn entity ->
            merged = entity |> NativeSubagent.drop_command() |> Map.merge(changes)

            case kind do
              "turn-item" -> retry_title(merged, status)
              "subagent" -> NativeSubagent.end_agents(merged, status, at)
              _ -> merged
            end
          end),
        do: change
  end

  # Work a runtime keeps running after its turn's end (`@background_work`): the run's
  # (`of_run`, by kind and id), open, and not among what it `ended`. The ids of its items,
  # their nodes, and its subagents.
  defp kept(_of_run, nil), do: MapSet.new()

  defp kept(of_run, ended) do
    items =
      for {id, %{"type" => type, "status" => status} = item} <- of_run["turn-item"],
          type in @background_work and status in @open and {"turn-item", id} not in ended,
          id <- [id, item["nodeId"]],
          do: id

    subagents =
      for {id, %{"origin" => "provider_native", "status" => status}} <- of_run["subagent"],
          status in @open and {"subagent", id} not in ended,
          do: id

    MapSet.new(items ++ subagents)
  end

  defp trace_attributes(state) do
    %{
      "thread.id" => state.thread_id,
      "run.id" => state.turn.ids.run,
      "provider.driver" => Entities.driver(state.turn.ids)
    }
  end

  defp failure_cause(%{"message" => message}) when is_binary(message), do: message
  defp failure_cause(failure) when is_binary(failure), do: failure
  defp failure_cause(failure), do: inspect(failure)

  defp failure_message(%{"message" => message}), do: message
  defp failure_message(message), do: message

  # A structured failure (`OrchestrationV2ProviderFailure`) is the run's error item,
  # which the thread's `lastErrorClass` and `usageLimitResetAt` are read from.
  defp failure_item(stream, ids, failure, at) do
    item_id = failure_item_id(ids)

    Orchestration.create(
      "turn-item",
      item_id,
      Entities.turn_item(
        ids,
        item_id,
        "error",
        Orchestration.next_ordinal(stream),
        "failed",
        at,
        %{
          "title" =>
            cond do
              failure["class"] == "usage_limit" -> "Usage limit reached"
              failure["code"] == "queued_start_failed" -> "Queued provider could not start"
              failure["code"] == "turn_start_failed" -> "Turn failed to start"
              failure["code"] == "provider_turned_off" -> "Provider turned off"
              failure["code"] == "compact_empty_thread" -> "Cannot compact an empty thread"
              failure["code"] == "compact_before_handoff" -> "Nothing to compact yet"
              failure["code"] == "compact_unsupported" -> "Cannot compact this conversation"
              failure["code"] == "goal_unsupported" -> "Goal command not supported"
              failure["code"] == "provider_sign_out_failed" -> "Provider sign-out failed"
              failure["code"] == "worktree_unavailable" -> "Worktree could not be made"
              failure["code"] == "thread_state_unreadable" -> "Couldn't read thread state"
              true -> "Provider error"
            end,
          "failure" => failure
        }
      )
    )
  end

  defp failure_item_id(ids),
    do: item_id(ids, "terminal-failure:#{Map.get(ids, :provider_turn, ids.run)}")

  @doc """
  The changes that give run `ids.run`'s failure the reset its provider, or the hub it
  runs through, named only after the run ended: `fields` (`resetAt`, and the `message`
  that says it) merge onto the failure on the run's error item, the run's and its
  provider session's error text follow while they still read the old message (the
  thread's `usageLimitResetAt` is read only while they agree), and the thread's limit
  recovery is armed as `finish/3` would have (`stopped_limit/4`), or, when the run's end
  was `reported?` as a delegated task's failure, left to the user as a stopped run's is.
  None when the item is gone.
  """
  def learned_reset(stream, ids, fields, reported?) do
    item_id = failure_item_id(ids)

    case StreamState.get(stream, "turn-item")[item_id] do
      %{"failure" => %{} = was} ->
        failure = Map.merge(was, fields)

        follow = fn kind, id, key ->
          if (StreamState.get(stream, kind)[id] || %{})[key] == was["message"],
            do: Orchestration.upsert(stream, kind, id, &Map.put(&1, key, failure["message"]))
        end

        [
          Orchestration.upsert(stream, "turn-item", item_id, &Map.put(&1, "failure", failure)),
          follow.("run", ids.run, "failure"),
          follow.("provider-session", session_id(stream, ids), "lastError")
          | if(reported?,
              do: [unresumed(stream, ids, failure["resetAt"])],
              else: stopped_limit(stream, ids, "failed", failure)
            )
        ]

      _ ->
        []
    end
  end

  # "Run interrupted" in the transcript, under the stop's request when there was
  # one, saying who stopped it: the user, an agent (with its reason), or the
  # provider itself when nobody asked, with its own reason when it gave one.
  defp interrupt_result(stream, ids, at, stop_reason) do
    item_id = "turn-item:run:#{ids.run}:signal:interrupt-result"

    request =
      StreamState.get(stream, "turn-item")["turn-item:run:#{ids.run}:signal:interrupt-request"]

    StreamState.get(stream, "turn-item")[item_id] == nil &&
      Orchestration.create(
        "turn-item",
        item_id,
        Entities.turn_item(
          ids,
          item_id,
          "run_interrupt_result",
          Orchestration.next_ordinal(stream),
          "interrupted",
          at,
          %{
            "title" => "Interrupted",
            "parentItemId" => "turn-item:run:#{ids.run}:signal:interrupt-request",
            "message" => stopped_by(request, stop_reason)
          }
        )
      )
  end

  defp stopped_by(nil, reason) when is_binary(reason), do: reason
  defp stopped_by(nil, _reason), do: "Stopped by the provider"

  # A process other threads share stays while they work in it. Clients know a Force stop by
  # how this begins.
  defp stopped_by(%{"forcedAt" => at} = request, _reason) when is_binary(at) do
    case request["stillServes"] do
      nil -> "Force stopped by user"
      1 -> "Force stopped by user. Its agent's process still serves 1 working thread."
      n -> "Force stopped by user. Its agent's process still serves #{n} working threads."
    end
  end

  # The agent never confirmed the stop, so the MC stopped its process.
  defp stopped_by(request, :unacknowledged),
    do:
      stopped_by(request, nil) <>
        "; the agent did not acknowledge cancellation before the interrupt timeout"

  defp stopped_by(%{"stoppedBy" => "agent", "message" => reason}, _reason)
       when is_binary(reason) and reason != "Interrupt requested",
       do: "Stopped by an agent: #{reason}"

  defp stopped_by(%{"stoppedBy" => "agent"}, _reason), do: "Stopped by an agent"
  defp stopped_by(_request, _reason), do: "Stopped by user"

  # A sandboxed run has no checkpoint: its agent worked in the sandbox's copy of the
  # folder, which is a pull request's checkout whose `.gitattributes` would have git
  # here run this machine's filters on what the pull request holds.
  defp capture_checkpoint(%{sandbox: true}, _at), do: nil
  defp capture_checkpoint(%{review_sandbox: true}, _at), do: nil

  defp capture_checkpoint(%{scope_id: scope_id} = turn, at) do
    # Its own lane: a finish can run inside the turn's own start (a wake
    # replayed to its end), where the provider lane is the start itself.
    case HalC2.Orchestration.Effects.run_now(
           turn.ids.thread,
           "checkpoint.capture",
           %{
             "cwd" => captured_folder(turn),
             "scopeId" => scope_id,
             "runOrdinal" => turn.run_ordinal,
             "runId" => turn.ids.run,
             "rootNodeId" => turn.ids.root_node,
             "at" => at
           },
           :turn,
           "checkpoint"
         ) do
      {:ok, checkpoint} -> checkpoint
      _ -> nil
    end
  end

  defp capture_checkpoint(_turn, _at), do: nil

  # A side chat's checkpoints hold no files, as outside git, so it can rewind only its
  # conversation: the folder is its parent's to restore, and git would snapshot it twice
  # for every turn both work in.
  defp captured_folder(turn), do: if(Map.get(turn, :side_chat) != true, do: turn.cwd)

  defp baselines(turn, at) do
    HalC2.Checkpoint.baselines(
      captured_folder(turn),
      turn.scope_id,
      turn.run_ordinal,
      turn.ids.root_node,
      turn.ids.thread,
      at
    )
  end

  # Baselines not yet recorded as ready, which the previous run's own capture usually is.
  defp baseline_changes(stream, baselines) do
    Enum.flat_map(baselines, fn baseline ->
      case StreamState.get(stream, "checkpoint")[baseline["id"]] do
        nil ->
          [Orchestration.create("checkpoint", baseline["id"], baseline)]

        %{"status" => "ready"} ->
          []

        _ ->
          [Orchestration.upsert(stream, "checkpoint", baseline["id"], &Map.merge(&1, baseline))]
      end
    end)
  end

  # The checkpoint and the turn item that shows its changed files, and a notice
  # saying why when git failed to take it.
  defp checkpoint_changes(_stream, _turn, nil, _at), do: []

  defp checkpoint_changes(stream, turn, checkpoint, at) do
    {failure, checkpoint} = Map.pop(checkpoint, "failure")
    item_id = item_id(turn.ids, "checkpoint:#{checkpoint["id"]}")

    checkpoint_items(stream, turn, checkpoint, item_id, at) ++
      checkpoint_failure(stream, turn, checkpoint, failure, at)
  end

  defp checkpoint_failure(_stream, _turn, _checkpoint, nil, _at), do: []

  defp checkpoint_failure(stream, turn, checkpoint, failure, at) do
    id = item_id(turn.ids, "checkpoint-failure:#{checkpoint["id"]}")

    [
      Orchestration.create(
        "turn-item",
        id,
        Entities.turn_item(
          turn.ids,
          id,
          "system_notice",
          Orchestration.next_ordinal(stream) + 1,
          "completed",
          at,
          %{
            "title" => "Checkpoint not saved",
            "level" => "error",
            "message" => "Git failed to checkpoint this turn: #{String.trim(failure)}"
          }
        )
      )
    ]
  end

  defp checkpoint_items(stream, turn, checkpoint, item_id, at) do
    [
      Orchestration.create("checkpoint", checkpoint["id"], checkpoint),
      Orchestration.create(
        "turn-item",
        item_id,
        Entities.turn_item(
          turn.ids,
          item_id,
          "checkpoint",
          Orchestration.next_ordinal(stream),
          "completed",
          at,
          Map.merge(
            %{
              "checkpointId" => checkpoint["id"],
              "scopeId" => checkpoint["scopeId"],
              "files" => checkpoint["files"]
            },
            Map.take(checkpoint, ~w(leftOut leftOutTotal))
          )
        )
      )
    ]
  end

  @doc "Buffers streamed `delta` for an item's `field`; written as an append on flush."
  def buffer(state, native, field, delta) do
    key = {native, field}
    buffer = Map.update(state.buffer, key, delta, &(&1 <> delta))
    heard = state |> Map.get(:heard_at, %{}) |> Map.put(key, monotonic())
    state |> Map.merge(%{buffer: buffer, heard_at: heard}) |> flush_soon()
  end

  @doc """
  Has the runtime flush after the flush interval, or when it was going to if that is
  sooner: for what `buffer/4` gathers, and for text a runtime gathers elsewhere.
  """
  def flush_soon(state) do
    timer = state.flush_timer || Process.send_after(self(), :flush, @flush_ms)
    %{state | flush_timer: timer}
  end

  @doc """
  Writes buffered text. `:all` (item ends, prompts, the turn's end) writes
  everything; `:timer` holds assistant and reasoning text back by the project's
  `responseStreamingMode`: "paragraph" writes finished
  paragraphs and closed code blocks at most every 400 ms, and the paragraph being
  written once the agent has added nothing to it for 800 ms; "turn" writes nothing
  until a boundary. Tool output and plans stream as they come.
  """
  def flush(state, how \\ :all)

  def flush(%{buffer: buffer} = state, _how) when map_size(buffer) == 0, do: state

  def flush(state, how) do
    now = monotonic()
    mode = Map.get(state.turn || %{}, :streaming_mode, "paragraph")
    streamed = Map.get(state, :streamed, %{})
    # When each buffered text last grew. One an earlier MC left counts from its first look.
    heard = Map.merge(Map.new(state.buffer, &{elem(&1, 0), now}), Map.get(state, :heard_at, %{}))
    pause = Application.get_env(:hal_c2, :paragraph_pause_ms, 800)
    paused? = &(now - heard[&1] >= pause)

    {writes, held, streamed} =
      Enum.reduce(state.buffer, {[], %{}, streamed}, fn {key, pending},
                                                        {writes, held, streamed} ->
        {native, field} = key
        committed = streamed[key] || ""

        cond do
          how == :all or not prose?(state, native, field) ->
            {[{key, pending} | writes], held, Map.put(streamed, key, committed <> pending)}

          mode == "turn" or (recent?(state, now) and not paused?.(key)) ->
            {writes, Map.put(held, key, pending), streamed}

          true ->
            text = committed <> pending
            {ready, _rest} = if paused?.(key), do: split_paused(text), else: split_ready(text)

            if byte_size(ready) > byte_size(committed) do
              out =
                binary_part(ready, byte_size(committed), byte_size(ready) - byte_size(committed))

              rest = binary_part(pending, byte_size(out), byte_size(pending) - byte_size(out))
              held = if rest == "", do: held, else: Map.put(held, key, rest)
              {[{key, out} | writes], held, Map.put(streamed, key, ready)}
            else
              {writes, Map.put(held, key, pending), streamed}
            end
        end
      end)

    changes =
      Enum.flat_map(writes, fn {{native, field}, text} ->
        %{id: item_id, message: message_id} = item = Map.fetch!(state.items, native)

        cond do
          # A command's output stays off the log: the item says how much there is.
          field == "output" and item.kind == :command and CommandTail.running?() ->
            size = CommandTail.append(state.thread_id, item_id, text)
            [{"turn-item", item_id, %{"s" => %{"outputSize" => size}}}]

          true ->
            append = %{"a" => %{field => text}}

            [{"turn-item", item_id, append}] ++
              if(message_id && field == "text", do: [{"message", message_id, append}], else: [])
        end
      end)

    if changes != [], do: {:ok, _} = HalC2.Streams.commit(state.thread_id, :thread, changes)
    if state.flush_timer, do: Process.cancel_timer(state.flush_timer)

    wrote_prose = Enum.any?(writes, fn {{native, field}, _} -> prose?(state, native, field) end)

    # Held text gets another look once the throttle allows one or its pause is over. What
    # a pause leaves held (a title, an open code block) waits for more text, not a timer.
    waits =
      for {key, _} <- held,
          mode == "paragraph",
          not paused?.(key),
          do: heard[key] + pause - now

    timer =
      if waits != [],
        do: Process.send_after(self(), :flush, min(@text_ms, Enum.min(waits)))

    state
    |> Map.merge(%{
      buffer: held,
      flush_timer: timer,
      streamed: streamed,
      heard_at: Map.take(heard, Map.keys(held))
    })
    |> then(&if(wrote_prose and how == :timer, do: Map.put(&1, :text_at, now), else: &1))
  end

  defp monotonic, do: System.monotonic_time(:millisecond)

  defp recent?(state, now) do
    case Map.get(state, :text_at) do
      nil -> false
      at -> now - at < @text_ms
    end
  end

  defp prose?(state, native, "text"),
    do: match?(%{kind: k} when k in [:assistant, :reasoning], state.items[native])

  defp prose?(_state, _native, _field), do: false

  @doc """
  Splits text at its last blank line or closing code fence outside an open
  fence: `{ready, rest}`, where `ready` will not change shape as more arrives.
  Only whole lines count, so a partial line is never delivered.

  A section title (an ATX heading, or a line of only bold text that does not
  continue a paragraph) stays in `rest` until a content line follows it, so it is
  written with its paragraph, list item, table or whole code block, never alone.
  A title inside a code fence is code.
  """
  def split_ready(text) do
    # `para`: the line before was paragraph text. `title`: where the run of titles
    # (and blank lines) since the last content line starts, or nil; a blank line ends
    # what is ready there rather than after the titles.
    {boundary, _fence, _offset, _para, _title} =
      text
      |> String.split("\n")
      # The last piece has no newline after it yet.
      |> Enum.drop(-1)
      |> Enum.reduce({0, nil, 0, false, nil}, fn raw, {boundary, fence, offset, para, title} ->
        line = String.replace(raw, ~r/[ \t\r]+$/, "")
        next = offset + byte_size(raw) + 1

        # A backtick later in the line makes the leading ones inline code, not a fence.
        case Regex.run(~r/^( *)(`{3,}(?!.*`)|~{3,})/, line) do
          # A block ends the paragraph right above it.
          [_, indent, marker] when fence == nil ->
            {title || offset, {marker, byte_size(indent)}, next, false, title}

          [_, indent, marker] ->
            {open, open_indent} = fence

            if String.first(marker) == String.first(open) and
                 byte_size(marker) >= byte_size(open) and
                 byte_size(indent) <= open_indent + 3 and
                 byte_size(line) == byte_size(indent) + byte_size(marker),
               do: {next, nil, next, false, nil},
               else: {boundary, fence, next, false, title}

          nil ->
            cond do
              fence != nil -> {boundary, fence, next, false, title}
              blank?(line) and offset > 0 -> {title || next, nil, next, false, title}
              blank?(line) -> {boundary, nil, next, false, title}
              section_title?(line, para) -> {boundary, nil, next, false, title || offset}
              true -> {boundary, nil, next, true, nil}
            end
        end
      end)

    {binary_part(text, 0, boundary), binary_part(text, boundary, byte_size(text) - boundary)}
  end

  # What is ready of `text` when the agent has paused after it: the paragraph it stopped
  # in counts as finished. A title or an open code block is still held.
  defp split_paused(text) do
    {ready, _rest} = split_ready(text <> "\n\n")
    size = min(byte_size(ready), byte_size(text))
    {binary_part(text, 0, size), binary_part(text, size, byte_size(text) - size)}
  end

  defp blank?(line), do: Regex.match?(~r/^[ \t]*$/, line)

  # An ATX heading, or a bold-only line that starts a block: after paragraph text
  # (`para`) a bold line only continues the paragraph.
  defp section_title?(line, para) do
    Regex.match?(~r/^ {0,3}[#]{1,6}(?:[ \t]|$)/, line) or
      (not para and bold_line?(line))
  end

  defp bold_line?(line) do
    case Regex.run(~r/^ {0,3}(\*\*|__)(?=\S)(.+?)(?<=\S)\1$/u, line) do
      [_, delimiter, inner] ->
        not String.contains?(inner, delimiter) and Regex.match?(~r/[\p{L}\p{N}]/u, inner)

      nil ->
        false
    end
  end

  # --- provider retries ---------------------------------------------------------------

  @doc """
  The provider is retrying a request of the turn, its running retry entry the item of
  `native` (`terminal-failure:<provider turn>`). The first notice opens the turn's
  retry window; later ones leave its deadline where it is. A window still open after
  `:provider_retry_budget_ms` (10 minutes) ends the turn: the runtime gets
  `{:retry_deadline, token}` and stops the turn as the user's Stop does, and the turn
  fails with the retry's own failure (`retry_deadline/2`). Codex waits for the network
  without limit, a hung request can take many minutes per attempt, and a provider can
  announce a retry and never be heard from again: nothing else would end the turn, its
  run, or a delegated task's caller waiting on it.

  The window closes when the retry entry ends, and when the provider goes on with the
  turn: any other item it starts (`ensure_item/5`) shows the retry recovered. A turn
  that went on is no longer stuck, so its retry has no deadline after that, however
  long or quiet its reply.
  """
  def retrying(%{turn: %{} = turn} = state, native) do
    case turn[:retry_window] do
      %{native: ^native} ->
        state

      _ ->
        token = make_ref()
        budget = Application.get_env(:hal_c2, :provider_retry_budget_ms, 600_000)
        timer = Process.send_after(self(), {:retry_deadline, token}, budget)
        window = %{native: native, token: token, timer: timer}
        %{state | turn: Map.put(turn, :retry_window, window)}
    end
  end

  def retrying(state, _native), do: state

  @doc """
  A turn taken over from an earlier MC still in its retry window (`retrying/2`): that
  window's timer went with the old MC, so it is given a whole new one.
  """
  def rearm_retry(%{turn: %{retry_window: %{native: native}} = turn} = state),
    do: retrying(%{state | turn: Map.delete(turn, :retry_window)}, native)

  def rearm_retry(state), do: state

  @doc """
  The runtime's `{:retry_deadline, token}` (`retrying/2`): `{:stop, state}` when the
  turn is to be stopped now, its end then failing with the retry's failure, or `state`
  as it was when that window has closed since or the turn is already stopping (a user's
  Stop keeps its own end).
  """
  def retry_deadline(state, token) do
    with %{turn: %{retry_window: %{token: ^token, native: native}} = turn} <- state,
         false <- stopping?(state),
         %{id: item_id} <- state.items[native],
         %{"status" => "running"} = item <-
           StreamState.get(HalC2.Streams.state(state.thread_id), "turn-item")[item_id] do
      failure =
        Map.merge(
          %{"class" => "provider_error", "message" => "The provider kept retrying a request."},
          item["failure"] || %{}
        )

      {:stop,
       %{state | turn: Map.put(turn, :retry_failure, Map.put(failure, "retryable", false))}}
    else
      _ -> state
    end
  end

  # A runtime asked to stop the turn already: Pi, Claude and Muse mark it
  # `interrupted`, Codex `interrupting`.
  defp stopping?(state),
    do: Map.get(state, :interrupted, false) == true or Map.get(state, :interrupting) != nil

  @doc """
  Runs `fun` on `state` with the turn's retry window held aside, so the items it
  starts do not show the retry recovered: what a provider writes for a failed attempt,
  such as Claude's `<synthetic>` error answer, is not the provider going on.
  """
  def holding_retry(%{turn: %{retry_window: window} = turn} = state, fun) do
    state = fun.(%{state | turn: Map.delete(turn, :retry_window)})

    case state.turn do
      %{} = turn -> %{state | turn: Map.put(turn, :retry_window, window)}
      nil -> state
    end
  end

  def holding_retry(state, fun), do: fun.(state)

  @doc """
  The provider went on with the turn in a way no item of its own shows, such as a
  question it asks: a retry the turn was in recovered.
  """
  def went_on(state), do: recovered(state, :tool, [])

  # A new item other than a provider's notice or error: the provider went on with the
  # turn, so a retry it was in recovered. Its entry reads so and closes the window; a
  # later retry starts a new entry, and a new window.
  defp recovered(%{turn: %{retry_window: %{native: native}}} = state, kind, opts)
       when kind not in [:error, :notice] do
    if Keyword.get(opts, :confirms, true) and Map.has_key?(state.items, native) do
      state
      |> finish_item(native, "completed", &Map.put(&1, "title", "Provider recovered"))
      |> Map.update!(:items, &Map.delete(&1, native))
    else
      state
    end
  end

  defp recovered(state, _kind, _opts), do: state

  defp close_retry_window(
         %{turn: %{retry_window: %{native: native} = window} = turn} = state,
         native
       ) do
    Process.cancel_timer(window.timer)
    %{state | turn: Map.delete(turn, :retry_window)}
  end

  defp close_retry_window(state, _native), do: state

  @doc """
  How a turn ending with `status` and `failure` ends, as `{status, failure}`: a turn
  stopped at its retry deadline (`retry_deadline/2`) fails with the retry's failure,
  however its provider then reports the stop; one that completed regardless stands.
  """
  def retry_ending(%{turn: %{retry_failure: failure}}, status, _failure)
      when status != "completed",
      do: {"failed", failure}

  def retry_ending(_state, status, failure), do: {status, failure}

  @doc "Commits the changes `fun` builds from the thread's current state; nils are skipped."
  def commit(state, fun) do
    HalC2.Streams.transact(state.thread_id, :thread, fn stream ->
      {fun.(stream) |> Enum.filter(&is_tuple/1), :ok}
    end)
  end

  @doc """
  As `commit/2`, if run `run_id` is still active; `:ended`, committing nothing, if it
  is not. The claim of a run that ended is released.
  """
  def commit_active(state, run_id, fun) do
    committed =
      HalC2.Streams.transact(state.thread_id, :thread, fn stream ->
        if active?(stream, run_id),
          do: {fun.(stream) |> Enum.filter(&is_tuple/1), :ok},
          else: {[], :ended}
      end)

    if committed == :ended, do: TurnWatch.release(run_id)
    committed
  end
end
