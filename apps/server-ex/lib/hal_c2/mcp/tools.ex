defmodule HalC2.Mcp.Tools do
  @moduledoc """
  The tools of the `hal-c2` MCP server (`HalC2.Mcp`), each acting as the thread whose
  agent called it. Definitions come from `priv/mcp_tools.json` and, for moving threads
  between machines, `priv/mcp_mc_tools.json`; only the tools implemented here and in the
  area modules (`HalC2.Mcp.Tools.Threads`, `Queue`, `Projects`, `Cleanup`,
  `PullRequests`, `Pages`, `Secrets` and `Directories`), which share the access helpers
  below, are advertised.

  The access rules: a caller reaches the threads of every project of this MC, bar a
  few callers and threads kept to their project (`reach/3`); a list or search starts
  from its own project. Changing another thread needs a caller that is itself running,
  and never one whose runtime or interaction modes are broader than the caller's.
  """

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Projection.Timeline
  alias HalC2.Orchestration.{AwaitedWorktree, Entities, SideChat}

  @implemented ~w(hal_c2_thread_list hal_c2_thread_read hal_c2_thread_send hal_c2_thread_wait hal_c2_thread_interrupt
                  hal_c2_thread_search hal_c2_environment_read hal_c2_environment_preferences_update
                  hal_c2_project_list hal_c2_project_read list_scheduled_tasks schedule_task
                  update_scheduled_task delete_scheduled_task run_scheduled_task_now
                  hal_c2_preview_list hal_c2_preview_close hal_c2_background_wait send_to_user)

  @areas [
    HalC2.Mcp.Tools.Threads,
    HalC2.Mcp.Tools.Queue,
    HalC2.Mcp.Tools.Projects,
    HalC2.Mcp.Tools.Cleanup,
    HalC2.Mcp.Tools.PullRequests,
    HalC2.Mcp.Tools.Pages,
    HalC2.Mcp.Tools.Secrets,
    HalC2.Mcp.Tools.Directories
  ]

  @delegation ~w(delegate_task task_status task_cancel)

  # What an agent outside any thread (`HalC2.Mcp.outside/2`) may call: the tools that
  # name the threads and projects they act on. The rest act as the calling thread.
  @outside ~w(hal_c2_thread_list hal_c2_thread_read hal_c2_thread_send hal_c2_thread_wait
              hal_c2_thread_interrupt hal_c2_thread_search hal_c2_thread_launch
              hal_c2_environment_read hal_c2_project_list hal_c2_project_read
              list_scheduled_tasks run_scheduled_task_now orchestrator_capabilities
              hal_c2_page_list hal_c2_page_read hal_c2_page_search hal_c2_page_links
              hal_c2_space_dead_links hal_c2_deck_read)
  @preview HalC2.Mcp.Preview.names()
  @devices HalC2.Mcp.Devices.names()

  @runtime_ranks %{
    "approval-required" => 0,
    "auto-accept-edits" => 1,
    "auto" => 2,
    "full-access" => 3
  }
  @finished ~w(completed failed interrupted cancelled rolled_back)
  @refusal_chars 1000
  # How long the MC a thread moved to has to answer a send, stop or read.
  @owner_timeout :timer.minutes(2)

  # The tools a run that may only read is pre-approved for, as Claude names them
  # (`mcp__hal-c2__<tool>`): the advertised ones that only read, mirroring the
  # read-only annotations upstream's Claude adapter cross-checks. `send_to_user` only
  # shows the caller's own thread a message, so a run that may only read may send one.
  @read_only ~w(orchestrator_capabilities list_scheduled_tasks hal_c2_thread_list
                hal_c2_thread_wait hal_c2_pending_request_list hal_c2_pending_request_read
                hal_c2_thread_configuration hal_c2_thread_transfers hal_c2_worktree_status
                hal_c2_worktree_list hal_c2_worktree_cleanup_preview
                hal_c2_project_list hal_c2_project_read
                hal_c2_thread_search hal_c2_preview_list hal_c2_environment_read
                hal_c2_queue_list hal_c2_queue_read list_thread_pull_requests
                list_pull_request_subscriptions
                hal_c2_page_list hal_c2_page_read hal_c2_page_search
                hal_c2_page_links hal_c2_space_dead_links hal_c2_deck_read send_to_user
                hal_c2_directory_list hal_c2_drive_list)

  @doc "The read-only tools' Claude names, of those this MC advertises."
  @spec read_only_allowed() :: [String.t()]
  def read_only_allowed do
    advertised = MapSet.new(list(), & &1["name"])

    for name <- @read_only,
        MapSet.member?(advertised, name),
        do: "mcp__hal-c2__" <> name
  end

  @doc """
  The advertised tools as an agent outside any thread sees them: those that act as the
  calling thread say in their description that they need one.
  """
  def list_outside do
    for tool <- list() do
      if tool["name"] in @outside,
        do: tool,
        else: Map.update!(tool, "description", &(needs_thread(tool["name"]) <> " " <> &1))
    end
  end

  defp needs_thread(name),
    do:
      "Needs a calling thread: #{name} acts as the thread whose agent calls it, and " <>
        "an agent outside any thread has none."

  @doc """
  The advertised tools (MCP `tools/list`). Claude in plan mode asks the user about every
  call to a tool that does not declare itself read-only (`annotations`, upstream #34343),
  so a tool that changes anything must never declare it. `hal_c2_background_wait` does:
  all it changes is whether the caller's own work, already running, counts as awaited.
  """
  def list do
    names =
      @implemented ++ @delegation ++ @preview ++ @devices ++ Enum.flat_map(@areas, & &1.tools())

    for tool <- definitions(), tool["name"] in names do
      Map.take(tool, ["name", "description", "inputSchema", "annotations", "_meta"])
    end
  end

  defp definitions do
    case :persistent_term.get({__MODULE__, :definitions}, nil) do
      nil ->
        tools =
          Enum.flat_map(
            ~w(mcp_tools.json mcp_mc_tools.json),
            &(Application.app_dir(:hal_c2, Path.join("priv", &1))
              |> File.read!()
              |> JSON.decode!())
          )

        HalC2.PersistentTerm.put({__MODULE__, :definitions}, tools)
        tools

      tools ->
        tools
    end
  end

  # The most a list or read answers at once. An agent asking for more gets this much, not
  # a refusal (upstream #22901, #30976), and the tool's description names the number. A
  # maximum that is not a size of an answer stays in the tool's schema, as a refusal.
  @sizes %{
    "hal_c2_thread_list" => %{"limit" => 100},
    "hal_c2_thread_read" => %{"limit" => 100, "runLimit" => 50, "maxCharsPerItem" => 50_000},
    "hal_c2_thread_search" => %{"limit" => 50},
    "hal_c2_project_list" => %{"limit" => 100},
    "hal_c2_queue_list" => %{"limit" => 100},
    "hal_c2_preview_list" => %{"limit" => 50},
    "hal_c2_worktree_list" => %{"limit" => 200},
    "hal_c2_worktree_cleanup_preview" => %{"limit" => 50},
    "hal_c2_page_search" => %{"limit" => 50}
  }

  # A page of threads is compact unless asked for more (upstream #27814, #29268).
  @list_page 10

  @doc "The sizes a tool's answers are capped at, by argument, for the tools that have any."
  @spec sizes() :: %{String.t() => %{String.t() => pos_integer}}
  def sizes, do: @sizes

  @doc """
  The arguments of a call to `name` as its tool takes them: a size (`sizes/0`) over its
  maximum becomes the maximum, and a model selection whose `options` is null is one
  without options (upstream #29149). `{:error, message}` for a size that is not a whole
  number of at least 1.
  """
  @spec arguments(String.t(), map) :: {:ok, map} | {:error, String.t()}
  def arguments(name, args) do
    args =
      for key <- ~w(modelSelection defaultModelSelection),
          match?(%{^key => %{"options" => nil}}, args),
          reduce: args,
          do: (args -> Map.update!(args, key, &Map.delete(&1, "options")))

    Enum.reduce_while(@sizes[name] || %{}, {:ok, args}, fn {key, maximum}, {:ok, args} ->
      case args[key] do
        nil -> {:cont, {:ok, args}}
        n when is_integer(n) and n >= 1 -> {:cont, {:ok, Map.put(args, key, min(n, maximum))}}
        _ -> {:halt, {:error, "#{key} must be a whole number of at least 1."}}
      end
    end)
  end

  @doc false
  def begin_call("delegate_task", args, %{thread_id: id} = caller) when is_binary(id) do
    case caller_row(caller) do
      {:ok, me} ->
        case HalC2.Orchestration.Delegation.begin_delegate(
               me,
               caller.instance,
               args,
               caller[:call]
             ) do
          {:done, answer} ->
            {:done, task_link(answer)}

          {:receive, tags, timeout, del_state} ->
            {:receive, tags, timeout, {:delegate_wait, del_state}}
        end

      error ->
        {:done, error}
    end
  end

  def begin_call("hal_c2_thread_wait", args, %{thread_id: nil} = caller) do
    begin_thread_wait(args, Map.put(caller, :row, outside_row(caller)), true)
  end

  def begin_call("hal_c2_thread_wait", args, caller) do
    case caller_row(caller) do
      {:ok, me} -> begin_thread_wait(args, Map.put(caller, :row, me), false)
      error -> {:done, error}
    end
  end

  def begin_call("hal_c2_project_clone", args, %{thread_id: id} = caller) when is_binary(id) do
    case caller_row(caller) do
      {:ok, me} ->
        clone_wait(HalC2.Mcp.Tools.Projects.begin_clone(args, Map.put(caller, :row, me)))

      error ->
        {:done, error}
    end
  end

  def begin_call("request_secret", args, %{thread_id: id} = caller) when is_binary(id) do
    case caller_row(caller) do
      {:ok, me} ->
        secret_wait(HalC2.Mcp.Tools.Secrets.begin_request(args, Map.put(caller, :row, me)))

      error ->
        {:done, error}
    end
  end

  def begin_call(name, args, caller), do: {:done, call(name, args, caller)}

  # `HalC2.Pump` matches messages by tag, so a local wait consumes `:hal_c2_stream`
  # messages and a cross-MC wait consumes `:DOWN` and `:spawn_reply` messages arriving in
  # the waiting process's mailbox; callers (Bandit MCP connections and dedicated waiter
  # tasks) do not multiplex unrelated stream watches or monitors on it.
  @thread_wait_tags %{hal_c2_stream: true}
  @erpc_wait_tags %{DOWN: true, spawn_reply: true}

  @doc false
  def step({:call, name, args, caller}, :start), do: begin_call(name, args, caller)
  def step({:run_wait, args, caller}, :start), do: begin_thread_wait(args, caller, false)

  def step({:delegate_wait, del_state}, event) do
    case HalC2.Orchestration.Delegation.step_wait(del_state, event) do
      {:done, answer} -> {:done, task_link(answer)}
      {:receive, tags, timeout, next} -> {:receive, tags, timeout, {:delegate_wait, next}}
    end
  end

  def step({:clone_wait, clone}, event),
    do: clone_wait(HalC2.Mcp.Tools.Projects.step_clone(clone, event))

  def step({:secret_wait, waiting}, _event),
    do: secret_wait(HalC2.Mcp.Tools.Secrets.step_request(waiting))

  def step({:thread_wait, tw_state}, _event) do
    try do
      advance_thread_wait(tw_state)
    catch
      kind, reason ->
        HalC2.Streams.Server.unsubscribe(tw_state.thread_id, self())
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  def step({:remote_thread_wait, rw}, {:message, msg}) do
    case :erpc.check_response(msg, rw.req_id) do
      {:response, answer} ->
        finish_remote_thread_wait(answer, rw.outside)

      :no_response ->
        left = rw.deadline - System.monotonic_time(:millisecond)

        if left <= 0 do
          timeout_remote_thread_wait(rw)
        else
          {:receive, @erpc_wait_tags, left, {:remote_thread_wait, rw}}
        end
    end
  catch
    :error, {:erpc, reason} ->
      {:done, owner_unreachable(reason)}
  end

  def step({:remote_thread_wait, rw}, :timeout) do
    timeout_remote_thread_wait(rw)
  end

  defp clone_wait({:receive, tags, timeout, clone}),
    do: {:receive, tags, timeout, {:clone_wait, clone}}

  defp clone_wait({:done, _answer} = done), do: done

  defp secret_wait({:receive, tags, timeout, waiting}),
    do: {:receive, tags, timeout, {:secret_wait, waiting}}

  defp secret_wait({:done, _answer} = done), do: done

  @doc "Runs a tool: `{:ok, result}` or `{:error, code, message}` (`OrchestratorMcpFailure`)."
  # An agent outside any thread acts as no thread: it reaches the tools that name what
  # they act on, and each thread in their results carries a link it can open.
  def call("hal_c2_thread_wait", args, caller),
    do: HalC2.Pump.run(__MODULE__, {:call, "hal_c2_thread_wait", args, caller})

  def call(name, args, %{thread_id: nil} = caller) do
    known? = Enum.any?(list(), &(&1["name"] == name))

    cond do
      name == "hal_c2_thread_list" and caller.project_id == nil and
        not is_binary(args["projectId"]) and args["allProjects"] != true ->
        {:error, "project_required",
         "This agent runs outside any thread, so it has no project of its own: name one " <>
           "with projectId (hal_c2_project_list lists them), or pass allProjects: true " <>
           "for the threads of every project."}

      name in @outside ->
        with {:ok, result} <-
               (case area(name) do
                  nil -> {:error, "capability_denied", "#{name} is not available on this MC."}
                  area -> area.run(name, args, Map.put(caller, :row, outside_row(caller)))
                end),
             do: {:ok, with_urls(result, get_in(result, ["thread", "environmentId"]))}

      known? ->
        {:error, "thread_required", needs_thread(name)}

      true ->
        {:error, "capability_denied", "#{name} is not available on this MC."}
    end
  end

  # Delegated tasks belong to their caller thread (`HalC2.Orchestration.Delegation`).
  def call("delegate_task", args, %{thread_id: id} = caller) when is_binary(id),
    do: HalC2.Pump.run(__MODULE__, {:call, "delegate_task", args, caller})

  def call("hal_c2_project_clone", args, %{thread_id: id} = caller) when is_binary(id),
    do: HalC2.Pump.run(__MODULE__, {:call, "hal_c2_project_clone", args, caller})

  def call("task_status", %{"taskId" => id}, caller),
    do:
      caller.thread_id
      |> HalC2.Orchestration.Delegation.task_status(id, acknowledge: true)
      |> task_link()

  def call("task_cancel", %{"taskId" => id}, caller),
    do: HalC2.Orchestration.Delegation.cancel(caller.thread_id, id, requested_by: "agent")

  # The browser tools are the credential's preview capability to give: a
  # credential minted while the user withheld agent browser access (or while
  # the settings granting it could not be read) is refused here, everywhere
  # the token is honoured. A caller minted before capabilities existed has
  # none recorded and keeps the access its session was given.
  def call(name, args, caller) when name in @preview do
    capabilities = Map.get(caller, :capabilities)

    if capabilities == nil or MapSet.member?(capabilities, "preview") do
      HalC2.Mcp.Preview.call(name, args, caller)
    else
      {:error, "capability_denied",
       "Agent browser access is turned off for this thread's project, so #{name} is not available to its agent."}
    end
  end

  def call(name, args, caller) when name in @devices,
    do: HalC2.Mcp.Devices.call(name, args, caller)

  def call(name, args, caller) do
    if area = area(name) do
      with {:ok, me} <- caller_row(caller),
           do: area.run(name, args, Map.put(caller, :row, in_turn(me)))
    else
      {:error, "capability_denied", "#{name} is not available on this MC."}
    end
  end

  defp area(name),
    do: if(name in @implemented, do: __MODULE__, else: Enum.find(@areas, &(name in &1.tools())))

  @doc """
  `row`, a thread's sidebar row or entity, with the interaction mode its running turn
  works in: what its agent may do meanwhile, whatever the user has switched the thread to.
  """
  def in_turn(%{"id" => id} = row) when is_binary(id), do: Entities.in_run(row, turn(id))
  def in_turn(row), do: row

  defp turn(id) do
    id
    |> stream()
    |> StreamState.list("run")
    |> Enum.filter(&(&1["status"] in ~w(preparing starting running waiting)))
    |> Enum.max_by(&(&1["ordinal"] || 0), fn -> nil end)
  end

  @doc """
  The mode of a message the calling thread `me` sends to thread `id`: plan for its own
  while it plans, so a turn that only plans starts none that builds; nil, the thread's
  own mode, for any other.
  """
  def own_mode(id, %{"id" => id, "interactionMode" => "plan"}), do: "plan"
  def own_mode(_id, _me), do: nil

  @doc """
  The row an agent outside any thread acts as: no thread of its own, its credential's
  project (or none), and its access ceiling as its modes, so the access checks the
  tools share hold it to what it was approved for.
  """
  def outside_row(caller) do
    %{
      "id" => nil,
      "projectId" => caller.project_id,
      "runtimeMode" => caller.access,
      "interactionMode" => "default",
      "archivedAt" => nil,
      "providerInstanceId" => nil
    }
  end

  @doc "Whether `caller` is an agent outside any thread (`HalC2.Mcp.outside/2`)."
  def outside?(caller), do: Map.get(caller, :thread_id, :thread) == nil

  @doc """
  The link that opens thread `id` in a HAL-C2 client, as a plain URL: what an agent
  outside HAL-C2 can open or hand to its user (`thread_link/2` is the Markdown link the
  clients draw).
  """
  def thread_url(id, environment \\ nil),
    do: "hal-c2://thread/#{environment || HalC2.Environment.id()}/#{id}"

  # Each thread in a result, wherever it sits, with the URL that opens it, on the machine
  # `environment` for a read of another machine's thread.
  defp with_urls(result, environment \\ nil)

  defp with_urls(%{} = map, environment) do
    urls = Map.new(map, fn {k, v} -> {k, with_urls(v, environment)} end)

    case map do
      %{"threadId" => id} when is_binary(id) ->
        Map.put(urls, "threadUrl", thread_url(id, environment))

      _ ->
        urls
    end
  end

  defp with_urls(list, environment) when is_list(list),
    do: Enum.map(list, &with_urls(&1, environment))

  defp with_urls(other, _environment), do: other

  # --- threads ---------------------------------------------------------------------

  @doc """
  How long `hal_c2_thread_wait` waits for a requested `timeoutMs`: 10 minutes when none
  is given, at least 1 millisecond and at most 1 hour.
  """
  def wait_timeout(requested), do: min(max(parse_number(requested, 600_000), 1), 3_600_000)

  @doc """
  `wait_timeout/1` cut to what the caller's provider can wait for
  (`HalC2.Mcp.max_wait_ms/1`). A caller forwarded from another MC brings that MC's
  answer as `max_wait_ms`: this one may not know the caller's provider instance.
  """
  def wait_limit(requested, caller),
    do: min(wait_timeout(requested), max_wait(caller))

  defp max_wait(%{max_wait_ms: ms}), do: ms
  defp max_wait(caller), do: HalC2.Mcp.max_wait_ms(caller.instance)

  # A read's defaults keep an agent's context small (upstream #29268), and the whole
  # answer stays within what MCP clients take (upstream #33455).
  @read_page 10
  @read_chars 2_000
  @read_bytes 30_000
  # Room for the paging fields added after the items are fitted (`nextPosition`,
  # `hasMore`, `earliestPosition`, `hasEarlier`).
  @read_paging 128

  @doc false
  def run(name, args, caller)

  def run("hal_c2_thread_list", args, %{row: me}) do
    with {:ok, scope} <- list_scope(args, me) do
      statuses = args["statuses"]
      title = args["titleContains"] && String.downcase(args["titleContains"])

      threads =
        if(scope == :all, do: all_threads(), else: project_threads(scope))
        |> Enum.reject(&linked_task?/1)
        |> Enum.filter(&(statuses in [nil, []] or status(&1) in statuses))
        |> Enum.filter(
          &(title == nil or String.contains?(String.downcase(&1["title"] || ""), title))
        )
        |> Enum.filter(
          &(args["includeSubagents"] != false or
              get_in(&1, ["lineage", "relationshipToParent"]) != "subagent")
        )
        |> Enum.filter(&(not is_boolean(args["settled"]) or settled?(&1) == args["settled"]))
        |> Enum.filter(&(not is_boolean(args["snoozed"]) or snoozed?(&1) == args["snoozed"]))

      cursor = args["cursor"] || 0
      limit = args["limit"] || @list_page
      page = Enum.slice(threads, cursor, limit)

      {:ok,
       %{
         "projectId" => if(scope != :all, do: scope),
         "currentThreadId" => me["id"],
         "threads" => Enum.map(page, &list_item/1),
         "limit" => limit,
         "nextCursor" => if(cursor + length(page) < length(threads), do: cursor + length(page)),
         "total" => length(threads)
       }}
    end
  end

  def run("hal_c2_thread_read", args, %{row: me} = caller) do
    with {:here, row} <- place(named_thread(me, args["threadId"], :look), args, caller) do
      view = args["view"] || "messages"
      limit = args["limit"] || @read_page
      max_chars = args["maxCharsPerItem"] || @read_chars
      run_limit = args["runLimit"] || 10
      offset = args["textOffset"] || 0

      # Forwards from `afterPosition`, backwards from `beforePosition`, or the newest
      # items (upstream #33428).
      direction =
        cond do
          args["afterPosition"] != nil -> {:after, args["afterPosition"]}
          args["beforePosition"] != nil -> {:before, args["beforePosition"]}
          true -> {:before, :newest}
        end

      shown? =
        &((view == "activity" or &1["type"] in ["user_message", "assistant_message"]) and
            (args["itemId"] == nil or &1["id"] == args["itemId"]))

      # One pass over every item, older runs' read from disk a page at a time: how many
      # are shown and the page asked for.
      #
      # The pass and the messages it shows are read as one (`HalC2.Streams.read/2`).
      {state, total, page, messages} =
        HalC2.Streams.read(row["id"], fn state ->
          # Why the transcript leaves each item out, older runs' items included.
          index = Timeline.index(state)

          {total, page} =
            state
            |> StreamState.all("turn-item")
            |> Enum.reduce({0, {0, :queue.new()}}, fn item, {total, page} ->
              if shown?.(item),
                do: {total + 1, take(page, {item, total}, direction, limit)},
                else: {total, page}
            end)

          page =
            for {item, position} <- page |> elem(1) |> :queue.to_list() do
              case Timeline.hidden(index, item) do
                nil -> {item, position}
                reason -> {Map.put(item, "hidden", reason), position}
              end
            end

          messages =
            for {{"message", id}, message} <-
                  StreamState.lookup(
                    state,
                    for({%{"messageId" => id}, _} when is_binary(id) <- page, do: {"message", id})
                  ),
                into: %{},
                do: {id, message}

          {state, total, page, messages}
        end)

      first_page? = direction == {:before, :newest} and offset == 0

      result = %{
        "thread" =>
          row |> list_item() |> Map.delete("pullRequests") |> Map.put("totalItems", total),
        "recentRuns" =>
          state
          |> StreamState.list("run")
          |> Enum.sort_by(&(&1["ordinal"] || 0), :desc)
          |> Enum.take(run_limit)
          |> Enum.map(&run_summary/1),
        "limit" => limit,
        "runLimit" => run_limit,
        "maxCharsPerItem" => max_chars
      }

      result = Map.merge(result, read_pull_requests(row, first_page?))

      read =
        for {item, position} <- page,
            do: {item, position, timeline_item(item, position, messages, max_chars, offset)}

      read = fit(result, read, direction, offset, messages)
      items = Enum.map(read, &elem(&1, 2))

      # Reading a finished direct child's answer to its end is the caller taking its
      # result: its automatic delivery is acknowledged, so no wake follows. Only an
      # answer the transcript shows, read to its end, counts, and only for a task whose
      # result holds it (`acknowledge_child_read/4`): not an early progress message, the
      # first page of a long child, or one cut to fit the read's budget (upstream #33455).
      answers_read =
        for {item, _, %{"type" => "assistant_message", "truncated" => false}} <- read,
            item["hidden"] == nil,
            text = messages[item["messageId"]]["text"] || item["text"],
            do: text

      if me["id"] != nil and answers_read != [] do
        observed =
          me["id"]
          |> stream()
          |> StreamState.list("run")
          |> Enum.filter(&(&1["status"] in ~w(preparing starting running waiting)))
          |> Enum.max_by(&(&1["ordinal"] || 0), fn -> %{} end)
          |> Map.get("id")

        HalC2.Orchestration.Delegation.acknowledge_child_read(
          me["id"],
          row["id"],
          observed,
          answers_read
        )
      end

      {first, last} =
        case read do
          [] -> {nil, nil}
          _ -> {read |> hd() |> elem(1), read |> List.last() |> elem(1)}
        end

      {:ok,
       Map.merge(result, %{
         "items" => items,
         "nextPosition" => last,
         "hasMore" =>
           case direction do
             {:after, after_position} -> total > (last || after_position) + 1
             _ -> last != nil and total > last + 1
           end,
         "earliestPosition" => first,
         "hasEarlier" =>
           case {direction, first} do
             {{:before, before}, nil} -> before != :newest and before > 0 and total > 0
             {_, nil} -> false
             _ -> first > 0
           end
       })}
    end
  end

  def run("hal_c2_thread_send", args, %{row: me} = caller) do
    with {:ok, row} <- named_thread(me, args["threadId"], :change),
         :ok <- live(caller) do
      deliver(row["id"], me, args)
    end
  end

  def run("hal_c2_thread_wait", args, %{row: _} = caller),
    do: HalC2.Pump.run(__MODULE__, {:run_wait, args, caller})

  def run("hal_c2_thread_interrupt", args, %{row: me} = caller) do
    with {:ok, row} <- named_thread(me, args["threadId"], :change),
         :ok <- live(caller),
         :ok <- no_escalation(me, thread(row["id"]) || row) do
      interrupt(row["id"], args, me["id"])
    end
  end

  # Claude 5.1+ returns text written before a tool call only as a summary, while tool
  # input arrives whole (upstream #36384). Claude's adapter shows the message from the
  # call itself, as Claude's own text; this only acknowledges it. Other providers'
  # text arrives whole, and their adapters would show the call as a tool call.
  def run("send_to_user", _args, caller) do
    if Orchestration.runtime(caller.instance) == HalC2.Claude.ThreadRuntime,
      do: {:ok, %{"message" => "Shown to the user. Don't repeat it."}},
      else:
        {:error, "invalid_request",
         "This provider shows your text in full: write the message in your reply."}
  end

  @nothing_awaited "None of these IDs is running background work on this thread, so this request registers no wait for them. If the task already finished, read its output now. Otherwise pass the task ID of a background command or Monitor you started. Subagent, Agent tool and delegate_task IDs don't go here."

  @no_background_wait "This provider cannot mark background work as awaited."

  # Marks the caller's own background work as awaited (or not), so it holds the thread
  # Working; only adapters that track a background roster can, and of the ACP agents, which
  # share one, only OpenCode.
  def run("hal_c2_background_wait", args, %{row: me} = caller) do
    ids =
      for id <- List.wrap(args["taskIds"]), is_binary(id), id = String.trim(id), id != "", do: id

    runtime = Orchestration.runtime(caller.instance)

    cond do
      ids == [] or length(ids) > 20 ->
        {:error, "invalid_request", "taskIds must list 1 to 20 background task ids."}

      not (Code.ensure_loaded?(runtime) and function_exported?(runtime, :await_background, 3)) ->
        {:error, "invalid_request", @no_background_wait}

      true ->
        waiting = args["waiting"] != false

        case runtime.await_background(me["id"], ids, waiting) do
          :unsupported ->
            {:error, "invalid_request", @no_background_wait}

          # A wait that marks nothing would read as one the agent can end its turn on,
          # and nothing would wake it (upstream #29773). Clearing a mark on work that
          # has ended is no mistake.
          {:ok, []} when waiting ->
            {:error, "invalid_request", @nothing_awaited}

          {:ok, matched} ->
            {:ok, %{"matched" => matched, "unmatched" => Enum.uniq(ids) -- matched}}
        end
    end
  end

  def run("hal_c2_thread_search", args, %{row: me}) do
    case HalC2.Search.threads(Map.take(args, ["query", "limit"])) do
      {:ok, %{"matches" => matches}} ->
        {:ok,
         %{
           "currentThreadId" => me && me["id"],
           "matches" =>
             for(
               match <- matches,
               me == nil or me["projectId"] == nil or match["projectId"] == me["projectId"],
               do: Map.put(match, "threadLink", link_to(match["threadId"]))
             )
         }}

      {:error, message} ->
        {:error, "invalid_request", message}
    end
  end

  # --- environment and projects ------------------------------------------------------

  def run("hal_c2_environment_read", _args, %{row: me} = caller) do
    with :ok <- own_environment(caller) do
      environment = HalC2.Environment.descriptor()
      {settings, _version} = HalC2.Settings.get()

      {:ok,
       %{
         "environmentId" => environment["environmentId"],
         "label" => environment["label"],
         "platform" => environment["platform"],
         "machines" => machines(),
         "preferences" => preferences(settings),
         "currentThreadId" => me["id"],
         "currentProjectId" => me["projectId"],
         "providers" =>
           for provider <- HalC2.Settings.providers_for(me["projectId"]),
               provider["enabled"] != false do
             %{
               "providerInstanceId" => provider["instanceId"],
               "driver" => provider["driver"],
               "status" => provider["status"],
               "models" => for(model <- provider["models"] || [], do: model["slug"])
             }
           end
       }}
    end
  end

  def run("hal_c2_environment_preferences_update", args, caller) do
    with :ok <- own_environment(caller),
         :ok <- live(caller),
         :ok <-
           unrestricted(caller, "Preference updates require a live full-access/default thread.") do
      patch =
        Map.take(
          args,
          ~w(defaultThreadEnvMode newWorktreesStartFromOrigin enableProviderUpdateChecks backgroundActivity sourceControlWritingStyle)
        )

      with {:ok, settings} <- update_settings(patch), do: {:ok, preferences(settings)}
    end
  end

  def run("hal_c2_project_list", args, _caller) do
    projects =
      for {{_mc, _}, {"project", row}} <- HalC2.Shell.query(mc: :local, kind: "project"),
          row["deletedAt"] == nil,
          do: project(row)

    cursor = args["cursor"] || 0
    page = Enum.slice(projects, cursor, args["limit"] || 20)

    {:ok,
     %{
       "projects" => page,
       "nextCursor" => if(cursor + length(page) < length(projects), do: cursor + length(page)),
       "total" => length(projects)
     }}
  end

  def run("hal_c2_project_read", %{"projectId" => id}, _caller) do
    case project_row(id) do
      nil -> {:error, "invalid_request", "The project was not found."}
      row -> {:ok, %{"project" => project(row)}}
    end
  end

  # --- scheduled tasks ----------------------------------------------------------------

  # The tasks the caller manages, narrowed to the task and project asked for: a task
  # is found only when both match it.
  def run("list_scheduled_tasks", args, %{row: me}) do
    {:ok, %{"tasks" => tasks}} = HalC2.ScheduledTasks.list()

    tasks =
      Enum.filter(
        tasks,
        &(manages?(me, &1) and
            args["projectId"] in [nil, &1["projectId"]] and
            args["scheduledTaskId"] in [nil, &1["id"]])
      )

    {:ok, %{"tasks" => tasks}}
  end

  def run("schedule_task", args, %{row: me} = caller) do
    project = args["projectId"] || me["projectId"]

    with :ok <- live(caller),
         :ok <- schedules_in(me, project),
         {:ok, bound?} <- bound(me, project, args["bindToCurrentThread"]),
         :ok <- fresh_needs_thread(args["freshSession"], bound?) do
      input =
        %{
          "title" => args["title"] || String.slice(args["prompt"] || "", 0, 60),
          "prompt" => args["prompt"],
          "enabled" => args["enabled"] != false,
          "schedule" => args["schedule"],
          "projectId" => project,
          "threadId" => if(bound?, do: me["id"]),
          "workspaceStrategy" => if(bound?, do: %{"type" => "root"}, else: fresh_worktree()),
          "modelSelection" => me["modelSelection"],
          "runtimeMode" => me["runtimeMode"],
          "interactionMode" => me["interactionMode"],
          "createdBy" => "agent",
          "createdByThreadId" => me["id"],
          "creationSource" => "mcp"
        }
        |> then(
          &if(args["freshSession"] == true,
            do: Map.put(&1, "threadMode", "fresh_session"),
            else: &1
          )
        )

      case HalC2.ScheduledTasks.upsert(input) do
        {:ok, %{"task" => task}} -> {:ok, %{"task" => task}}
        {:error, %{"message" => message}} -> {:error, "invalid_request", message}
      end
    end
  end

  def run("update_scheduled_task", %{"scheduledTaskId" => id} = args, %{row: me} = caller) do
    {:ok, %{"tasks" => tasks}} = HalC2.ScheduledTasks.list()

    bind = args["bindToCurrentThread"]

    with :ok <- live(caller),
         %{} = task <-
           Enum.find(tasks, &(&1["id"] == id and manages?(me, &1))) ||
             {:error, "task_not_found",
              "Scheduled task #{id} was not found in the calling project."},
         :ok <- no_broader_task(me, task),
         {:ok, _} <- bound(me, task["projectId"], bind),
         bound? = if(bind == nil, do: task["threadId"] != nil, else: bind),
         :ok <- fresh_needs_thread(args["freshSession"], bound?) do
      # Only what the call passes: the user may have the rest of the task open.
      passed =
        for key <- ~w(title prompt enabled), args[key] != nil, into: %{}, do: {key, args[key]}

      schedule = schedule(args["schedule"])

      input =
        %{"id" => id, "requireExisting" => true}
        |> Map.merge(passed)
        # An agent that names a schedule means it, a webhook's included.
        |> Map.merge(
          if(schedule, do: %{"schedule" => schedule, "replaceWebhook" => true}, else: %{})
        )
        |> Map.merge(binding(bind, me["id"], task))
        # A bound task's runs start a new conversation each (`freshSession`) or go on
        # in the thread's (upstream #34801).
        |> then(
          &case args["freshSession"] do
            true -> Map.put(&1, "threadMode", "fresh_session")
            false when bound? -> Map.put(&1, "threadMode", "continue")
            _ -> &1
          end
        )

      case HalC2.ScheduledTasks.upsert(input) do
        {:ok, %{"task" => task}} -> {:ok, scheduled_task(task)}
        {:error, %{"message" => message}} -> {:error, "orchestration_error", message}
      end
    end
  end

  def run("delete_scheduled_task", %{"scheduledTaskId" => id}, %{row: me} = caller) do
    with :ok <- live(caller),
         {:ok, _task} <- own_task(me, id) do
      case HalC2.ScheduledTasks.delete(%{"id" => id}) do
        {:ok, _} -> {:ok, %{"taskId" => id, "deleted" => true}}
        {:error, %{"message" => message}} -> {:error, "orchestration_error", message}
      end
    end
  end

  def run("run_scheduled_task_now", %{"taskId" => id}, %{row: me} = caller) do
    with :ok <- live(caller),
         {:ok, task} <- own_task(me, id),
         :ok <- no_broader_task(me, task) do
      case HalC2.ScheduledTasks.run_now(%{"id" => id}) do
        {:ok, %{"task" => task} = ran} ->
          # The run's thread, not the task's: a task that starts a thread each run has none.
          thread = ran["threadId"]

          {:ok,
           Map.take(task, ~w(lastRunStatus runCount nextRunAt))
           |> Map.merge(%{"taskId" => id, "threadId" => thread})
           |> then(&if(thread, do: Map.put(&1, "threadLink", link_to(thread)), else: &1))}

        {:error, %{"message" => message}} ->
          {:error, "orchestration_error", message}
      end
    end
  end

  # --- preview tabs ----------------------------------------------------------------------

  def run("hal_c2_preview_list", args, %{row: me}) do
    {:ok, result} = HalC2.Preview.list(%{"threadId" => me["id"]})
    cursor = args["cursor"] || 0
    stop = cursor + (args["limit"] || 20)

    {:ok,
     Map.merge(result, %{
       "sessions" => Enum.slice(result["sessions"], cursor, stop - cursor),
       "nextCursor" => if(stop < length(result["sessions"]), do: stop)
     })}
  end

  # Only the agent session that opened a tab can close it; a tab no agent
  # opened is unclaimed, the user's to close, and another session's is that session's.
  def run("hal_c2_preview_close", %{"tabId" => tab}, %{row: me} = caller) do
    scope = %{thread_id: me["id"], instance: caller.instance}

    case HalC2.PreviewAutomation.tab_ownership(scope, tab) do
      :own ->
        {:ok, _} = HalC2.Preview.close(%{"threadId" => me["id"], "tabId" => tab})
        HalC2.PreviewAutomation.forget_tab(scope, tab)
        {:ok, %{}}

      :other_agent ->
        {:error, "preview_tab_other_agent",
         "That preview tab belongs to another agent session; only the session that opened it can close it."}

      :not_agent ->
        {:error, "preview_tab_unclaimed",
         "You did not open that preview tab and no agent owns it; ask the user to close it in the browser panel."}
    end
  end

  # --- access ---------------------------------------------------------------------------
  # Shared by the area modules; each takes the caller (with its `row`) or its row.

  @doc """
  The cluster's other machines, from what this MC already holds: nothing more about
  one than `hal_c2_thread_move_destinations` tells, and none of them is asked.
  """
  def machines do
    online = Node.list()
    own = HalC2.Environment.id()

    # This MC is told apart by its environment: it may have changed its node name since
    # the shell recorded it.
    for {mc, descriptor} <- Enum.sort_by(HalC2.Shell.environments(), &elem(&1, 1)["label"]),
        descriptor["environmentId"] != own do
      %{
        "environmentId" => descriptor["environmentId"],
        "label" => descriptor["label"],
        # Without the hardware id, as `HalC2.Environment.public_descriptor/0` gives it.
        "platform" => Map.delete(descriptor["platform"] || %{}, "machineId"),
        "online" => mc in online
      }
    end
  end

  defp caller_row(%{thread_id: id}) do
    case HalC2.Shell.row(node(), id) do
      {"thread", %{"deletedAt" => nil} = row} -> {:ok, row}
      _ -> {:error, "thread_not_found", "The calling thread was not found."}
    end
  end

  @elsewhere "The thread was not found in the calling project."

  @doc """
  Whether the caller `me` may do `access` to the thread `row`, both as sidebar rows
  whose `plugin` mark is the one they run under (`plugin_mark/1`):

  - `:look` reads its messages and moves it in the sidebar: any thread;
  - `:read` reads its configuration, queue, requests and transfers, or waits for it;
  - `:change` messages, stops or changes it;
  - `:move` takes it to another machine: only a thread of the caller's project.

  A caller reaches every project's threads. An agent outside any thread that was given
  a project, and a plugin's sandboxed agent, stay in theirs; and a plugin's run or
  review is changed only from its own project.
  """
  def reach(_me, _row, :look), do: :ok
  def reach(%{"id" => nil, "projectId" => nil}, _row, _access), do: :ok
  def reach(%{"projectId" => project}, %{"projectId" => project}, _access), do: :ok

  def reach(me, row, access) do
    cond do
      kept?(me) or access == :move ->
        {:error, "thread_not_found", @elsewhere}

      access == :change and is_map(row["plugin"]) ->
        {:error, "capability_denied",
         "Thread \"#{row["id"]}\" is a plugin's work in another project. " <>
           "You can read it, but only its own project's threads can message or change it."}

      true ->
        :ok
    end
  end

  @doc """
  Whether the caller may do `access` (`reach/3`) to the thread `id`, deleted or not. One
  this MC has no row of is in no project.
  """
  def reaches?(me, id, access) do
    row =
      case HalC2.Shell.row(node(), id) do
        {"thread", row} -> row
        _ -> %{"id" => id}
      end

    reach(plugin_mark(me), plugin_mark(row), access) == :ok
  end

  @doc "Whether the caller stays in its project and reaches no other's threads (`reach/3`)."
  def kept_to_project?(me), do: reach(plugin_mark(me), %{}, :read) != :ok

  defp kept?(%{"id" => nil}), do: true
  defp kept?(me), do: match?(%{"plugin" => %{"sandboxed" => true}}, me)

  @doc """
  The thread an agent names (the caller itself for nil) as its sidebar row, when it is
  not deleted and the caller may do `access` to it (`reach/3`).
  """
  def named_thread(%{"id" => nil}, nil, _access), do: no_own_thread()
  def named_thread(me, nil, _access), do: {:ok, me}

  def named_thread(me, id, access) do
    me = plugin_mark(me)
    reaches? = &(reach(me, plugin_mark(&1), access) == :ok)
    # What a caller kept to its project is told of a thread it cannot reach, there or not.
    own_only? = access != :look and (access == :move or kept?(me)) and me["projectId"] != nil

    case HalC2.Shell.row(node(), id) do
      {"thread", %{"deletedAt" => nil} = row} ->
        with :ok <- reach(me, plugin_mark(row), access), do: {:ok, row}

      {"thread", _} when not own_only? ->
        {:error, "thread_not_found", "Thread #{id} is no longer available."}

      _ ->
        missing = if own_only?, do: @elsewhere, else: "The thread was not found."
        {:error, "thread_not_found", missing <> did_you_mean(id, reaches?)}
    end
  end

  # A delegated worker has no plugin mark of its own: it works under its parent's.
  defp plugin_mark(row, depth \\ 0)
  defp plugin_mark(%{"plugin" => %{}} = row, _depth), do: row

  defp plugin_mark(
         %{"lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => id}} = row,
         depth
       )
       when is_binary(id) and depth < 16 do
    with {"thread", parent} <- HalC2.Shell.row(node(), id),
         %{"plugin" => %{} = mark} <- plugin_mark(parent, depth + 1),
         do: Map.put(row, "plugin", mark),
         else: (_ -> row)
  end

  defp plugin_mark(row, _depth), do: row

  defp no_own_thread,
    do:
      {:error, "invalid_request",
       "Name the thread with threadId: this agent runs outside any thread, so it has none of its own."}

  # The environment tools act on this MC's preferences, so a credential another
  # environment issued — its stamp names a different environment id — is refused
  # even where the token is otherwise honoured. A caller minted before
  # credentials carried the stamp has none and keeps its access. No production
  # path reaches this yet: credentials are minted into this MC's local table
  # and the environment tools are never forwarded between MCs, so the stamp
  # only differs when a cluster-peer token is honoured here later.
  defp own_environment(caller) do
    case Map.get(caller, :environment_id) do
      nil -> :ok
      id -> if id == HalC2.Environment.id(), do: :ok, else: foreign_credential()
    end
  end

  defp foreign_credential,
    do: {:error, "capability_denied", "This credential belongs to another environment."}

  # An agent that names a thread by the bare part of its `mcp:` id, or a delegated
  # thread's id with its command id's colons unescaped, is pointed at the stored id,
  # but only when that thread exists (upstream #31908), the caller reaches it (`reaches?`
  # on its row) and no other thread matches as well.
  defp did_you_mean(id, reaches?) when is_binary(id) do
    case Enum.filter(suggestions(id), &live_thread?(&1, reaches?)) do
      [match] -> " Did you mean `#{match}`?"
      _ -> ""
    end
  end

  defp did_you_mean(_id, _reaches?), do: ""

  defp suggestions("thread:delegated-task:" <> rest = id) do
    escaped = "thread:delegated-task:" <> URI.encode(rest, &URI.char_unreserved?/1)
    if escaped == id, do: ["mcp:" <> id], else: [escaped, "mcp:" <> id]
  end

  defp suggestions(id), do: ["mcp:" <> id]

  defp live_thread?(id, reaches?) do
    case HalC2.Shell.row(node(), id) do
      {"thread", %{"deletedAt" => nil} = row} -> reaches?.(row)
      _ -> false
    end
  end

  @doc """
  A thread the caller may change: one it reaches, with the caller running and the
  target's modes no broader than its own.
  """
  def writable(%{row: me} = caller, id) do
    with {:ok, row} <- named_thread(me, id, :change),
         :ok <- live(caller),
         :ok <- no_escalation(me, row),
         do: {:ok, row}
  end

  @doc """
  Only a caller that is itself running may change things. Read from its stream:
  sidebar rows trail a run's end. A subagent the caller's own provider session
  started still runs in the background after the turn and calls tools with the
  thread's credential, so it keeps the caller running too: one whose run was on
  the caller's provider instance and in the thread's current provider session.
  Delegating checks its own parent run (`HalC2.Orchestration.Delegation`).
  """
  def live(%{row: %{"id" => nil}}), do: :ok

  def live(%{row: me, instance: instance}) do
    state = stream(me["id"])
    runs = StreamState.list(state, "run")
    running = Enum.any?(runs, &(&1["status"] in ~w(starting running waiting)))

    if me["archivedAt"] == nil and me["providerInstanceId"] in [nil, instance] and
         (running or background_subagent?(state, me["id"], runs, instance)),
       do: :ok,
       else:
         {:error, "parent_not_active",
          "The calling provider no longer owns an active thread run."}
  end

  defp background_subagent?(state, thread_id, runs, instance) do
    session = (StreamState.get(state, "thread")[thread_id] || %{})["activeProviderThreadId"]
    runs = Map.new(runs, &{&1["id"], &1})

    session != nil and
      state
      |> StreamState.list("turn-item")
      |> Enum.any?(fn item ->
        run = runs[item["runId"]]

        item["type"] == "subagent" and item["status"] in ~w(pending running waiting) and
          run != nil and run["status"] != "rolled_back" and
          run["providerInstanceId"] == instance and run["providerThreadId"] == session
      end)
  end

  @doc "Environment-wide changes need an unarchived full-access/default caller."
  def unrestricted(%{row: me}, message) do
    if me["archivedAt"] == nil and me["runtimeMode"] == "full-access" and
         me["interactionMode"] == "default",
       do: :ok,
       else: {:error, "capability_denied", message}
  end

  @doc """
  Refuses a target whose runtime or interaction mode, or that of the turn it runs, is
  broader than the caller's. A thread is never broader than itself.
  """
  def no_escalation(%{"id" => id}, %{"id" => id}) when is_binary(id), do: :ok

  def no_escalation(me, target) do
    target =
      if me["interactionMode"] == "plan" and target["interactionMode"] == "plan" and
           target["schedule"] == nil,
         do: in_turn(target),
         else: target

    cond do
      rank(target["runtimeMode"]) > rank(me["runtimeMode"]) ->
        {:error, "runtime_mode_escalation_denied", above_caller(me, target)}

      target["interactionMode"] != "plan" and me["interactionMode"] == "plan" ->
        {:error, "interaction_mode_escalation_denied", above_caller(me, target)}

      true ->
        :ok
    end
  end

  # Names the target and both modes, and the way forward: no approval request is
  # made, so only a user acting in the target thread can do it (upstream #36934).
  defp above_caller(me, target) do
    what = if target["schedule"], do: "Scheduled task", else: "Thread"

    "#{what} \"#{target["id"]}\" runs in #{target["runtimeMode"]}/#{target["interactionMode"]}, " <>
      "above this caller's #{me["runtimeMode"]}/#{me["interactionMode"]} limit. " <>
      "This call does not create an approval request. " <>
      "Have the user act directly in the target thread through an authorized client."
  end

  @doc "A requested mode (the caller's own for nil or `inherit`), unless broader than the caller's."
  def mode(:runtime, me, requested) when requested in [nil, "inherit"],
    do: {:ok, me["runtimeMode"]}

  def mode(:interaction, me, requested) when requested in [nil, "inherit"],
    do: {:ok, me["interactionMode"]}

  def mode(:runtime, me, requested) do
    if rank(requested) > rank(me["runtimeMode"]),
      do:
        {:error, "runtime_mode_escalation_denied",
         "Child runtime mode #{requested} is broader than parent mode #{me["runtimeMode"]}."},
      else: {:ok, requested}
  end

  def mode(:interaction, me, requested) do
    if requested != "plan" and me["interactionMode"] == "plan",
      do:
        {:error, "interaction_mode_escalation_denied",
         "Child interaction mode #{requested} is broader than parent mode plan."},
      else: {:ok, requested}
  end

  @doc """
  The access mode on a new thread's provider (`selection`): one asked for (`requested`)
  that it does not offer is refused with those it does; an inherited one it lacks becomes
  the broadest it offers that is no broader. `mode` is already no broader than the caller's.
  """
  def offered(mode, requested, selection) do
    instance = (selection || %{})["instanceId"]

    modes =
      Enum.find_value(HalC2.Environment.providers(), &(&1["instanceId"] == instance && &1))
      |> case do
        %{"supportedRuntimeModes" => [_ | _] = modes} -> modes
        _ -> nil
      end

    rank = &rank(&1)

    cond do
      modes == nil or mode in modes or mode == nil ->
        {:ok, mode}

      requested not in [nil, "inherit"] ->
        {:error, "runtime_mode_unsupported",
         "Provider #{instance} does not offer runtime mode #{mode}; it offers #{Enum.join(modes, ", ")}."}

      narrower =
          modes |> Enum.filter(&(rank.(&1) <= rank.(mode))) |> Enum.max_by(rank, fn -> nil end) ->
        {:ok, narrower}

      true ->
        {:error, "runtime_mode_unsupported",
         "Provider #{instance} offers no runtime mode as narrow as #{mode}; it offers #{Enum.join(modes, ", ")}."}
    end
  end

  defp rank(mode), do: Map.get(@runtime_ranks, mode, 3)

  @doc "Runtime mode `mode`, or `ceiling` where `mode` is broader."
  def clamp_mode(mode, ceiling), do: if(rank(mode) > rank(ceiling), do: ceiling, else: mode)

  defp own_task(me, id) do
    {:ok, %{"tasks" => tasks}} = HalC2.ScheduledTasks.list()

    case Enum.find(tasks, &(&1["id"] == id)) do
      nil ->
        {:error, "invalid_request", HalC2.ScheduledTasks.not_found()}

      task ->
        if manages?(me, task),
          do: {:ok, task},
          else: {:error, "invalid_request", "The task was not found in the calling project."}
    end
  end

  # Outside its own project a caller sends nothing through a task whose runs have
  # broader modes than its own, as it messages no such thread (`no_escalation/2`).
  defp no_broader_task(%{"projectId" => project}, %{"projectId" => project}), do: :ok
  defp no_broader_task(me, task), do: no_escalation(me, task)

  @doc """
  Whether the caller `me` lists, changes, deletes and runs the scheduled task `task`:
  one of its own project, or one it made (`schedule_task`), whichever project that is in.
  """
  def manages?(me, task) do
    task["projectId"] == me["projectId"] or
      (is_binary(me["id"]) and task["createdByThreadId"] == me["id"])
  end

  # Whether the caller may schedule a task in the project: its own, or another of this
  # MC unless it is kept to its own as `reach/3` keeps it.
  defp schedules_in(%{"projectId" => project}, project), do: :ok

  defp schedules_in(me, project) do
    cond do
      kept?(plugin_mark(me)) ->
        {:error, "capability_denied", "This agent schedules tasks in its own project only."}

      project_row(project) == nil ->
        {:error, "invalid_request", "The project was not found."}

      true ->
        :ok
    end
  end

  # Whether a task's runs post into the caller's thread, as `bindToCurrentThread` says:
  # unless it says no in the caller's own project, never in another.
  defp bound(%{"projectId" => project}, project, bind), do: {:ok, bind != false}

  defp bound(_me, _project, true) do
    {:error, "invalid_request",
     "A task in another project cannot post into this thread. Leave bindToCurrentThread " <>
       "out: each run then starts a new thread in that project."}
  end

  defp bound(_me, _project, _bind), do: {:ok, false}

  # --- helpers --------------------------------------------------------------------------

  @doc "A fresh command id for a tool call."
  def command_id, do: "mcp:" <> HalC2.Environment.uuid4()

  @doc "A thread's own entity, current where its sidebar row may trail."
  def thread(id), do: StreamState.get(stream(id), "thread")[id]

  @doc "A project of this MC that is not deleted, or nil. Project rows omit null fields."
  def project_row(id) do
    case HalC2.Shell.row(node(), id) do
      {"project", row} -> if row["deletedAt"] == nil, do: row
      _ -> nil
    end
  end

  @doc "A project's threads that are not deleted, nor side chats, most recently updated first."
  def project_threads(project_id) do
    for(
      {{_mc, _}, {"thread", row}} <-
        HalC2.Shell.query(mc: :local, kind: "thread", where: %{"projectId" => project_id}),
      row["deletedAt"] == nil and not SideChat.side_chat?(row),
      do: row
    )
    |> Enum.sort_by(&(&1["updatedAt"] || ""), :desc)
  end

  # The project a list reads: the caller's, one named by `projectId` (an unknown one is
  # refused, upstream #29187), or every project.
  defp list_scope(%{"allProjects" => true}, _me), do: {:ok, :all}

  defp list_scope(%{"projectId" => id}, _me) when is_binary(id) do
    if project_row(id),
      do: {:ok, id},
      else: {:error, "invalid_request", "Project #{id} was not found."}
  end

  defp list_scope(_args, me), do: {:ok, me["projectId"]}

  # A task another environment delegated here is that environment's work, not one of
  # this MC's threads (upstream #36961): a subagent whose parent is no thread of the
  # cluster.
  defp linked_task?(row) do
    case row["lineage"] do
      %{"relationshipToParent" => "subagent", "parentThreadId" => parent}
      when is_binary(parent) ->
        not Enum.any?(
          [node() | HalC2.Shell.held_mcs()],
          &match?({"thread", _}, HalC2.Shell.row(&1, parent))
        )

      _ ->
        false
    end
  end

  # The page a read keeps as each shown item passes: the first `limit` after a
  # position, or the last `limit` before one (`:newest` for the end).
  defp take({taken, queue}, {_, position} = entry, {:after, after_position}, limit) do
    if position > after_position and taken < limit,
      do: {taken + 1, :queue.in(entry, queue)},
      else: {taken, queue}
  end

  defp take({taken, queue}, {_, position} = entry, {:before, before}, limit) do
    cond do
      before != :newest and position >= before -> {taken, queue}
      taken < limit -> {taken + 1, :queue.in(entry, queue)}
      true -> {taken, :queue.in(entry, :queue.drop(queue))}
    end
  end

  # The read's items cut to `@read_bytes` with the rest of the answer: items farthest
  # from where the read starts are dropped first (the oldest of the newest, the last
  # after a position), and the one left is cut further when it alone is too long.
  defp fit(result, read, direction, offset, messages) do
    size = byte_size(JSON.encode!(Map.put(result, "items", Enum.map(read, &elem(&1, 2)))))
    excess = size + @read_paging - @read_bytes

    cond do
      excess <= 0 ->
        read

      length(read) > 1 ->
        read = if match?({:after, _}, direction), do: Enum.drop(read, -1), else: tl(read)
        fit(result, read, direction, offset, messages)

      true ->
        [{item, position, %{"text" => text}}] = read
        units = div(byte_size(:unicode.characters_to_binary(text, :utf8, {:utf16, :big})), 2)

        if units <= 1 do
          read
        else
          shorter = timeline_item(item, position, messages, max(units - excess, 1), offset)
          fit(result, [{item, position, shorter}], direction, offset, messages)
        end
    end
  end

  # The pull requests a read carries: how many are linked and how many are open, and
  # on its first page at most five open ones with their watch state (upstream #34895,
  # #35858); `list_thread_pull_requests` lists them all.
  @read_pull_requests 5

  defp read_pull_requests(row, first_page?) do
    links = HalC2.Projection.PullRequests.visible(row["pullRequests"] || [])
    open = Enum.filter(links, &(get_in(&1, ["snapshot", "state"]) not in ["merged", "closed"]))

    counts = %{"pullRequestCount" => length(links), "openPullRequestCount" => length(open)}

    if first_page? do
      Map.put(
        counts,
        "pullRequests",
        for link <- Enum.take(open, @read_pull_requests) do
          watching = HalC2.PullRequests.Wakes.subscribed(link) != []

          pull_request(link)
          |> Map.merge(%{
            "watching" => watching,
            "watchStartedAt" => if(watching, do: link["linkedAt"])
          })
        end
      )
    else
      counts
    end
  end

  @doc "Every thread on this MC but side chats and deleted ones, most recently updated first."
  def all_threads do
    for(
      {{_mc, _}, {"thread", row}} <- HalC2.Shell.query(mc: :local, kind: "thread"),
      row["deletedAt"] == nil and not SideChat.side_chat?(row),
      do: row
    )
    |> Enum.sort_by(&(&1["updatedAt"] || ""), :desc)
  end

  # Whether the thread is still parked by its snooze: one that woke early because it
  # needs the user, or whose wake time passed, is not (`Settlement.snoozed?/2`).
  defp snoozed?(row),
    do: HalC2.Orchestration.Settlement.snoozed?(row, System.system_time(:millisecond))

  # A thread's status as lists and reads report it: its run's, or `waiting` while its turn
  # ended and work it waits on still runs, or its turn does nothing but wait on another
  # thread, as the sidebar's Waiting pill has it (`HalC2.Projection.BackgroundWork`;
  # upstream #34674, #33858, #21500).
  defp status(row) do
    if row["pendingBackgroundTasks"] not in [nil, []],
      do: "waiting",
      else: row["activityRunStatus"] || row["status"]
  end

  # Whether the thread is settled: moved out of the active list by the user or
  # by automatic settlement (`thread.settle` records the override either way).
  defp settled?(row), do: row["settledOverride"] == "settled"

  # The settlement a list or read answer carries: whether the thread settled and
  # when, and why it can or cannot settle now — automatic settlement's own
  # blockers (`HalC2.Orchestration.Settlement.blocker/2`).
  defp settlement(row) do
    settled = settled?(row)
    blocker = HalC2.Orchestration.Settlement.blocker(row, System.system_time(:millisecond))

    %{
      "settled" => settled,
      "settledAt" => if(settled, do: row["settledAt"]),
      "canSettle" => blocker == nil,
      "settlementReason" => blocker || "nothing is running or pending"
    }
  end

  @doc """
  A ready Markdown link to thread `id` on this MC, labelled with its `title`, for an agent
  to put in its answer as it is (Upstream #24784, #33255): the clients open
  `hal-c2://thread/<environment>/<thread>`. Only `\\`, `[` and `]` are escaped in the
  label, so the title reads as the MC has it.
  """
  def thread_link(id, title) do
    label =
      if(title in [nil, ""], do: id, else: title)
      |> String.replace(~r/[\\\[\]]/, "\\\\\\0")

    "[#{label}](hal-c2://thread/#{HalC2.Environment.id()}/#{id})"
  end

  # A task's child thread is linked like any other, under the task's title.
  defp task_link({:ok, %{"childThreadId" => child} = task}) when is_binary(child),
    do: {:ok, Map.put(task, "threadLink", thread_link(child, task["title"]))}

  defp task_link(result), do: result

  @doc "`thread_link/2` for thread `id`, titled as this MC's rows have it."
  def link_to(id) do
    case HalC2.Shell.row(node(), id) do
      {"thread", row} -> thread_link(id, row["title"])
      _ -> thread_link(id, nil)
    end
  end

  @doc "A thread as `hal_c2_thread_list` lists it."
  def list_item(row) do
    Map.merge(
      %{
        "threadId" => row["id"],
        "threadLink" => thread_link(row["id"], row["title"]),
        "projectId" => row["projectId"],
        "title" => row["title"],
        "status" => status(row),
        "providerInstanceId" => row["providerInstanceId"],
        "model" => get_in(row, ["modelSelection", "model"]),
        "runtimeMode" => row["runtimeMode"],
        "interactionMode" => row["interactionMode"],
        "branch" => row["branch"],
        "worktreePath" => row["worktreePath"],
        "activeRunId" => row["activeRunId"],
        "latestRunId" => row["latestRunId"],
        "archived" => row["archivedAt"] != nil,
        "snoozed" => snoozed?(row),
        "snoozedUntil" => row["snoozedUntil"],
        "pullRequests" =>
          Enum.map(
            HalC2.Projection.PullRequests.visible(row["pullRequests"] || []),
            &pull_request/1
          ),
        "parentThreadId" => get_in(row, ["lineage", "parentThreadId"]),
        "updatedAt" => row["updatedAt"]
      },
      settlement(row)
    )
  end

  defp pull_request(link),
    do:
      link
      |> HalC2.Projection.PullRequests.normalize()
      |> Map.merge(%{"url" => link["url"], "state" => get_in(link, ["snapshot", "state"])})

  defp run_summary(run),
    do: %{
      "runId" => run["id"],
      "ordinal" => run["ordinal"],
      "status" => run["status"],
      "requestedAt" => run["requestedAt"],
      "startedAt" => run["startedAt"],
      "completedAt" => run["completedAt"]
    }

  # An approval reads as what it asks, with the provider's reason for asking when it
  # gave one (Upstream #22546).
  defp timeline_item(item, position, messages, max_chars, offset) do
    text =
      (item["messageId"] && get_in(messages, [item["messageId"], "text"])) || item["text"] ||
        item["title"] || item["markdown"] || item["prompt"] || ""

    {page, truncated?} = text_page(text, offset, max_chars)
    message = item["messageId"] && messages[item["messageId"]]

    %{
      "position" => position,
      "itemId" => item["id"],
      "type" => item["type"],
      "runId" => item["runId"],
      "status" => item["status"],
      "sentByThreadId" =>
        item["messageId"] && get_in(messages, [item["messageId"], "senderThreadId"]),
      "text" => page,
      "truncated" => truncated?
    }
    |> then(fn read ->
      if item["hidden"], do: Map.put(read, "hidden", item["hidden"]), else: read
    end)
    |> then(fn read ->
      if is_binary(item["reason"]),
        do: Map.put(read, "reason", elem(text_page(item["reason"], 0, max_chars), 0)),
        else: read
    end)
    |> put_folds(message, text)
  end

  # A message too long to send whole was saved as a file
  # (`HalC2.Attachments.fold_long_text/3`): its text names the file, and the read says
  # where it is, so the whole of the user's words can be read.
  defp put_folds(read, %{} = message, text) do
    case for file <- HalC2.Attachments.folded_into(text, List.wrap(message["attachments"])),
             path = HalC2.Attachments.path(file),
             do: %{"name" => file["name"], "path" => path} do
      [] -> read
      files -> Map.put(read, "files", files)
    end
  end

  defp put_folds(read, _message, _text), do: read

  defp project(row),
    do:
      Map.take(
        row,
        ~w(id title workspaceRoot defaultModelSelection pinnedAt archivedAt createdAt updatedAt)
      )

  @doc "A thread's stream state."
  def stream(thread_id), do: HalC2.Streams.state(thread_id)

  @doc """
  Sends the message of `sender`, the calling agent's thread row, to a thread of this
  MC, or of the MC it moved to: `auto` steers a running turn and starts one otherwise,
  and queues a message sent as a fresh session (`freshSession`) behind that turn.
  The thread's modes are checked where it lives, as they are now.
  """
  def deliver(id, sender, args) do
    case HalC2.Shell.row(node(), id) do
      {"thread", %{"movedTo" => %{"mc" => mc}}} when is_binary(mc) ->
        on_mc(mc, __MODULE__, :deliver, [id, sender, args], @owner_timeout)

      {"thread", %{"archivedAt" => archived}} when archived != nil ->
        {:error, "thread_not_sendable", "The thread is archived."}

      {"thread", row} ->
        # The stream's modes: the sidebar row trails a change.
        # So is its running turn: a send just after a turn starts steers it.
        with :ok <- no_escalation(sender, thread(id) || row),
             do: dispatch_message(Map.put(row, "activeRunId", active_run(id)), sender, args)

      nil ->
        {:error, "thread_not_found", "The thread was not found."}
    end
  end

  # The thread's newest turn that can still be steered or interrupted, as the sidebar
  # row's `activeRunId` names it once the projection catches up.
  defp active_run(id) do
    stream(id)
    |> StreamState.list("run")
    |> Enum.filter(&(&1["status"] in ~w(preparing starting running)))
    |> Enum.max_by(&(&1["ordinal"] || 0), fn -> %{} end)
    |> Map.get("id")
  end

  defp dispatch_message(row, %{"id" => sender_id} = sender, args) do
    # A retry with the same request key names the same message and command, so
    # the command receipt answers it without delivering the message twice.
    key = args["clientRequestId"]

    message_id =
      if key,
        do: "message:mcp:#{sender_id}:#{key}",
        else: "message:mcp:" <> HalC2.Environment.uuid4()

    active = row["activeRunId"]
    fresh? = args["freshSession"] == true

    mode =
      case {args["mode"] || "auto", active} do
        {"auto", active} when fresh? and active != nil -> %{"type" => "queue_after_active"}
        {"queue", _} -> %{"type" => "queue_after_active"}
        {"restart", _} -> %{"type" => "restart_active", "targetRunId" => active}
        {"auto", nil} -> %{"type" => "start_immediately"}
        _ -> %{"type" => "steer_active", "targetRunId" => active}
      end

    cond do
      fresh? and args["mode"] == "steer" ->
        {:error, "invalid_request",
         "A fresh session starts with a turn of its own, so it cannot steer the running one. " <>
           "Send with mode \"auto\" or \"queue\" to start it after that turn, or \"restart\" to interrupt the turn."}

      mode["type"] in ["steer_active", "restart_active"] and active == nil ->
        {:error, "thread_not_sendable",
         "The thread has no running turn to #{args["mode"]}. " <>
           "Send with mode \"auto\" or \"queue\" to start a new turn there."}

      # A send that starts a turn now needs the thread's checkout: one that cannot be
      # made again fails here, before anything is sent (upstream #36251). Steering a
      # live turn needs none.
      reason = active == nil && unrecoverable_worktree(row["id"]) ->
        {:error, "thread_not_sendable", reason}

      true ->
        command = %{
          "type" => "message.dispatch",
          "commandId" => "command:mcp:#{sender_id}:" <> (args["clientRequestId"] || message_id),
          "threadId" => row["id"],
          "messageId" => message_id,
          "senderThreadId" => sender_id,
          "text" => args["message"],
          "attachments" => [],
          "dispatchMode" => mode,
          "interactionMode" => own_mode(row["id"], sender),
          "createdBy" => "agent",
          "creationSource" => "mcp"
        }

        # The MC decides whether the turn takes it, as that turn is when it arrives.
        command =
          cond do
            fresh? ->
              Map.put(command, "freshSession", true)

            mode["type"] == "steer_active" and args["mode"] in [nil, "auto"] ->
              Map.put(command, "deliveryIntent", "auto")

            true ->
              command
          end

        {sent, task_id} = send_message(command, active)

        with {:ok, _} <- sent do
          run = message_run(row["id"], message_id)

          {:ok,
           %{
             "threadId" => row["id"],
             "threadLink" => thread_link(row["id"], row["title"]),
             "messageId" => message_id,
             "runId" => run && run["id"],
             "status" => (run && run["status"]) || "queued",
             "delivery" => delivery(row["id"], mode, message_id, run)
           }
           |> Map.merge(waiting(row["id"], run))
           |> then(&if(task_id, do: Map.put(&1, "taskId", task_id), else: &1))}
        end
    end
  end

  # A message the child's running turn takes is part of the work that turn does. One that
  # starts a finished subagent's turn, now or behind one the user started, is a follow-up
  # task of its own, which must be recorded before that turn can end: so an automatic
  # send is asked to join the turn, and sent as one that waits when it does not.
  defp send_message(%{"deliveryIntent" => "auto"} = command, _active) do
    case Orchestration.dispatch_once(Map.put(command, "joinOnly", true)) do
      {:error, %{"code" => "not_joined"}} ->
        command
        |> Map.delete("deliveryIntent")
        |> Map.put("dispatchMode", %{"type" => "queue_after_active"})
        |> follow_up()

      # A goal command that stops the turn starts one of its own, as a message sent to
      # wait does.
      {:error, %{"code" => "takes_over"}} ->
        follow_up(command)

      # A send made again names the task the first one was recorded as.
      {:ok, _} = sent ->
        follow_up(command, fn -> sent end)

      refused ->
        {orchestration(refused), nil}
    end
  end

  defp send_message(%{"dispatchMode" => %{"type" => type}} = command, active)
       when active == nil or type == "queue_after_active",
       do: follow_up(command)

  defp send_message(command, _active),
    do: {orchestration(Orchestration.dispatch_once(command)), nil}

  defp follow_up(command),
    do: follow_up(command, fn -> orchestration(Orchestration.dispatch_once(command)) end)

  defp follow_up(command, send) do
    HalC2.Orchestration.Delegation.follow_up(
      command["senderThreadId"],
      command["threadId"],
      command["messageId"],
      command["text"],
      send
    )
  end

  # How the message went out, as the thread has it: the turn it was meant for may have
  # ended, and another begun, before the send was decided.
  defp delivery(_thread_id, %{"type" => "queue_after_active" = asked}, _message_id, _run),
    do: asked

  defp delivery(_thread_id, %{"type" => asked}, _message_id, nil), do: asked

  defp delivery(thread_id, mode, message_id, run) do
    target = StreamState.get(stream(thread_id), "run")[mode["targetRunId"]] || %{}

    cond do
      run["userMessageId"] != message_id or run["steersRunId"] != nil -> "steer_active"
      # It interrupted the turn it was meant for.
      target["steeredByRunId"] == run["id"] -> mode["type"]
      run["status"] == "queued" -> "queue_after_active"
      true -> "start_immediately"
    end
  end

  defp unrecoverable_worktree(id) do
    case Orchestration.restore_worktree(id) do
      :ok -> nil
      {:error, %{"message" => reason}} -> reason
    end
  end

  # What a queued message waits on, so its sender can choose another way: its place
  # in the queue, a hold only a resume lifts, the turn ahead of it and how long that
  # has run, and a request the thread stopped on. Its status and all of these as one
  # snapshot has them: a message enqueued ahead of it since included, and nothing of
  # the queue for one that started since.
  defp waiting(thread_id, %{"status" => "queued", "id" => run_id} = run) do
    state = stream(thread_id)

    case StreamState.get(state, "run")[run_id] || run do
      %{"status" => "queued"} = run -> queued(state, thread_id, run)
      run -> %{"status" => run["status"]}
    end
  end

  defp waiting(_thread_id, _run), do: %{}

  defp queued(state, thread_id, run) do
    stuck = AwaitedWorktree.stuck?(state, StreamState.get(state, "thread")[thread_id])
    runs = StreamState.list(state, "run")
    queued = runs |> Enum.filter(&(&1["status"] == "queued"))
    active = Enum.find(runs, &(&1["status"] in ~w(preparing starting running waiting)))

    blocked =
      state
      |> StreamState.list("runtime-request")
      |> Enum.find(
        &(&1["status"] == "pending" and get_in(&1, ["responseCapability", "type"]) != "message")
      )

    position =
      Enum.count(
        queued,
        &({&1["queuePosition"] || 0, &1["ordinal"] || 0} <
            {run["queuePosition"] || 0, run["ordinal"] || 0})
      ) + 1

    %{
      "status" => "queued",
      "queuePosition" => position,
      "queueHeld" => run["queueHeld"] == true,
      "activeRunId" => active && active["id"],
      "activeRunStartedAt" => active && (active["startedAt"] || active["createdAt"]),
      "blockedOn" => blocked && %{"requestId" => blocked["id"], "kind" => blocked["kind"]},
      "worktreeMissing" => if(stuck, do: true),
      "next" =>
        if(stuck,
          do: HalC2.Orchestration.Delegation.worktree_missing_next(),
          else: queued_next(run, blocked)
        )
    }
    |> Map.reject(fn {_key, value} -> value == nil end)
  end

  defp queued_next(%{"queueHeld" => true}, _blocked),
    do:
      "The queue is held: nothing starts it but hal_c2_queue_resume (or the user's Resume). Cancel the message with hal_c2_queue_cancel if it is no longer wanted."

  defp queued_next(_run, %{} = _blocked),
    do:
      "The thread is blocked on a request: hal_c2_pending_request_read it and answer it if it is yours to answer, or tell the user."

  defp queued_next(_run, _blocked),
    do:
      "It starts when the working turn ends. If it cannot wait, hal_c2_queue_promote_to_steer joins it to that turn."

  @doc """
  Interrupts a run of a thread of this MC, or of the MC it moved to, on behalf
  of `caller_id`. The retry key is scoped by caller, so one agent's key never
  answers another's call; a retry with the same key gets the first answer back
  from its receipt, whenever it comes.
  """
  def interrupt(id, args, caller_id \\ nil) do
    command_id =
      "command:mcp:interrupt:#{caller_id || id}:" <>
        (args["clientRequestId"] || HalC2.Environment.uuid4())

    case HalC2.Shell.row(node(), id) do
      {"thread", %{"movedTo" => %{"mc" => mc}}} when is_binary(mc) ->
        on_mc(mc, __MODULE__, :interrupt, [id, args, caller_id], @owner_timeout)

      {"thread", _row} ->
        case interrupt_receipt(args["clientRequestId"], command_id, id) do
          {:ok, answer} -> {:ok, answer}
          {:error, _, _} = refused -> refused
          nil -> interrupt_now(id, args, command_id)
        end

      nil ->
        {:error, "thread_not_found", "The thread was not found."}
    end
  end

  # The first answer a keyed interrupt gave, kept beside the command receipts:
  # a retry after a lost response is answered from it, not from whatever run
  # happens to be active (or finished) by then. A key already spent on another
  # thread is refused, as `dispatch_once` refuses it.
  defp interrupt_receipt(nil, _command_id, _id), do: nil

  defp interrupt_receipt(_key, command_id, id) do
    case HalC2.Store.meta(HalC2.Store.path(), "mcp-interrupt:" <> command_id) do
      nil ->
        nil

      receipt ->
        case JSON.decode!(receipt) do
          %{"threadId" => ^id, "answer" => answer} ->
            {:ok, answer}

          %{"threadId" => handled} ->
            {:error, "orchestration_error",
             "Command #{command_id} was already handled for thread #{handled} and cannot be replayed for #{id}."}
        end
    end
  end

  defp keep_interrupt_receipt(nil, _command_id, _answer), do: :ok

  defp keep_interrupt_receipt(_key, command_id, answer) do
    HalC2.Store.put_meta(
      "mcp-interrupt:" <> command_id,
      JSON.encode!(%{"threadId" => answer["threadId"], "answer" => answer})
    )

    :ok
  end

  defp interrupt_now(id, args, command_id) do
    # From the stream: the sidebar row trails a run's start. A run that
    # already finished, and a thread with none running, answer what
    # happened without another side effect.
    runs = StreamState.list(stream(id), "run")
    named = args["runId"] && Enum.find(runs, &(&1["id"] == args["runId"]))

    active =
      Enum.find(
        runs,
        &(&1["status"] in ~w(preparing starting running waiting) and
            (args["runId"] == nil or &1["id"] == args["runId"]))
      )

    cond do
      active != nil ->
        run = active["id"]

        with {:ok, _} <-
               orchestration(
                 Orchestration.dispatch_once(
                   Map.merge(
                     %{
                       "type" => "run.interrupt",
                       "commandId" => command_id,
                       "threadId" => id,
                       "runId" => run,
                       "requestedBy" => "agent"
                     },
                     # An agent's Stop holds the queue as the user's does, unless it asks not to.
                     args
                     |> Map.take(["holdQueue"])
                     |> then(
                       &if(is_binary(args["reason"]),
                         do: Map.put(&1, "reason", args["reason"]),
                         else: &1
                       )
                     )
                   )
                 )
               ) do
          answer = %{
            "threadId" => id,
            "runId" => run,
            "status" => "interrupt_requested",
            "interrupted" => true
          }

          keep_interrupt_receipt(args["clientRequestId"], command_id, answer)
          {:ok, answer}
        end

      named != nil ->
        {:ok,
         %{
           "threadId" => id,
           "runId" => named["id"],
           "status" => named["status"],
           "interrupted" => false
         }}

      args["runId"] != nil ->
        {:error, "invalid_request", "Run #{args["runId"]} was not found in the thread."}

      # Kept too: a retry must not interrupt a run that started after this answer.
      true ->
        answer = %{
          "threadId" => id,
          "runId" => nil,
          "status" => "no_active_run",
          "interrupted" => false
        }

        keep_interrupt_receipt(args["clientRequestId"], command_id, answer)
        {:ok, answer}
    end
  end

  # Where a thread to read is, from what `named_thread/3` says of it here: `{:here, row}`,
  # or the answer of the machine of the cluster that has it (`HalC2.Mcp.Tools.Elsewhere`).
  # That machine answers for itself only (`for_machine`). A caller kept to its project,
  # which is a record of this MC, is told nothing of threads this MC has no row of.
  defp place({:ok, %{"movedTo" => %{"mc" => mc}}}, args, caller) when is_binary(mc),
    do: elsewhere(args, {:error, "thread_not_found", "The thread was not found."}, caller)

  defp place({:ok, row}, _args, _caller), do: {:here, row}

  defp place({:error, "thread_not_found", _} = missing, %{"threadId" => id} = args, caller) do
    if kept_to_project?(caller.row) or HalC2.Shell.row(node(), id) != nil,
      do: missing,
      else: elsewhere(args, missing, caller)
  end

  defp place(error, _args, _caller), do: error

  defp elsewhere(_args, missing, %{for_machine: true}), do: missing

  defp elsewhere(args, missing, _caller),
    do: HalC2.Mcp.Tools.Elsewhere.read(args, missing, @read_bytes)

  # A thread that moved to another MC of the cluster lives there: a wait for it runs on
  # that MC, in the project it moved into.
  defp remote_caller(caller, project) do
    caller
    |> Map.put(:row, Map.put(caller.row, "projectId", project))
    |> Map.put(:max_wait_ms, max_wait(caller))
  end

  # How long the other MC has to answer: a wait for as long as it may wait, and a
  # little more, so its own timeout answers first.
  defp owner_timeout(args, caller),
    do: wait_limit(args["timeoutMs"], caller) + :timer.seconds(30)

  defp on_mc(mc, module, fun, args, timeout) do
    :erpc.call(mc_node(mc), module, fun, args, timeout)
  catch
    :error, {:erpc, reason} -> owner_unreachable(reason)
  end

  defp mc_node(mc), do: String.to_atom(mc)

  defp owner_unreachable(reason) do
    {:error, "thread_unreachable",
     "The MC the thread moved to is unreachable (#{inspect(reason)})."}
  end

  @doc "The run a message of the thread belongs to, or nil."
  def message_run(thread_id, message_id) do
    state = stream(thread_id)

    with %{"runId" => run_id} <- StreamState.fetch(state, "message", message_id),
         do: StreamState.get(state, "run")[run_id],
         else: (_ -> nil)
  end

  defp begin_thread_wait(args, %{row: me} = caller, outside?) do
    case named_thread(me, args["threadId"], :read) do
      {:ok, %{"movedTo" => %{"mc" => mc, "projectId" => project}}}
      when is_binary(mc) and is_binary(project) ->
        begin_remote_thread_wait(mc, project, args, caller, outside?)

      {:ok, row} ->
        timeout = wait_limit(args["timeoutMs"], caller)
        deadline = System.monotonic_time(:millisecond) + timeout
        :ok = HalC2.Streams.watch(row["id"], self())

        tw_state = %{
          thread_id: row["id"],
          run_id: args["runId"],
          deadline: deadline,
          caller_id: me["id"],
          outside: outside?
        }

        try do
          advance_thread_wait(tw_state)
        catch
          kind, reason ->
            HalC2.Streams.Server.unsubscribe(row["id"], self())
            :erlang.raise(kind, reason, __STACKTRACE__)
        end

      error ->
        {:done, error}
    end
  end

  defp begin_remote_thread_wait(mc, project, args, caller, outside?) do
    caller = remote_caller(caller, project)
    timeout = owner_timeout(args, caller)
    deadline = System.monotonic_time(:millisecond) + timeout

    req_id =
      :erpc.send_request(mc_node(mc), __MODULE__, :run, [
        "hal_c2_thread_wait",
        args,
        caller
      ])

    {:receive, @erpc_wait_tags, timeout,
     {:remote_thread_wait, %{req_id: req_id, deadline: deadline, outside: outside?}}}
  catch
    :error, {:erpc, reason} ->
      {:done, owner_unreachable(reason)}
  end

  defp finish_remote_thread_wait({:ok, result}, outside?),
    do: {:done, {:ok, if(outside?, do: with_urls(result), else: result)}}

  defp finish_remote_thread_wait(error, _outside?), do: {:done, error}

  defp timeout_remote_thread_wait(%{req_id: req_id, outside: outside?}) do
    answer = :erpc.receive_response(req_id, 0)
    finish_remote_thread_wait(answer, outside?)
  catch
    :error, {:erpc, reason} ->
      {:done, owner_unreachable(reason)}
  end

  # Ends when the run finishes, the deadline passes, or the run stops on a request only
  # the user can answer. A wait on the thread (no run named) also waits out background
  # work its ended turn holds it Working for, and so the wake turn that work's end
  # starts: the wait answers with that turn, not the interim reply before it.
  defp advance_thread_wait(%{thread_id: thread_id, run_id: run_id, deadline: deadline} = tw) do
    state = stream(thread_id)
    runs = StreamState.list(state, "run")

    run =
      if run_id,
        do: Enum.find(runs, &(&1["id"] == run_id)),
        else: HalC2.Projection.Shell.latest_run(runs)

    left = deadline - System.monotonic_time(:millisecond)

    request =
      run && Enum.find(StreamState.list(state, "runtime-request"), &(&1["status"] == "pending"))

    held = run_id == nil and run != nil and run["status"] in @finished and holds_working?(state)

    cond do
      run == nil or (run["status"] in @finished and not held) ->
        HalC2.Streams.Server.unsubscribe(thread_id, self())
        {:done, format_thread_wait(tw, run, false, nil)}

      request != nil ->
        HalC2.Streams.Server.unsubscribe(thread_id, self())
        {:done, format_thread_wait(tw, run, false, request)}

      # Held, the thread reads as `waiting`, as lists and reads report it (`status/1`).
      left <= 0 ->
        HalC2.Streams.Server.unsubscribe(thread_id, self())
        run = if held, do: Map.put(run, "status", "waiting"), else: run
        {:done, format_thread_wait(tw, run, true, nil)}

      true ->
        {:receive, @thread_wait_tags, min(left, 5_000), {:thread_wait, tw}}
    end
  end

  # Whether background work holds the thread Working after its turn ended, as the
  # sidebar's Waiting pill has it (`HalC2.Projection.BackgroundWork.holding/1`): work the
  # agent awaits (`hal_c2_background_wait`) or a subagent. Its end, or the provider
  # ending it on exit, stop or restart, releases the hold (upstream #34696).
  defp holds_working?(state) do
    runs = StreamState.list(state, "run")

    HalC2.Projection.BackgroundWork.derive(
      latest_run: HalC2.Projection.Shell.latest_run(runs),
      provider_threads: StreamState.list(state, "provider-thread"),
      turn_items: StreamState.list(state, "turn-item"),
      active_provider_thread_id: (Timeline.thread(state) || %{})["activeProviderThreadId"],
      runs: runs
    )
    |> HalC2.Projection.BackgroundWork.holding()
    |> Kernel.!=([])
  end

  defp format_thread_wait(tw, run, timed_out, request) do
    result =
      %{
        "threadId" => tw.thread_id,
        "runId" => run && run["id"],
        "status" => (run && run["status"]) || "idle",
        "timedOut" => timed_out
      }
      |> then(&if(run["failure"], do: Map.put(&1, "failure", run["failure"]), else: &1))
      |> then(
        &if(request,
          do:
            Map.put(&1, "pendingRequest", %{
              "requestId" => request["id"],
              "kind" => request["kind"]
            }),
          else: &1
        )
      )

    # Waiting on a task of the caller's that works on: its completion wakes the caller.
    result =
      if timed_out and tw.caller_id != nil and
           HalC2.Orchestration.Delegation.working_task?(tw.caller_id, tw.thread_id),
         do: Map.put(result, "next", HalC2.Orchestration.Delegation.running_next()),
         else: result

    {:ok, if(tw.outside, do: with_urls(result), else: result)}
  end

  # The preferences agents may read and change, with the defaults clients fill in.
  defp preferences(settings) do
    style =
      Map.merge(
        %{
          "mode" => "repo_conventions",
          "customInstructions" => "",
          "followChangeRequestTemplates" => true
        },
        settings["sourceControlWritingStyle"] || %{}
      )

    text = style["customInstructions"]

    %{
      "defaultThreadEnvMode" => settings["defaultThreadEnvMode"],
      "newWorktreesStartFromOrigin" => Map.get(settings, "newWorktreesStartFromOrigin", true),
      "enableProviderUpdateChecks" => Map.get(settings, "enableProviderUpdateChecks", true),
      "backgroundActivity" => %{
        "profile" => get_in(settings, ["backgroundActivity", "profile"]) || "balanced"
      },
      "sourceControlWritingStyle" =>
        Map.merge(style, %{
          "customInstructions" => String.slice(text, 0, 4000),
          "truncated" => String.length(text) > 4000
        })
    }
  end

  # Merges a patch into the stored settings; a concurrent write makes it try again.
  defp update_settings(patch) do
    {settings, version} = HalC2.Settings.get()

    next =
      Enum.reduce(patch, settings, fn
        {key, value}, acc when key in ["backgroundActivity", "sourceControlWritingStyle"] ->
          Map.update(acc, key, value, &Map.merge(&1 || %{}, value))

        {key, value}, acc ->
          Map.put(acc, key, value)
      end)

    next =
      case get_in(patch, ["backgroundActivity", "profile"]) do
        nil -> next
        profile -> Map.put(next, "backgroundActivityProfile", profile)
      end

    case HalC2.Settings.put(next, version) do
      {:ok, _} -> {:ok, next}
      {:error, :stale} -> update_settings(patch)
      # A settings.json the MC cannot read refuses the save.
      {:error, error} -> orchestration({:error, error})
    end
  end

  defp scheduled_task(task),
    do: %{
      "scheduledTaskId" => task["id"],
      "title" => task["title"],
      "prompt" => task["prompt"],
      "enabled" => task["enabled"],
      "projectId" => task["projectId"],
      "boundThreadId" => task["threadId"],
      "schedule" => task["schedule"],
      "nextRunAt" => task["nextRunAt"],
      "lastRunStatus" => task["lastRunStatus"],
      "freshSession" => task["threadMode"] == "fresh_session"
    }

  # Where an update's `bindToCurrentThread` sends a task's runs
  # (`HalC2.ScheduledTasks.upsert/1`): left out, nothing about it changes. A task let
  # go of its thread gets a new worktree each run; one that had none keeps the
  # workspace it was saved with (upstream #32494).
  defp binding(nil, _thread_id, _task), do: %{"unbindThread" => false}
  defp binding(true, thread_id, _task), do: %{"threadId" => thread_id}

  defp binding(false, _thread_id, %{"threadId" => bound}) when is_binary(bound),
    do: %{"threadMode" => "new_thread", "workspaceStrategy" => fresh_worktree()}

  defp binding(false, _thread_id, _task), do: %{"threadMode" => "new_thread"}

  # A new worktree each run, from whichever branch is the project's default then.
  defp fresh_worktree,
    do: %{
      "type" => "worktree",
      "baseRef" => HalC2.WorktreeSetup.default_base(),
      "startFromOrigin" => true
    }

  # A fresh session starts in the task's thread: a task posting into none has no
  # conversation to start anew.
  defp fresh_needs_thread(true, false),
    do:
      {:error, "invalid_request",
       "freshSession needs a task bound to this thread: one in this project, " <>
         "with bindToCurrentThread left on."}

  defp fresh_needs_thread(_fresh, _bound?), do: :ok

  # Providers that cannot pass objects send the schedule as JSON text.
  defp schedule(text) when is_binary(text) do
    case JSON.decode(text) do
      {:ok, %{} = schedule} -> schedule
      _ -> nil
    end
  end

  defp schedule(schedule), do: schedule

  defp parse_number(value, _default) when is_number(value), do: round(value)
  defp parse_number(_value, default), do: default

  @doc "An orchestration result as a tool result."
  # A refusal carries the MC's reason, cut to `@refusal_chars` so a long one (a provider's
  # whole error output, say) stays readable as a tool result.
  def orchestration({:ok, _} = ok), do: ok

  def orchestration({:error, message}) when is_binary(message),
    do: {:error, "orchestration_error", refusal_reason(message)}

  def orchestration({:error, %{"message" => message}}) when is_binary(message),
    do: {:error, "orchestration_error", refusal_reason(message)}

  def orchestration({:error, other}),
    do: {:error, "orchestration_error", refusal_reason(inspect(other))}

  defp refusal_reason(message), do: elem(text_page(message, 0, @refusal_chars), 0)

  @doc """
  The page of `text` from `offset` that holds at most `max` characters, and whether more
  text follows it. Characters, offsets included, count as JSON clients count them: in
  UTF-16 code units. A page never ends inside a surrogate pair: it ends before an emoji
  that would cross `max`, or holds that emoji whole when it would otherwise be empty
  (Upstream #27273). An offset inside a pair starts the page at the pair; one at or past
  the end gives an empty last page, and a negative one starts at the beginning.
  """
  def text_page(text, offset, max) do
    units = :unicode.characters_to_binary(text, :utf8, {:utf16, :big})
    length = div(byte_size(units), 2)
    start = offset |> max(0) |> min(length)

    start =
      if start > 0 and start < length and low_surrogate?(unit(units, start)),
        do: start - 1,
        else: start

    stop =
      cond do
        start + max >= length -> length
        not high_surrogate?(unit(units, start + max - 1)) -> start + max
        start + max - 1 > start -> start + max - 1
        true -> start + max + 1
      end

    page =
      units
      |> binary_part(start * 2, (stop - start) * 2)
      |> :unicode.characters_to_binary({:utf16, :big}, :utf8)

    {page, length > stop}
  end

  defp unit(units, index), do: :binary.decode_unsigned(binary_part(units, index * 2, 2))
  defp high_surrogate?(unit), do: unit in 0xD800..0xDBFF
  defp low_surrogate?(unit), do: unit in 0xDC00..0xDFFF
end
