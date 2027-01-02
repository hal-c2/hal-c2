defmodule HalC2.Claude.IdleCompaction do
  @moduledoc """
  Compacts long idle Claude threads before their prompt cache expires (upstream
  #21682, #23037). Claude reports how long the cache its last request wrote lasts
  (`promptCacheExpiresAt` on the provider turn's `tokenUsage`); two minutes before
  then, a thread still idle since that run gets a `/compact` the MC sends, so the
  user's next message reprocesses the summary rather than the whole history at the
  uncached price.

  A thread whose cache has expired is compacted before the user's next message instead,
  if they were offered it and left it on (`compactFirst` on the message). The clients
  offer it from the thread's row (`compactOffer`, `offer/1`), and the MC decides again as
  the message arrives (`before_message/4`): the compaction starts and the message queues
  behind it in the one transaction (`HalC2.Orchestration`), so neither is ever without
  the other, and the message goes on with the full history if the compaction fails.

  When it compacts is a choice of three (`idleCompaction`): "onReturn", the default,
  leaves it to the user's next send and Claude's own resume prompt; "beforeCacheExpires"
  runs this sweep, and offers what it missed; "off" never compacts, offers nothing and
  answers Claude's resume prompt with
  continue. Each Claude instance can override it (its `config.idleCompaction`,
  "default" meaning the global choice). The on/off switch it replaced,
  `compactIdleThreads`, is still read, and still written for clients that know only it
  (`client_view/1`, `written/2`, upstream #23454).

  What is due is derived from the threads' persisted runs and usage, so a restart
  needs no timers restored, and a newer run (the user sent a message, a delegated
  result started a turn) ends the opportunity: the dispatch is refused unless the run
  it was for is still the thread's latest and nothing runs (`still_idle?/2`).
  """

  use GenServer

  require Logger

  alias HalC2.Orchestration.{Compact, GoalCommand, SideChat}
  alias HalC2.Projection.{BackgroundWork, Shell}
  alias HalC2.StreamState

  import HalC2.Projection.JS, only: [epoch_ms: 1]

  @interval 30_000
  @lead_ms 120_000
  # A conversation this long is worth compacting; a shorter one is cheap to reprocess.
  @long_tokens 100_000
  # How long a thread rests before a send is offered to compact it, where Claude did not
  # say that its cache lasts an hour (upstream #16631). A cache of minutes is no measure:
  # a thread left for ten minutes is not one the user comes back to.
  @hour 3_600_000
  @idle_ms 70 * 60_000
  @modes ~w(onReturn beforeCacheExpires off)
  @before "beforeCacheExpires"
  @live ~w(preparing queued starting running waiting)

  @doc "Options: `interval`, the sweep period in ms, or nil for no timer."
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    interval = Keyword.get(opts, :interval, @interval)
    if interval, do: send(self(), :tick)
    {:ok, interval}
  end

  @impl true
  def handle_info(:tick, interval) do
    try do
      sweep()
    catch
      :exit, {:timeout, _} = reason ->
        Logger.warning("idle compaction skipped: #{inspect(reason)}")
    end

    Process.send_after(self(), :tick, interval)
    {:noreply, interval, :hibernate}
  end

  @doc """
  The global choice: `idleCompaction`, else the old switch (`compactIdleThreads`, on
  being "beforeCacheExpires"), else "onReturn".
  """
  def global(settings) do
    case settings["idleCompaction"] || settings["compactIdleThreads"] do
      mode when mode in @modes -> mode
      true -> @before
      _ -> "onReturn"
    end
  end

  @doc "The choice for Claude instance `instance`: its own, else the global one."
  def mode(settings, instance) do
    own =
      HalC2.Settings.instance_config(settings, instance)["idleCompaction"] ||
        get_in(settings, ["providers", instance, "idleCompaction"])

    if own in @modes, do: own, else: global(settings)
  end

  @doc """
  The settings as a client reads them: the global choice, and the on/off switch older
  clients know beside it.
  """
  def client_view(settings) do
    mode = global(settings)
    Map.merge(settings, %{"idleCompaction" => mode, "compactIdleThreads" => mode == @before})
  end

  @doc """
  Settings a client writes over `stored`. A client that knows only the switch writes
  back the choice it was shown with the switch flipped: on is "beforeCacheExpires" and
  off is "off". One that dropped the choice keeps the stored one.
  """
  def written(settings, stored) do
    mode = global(stored)
    switch = settings["compactIdleThreads"]

    cond do
      settings["idleCompaction"] in [nil, mode] and is_boolean(switch) and
          switch != (mode == @before) ->
        Map.put(settings, "idleCompaction", if(switch, do: @before, else: "off"))

      settings["idleCompaction"] == nil and Map.has_key?(stored, "idleCompaction") ->
        Map.put(settings, "idleCompaction", mode)

      true ->
        settings
    end
  end

  @doc """
  Compacts every idle Claude thread on this MC whose cache expires within two minutes
  of `now_ms` (the clock by default); returns the commands dispatched. An MC without
  automatic actions (`HAL_C2_MC_NO_AUTO_ACTIONS`) dispatches none.
  """
  def sweep(now_ms \\ System.system_time(:millisecond)) do
    settings = HalC2.Settings.settings()

    for {{_mc, thread_id}, {"thread", row}} <- HalC2.Shell.query(mc: :local, kind: "thread"),
        Application.get_env(:hal_c2, :auto_actions, true),
        # The row rules out what needs nothing without reading the stream: a thread
        # that did nothing within the longest cache lifetime, or set otherwise.
        recent?(row, now_ms),
        quiet?(row, now_ms),
        instance = instance(settings, row),
        instance != nil and mode(settings, instance) == @before,
        state = HalC2.Streams.state(thread_id),
        command = command(state, thread_id, now_ms),
        command != nil do
      case HalC2.Orchestration.dispatch(command) do
        {:ok, _} ->
          command

        error ->
          Logger.warning("idle compaction of #{thread_id} failed: #{inspect(error)}")
          nil
      end
    end
    |> Enum.reject(&is_nil/1)
  end

  @doc """
  The `/compact` the MC sends to thread `thread_id` in `state` at `now_ms`, or nil: its
  latest run is a completed turn, not a compaction, of a long conversation whose cache
  expires within two minutes, and nothing runs or waits on the user.
  """
  def command(state, thread_id, now_ms) do
    thread = Shell.thread_shell(state)
    run = latest_started(StreamState.list(state, "run"))
    usage = run && usage(state, run["id"])
    expires = usage && epoch_ms(usage["promptCacheExpiresAt"])

    if is_integer(expires) and now_ms >= expires - @lead_ms and now_ms < expires and
         (usage["usedTokens"] || 0) >= @long_tokens and quiet?(thread, now_ms) and
         still_idle?(state, run["id"]) do
      %{
        "type" => "message.dispatch",
        "commandId" => "idle-compact:#{run["id"]}",
        "threadId" => thread_id,
        "idleCompactionOfRunId" => run["id"]
      }
      |> Map.merge(compact(Compact.before_expiry_id(run["id"]), @before))
    end
  end

  @doc """
  What the thread in `state` would be compacted for before its user's next message, or
  nil: its latest run is a completed turn of Claude's, not a compaction, of a
  conversation of `tokens`, long enough to be worth it, and nothing runs or waits. `from`
  (ms) is when it has been idle long enough: once its cache expired, where that lasts an
  hour, else 70 minutes after the turn. It changes only when a run does, whatever the
  time is.
  """
  def offer(state) do
    with %{"status" => "completed"} = run <- latest_started(StreamState.list(state, "run")),
         %{"driver" => "claudeAgent"} <-
           StreamState.get(state, "provider-thread")[run["providerThreadId"]],
         %{"usedTokens" => tokens} = usage when is_integer(tokens) and tokens >= @long_tokens <-
           usage(state, run["id"]),
         completed when is_integer(completed) <- epoch_ms(run["completedAt"]),
         true <- still_idle?(state, run["id"]) do
      expires = epoch_ms(usage["promptCacheExpiresAt"])

      %{
        tokens: tokens,
        from:
          if(is_integer(expires) and (usage["promptCacheTtlMs"] || 0) >= @hour,
            do: expires,
            else: completed + @idle_ms
          ),
        instance: run["providerInstanceId"]
      }
    else
      _ -> nil
    end
  end

  @doc """
  The `/compact` to run before the user's message `command`, which goes to Claude
  instance `instance`, or nil: they left the offer on, the message is an ordinary one or
  sets a goal, and the thread in `state` is still long and idle at `now_ms` on that
  instance, which may compact idle threads. Any other `/goal` (to see or clear one) has
  Claude read nothing of the history, so it is answered at once. The clients say the same
  (`waitsForCompaction`, packages/client-runtime/src/state/compactOffer.ts).
  """
  def before_message(state, command, instance, now_ms) do
    with %{"compactFirst" => true, "messageId" => id} when is_binary(id) <- command,
         true <- command["freshSession"] != true,
         false <- Regex.match?(~r{^\s*/(compact|logout)(\s|$)}i, command["text"] || ""),
         false <- GoalCommand.of(command, "claudeAgent") in [:show, :clear, :pause, :resume],
         %{from: from, instance: ^instance} when now_ms >= from <- offer(state),
         true <- mode(HalC2.Settings.settings(), instance) != "off" do
      compact(Compact.on_return_id(id), "onReturn")
    else
      _ -> nil
    end
  end

  # The MC's own "/compact" as message `id`, and why it sends it (`idleCompaction`).
  defp compact(id, why),
    do: %{
      "messageId" => id,
      "idleCompaction" => why,
      "text" => "/compact",
      "attachments" => [],
      "dispatchMode" => %{"type" => "start_immediately"},
      "createdBy" => "system",
      "creationSource" => "server"
    }

  @doc """
  Whether run `run_id` is still where the thread rests: its latest started run,
  completed, not itself a compaction, with nothing running or queued behind it and no
  delegated task's result still to be delivered (upstream #33863). A never-started
  follow-up the user removed or steered does not count (upstream #29904).
  """
  def still_idle?(state, run_id) do
    runs = StreamState.list(state, "run")

    case latest_started(runs) do
      %{"id" => ^run_id, "status" => "completed"} = run ->
        not Enum.any?(runs, &(&1["status"] in @live)) and not compaction?(state, run) and
          not Enum.any?(
            StreamState.list(state, "subagent"),
            &(get_in(&1, ["completionDelivery", "state"]) == "pending")
          )

      _ ->
        false
    end
  end

  # Not `Shell.latest_run/1`, which passes over the compactions this has to see.
  defp latest_started(runs),
    do:
      runs
      |> Enum.filter(& &1["startedAt"])
      |> Enum.max_by(&(&1["ordinal"] || 0), fn -> nil end)

  defp compaction?(state, run) do
    message = StreamState.get(state, "message")[run["userMessageId"]]
    is_map(message) and Compact.bare(message) == "/compact"
  end

  # The run's last reported usage: of its provider turns, the latest that has one.
  defp usage(state, run_id) do
    attempts =
      for %{"runId" => ^run_id, "id" => id} <- StreamState.list(state, "run-attempt"),
          into: MapSet.new(),
          do: id

    state
    |> StreamState.list("provider-turn")
    |> Enum.filter(&(MapSet.member?(attempts, &1["runAttemptId"]) and is_map(&1["tokenUsage"])))
    |> Enum.max_by(&(&1["ordinal"] || 0), fn -> nil end)
    |> then(&(&1 && &1["tokenUsage"]))
  end

  defp recent?(row, now_ms) do
    done = epoch_ms(row["latestRunCompletedAt"] || row["updatedAt"])
    is_integer(done) and now_ms - done < 3_600_000 + @lead_ms
  end

  # Not put away, on its own (a delegated task's subagent is its caller's business), and
  # not waiting on the user or on background work of its own.
  defp quiet?(thread, now_ms) do
    thread["archivedAt"] == nil and thread["deletedAt"] == nil and
      thread["settledOverride"] != "settled" and
      (epoch_ms(thread["snoozedUntil"]) || 0) <= now_ms and
      thread["pendingRuntimeRequest"] == nil and
      BackgroundWork.own(thread["pendingBackgroundTasks"]) == [] and
      get_in(thread, ["lineage", "relationshipToParent"]) != "subagent" and
      not SideChat.side_chat?(thread) and
      thread["moving"] == nil and thread["movedTo"] == nil
  end

  # The Claude instance that holds the cache; nil for another provider's thread.
  defp instance(settings, row) do
    instance = get_in(row, ["modelSelection", "instanceId"]) || row["providerInstanceId"]

    if instance == "claudeAgent" or
         get_in(settings, ["providerInstances", instance, "driver"]) == "claudeAgent",
       do: instance
  end
end
