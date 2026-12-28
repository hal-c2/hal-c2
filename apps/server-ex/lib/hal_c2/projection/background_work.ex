defmodule HalC2.Projection.BackgroundWork do
  @moduledoc """
  Work that outlives a thread's settled turn.

  Tasks come from the provider thread roster (Claude background tasks) and from
  still-active command, dynamic tool and subagent turn items, deduplicated by native
  task id. Nothing is pending while a foreground run is active or the latest run has
  not settled; a rolled-back latest run abandons everything.

  `derive/1` is everything still running, which keeps the provider process and the
  thread's files alive. Only some of it holds the thread Working (the sidebar's
  Waiting pill, settlement, a delegated task's end): `holding/1`. A command or a
  monitor is as often a dev server or its watchdog as a wait, and only the agent
  knows which, so one holds only when the agent marked it as work it waits on
  (`"awaited"`, `hal_c2_background_wait`); subagents and other tasks always hold.

  A turn still running holds the thread the same way while all it does is wait on
  another thread: `thread_waits/2`. So does a pull request the thread watches while its
  checks run: `check_waits/3`.
  """

  import HalC2.Projection.JS, only: [get: 2, json: 1, trim: 1]

  alias HalC2.Acp.OwnTools
  alias HalC2.Projection.PullRequests
  alias HalC2.PullRequests.Wakes

  @background_types ~w(command_execution dynamic_tool subagent)
  @active_statuses ~w(pending running waiting)
  @interruptible ~w(preparing starting running)
  # `waiting` is a successful turn before checkpoint capture; `rolled_back` is not settled.
  @settled ~w(cancelled completed failed interrupted waiting)
  # Commands and monitors, as items and as roster task types: they hold only when awaited.
  @unless_awaited ~w(command_execution dynamic_tool local_bash monitor command)
  # What a running turn does, as opposed to what it says (text, reasoning, plans) or asks.
  @work ~w(command_execution compaction dynamic_tool file_change file_search subagent web_search)

  @type task :: %{required(String.t()) => String.t()}

  @doc """
  Options: `:latest_run`, `:provider_threads`, `:turn_items`, and optionally
  `:active_provider_thread_id` (only that thread's roster counts), `:runs` (to drop
  items of rolled-back runs and detect an active run) and `:has_active_run`.
  """
  @spec derive(keyword) :: [task]
  def derive(opts) do
    runs = Keyword.get(opts, :runs)

    has_active_run =
      Keyword.get_lazy(opts, :has_active_run, fn ->
        Enum.any?(runs || [], &(get(&1, "status") in @interruptible))
      end)

    latest_run = Keyword.get(opts, :latest_run)

    if has_active_run or latest_run == nil or get(latest_run, "status") not in @settled do
      []
    else
      rolled_back =
        for run <- runs || [],
            get(run, "status") == "rolled_back",
            into: MapSet.new(),
            do: get(run, "id")

      provider_threads =
        case Keyword.get(opts, :active_provider_thread_id) do
          nil -> Keyword.fetch!(opts, :provider_threads)
          id -> Enum.filter(Keyword.fetch!(opts, :provider_threads), &(get(&1, "id") == id))
        end

      roster =
        for thread <- provider_threads,
            task <- get(thread, "pendingBackgroundTasks") || [],
            get(task, "taskId") != "",
            do: roster_task(task)

      items =
        for item <- Keyword.fetch!(opts, :turn_items),
            pending_item?(item, rolled_back),
            do: item_task(item)

      Enum.uniq_by(roster ++ items, & &1["taskId"])
    end
  end

  @doc """
  The calls a running `run` is blocked on when all the work it has in flight is waiting
  on another thread (`hal_c2_thread_wait`, or `delegate_task` in wait mode), as awaited
  tasks: the thread reads Waiting, not Working, until a call ends or other work starts
  (upstream #21500). A delegated task's own item in this thread is its child's work,
  not the run's. Empty otherwise, and for a run not yet running.
  """
  @spec thread_waits(map | nil, [map]) :: [task]
  def thread_waits(%{"status" => "running", "id" => run_id}, turn_items) do
    work =
      Enum.filter(
        turn_items,
        &(get(&1, "runId") == run_id and get(&1, "type") in @work and
            get(&1, "status") in @active_statuses and not delegated?(&1))
      )

    if work != [] and Enum.all?(work, &thread_wait?/1),
      do: for(item <- work, do: item |> item_task() |> Map.put("awaited", true)),
      else: []
  end

  def thread_waits(_run, _turn_items), do: []

  # `HalC2.Orchestration.Delegation`'s item for a task it started.
  defp delegated?(item), do: String.starts_with?(get(item, "id") || "", "turn-item:subagent:")

  # Each provider names an MCP tool with its server in its own way. An agent's own tool, or
  # another server's, may have the same name and waits on no thread.
  defp thread_wait?(%{"type" => "dynamic_tool", "toolName" => name} = item) do
    case OwnTools.named(%{"title" => name}, &(&1 in ~w(hal_c2_thread_wait delegate_task))) do
      {"hal-c2.hal_c2_thread_wait", _} -> true
      {"hal-c2.delegate_task", _} -> match?(%{"mode" => "wait"}, item["input"])
      nil -> false
    end
  end

  defp thread_wait?(_item), do: false

  @watch "pull_request_watch"

  @doc """
  The pull requests `thread` waits on once its agent is done, as tasks (upstream
  #33214): each open one it is woken for the checks of (`Wakes.subscribed/1`) while its
  checks run, or while a push the agent made has not been read back from the host
  (`PullRequests.checks_awaited?/1`). They hold the thread Working, and from settling on
  its own, until the checks finish; they keep no process alive.

  Only a thread whose latest run ended well waits: a failure, a question or a Stop
  (`Wakes.stopped?/2`) is the user's to see at once. A delegated task's child does not,
  its pull requests pass to its caller; nor does a thread put away, or any while the
  wakes are off.
  """
  @spec check_waits(map, map | nil, map | nil) :: [task]
  def check_waits(thread, %{"status" => status} = latest_run, nil)
      when status in ~w(completed waiting) do
    away? =
      Enum.any?(~w(archivedAt deletedAt settledAt movedTo), &(get(thread, &1) != nil)) or
        get(thread, "settledOverride") == "settled" or
        get(get(thread, "lineage"), "relationshipToParent") == "subagent" or
        Wakes.stopped?(thread, latest_run)

    links =
      if away?,
        do: [],
        else:
          for(
            link <- PullRequests.visible(PullRequests.of(thread)),
            PullRequests.checks_awaited?(link) and "checks" in Wakes.subscribed(link),
            do: link
          )

    if links != [] and Wakes.on?() do
      for link <- links do
        %{
          "taskId" => "pull-request-watch:#{PullRequests.key(link)}",
          "taskType" => @watch,
          "description" => "Watching pull request ##{link["number"]}"
        }
      end
    else
      []
    end
  end

  def check_waits(_thread, _latest_run, _active_run), do: []

  @wakeup "scheduled_wakeup"

  @doc """
  `provider_thread` with the wakeup its agent scheduled for itself on its roster, or
  without one. It holds the thread Working, and its process up, as other work does, but
  refuses no change of model or provider (`busy/1`): the new process forgets it.
  """
  @spec put_wakeup(map, boolean) :: map
  def put_wakeup(provider_thread, scheduled?) do
    others = Enum.reject(provider_thread["pendingBackgroundTasks"] || [], &wakeup?/1)

    wakeup = %{
      "taskId" => "claude-scheduled-wakeup",
      "taskType" => @wakeup,
      "description" => "Scheduled wakeup"
    }

    Map.put(
      provider_thread,
      "pendingBackgroundTasks",
      if(scheduled?, do: others ++ [wakeup], else: others)
    )
  end

  @doc "The `tasks` a new process would cut short: all but a scheduled wakeup."
  @spec busy([task]) :: [task]
  def busy(tasks), do: Enum.reject(tasks, &wakeup?/1)

  defp wakeup?(task), do: task["taskType"] == @wakeup

  @doc "The `tasks` that are the thread's own work: all but the pull requests it watches."
  @spec own([task] | nil) :: [task]
  def own(tasks), do: Enum.reject(tasks || [], &(&1["taskType"] == @watch))

  @doc "The tasks of `derive/1` that hold the thread Working."
  @spec holding([task]) :: [task]
  def holding(tasks), do: Enum.filter(tasks, &holds?/1)

  defp holds?(task),
    do: task["awaited"] == true or task["taskType"] not in @unless_awaited

  defp roster_task(task) do
    Map.take(task, ["taskId", "taskType"])
    |> json()
    |> put_present("description", non_blank(get(task, "description")))
    |> put_present("awaited", if(get(task, "awaited") == true, do: true))
  end

  defp pending_item?(item, rolled_back) do
    get(item, "type") in @background_types and get(item, "status") in @active_statuses and
      not (get(item, "runId") != nil and MapSet.member?(rolled_back, get(item, "runId")))
  end

  defp item_task(item) do
    type = if monitor?(item), do: "monitor", else: get(item, "type")

    %{"taskId" => native_task_id(item), "taskType" => type}
    |> put_present("description", describe(item))
    |> put_present("awaited", if(get(item, "awaited") == true, do: true))
  end

  defp native_task_id(item) do
    case get(get(item, "nativeItemRef"), "nativeId") do
      id when is_binary(id) and id != "" -> id
      _ -> get(item, "id")
    end
  end

  @doc """
  Whether a turn item is a monitor. One that runs for the life of its session watches
  too, whatever its tool is called.
  """
  def monitor?(item) do
    get(item, "type") == "dynamic_tool" and
      (monitor_name?(get(item, "toolName")) or
         match?(%{"persistent" => true}, get(item, "input")))
  end

  @doc "Whether a tool's name is a monitor's: `Monitor`, or `Monitor: <what it watches>`."
  def monitor_name?("Monitor"), do: true
  def monitor_name?("Monitor: " <> _), do: true
  def monitor_name?(_name), do: false

  @doc "What a turn item is about, on one line, as its task's description says it; or nil."
  def describe(item) do
    type = get(item, "type")

    cond do
      non_blank(get(item, "title")) ->
        non_blank(get(item, "title"))

      type == "command_execution" and is_binary(get(item, "input")) ->
        non_blank(get(item, "input"))

      monitor?(item) and is_map(get(item, "input")) and
          non_blank(get(get(item, "input"), "description")) != nil ->
        non_blank(get(get(item, "input"), "description"))

      type == "dynamic_tool" and non_blank(get(item, "toolName")) ->
        non_blank(get(item, "toolName"))

      type == "subagent" and is_binary(get(item, "prompt")) ->
        non_blank(get(item, "prompt"))

      true ->
        nil
    end
  end

  # A description is one line, the first that says anything: a subagent's
  # prompt or a heredoc command is many, and clients show it in a single row. A long one
  # is cut there.
  @longest 200
  defp non_blank(value) when is_binary(value) do
    value
    |> String.split(["\r\n", "\n", "\r"])
    |> Enum.find_value(fn line ->
      case trim(line) do
        "" -> nil
        trimmed -> String.slice(trimmed, 0, @longest)
      end
    end)
  end

  defp non_blank(_), do: nil

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)
end
