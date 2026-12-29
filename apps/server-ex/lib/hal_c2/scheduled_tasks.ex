defmodule HalC2.ScheduledTasks do
  @moduledoc """
  Scheduled tasks (`scheduledTasks.*`) and the one timer behind every schedule.

  A scheduled task is a flow: a `trigger.schedule` node feeding an `agent.send`
  node marked `scheduledTask`, whose config holds the prompt, destination and
  launch settings (`HalC2.Flows.Nodes.AgentSend`). The task's id is its flow's,
  its title the flow's name, its paused state the flow's off state, and editing
  it in the flow editor edits the task. The functions the scheduled tasks
  settings and the `schedule_task` MCP tools call (`list/1`, `upsert/1`,
  `delete/1`, `set_enabled/1`, `run_now/1`, `start/1` for a task's id) are a
  view over those flows, with the wire shape scheduled tasks have always had
  (`packages/contracts/src/scheduledTask.ts`). Tasks saved before they were
  flows become flows as the MC starts (`HalC2.Flows.migrate_scheduled_tasks/0`).

  This process is the timer every `trigger.schedule` arms, and a Space page's
  schedule with it. Its records live in `<home>/scheduled-tasks.json`: one per
  armed (or once-armed) schedule node and per scheduled page, each holding its
  schedule, its next run and its run history — for a scheduled task, the very
  fields its settings show, which is why its record stays, turned off, while
  its flow is off. Nothing here holds a task's prompt any more. One timer
  wakes for the next due run, at least every minute, so a changed clock or a
  sleeping host is noticed. A fixed-time run missed by more than ten minutes
  (the host was off) moves to its next slot instead of firing late, and so
  does every due run on an MC without automatic actions
  (`HAL_C2_MC_NO_AUTO_ACTIONS`), where a task only runs when asked
  (`scheduledTasks.runNow`). Watchers (client sockets) get
  `{:hal_c2_scheduled_tasks, mc, tasks}` (the view) whenever a task changes
  or its run log gains an entry, a skipped or turned-away run too, which an
  open editor reads again. The process keeps the view's shape from
  `refresh_flow/1` and merges each task's timer fields into it as it tells
  them, so it never reads a flow's stream itself — nothing that holds a
  stream's transaction may call this process, because it writes to those
  streams.

  A file that is there but cannot be read as a list of records is never written
  over: it holds tasks, and a page's is nowhere else. Until it can be read, or is
  gone, what a user asks to change is refused with why (`changeable/0`), every task
  shows the same as its `triggerError`, and flows arm and run from memory. What the
  file held is then taken in, under what was armed and ran meanwhile (`adopted/2`).

  A file that cannot be written keeps what it last held, and the tasks go on from
  memory, showing and refusing the same way until a save works; each tick and each
  change a user asks for tries one. The change that finds it out is made if it is a
  flow's, which is saved with the flow, and refused if it is a page's (`kept/5`). A
  restart before a save works starts from the old file, so a run made meanwhile may
  run again and is missing from the task's history.

  A run gets an hour. For a flow that hour ends when the flow's run does
  (`HalC2.Flows.scheduled/2` waits for it). One that has not finished by then
  is stopped, its flow run is cancelled — which stops the turn its prompt
  started, in its own thread, never another — and the run is recorded as
  failed ("The run timed out."), so a prompt that never comes back cannot
  keep its task `running` for good.

  A record can keep a Space page up to date instead (`HalC2.Space.Schedule`): it has a
  `page` target, and its run writes the page rather than sending a prompt. Such a task
  is seen and managed on its page, so `list/1` and watchers leave it out; every change
  to it is shown on the page's `schedule` field in the Space's stream. While its page is
  in the trash the task is `held`: it has no next run, and letting go of it aims the
  next run afresh, so what it missed does not run. A stream
  that does not answer in time is left for the next tick (`by_space/4`).

  A task whose trigger is a webhook has no next run: a request to its URL runs it
  (`webhook/2`, `deliver/3`, `HalC2.ScheduledTasks.WebhookEndpoint`). The URL's token
  and the signature's secret are MC secrets named after the task
  (`HalC2.Secrets`), never in its flow. Its timer record keeps the delivery log
  (`webhookDeliveries`, the last 50 that passed its checks, and `webhookIgnored`,
  the last 20 it turned away) and the duplicate keys it saw in the last seven days.
  With a grouping key, deliveries of one key join a window (`webhookWindows`,
  `HalC2.ScheduledTasks.Windows`) and one run starts at its deadline, after the task's
  last run if that is still going: nobody would send those requests again. The run's key
  is made from its window, so a window an MC stop left half closed starts it once.
  Every task keeps that log, which is its run history (`webhook_deliveries/1`): a
  timed or "Run now" run is logged in `webhookDeliveries` too, with its `trigger`,
  and a timed run that skips because its last prompt still waits in the thread's
  queue (`waiting?/3`) is logged in `webhookIgnored`, as `busy`.
  """

  use GenServer

  require Logger

  alias HalC2.Flows
  alias HalC2.Flows.Live
  alias HalC2.Flows.Nodes.AgentSend
  alias HalC2.ManagedPolicy.Limits
  alias HalC2.Orchestration
  alias HalC2.ScheduledTasks.Webhook
  alias HalC2.ScheduledTasks.Windows
  alias HalC2.ScheduledTasks.Zone

  @min_interval 60_000
  @past_run "The run time has passed. Pick a time in the future."
  @flows_down "Flows had not started yet on this MC."
  @still_queued "Skipped: its last prompt is still waiting in the thread's queue."
  @missed_grace 10 * 60_000
  @max_sleep 60_000
  @run_timeout_ms 60 * 60_000
  @cleanup_timeout_ms 5 * 60_000
  @pages_timeout_ms 2_000
  # How many snapshots `refresh_all/0` retakes when a view change lands
  # during each one before it gives up; the changes that staled them
  # already updated the view themselves (`{:put_view, _, _}`).
  @max_refresh_attempts 10
  # What a run changes on a task; a flow's timer record holds them.
  @run_fields ~w(nextRunAt lastRunAt lastRunStatus lastRunError runCount)
  # What a refused run says, the same to the user and to an agent.
  @not_found "Schedule task not found."
  @already_running "Schedule task is already running."
  @not_kept "This request could not be saved, so it was not run. Send it again later."
  @webhook_runs "Webhook tasks run when their URL receives a request."
  @keeps_webhook "This task runs on a webhook, which this app cannot edit. Update the app to change its schedule."
  @url_changed "This task's webhook URL changed since it was shown. Check the URL shown now, then rotate it again if you still want to."
  # A webhook task's limits: deliveries that pass its checks in a minute, ignored
  # ones logged in a minute, the log's two halves, and how long a duplicate key holds.
  @webhook_rate 60
  @webhook_ignored_rate 10
  @webhook_deliveries 50
  @webhook_ignored 20
  @webhook_key_ms 7 * 24 * 60 * 60_000
  @webhook_keys 2_000
  # The grouping windows a task has open at once, and how much of the prompt its log shows.
  @webhook_windows 100
  @logged_prompt 1_000
  @no_auto_actions "This MC does not run tasks on its own."
  @cut_off "The server stopped during this run."
  @prompt_too_long "The filled-in prompt is too long."
  @schedule_changed "This task's schedule changed since it was shown. Look at the task again before you save."
  # A webhook task's id is part of its URL and of its secret's file name.
  @url_id ~r/^[A-Za-z0-9_-]{1,128}$/

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  # --- the scheduled tasks view ------------------------------------------------
  # These run in their caller, over the flows; only the timer records they need
  # come from the process. An id that names no scheduled task's flow names a
  # timer record instead (a page's task, a flow's own record), as it did when
  # every caller but the settings used this process's ids.

  @doc "The scheduled tasks: every flow that is one, newest first."
  def list(_input \\ %{}) do
    message = file_error()
    {:ok, %{"tasks" => Enum.map(view_tasks(), &unsaved(&1, message))}}
  end

  @doc """
  Whether a change to a task can be saved: `:ok`, or the error saying why the saved
  tasks could not be read or written. The file is read again on each call, and
  written again if that failed last.
  """
  def changeable, do: GenServer.call(__MODULE__, :changeable)

  defp file_error do
    if Process.whereis(__MODULE__), do: GenServer.call(__MODULE__, :file_error)
  catch
    :exit, _ -> nil
  end

  @doc """
  Saves a scheduled task, as the flow it is: a new one's flow is made (with the
  given `id`, or a fresh one), a saved one's flow is renamed, reconfigured and
  turned on or off to match. Fields a save does not carry keep their values,
  as they always have. A save that says where runs go (`threadMode`, or
  `unbindThread`) keeps the stored thread unless it names one, unbinds or picks
  `new_thread` (`saved_thread/2`); an older client's save without a `threadId`
  unbinds, as it always has. A
  saved task's sending node is sent only the fields the save carries, so an
  edit of the node in the flow editor between this save's read of the task
  and its write is kept rather than written back over. An unchanged schedule
  keeps its pending run.

  A save that would turn a webhook task into a timed one is refused unless it
  says so with `replaceWebhook: true`: the change drops the task's URL and
  secret, and a client without webhook forms sends back the schedule it can
  show. A save that leaves the schedule out, or carries the webhook schedule
  it read, keeps the trigger.

  Where the machine's policy turns webhook tasks off, a save that makes one, or leaves
  one on, is refused; one already there can still be edited while it is off.
  """
  def upsert(input) do
    id = input["id"] || HalC2.Environment.uuid4()
    with :ok <- changeable(), do: locked(id, fn -> upsert_locked(id, input) end)
  end

  # One save of a task at a time, keyed by its id, as `HalC2.Acp.locked/2`
  # holds an instance's: a save runs in its caller and reads the task's
  # flow before its writes (the flow's making, its rename, its nodes, its
  # on/off state), so two at once could interleave those steps on the same
  # snapshot. Saves of other tasks are not held up. A flow-editor edit
  # takes no such lock; what keeps it is the partial sending config below
  # (`partial_send_config/3`), merged into the node's current config by
  # `HalC2.Flows.update_node/1` in its stream transaction.
  defp locked(id, fun), do: :global.trans({{__MODULE__, id}, self()}, fun, [node()])

  defp upsert_locked(id, input) do
    parts = task_parts(id)
    input = input |> utc_run_at() |> in_project_folder(parts) |> in_typed_checkout(parts)

    with :ok <- on_base(input["baseScheduleRevision"], parts),
         {:ok, input, secret} <- webhook_input(id, input, parts) do
      save_checked(id, input, parts, secret)
    else
      {:error, message} -> error(message, input["id"])
    end
  end

  # An edit that names the schedule it was made on (a task's `scheduleRevision`) is only
  # saved over that one: of two edits at once the second is refused, not the first lost,
  # and one made for a webhook does not land on a task that stopped being one, nor make
  # a deleted task anew. One that names none is saved over whatever is there.
  defp on_base(nil, _parts), do: :ok
  defp on_base(_base, nil), do: {:error, @not_found}

  defp on_base(base, parts) do
    if base == schedule_revision(task_schedule(parts)), do: :ok, else: {:error, @schedule_changed}
  end

  defp task_schedule(parts),
    do: HalC2.Flows.Nodes.Schedule.schedule(parts.schedule["config"] || %{})

  defp schedule_revision(schedule) do
    :crypto.hash(:sha256, :erlang.term_to_binary(schedule, [:deterministic]))
    |> binary_part(0, 12)
    |> Base.encode16(case: :lower)
  end

  defp save_checked(id, input, parts, secret) do
    # Refused before any flow is made or changed: a save the task's node would
    # refuse (no prompt, no project) leaves the task as it was.
    refused = refused_send(input, parts)

    cond do
      input["requireExisting"] == true and parts == nil ->
        error(@not_found, input["id"])

      Map.has_key?(input, "schedule") and invalid_schedule?(input["schedule"]) ->
        error("The schedule is not valid.", input["id"])

      replaces_webhook?(input, parts) ->
        error(@keeps_webhook, input["id"])

      blocked = blocked_webhook(input, parts) ->
        error(blocked, input["id"])

      Map.has_key?(input, "threadMode") and not AgentSend.thread_mode?(input["threadMode"]) ->
        error("The thread mode is not valid.", input["id"])

      other_project?(input, parts) ->
        error("That thread is in another project. Pick a thread in the task's project.", id)

      past_once?(input, parts) ->
        error(@past_run, input["id"])

      refused ->
        error(refused, input["id"])

      true ->
        # A webhook's token is kept before its flow is saved, so the task has
        # its URL as soon as it is one. A task becoming one gets a new token and
        # only the secret it is given: a URL or secret left from before is never
        # its again.
        if webhook?(input["schedule"]),
          do: put_webhook_secrets(id, secret, if(webhook_task?(parts), do: :keep, else: :new))

        with :ok <- save_task(id, input, parts),
             :ok <-
               if(Map.has_key?(input, "schedule") and not webhook?(input["schedule"]),
                 do: delete_webhook_secrets(id),
                 else: :ok
               ) do
          {:ok, %{"task" => id |> view_entry() |> unsaved(file_error())}}
        end
    end
  end

  # A webhook schedule as a save gives it: the signature, filters and duplicate
  # settings it leaves out are kept (an older client cannot wipe them), and the
  # signature's secret is taken out (`{:ok, input, secret}`, nil for the one kept).
  defp webhook_input(id, %{"schedule" => %{"type" => "webhook"} = schedule} = input, parts) do
    stored =
      case parts && task_schedule(parts) do
        %{"type" => "webhook"} = stored -> stored
        _ -> %{}
      end

    schedule =
      Enum.reduce(~w(signature filters dedupe), schedule, fn key, schedule ->
        if Map.has_key?(schedule, key), do: schedule, else: Map.put(schedule, key, stored[key])
      end)
      |> keeping_group(stored["dedupe"])

    {secret, schedule} =
      case schedule["signature"] do
        %{} = signature ->
          {signature["secret"], put_in(schedule["signature"], Map.delete(signature, "secret"))}

        _ ->
          {nil, schedule}
      end

    cond do
      not Regex.match?(@url_id, id) ->
        {:error, "This task's id cannot be part of a URL, so it cannot run on a webhook."}

      secret != nil and not (is_binary(secret) and secret != "") ->
        {:error, "The signature's secret is not valid."}

      refused = Webhook.refused(schedule) ->
        {:error, refused}

      schedule["signature"] != nil and secret == nil and
          (stored == %{} or webhook_secrets(id)["secret"] == nil) ->
        {:error, "A signature needs its secret."}

      true ->
        {:ok, %{input | "schedule" => schedule}, secret}
    end
  end

  defp webhook_input(_id, input, _parts), do: {:ok, input, nil}

  # A client from before grouping names the replay key alone, which leaves the rest as is.
  defp keeping_group(%{"dedupe" => %{} = dedupe} = schedule, %{} = stored) do
    group = Map.take(stored, ~w(coalesceKey coalesceWindowSeconds))
    %{schedule | "dedupe" => Map.merge(group, dedupe)}
  end

  defp keeping_group(schedule, _stored), do: schedule

  defp replaces_webhook?(input, parts) do
    parts != nil and Map.has_key?(input, "schedule") and not webhook?(input["schedule"]) and
      input["replaceWebhook"] != true and
      webhook?(task_schedule(parts))
  end

  # Why the policy refuses what the save leaves: a new webhook, or one that is on.
  defp blocked_webhook(input, parts) do
    schedule =
      if Map.has_key?(input, "schedule"),
        do: input["schedule"],
        else: parts && task_schedule(parts)

    if webhook?(schedule) and (enabled_after?(input, parts) or not webhook_task?(parts)),
      do: Limits.switched_off("webhookTasks")
  end

  defp enabled_after?(input, parts) do
    if is_boolean(input["enabled"]),
      do: input["enabled"],
      else: parts != nil and parts.flow["enabled"] == true
  end

  defp webhook?(%{"type" => "webhook"}), do: true
  defp webhook?(_schedule), do: false

  defp webhook_secret_name(id), do: "scheduled-task-webhook-" <> id

  # The task's URL token and signature secret, `%{}` when it has none.
  defp webhook_secrets(id) do
    with true <- Regex.match?(@url_id, id),
         bytes when is_binary(bytes) <- HalC2.Secrets.get(webhook_secret_name(id)),
         {:ok, %{} = secrets} <- JSON.decode(bytes) do
      secrets
    else
      _ -> %{}
    end
  end

  # Writes the task's token and secret. `:keep` keeps the stored token (made the first
  # time) and `:rotate` makes a new one, both keeping the stored secret unless given
  # one; `:new` keeps nothing stored, for a task becoming a webhook.
  defp put_webhook_secrets(id, secret, how) do
    stored = if how == :new, do: %{}, else: webhook_secrets(id)

    secrets = %{
      "token" => (how == :keep && stored["token"]) || new_token(),
      "secret" => secret || stored["secret"]
    }

    if secrets != stored,
      do: HalC2.Secrets.put(webhook_secret_name(id), JSON.encode!(secrets))

    :ok
  end

  # `{:error, %{"message" => ...}}` when they are still there, so the save or
  # delete that dropped them says so and running it again retries.
  defp delete_webhook_secrets(id) do
    with true <- Regex.match?(@url_id, id),
         {:error, reason} <- HalC2.Secrets.remove(webhook_secret_name(id)) do
      error(
        "This task's old webhook URL and secret could not be removed (#{:file.format_error(reason)}). Try again.",
        id
      )
    else
      _ -> :ok
    end
  end

  defp new_token, do: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

  # A one-time run is kept in UTC, as every other time the MC keeps.
  defp utc_run_at(%{"schedule" => %{"type" => "once", "runAt" => run_at} = schedule} = input),
    do: %{
      input
      | "schedule" => %{schedule | "runAt" => HalC2.Flows.Nodes.Schedule.canonical_run_at(run_at)}
    }

  defp utc_run_at(input), do: input

  # A save that turns a task on, or aims it anew, at a one-time run already
  # past is refused: it would never run. A save that leaves both as they were
  # (a new prompt for a task that already ran) is not.
  defp past_once?(input, parts) do
    existing = parts && HalC2.Flows.Nodes.Schedule.schedule(parts.schedule["config"] || %{})
    was_on = parts != nil and parts.flow["enabled"] == true
    enabled = enabled_after?(input, parts)
    schedule = if Map.has_key?(input, "schedule"), do: input["schedule"], else: existing
    unchanged = parts != nil and enabled == was_on and same_schedule?(existing, schedule)

    enabled and not unchanged and past_run?(schedule)
  end

  defp past_run?(%{"type" => "once"} = schedule), do: next_run(schedule, now()) == nil
  defp past_run?(_schedule), do: false

  # A task moved to a thread sends there with its own project's settings, so the
  # thread must be in that project. A thread this MC's sidebar does not hold is left
  # for the run to find.
  defp other_project?(input, parts) do
    existing = (parts && parts.send["config"]) || %{}

    project =
      if Map.has_key?(input, "projectId"), do: input["projectId"], else: existing["projectId"]

    with thread when is_binary(thread) <- input["threadId"],
         true <- thread != existing["threadId"],
         {"thread", %{"projectId" => other}} when is_binary(other) <- thread_row(thread) do
      other != project
    else
      _ -> false
    end
  end

  defp thread_row(thread_id) do
    HalC2.Shell.row(node(), thread_id)
  rescue
    ArgumentError -> nil
  end

  # A new worktree asked for in a project outside Git is saved as its folder: there
  # is no repository to make a worktree of, and the task's runs start there instead.
  defp in_project_folder(%{"workspaceStrategy" => %{"type" => "worktree"}} = input, parts) do
    project = input["projectId"] || (parts && parts.send["config"]["projectId"])

    if outside_git?(project),
      do: Map.put(input, "workspaceStrategy", %{"type" => "root"}),
      else: input
  end

  defp in_project_folder(input, _parts), do: input

  # The checkout to run in is the folder typed, spaces and all, when it is there. One the
  # task already has stays, though its folder is gone.
  defp in_typed_checkout(
         %{"workspaceStrategy" => %{"worktreePath" => path} = strategy} = input,
         parts
       )
       when is_binary(path) do
    if parts && parts.send["config"]["workspaceStrategy"]["worktreePath"] == path,
      do: input,
      else:
        put_in(input["workspaceStrategy"], %{
          strategy
          | "worktreePath" => HalC2.Projects.typed_folder(path)
        })
  end

  defp in_typed_checkout(input, _parts), do: input

  @doc """
  Whether the project `project_id`'s folder is on this MC and outside any Git
  repository, so a new worktree cannot be made for it. A project or folder that
  is not there is not: a run then fails for that, as it would have.
  """
  def outside_git?(project_id) do
    case HalC2.Space.Files.root(project_id) do
      {:ok, root} -> File.dir?(root) and not HalC2.Checkpoint.repo?(root)
      {:error, _} -> false
    end
  end

  defp refused_send(input, parts) do
    existing = (parts && parts.send["config"]) || %{}

    case HalC2.Flows.Nodes.AgentSend.validate(saved_send_config(input, existing, nil)) do
      :ok -> nil
      {:error, message} -> message
    end
  end

  def delete(%{"id" => id}) do
    case task_parts(id) do
      nil ->
        GenServer.call(__MODULE__, {:delete, id})

      parts ->
        case parts.flow["owner"] do
          # What `Flows.delete/1` would refuse is refused before the timer
          # is touched, so a refused delete keeps the task armed as it was.
          %{"type" => "plugin", "pluginId" => plugin} ->
            error(
              "The plugin #{plugin} ships this flow, so it goes with the plugin. Turn it off instead.",
              id
            )

          _owner ->
            # Its webhook secrets first, so a delete that cannot remove them
            # leaves the task whole and can be run again. Then the timer record:
            # ending it answers whoever waits on its run.
            with :ok <- changeable(),
                 :ok <- delete_webhook_secrets(id) do
              if parts.timer, do: GenServer.call(__MODULE__, {:delete, parts.timer["id"]})
              delete_flow(id)
            end
        end
    end
  end

  @doc """
  Deletes the tasks bound to the deleted thread `thread_id`, each as `delete/1` does:
  its run ends, and its webhook's URL and secret go. One a plugin ships stays with its
  plugin, and those of a thread that moved to another MC stay when the record it left
  here is deleted: the thread itself lives on. Answers `{:retry, reason}` when one
  could not be deleted, for the thread's recorded clean-up
  (`HalC2.Orchestration.Effects`) to ask again.
  """
  def delete_bound(thread_id) do
    if deleted?(thread_id), do: delete_tasks_of(thread_id), else: :ok
  end

  defp deleted?(thread_id) do
    thread = HalC2.StreamState.get(HalC2.Streams.state(thread_id), "thread")[thread_id]
    thread["deletedAt"] != nil and thread["movedTo"] == nil
  end

  defp delete_tasks_of(thread_id) do
    kept =
      for %{"id" => id, "threadId" => ^thread_id} <- view_tasks(),
          # Read again under the task's lock: a save may have just unbound it.
          {:error, %{"message" => message}} <- [locked(id, fn -> delete_if(id, thread_id) end)],
          message != @not_found,
          do: message

    case kept do
      [] -> :ok
      [message | _] -> {:retry, message}
    end
  end

  defp delete_if(id, thread_id) do
    with %{flow: flow, send: send} <- task_parts(id),
         false <- match?(%{"type" => "plugin"}, flow["owner"]),
         ^thread_id <- AgentSend.thread(send["config"]) do
      delete(%{"id" => id})
    else
      _ -> :ok
    end
  end

  defp delete_flow(id) do
    case Flows.delete(id) do
      {:ok, _} ->
        {:ok, %{"id" => id}}

      {:error, %{"message" => message}} ->
        error(message, id)

      other ->
        other
    end
  end

  def set_enabled(%{"id" => id, "enabled" => enabled}) do
    case task_parts(id) do
      nil ->
        GenServer.call(__MODULE__, {:set_enabled, id, enabled})

      parts ->
        resume_past_once? =
          enabled == true and parts.flow["enabled"] != true and
            past_run?(HalC2.Flows.Nodes.Schedule.schedule(parts.schedule["config"] || %{}))

        with :ok <- changeable() do
          case if(resume_past_once?,
                 do: {:error, @past_run},
                 else: Flows.set_enabled(id, enabled)
               ) do
            {:ok, _} -> {:ok, %{"task" => id |> view_entry() |> unsaved(file_error())}}
            {:error, message} when is_binary(message) -> error(message, id)
            other -> other
          end
        end
    end
  end

  @doc "What a request for a task that is not there is told."
  def not_found, do: @not_found

  @doc """
  Runs a task now and replies once its message is sent, with the task and the
  `threadId` the run sent it to (none for a run that failed).
  """
  # The call waits as long as a run may take (the cap below, plus slack for the
  # timer to record the timeout and answer), so a caller whose run wedges
  # is answered with the timed-out task instead of a call timeout long before.
  # The websocket RPC serving it gives this method the same budget
  # (`HalC2.Web.Socket.rpc_timeout/1`), so the answer reaches clients too.
  def run_now(%{"id" => id}) do
    case task_parts(id) do
      nil ->
        __MODULE__
        |> GenServer.call({:run_now, id}, run_timeout_ms() + 5_000)
        |> run_answer(nil)

      parts ->
        if webhook_task?(parts) do
          error(@webhook_runs, id)
        else
          parts
          |> ensure_timer()
          |> then(&GenServer.call(__MODULE__, {:run_now, &1}, run_timeout_ms() + 5_000))
          |> run_answer(parts)
          |> task_answer(parts, id)
        end
    end
  end

  @doc "Starts a task's run and replies at once, with its status `running`."
  def start(%{"id" => id}) do
    case task_parts(id) do
      nil ->
        GenServer.call(__MODULE__, {:start, id})

      parts ->
        if webhook_task?(parts) do
          error(@webhook_runs, id)
        else
          parts
          |> ensure_timer()
          |> then(&GenServer.call(__MODULE__, {:start, &1}))
          |> task_answer(parts, id)
        end
    end
  end

  @doc """
  Tells the task whose prompt started run `run_id` of thread `thread_id` how that run
  ended, when it did not complete: failed, stopped, cancelled before it started, or
  rolled back (`run_id` nil reads the thread's rolled back runs). The task's last run
  then shows as failed, with why (upstream #34815). A queued prompt promoted to steer
  the running turn went on in that turn: its cancelled run tells nothing. Called off
  the process that ended the run.
  """
  def run_ended(thread_id, run_id) do
    if Process.whereis(__MODULE__) do
      state = HalC2.Streams.state(thread_id)
      messages = HalC2.StreamState.get(state, "message")
      runs = HalC2.StreamState.list(state, "run")

      ended =
        if run_id,
          do: Enum.filter(runs, &(&1["id"] == run_id)),
          else: Enum.filter(runs, &(&1["status"] == "rolled_back"))

      for run <- ended,
          %{"scheduledTaskId" => task_id, "createdAt" => sent} = message <- [
            messages[run["userMessageId"]]
          ],
          is_binary(task_id),
          reason when is_binary(reason) <- [ended_reason(run, message)],
          do: GenServer.cast(__MODULE__, {:outcome, task_id, sent, reason})
    end

    :ok
  catch
    # A thread gone or unreadable has no prompt to tell of.
    _kind, _reason -> :ok
  end

  defp ended_reason(%{"status" => "failed"} = run, _message) do
    case run["failure"] do
      why when is_binary(why) and why != "" -> "The run failed. " <> why
      _ -> "The run failed."
    end
  end

  defp ended_reason(%{"status" => "interrupted"}, _message), do: "The run was stopped."
  defp ended_reason(%{"status" => "rolled_back"}, _message), do: "The run was rolled back."

  defp ended_reason(%{"status" => "cancelled", "id" => id}, message),
    do: if(message["runId"] in [nil, id], do: "The run was cancelled.")

  defp ended_reason(_run, _message), do: nil

  defp webhook_task?(nil), do: false

  defp webhook_task?(parts),
    do: webhook?(HalC2.Flows.Nodes.Schedule.schedule(parts.schedule["config"] || %{}))

  # --- webhooks ----------------------------------------------------------------

  @doc """
  The webhook task `id` whose URL token is `token`: `{:ok, hook}`, else
  `:not_found` — for a wrong token, an unknown task and a task that does not run
  on a webhook alike, so the URL tells a guesser nothing. Where the machine's policy
  turns webhook tasks off, the right token gets `{:refused, 403, message}`.
  """
  def webhook(id, token) when is_binary(id) and is_binary(token) do
    with %{"token" => stored} = secrets <- webhook_secrets(id),
         true <- Plug.Crypto.secure_compare(stored, token),
         %{} = parts <- task_parts(id),
         %{"type" => "webhook"} = schedule <-
           HalC2.Flows.Nodes.Schedule.schedule(parts.schedule["config"] || %{}),
         nil <- Limits.switched_off("webhookTasks") do
      {:ok, %{parts: parts, schedule: schedule, secret: secrets["secret"]}}
    else
      message when is_binary(message) -> {:refused, 403, message}
      _ -> :not_found
    end
  end

  def webhook(_id, _token), do: :not_found

  @doc """
  Runs the webhook task `id` for a request (`HalC2.ScheduledTasks.Webhook.request/3`)
  to its URL with `token`, checked in this order: the token (`:not_found`), its
  signature (401), its filters (202, logged as filtered), the task being on and this
  MC running tasks on its own (202), 60 deliveries a minute (429), its duplicate
  key (202, logged as a duplicate; 429 when it holds as many keys as it keeps), and
  its run still going (503, the key not kept, so a retry runs). One that passes
  starts a run, which fills its prompt in from the request, and answers
  `{:accepted, delivery_id}` at once. When its duplicate key cannot be saved it does
  not run (500, the key not kept): a restart would forget it and run its retry again.

  One with a grouping key opens a window, answered `{:accepted, window_id}`, or joins the
  one open for its key (202, coalesced), however busy the task is; 500 when it cannot be
  kept, and 429 when the task has too many windows open.

  The token, the task and its settings are read under the task's save lock, as a
  rotation and a save change them, so a request is never let in on a URL or
  secret that was replaced while its body was read.
  """
  def deliver(id, token, request) do
    locked(id, fn ->
      case webhook(id, token) do
        {:ok, hook} -> admit(hook, request)
        turned_away -> turned_away
      end
    end)
  end

  defp admit(%{parts: parts, schedule: schedule, secret: secret}, request) do
    signed = Webhook.signed?(schedule["signature"], secret, request)

    filtered =
      with true <- signed,
           {:filtered, message} <- Webhook.filter(schedule["filters"] || [], request) do
        message
      else
        _ -> nil
      end

    dedupe = schedule["dedupe"] || %{}
    key = signed and hashed_key(dedupe["replayKey"], request)
    seconds = dedupe["coalesceWindowSeconds"]
    group = signed and seconds != nil and hashed_key(dedupe["coalesceKey"], request)

    info = %{
      signed: signed,
      filtered: filtered,
      enabled: parts.flow["enabled"] == true,
      key: if(is_binary(key), do: key),
      window: if(is_binary(group), do: {group, seconds, Windows.pack(request)}),
      # Filled in by the run, once the request is let in (`fire_run/3`).
      prompt: {(parts.send["config"] || %{})["prompt"] || "", request}
    }

    cond do
      key == :too_large -> {:refused, 413, "The request's duplicate request key is over 2 MiB."}
      group == :too_large -> {:refused, 413, "The request's grouping key is over 2 MiB."}
      true -> call_deliver(ensure_timer(parts), info)
    end
  end

  # The caller's crash log would show the message, which holds the request.
  defp call_deliver(id, info) do
    GenServer.call(__MODULE__, {:deliver, id, info})
  catch
    :exit, {reason, {GenServer, :call, _}} -> exit({reason, {GenServer, :call, [__MODULE__]}})
  end

  defp hashed_key(template, request) do
    with key when is_binary(key) <- Webhook.key(template, request),
         do: Base.encode16(:crypto.hash(:sha256, key), case: :lower)
  end

  @doc "A task's run log, newest first: the runs it started and those it skipped or turned away."
  def webhook_deliveries(%{"id" => id}) do
    case task_parts(id) do
      nil ->
        error(@not_found, id)

      parts ->
        timer = parts.timer || %{}

        deliveries =
          ((timer["webhookDeliveries"] || []) ++
             (timer["webhookIgnored"] || []) ++
             Enum.map(Windows.waiting(timer), &Windows.entry/1))
          |> Enum.sort_by(& &1["receivedAt"], :desc)

        {:ok, %{"deliveries" => deliveries}}
    end
  end

  @doc """
  A webhook task's URL path, `/hooks/scheduled-tasks/<id>/<token>`, and with it the
  full `url` when this MC says where senders reach it (`webhookBaseUrl`). A client
  knows only the address of the MC it connected to, and this call reaches the MC the
  task lives on, so a task on another machine of the cluster shows its full URL too.
  """
  def webhook_url(%{"id" => id}), do: with_webhook(id, fn -> url_answer(id) end)

  @doc """
  Gives a webhook task a new URL; the old one stops working at once. `path` is the URL
  path the client showed: one the task no longer has (rotated since, or a task made
  again under the id) is refused, so a confirmation never replaces a URL its user did
  not see. Watchers are told after, with the view they hold (it never carries the
  URL), so a client showing the old URL reads the new one; a scheduler that cannot be
  told does not undo the answer, since the old URL is gone either way.
  """
  def rotate_webhook_token(%{"id" => id} = input) do
    with_webhook(id, fn ->
      if shown?(id, input["path"]) do
        put_webhook_secrets(id, nil, :rotate)
        GenServer.cast(__MODULE__, :tell)
        url_answer(id)
      else
        error(@url_changed, id)
      end
    end)
  end

  defp shown?(id, path) when is_binary(path) do
    case url_answer(id) do
      {:ok, %{"path" => current}} -> Plug.Crypto.secure_compare(current, path)
      _ -> false
    end
  end

  defp shown?(_id, _path), do: false

  defp with_webhook(id, fun) do
    locked(id, fn ->
      case task_parts(id) do
        nil ->
          error(@not_found, id)

        parts ->
          if webhook_task?(parts),
            do: fun.(),
            else: error("This task does not run on a webhook.", id)
      end
    end)
  end

  defp url_answer(id) do
    case webhook_secrets(id) do
      %{"token" => token} -> {:ok, with_url("/hooks/scheduled-tasks/#{id}/#{token}")}
      _ -> error(@not_found, id)
    end
  end

  defp with_url(path) do
    case webhook_base_url() do
      nil -> %{"path" => path}
      base -> %{"path" => path, "url" => base <> path}
    end
  end

  # Where senders reach this MC's webhooks (`webhookBaseUrl`, such as a reverse proxy's
  # `https://hooks.example.com/hal`), without a trailing slash; nil when unset or not an
  # http or https address with a host and no credentials, query or fragment.
  defp webhook_base_url do
    with base when is_binary(base) <- HalC2.Settings.settings()["webhookBaseUrl"],
         base = base |> String.trim() |> String.trim_trailing("/"),
         {:ok,
          %URI{scheme: scheme, host: host, port: port, userinfo: nil, query: nil, fragment: nil}}
         when scheme in ["http", "https"] and is_binary(host) and host != "" and
                (is_nil(port) or port in 1..65_535) <- URI.new(base) do
      base
    else
      _ -> nil
    end
  end

  # A run's reply is built from the timer record the run's own receipt
  # carries, not a later read of it: a start answers `running` even when
  # the run has already finished by the time the reply is built, and a run
  # waited on answers with that run's result, not a later one's.
  defp task_answer({:ok, %{"task" => record} = reply}, parts, _id),
    do: {:ok, %{reply | "task" => task_view(%{parts | timer: record})}}

  defp task_answer({:error, %{} = e}, _parts, id), do: {:error, Map.put(e, "taskId", id)}
  defp task_answer(other, _parts, _id), do: other

  # Which thread a run's prompt went to is on the run itself, not the task: a task that
  # starts a thread each run names none, and one bound since names another.
  defp run_answer({:ok, %{"runId" => run_id} = reply}, parts) do
    reply = Map.delete(reply, "runId")

    with %{} <- parts,
         %{"value" => %{"threadId" => thread_id}} <-
           HalC2.Flows.State.output(parts.flow["id"], run_id, parts.send["id"], "thread") do
      {:ok, Map.put(reply, "threadId", thread_id)}
    else
      _ -> {:ok, reply}
    end
  end

  defp run_answer(reply, _parts), do: reply

  @doc "The tasks that keep a page up to date."
  def page_tasks, do: GenServer.call(__MODULE__, :page_tasks)

  @doc """
  Saves the task of a page (`id`, `page`, `prompt`, `schedule`): a new one starts
  enabled, a changed one stays paused or running as it is.
  """
  def put_page_task(input), do: GenServer.call(__MODULE__, {:put_page_task, input})

  @doc "The timer records that start a flow."
  def flow_tasks, do: GenServer.call(__MODULE__, :flow_tasks)

  @doc """
  Saves the timer record of a flow's schedule trigger (`id`, `flow`:
  `%{"flowId", "nodeId"}`, `title`, `schedule`). Its run starts the flow
  (`HalC2.Flows.scheduled/2`); like a page's, it is seen on its flow and left
  out of `list/1` — unless the flow is a scheduled task, whose task's history
  and next run it is. Arming a schedule saves its record turned on; the flow
  going off turns the record off with it, and the record goes only with its
  node or flow.
  """
  def put_flow_task(input), do: GenServer.call(__MODULE__, {:put_flow_task, input})

  @doc "The task records saved before scheduled tasks were flows, for their move."
  def prompt_tasks, do: GenServer.call(__MODULE__, :prompt_tasks)

  @doc """
  Turns the saved task `id`'s record into its flow's timer record (`timer_id`,
  for the schedule node `node_id`), keeping its schedule, next run and history.
  """
  def migrated(id, timer_id, node_id),
    do: GenServer.call(__MODULE__, {:migrated, id, timer_id, node_id})

  @doc """
  Turns a flow's timer record off during boot pruning when its flow is off and
  unheld, unless the record is still marked `flowEnablePending` (an interrupted
  scheduled-task move whose flow could not yet be turned on). Checked here so a
  stale snapshot cannot turn a pending move off.
  """
  def prune_disable(id), do: GenServer.call(__MODULE__, {:prune_disable, id})

  @doc """
  Tells the watchers the task the flow `flow_id` is now (or that it is none):
  called as a flow changes, in the changer, so this process never reads a
  flow's stream. Without this process running there is nobody to tell.
  """
  def refresh_flow(flow_id) do
    if Process.whereis(__MODULE__),
      do: GenServer.call(__MODULE__, {:put_view, flow_id, watch_entry(flow_id)}),
      else: :ok
  catch
    :exit, _ -> :ok
  end

  @doc """
  Tells the watchers every task there is, as the MC starts. The snapshot
  is taken here, in the caller, and carries the view's generation from
  before it: a task saved while the snapshot was being taken bumps the
  generation (`refresh_flow/1`), the snapshot is answered `:stale`
  instead of overwriting the newer view, and a fresh one is taken.
  """
  def refresh_all, do: refresh_all(@max_refresh_attempts)

  defp refresh_all(0), do: :ok

  defp refresh_all(attempts) do
    if Process.whereis(__MODULE__) do
      generation = GenServer.call(__MODULE__, :view_generation)

      case GenServer.call(__MODULE__, {:refresh_view, generation, view_tasks(true)}) do
        :ok -> :ok
        :stale -> refresh_all(attempts - 1)
      end
    else
      :ok
    end
  catch
    :exit, _ -> :ok
  end

  @doc """
  Holds, lets go of, or deletes the page tasks of a Space by what became of their pages.
  Always `:ok`: what the Space decided stands, and a Space that did not answer is asked
  again on the next tick.
  """
  def reconcile_pages(space_id) do
    if Process.whereis(__MODULE__),
      do: GenServer.call(__MODULE__, {:reconcile_pages, space_id}),
      else: :ok
  catch
    :exit, _ -> :ok
  end

  def subscribe(pid, ref \\ nil), do: GenServer.call(__MODULE__, {:subscribe, pid, ref})
  def unsubscribe(pid, ref \\ nil), do: GenServer.cast(__MODULE__, {:unsubscribe, pid, ref})

  # --- the view over the flows ---------------------------------------------------
  # A flow is a scheduled task when it has a schedule trigger and a prompt-sending
  # node marked `scheduledTask`; the first of each, in reading order, is the
  # task's. Everything the task's shape needs is the flow's, its nodes', or its
  # timer record's.

  defp view_tasks(watch \\ false) do
    timers = timers_by_node()

    Flows.list()
    |> Enum.flat_map(fn flow ->
      case task_parts(flow, timers) do
        nil -> []
        parts -> [task_entry(parts, watch)]
      end
    end)
    |> Enum.sort_by(&{&1["createdAt"], &1["id"]}, :desc)
  end

  # A task as watchers hold it: the wire shape plus the schedule node its
  # timer is picked by in `merged_view/1`, which strips the key again.
  defp task_entry(parts, true),
    do: parts |> task_view() |> Map.put("_scheduleNodeId", parts.schedule["id"])

  defp task_entry(parts, false), do: task_view(parts)

  defp view_entry(id) do
    case task_parts(id) do
      nil -> nil
      parts -> task_view(parts)
    end
  end

  defp watch_entry(id) do
    case task_parts(id) do
      nil -> nil
      parts -> task_entry(parts, true)
    end
  end

  # The parts of the scheduled task the flow `id` is, or nil when it is none
  # (or when there are no streams to read a flow from, in a timer-only test).
  defp task_parts(id) when is_binary(id) do
    case Process.whereis(HalC2.Streams.Registry) && Flows.get(id) do
      nil -> nil
      flow -> task_parts(flow, timers_by_node())
    end
  end

  defp task_parts(_id), do: nil

  defp task_parts(flow, timers) do
    nodes = task_nodes(flow["id"])
    schedule = Enum.find(nodes, &(&1["type"] == "trigger.schedule"))
    send = send_node(nodes)

    if schedule && send && valid_task?(flow, schedule, send) do
      %{
        flow: flow,
        schedule: schedule,
        send: send,
        timer: timers[{flow["id"], schedule["id"]}]
      }
    end
  end

  # The flow's nodes in reading order, the first of each kind being the task's.
  defp task_nodes(flow_id) do
    Flows.graph(HalC2.Streams.state(Flows.stream_id(flow_id))).nodes
    |> Map.values()
    |> Enum.sort_by(&{&1["position"]["y"], &1["position"]["x"], &1["id"]})
  end

  defp send_node(nodes),
    do:
      Enum.find(
        nodes,
        &(&1["type"] == "agent.send" and (&1["config"] || %{})["scheduledTask"] == true)
      )

  # The thread the flow `flow_id`'s sending node names, read from the flow
  # itself: for a run whose scheduler's view does not have it yet.
  defp flow_thread(flow_id) do
    case flow_send_node(flow_id) do
      %{"config" => %{} = config} -> AgentSend.thread(config)
      _ -> nil
    end
  end

  defp flow_send_node(flow_id) do
    if Process.whereis(HalC2.Streams.Registry) && Flows.get(flow_id),
      do: send_node(task_nodes(flow_id)) || :none,
      else: :none
  end

  # Whether what the view would make of this flow is a task the contract
  # (`packages/contracts/src/scheduledTask.ts`) can hold: a non-empty title
  # and prompt, a project, and a schedule that reads as one. Edits through
  # `HalC2.Flows` refuse to save a node that breaks this
  # (`HalC2.Flows.Nodes.AgentSend.validate/1`); a flow that still breaks it
  # — saved before that, or written by nobody's editor — is left out of the
  # view instead of making the whole frame undecodable on every client.
  defp valid_task?(flow, schedule, send) do
    config = send["config"] || %{}

    filled?(flow["name"]) and filled?(config["prompt"]) and filled?(config["projectId"]) and
      readable_schedule?(HalC2.Flows.Nodes.Schedule.schedule(schedule["config"] || %{}))
  end

  # The read model's schedule, not the write floor: an interval an older MC
  # saved under a minute still lists (`HalC2.Flows.Nodes.Schedule`).
  defp readable_schedule?(%{"type" => "interval", "everyMs" => ms}),
    do: is_integer(ms) and ms > 0

  defp readable_schedule?(%{"type" => "fixed_time", "timeOfDay" => time}),
    do: time_of_day(time) != nil

  defp readable_schedule?(%{"type" => "once", "runAt" => run_at}),
    do: HalC2.Flows.Nodes.Schedule.run_at(run_at) != nil

  defp readable_schedule?(%{"type" => "webhook"}), do: true
  defp readable_schedule?(_schedule), do: false

  defp filled?(value), do: is_binary(value) and String.trim(value) != ""

  # Each schedule node has its own timer record, so the index is by the
  # node the record belongs to as well as its flow: a flow with two
  # schedules shows the task's own schedule's timer, not the other's.
  defp timers_by_node do
    if Process.whereis(__MODULE__) do
      Map.new(flow_tasks(), &{{&1["flow"]["flowId"], &1["flow"]["nodeId"]}, &1})
    else
      %{}
    end
  catch
    :exit, _ -> %{}
  end

  defp task_view(%{flow: flow, schedule: schedule, send: send, timer: timer}) do
    config = send["config"] || %{}
    shape = HalC2.Flows.Nodes.Schedule.schedule(schedule["config"] || %{})

    %{
      "id" => flow["id"],
      "title" => flow["name"],
      "prompt" => config["prompt"] || "",
      "enabled" => flow["enabled"] == true or turning_on?(timer),
      "schedule" => shape,
      "scheduleRevision" => schedule_revision(shape),
      "projectId" => config["projectId"],
      "threadId" => AgentSend.thread(config),
      "threadMode" => AgentSend.thread_mode(config),
      "workspaceStrategy" => config["workspaceStrategy"],
      "modelSelection" => config["modelSelection"],
      "runtimeMode" => config["runtimeMode"],
      "interactionMode" => config["interactionMode"],
      "createdBy" => config["createdBy"] || "user",
      "creationSource" => config["creationSource"] || "web",
      "createdAt" => flow["createdAt"],
      "updatedAt" => latest(flow["updatedAt"], timer && timer["updatedAt"]),
      "nextRunAt" => timer && timer["nextRunAt"],
      "lastRunAt" => timer && timer["lastRunAt"],
      "lastRunStatus" => (timer && timer["lastRunStatus"]) || "never",
      "lastRunError" => timer && timer["lastRunError"],
      "runCount" => (timer && timer["runCount"]) || 0
    }
    # Why a task that is on could not arm (its flow's Live did not start); the
    # poller starts it again each round and clears this once it does.
    |> then(
      &if(flow["triggerError"], do: Map.put(&1, "triggerError", flow["triggerError"]), else: &1)
    )
    |> put_maker(config)
    |> webhook_view()
    |> zoned()
  end

  # A daily time is the MC's local time, so it says which zone that is, as the zone is
  # called at the next run ("PDT", later "PST").
  defp zoned(%{"schedule" => %{"type" => "fixed_time"}} = view) do
    at =
      case DateTime.from_iso8601(view["nextRunAt"] || "") do
        {:ok, next, _} -> next
        _ -> now()
      end

    case Zone.short_name(at) do
      nil -> Map.delete(view, "timeZone")
      name -> Map.put(view, "timeZone", name)
    end
  end

  defp zoned(view), do: view

  # The thread whose agent made the task (`schedule_task`), which manages it from any project.
  defp put_maker(map, %{"createdByThreadId" => id}) when is_binary(id),
    do: Map.put(map, "createdByThreadId", id)

  defp put_maker(map, _source), do: map

  # Whether a webhook task's signature has its secret, which is write-only. The
  # URL is not in the view: its token authorizes runs, and the view reaches
  # read-only sessions and agents (`webhook_url/1` reveals it).
  defp webhook_view(%{"id" => id, "schedule" => %{"type" => "webhook"}} = view),
    do: Map.put(view, "webhook", %{"hasSecret" => is_binary(webhook_secrets(id)["secret"])})

  defp webhook_view(view), do: view

  # ISO times in one format sort as they read.
  defp latest(a, b) when is_binary(a) and is_binary(b), do: max(a, b)
  defp latest(a, _b), do: a

  # The task's timer record's id, the record made first when its flow was never
  # armed (a paused task runs by hand through its record, as every run does).
  defp ensure_timer(%{timer: %{"id" => id}}), do: id

  defp ensure_timer(%{flow: flow, schedule: schedule}) do
    id = Live.task_id(flow["id"], schedule["id"])

    put_flow_task(%{
      "id" => id,
      "title" => flow["name"],
      "flow" => %{"flowId" => flow["id"], "nodeId" => schedule["id"]},
      "schedule" => HalC2.Flows.Nodes.Schedule.schedule(schedule["config"] || %{})
    })

    unless flow["enabled"],
      do: GenServer.call(__MODULE__, {:set_enabled, id, false})

    id
  end

  # Saves the task `id` from an upsert's input: its flow (made or completed
  # first), its nodes' configs, and its on/off state.
  defp save_task(id, input, parts) do
    existing? = parts != nil
    parts = parts || make_task_flow(id, input)
    title = input["title"] || parts.flow["name"] || "Scheduled task"
    if title != parts.flow["name"], do: Flows.rename(id, title)

    if Map.has_key?(input, "schedule") do
      Flows.update_node(
        %{
          "flowId" => id,
          "nodeId" => parts.schedule["id"],
          "config" => Flows.schedule_config(input["schedule"])
        },
        webhook: true
      )
    end

    Flows.update_node(%{
      "flowId" => id,
      "nodeId" => parts.send["id"],
      "config" =>
        if(existing?,
          do: partial_send_config(input, parts.send["config"] || %{}, title),
          else: saved_send_config(input, parts.send["config"] || %{}, title)
        )
    })

    enabled =
      if is_boolean(input["enabled"]), do: input["enabled"], else: parts.flow["enabled"]

    if enabled != Flows.get(id)["enabled"], do: Flows.set_enabled(id, enabled)

    # A paused task still has its record (its history, and what a run by hand
    # goes through), made now when its flow was never armed. A flow deleted
    # while its save was in flight is simply not there any more.
    case task_parts(id) do
      nil -> error(@not_found, id)
      latest -> ensure_timer(latest) && :ok
    end
  end

  # The flow of a task being saved for the first time, completed when a flow
  # with its id is already there without being a task yet.
  defp make_task_flow(id, input) do
    flow =
      case Flows.get(id) do
        nil ->
          {:ok, flow} = Flows.create(input["title"] || "Scheduled task", id)
          flow

        flow ->
          flow
      end

    nodes = Flows.graph(HalC2.Streams.state(Flows.stream_id(id))).nodes

    schedule =
      Enum.find(Map.values(nodes), &(&1["type"] == "trigger.schedule")) ||
        add_task_node(id, "trigger.schedule", 0, Flows.schedule_config(input["schedule"]))

    send =
      Enum.find(
        Map.values(nodes),
        &(&1["type"] == "agent.send" and (&1["config"] || %{})["scheduledTask"] == true)
      ) || add_task_node(id, "agent.send", 300, saved_send_config(input, %{}, input["title"]))

    Flows.connect(%{
      "flowId" => id,
      "from" => %{"nodeId" => schedule["id"], "port" => "event"},
      "to" => %{"nodeId" => send["id"], "port" => "event"}
    })

    %{flow: flow, schedule: schedule, send: send, timer: timers_by_node()[{id, schedule["id"]}]}
  end

  defp add_task_node(flow_id, type, x, config) do
    {:ok, node} =
      Flows.add_node(
        %{
          "flowId" => flow_id,
          "type" => type,
          "position" => %{"x" => x, "y" => 0},
          "config" => config
        },
        webhook: true
      )

    node
  end

  # A save's full sending config over the node's: what the save carries
  # wins, the thread is `saved_thread/2`'s, and who made the task stays
  # unless the save says. The task's title is its new threads'. Used to
  # refuse a save up front (`refused_send/2`) and to write a new task's
  # node; a saved task's node gets `partial_send_config/3` instead.
  defp saved_send_config(input, existing, title) do
    carried = fn key -> if Map.has_key?(input, key), do: input[key], else: existing[key] end
    thread = saved_thread(input, existing)

    %{
      "scheduledTask" => true,
      "prompt" => carried.("prompt"),
      "projectId" => carried.("projectId"),
      "threadId" => thread,
      "threadMode" => saved_mode(input, existing, thread),
      "title" => title,
      "workspaceStrategy" => carried.("workspaceStrategy"),
      "modelSelection" => carried.("modelSelection"),
      "runtimeMode" => carried.("runtimeMode"),
      "interactionMode" => carried.("interactionMode"),
      "createdBy" => input["createdBy"] || existing["createdBy"] || "user",
      "creationSource" => input["creationSource"] || existing["creationSource"] || "web"
    }
    |> put_maker(input)
  end

  # What a save of a saved task sends its sending node: only the fields it
  # carries, so `HalC2.Flows.update_node/1` merges them into the node's
  # config as it stands when the write lands — a flow-editor edit since
  # this save read the task is not written back over with the read's
  # values, nor is the thread a one-thread task's first run bound since.
  # The thread is sent when the save changes it (nil, deleting the key,
  # unbinds), and so is the task's `title`; who made the task is sent
  # only when the save says.
  defp partial_send_config(input, existing, title) do
    carried = ~w(prompt projectId workspaceStrategy modelSelection runtimeMode interactionMode)
    thread = saved_thread(input, existing)
    mode = saved_mode(input, existing, thread)
    # Like the prompt, the mode goes only when this save changes it.
    destination =
      if Map.has_key?(input, "threadMode") or mode != existing["threadMode"],
        do: %{"threadMode" => mode},
        else: %{}

    destination =
      if keeps_thread?(input), do: destination, else: Map.put(destination, "threadId", thread)

    config =
      Enum.reduce(carried, Map.put(destination, "title", title), fn key, acc ->
        if Map.has_key?(input, key), do: Map.put(acc, key, input[key]), else: acc
      end)

    Enum.reduce(~w(createdBy creationSource), config, fn key, acc ->
      if input[key], do: Map.put(acc, key, input[key]), else: acc
    end)
  end

  # A save that says where runs go keeps the stored thread unless it names one,
  # clears it (`unbindThread`) or picks a new thread each run; a form opened before
  # a one-thread task's first run cannot unbind the thread that run made. An older
  # client's save says nothing of that, and one without a `threadId` unbinds.
  defp saved_thread(input, existing) do
    cond do
      is_binary(input["threadId"]) -> input["threadId"]
      keeps_thread?(input) -> existing["threadId"]
      true -> nil
    end
  end

  defp keeps_thread?(input) do
    not is_binary(input["threadId"]) and input["unbindThread"] != true and
      input["threadMode"] != "new_thread" and
      (Map.has_key?(input, "threadMode") or Map.has_key?(input, "unbindThread"))
  end

  # The save's mode, else the stored one: binding a task that started a thread each
  # run makes it continue the thread's conversation, and clearing a one-thread
  # task's thread (`unbindThread`) has its next run start the thread it keeps. An
  # older client's save without a thread makes the task start a thread each run.
  defp saved_mode(input, existing, thread) do
    stored = existing["threadMode"]

    cond do
      Map.has_key?(input, "threadMode") -> input["threadMode"]
      thread != nil -> if stored in [nil, "new_thread"], do: "continue", else: stored
      input["unbindThread"] == true or keeps_thread?(input) -> stored || "new_thread"
      true -> "new_thread"
    end
  end

  # --- server ------------------------------------------------------------------

  @impl true
  def init(nil) do
    # Runs are linked to this process; trapping exits keeps one that exits from taking
    # the scheduler down.
    Process.flag(:trap_exit, true)
    path = Path.join(HalC2.Paths.data_dir(), "scheduled-tasks.json")

    state = %{
      path: path,
      tasks: %{},
      # Why the file cannot be read or written, while it cannot, and whether the records
      # it held are in `tasks` yet: a file unreadable as the MC starts is taken in later.
      file_error: nil,
      loaded: false,
      runs: %{},
      watchers: %{},
      timer: nil,
      unsettled: MapSet.new(),
      silent: MapSet.new(),
      # The scheduled tasks as their flows shape them, told by whoever changes
      # a flow; empty until flows start and say (`refresh_all/0` in the boot).
      # The generation counts the changes to it, so a whole-view snapshot
      # taken before one of them is known stale when it is submitted.
      view: [],
      view_generation: 0,
      # Per timer record, when its recent webhook deliveries passed its checks and
      # when its recent ignored ones were logged: the rate limits, kept in memory.
      webhook_hits: %{},
      webhook_logged: %{},
      # The grouping windows whose request is on disk, those no task has any more among
      # them until the next save (`swept/1`).
      window_files: Windows.stored(),
      # Records this MC cannot read: never run, and kept as they are, but no longer
      # marked running, so a repaired one is not taken for a run still going.
      unreadable: []
    }

    {_, state} = checked(state)
    {:ok, if(state.unreadable == [], do: state, else: save(state)), {:continue, :pages}}
  end

  # A page trashed or deleted as the MC stopped is settled before anything can run, and
  # a run the stop cut off is shown as failed on its page.
  @impl true
  def handle_continue(:pages, state) do
    # The view is rebuilt in a process of its own (it reads flows' streams),
    # so a timer restarted without the flows tells watchers the tasks again;
    # the flows' boot does the same when the whole MC starts.
    if state.loaded, do: spawn(fn -> refresh_all() end), else: rejoin_flows()
    {:noreply, state |> reconcile(page_tasks(state)) |> changed()}
  end

  @impl true
  def handle_call(:prompt_tasks, _from, state),
    do: {:reply, state |> sorted() |> Enum.reject(&(&1["page"] || &1["flow"])), state}

  def handle_call({:migrated, id, timer_id, node_id}, _from, state) do
    state =
      case state.tasks[id] do
        nil ->
          state

        task ->
          # An enabled task's conversion leaves `flowEnablePending` on its
          # timer record until the flow is armed (`{:put_flow_task, _}`):
          # the move turns the flow on after this, and an MC that stops
          # between the two is finished by the next start's reconcile
          # (`HalC2.Flows.migrate_scheduled_tasks/0`) instead of the record
          # being turned off under a flow that was never turned on.
          pending = if task["enabled"] == true, do: %{"flowEnablePending" => true}, else: %{}

          records =
            if state.tasks[timer_id] do
              Map.update!(state.tasks, timer_id, &Map.merge(&1, pending))
            else
              timer =
                task
                |> Map.take(~w(title enabled schedule createdAt updatedAt nextRunAt lastRunAt
                     lastRunStatus lastRunError runCount createdBy))
                |> Map.merge(%{
                  "id" => timer_id,
                  "flow" => %{"flowId" => id, "nodeId" => node_id},
                  "threadId" => nil,
                  "creationSource" => "flow"
                })
                |> Map.merge(pending)

              Map.put(state.tasks, timer_id, aim(timer))
            end

          changed(%{state | tasks: Map.delete(records, id)})
      end

    {:reply, :ok, state}
  end

  def handle_call(:view_generation, _from, state),
    do: {:reply, state.view_generation, state}

  # A snapshot whose generation a `{:put_view, _, _}` has since bumped is
  # older than the view it would replace: applying it would drop the task
  # that change saved until the next change, so it is answered `:stale`
  # and retaken (`refresh_all/0`). One that matches is told only when it
  # changes what watchers hold, as a single task's change is. Flows take
  # one as they start, so the timer is aimed again: the records it held
  # back until then (`armed?/1`) are due now.
  def handle_call({:refresh_view, generation, tasks}, _from, state) do
    cond do
      generation != state.view_generation ->
        {:reply, :stale, state}

      tasks == state.view ->
        {:reply, :ok, schedule(state)}

      true ->
        changed = %{state | view: tasks, view_generation: generation + 1}
        if merged_view(changed) != merged_view(state), do: tell(changed)
        {:reply, :ok, schedule(changed)}
    end
  end

  def handle_call({:put_view, id, entry}, _from, state) do
    if entry == nil and not Enum.any?(state.view, &(&1["id"] == id)) do
      # A flow that is no task, and was none the view held: nothing to merge
      # or tell. The generation still moves: a snapshot taken before this
      # removal may carry the task (one deleted as the MC started, before
      # its entry first reached the view) and must be retaken, not applied.
      {:reply, :ok, %{state | view_generation: state.view_generation + 1}}
    else
      view =
        state.view
        |> Enum.reject(&(&1["id"] == id))
        |> Kernel.++(List.wrap(entry))
        |> Enum.sort_by(&{&1["createdAt"], &1["id"]}, :desc)

      # Every flow's change lands here; only one that changes the list is
      # told, and only one that changes the view stales a snapshot of it
      # being taken in a caller (`refresh_all/0`) — a removal the branch
      # above took stales one too, though the view it leaves is the same.
      changed =
        if view == state.view,
          do: state,
          else: %{state | view: view, view_generation: state.view_generation + 1}

      if merged_view(changed) != merged_view(state), do: tell(changed)
      {:reply, :ok, changed}
    end
  end

  def handle_call(:file_error, _from, state), do: {:reply, state.file_error, state}

  def handle_call(:changeable, _from, state) do
    state = rechecked(state)
    {:reply, if(state.file_error, do: error(state.file_error, nil), else: :ok), state}
  end

  def handle_call(:page_tasks, _from, state), do: {:reply, page_tasks(state), state}

  def handle_call(:flow_tasks, _from, state),
    do: {:reply, state |> sorted() |> Enum.filter(& &1["flow"]), state}

  def handle_call({:put_flow_task, input}, _from, state) do
    existing = state.tasks[input["id"]]

    if invalid_schedule?(input["schedule"]) and not legacy_rearm?(input, existing) do
      {:reply, error("The schedule is not valid.", input["id"]), state}
    else
      task =
        input
        |> Map.merge(%{"enabled" => true, "creationSource" => "flow"})
        |> build(existing, now())
        |> Map.put("flow", input["flow"])
        # Armed, so a migrated task's flow is on: its move is finished.
        |> Map.delete("flowEnablePending")

      state = state |> put(task) |> healed(task["id"]) |> changed()
      {:reply, {:ok, %{"task" => state.tasks[task["id"]]}}, state}
    end
  end

  def handle_call({:put_page_task, input}, _from, state) do
    state = rechecked(state)
    existing = state.tasks[input["id"]]

    cond do
      invalid_schedule?(input["schedule"]) ->
        {:reply, error("The schedule is not valid.", input["id"]), state}

      # A page's record has no URL to be called on; it updates on a timed schedule.
      webhook?(input["schedule"]) ->
        {:reply, error("A page updates on a timed schedule, not a webhook.", input["id"]), state}

      true ->
        enabled = if existing, do: existing["enabled"], else: true

        task =
          input
          |> Map.merge(%{"enabled" => enabled, "creationSource" => "space"})
          |> build(existing, now())
          |> Map.put("page", input["page"])

        next = state |> heard(task) |> put(task) |> healed(task["id"])
        kept(state, next, task["id"], %{"task" => next.tasks[task["id"]]})
    end
  end

  def handle_call({:start, id}, _from, state) do
    cond do
      state.tasks[id] == nil ->
        {:reply, not_found(state, id), state}

      running?(state, id) ->
        {:reply, error(@already_running, id), state}

      true ->
        state = state |> heard(state.tasks[id]) |> start_run(state.tasks[id], "manual", nil)
        {:reply, {:ok, %{"task" => state.tasks[id]}}, state}
    end
  end

  def handle_call({:reconcile_pages, space_id}, _from, state) do
    tasks = Enum.filter(page_tasks(state), &(&1["page"]["spaceId"] == space_id))
    {:reply, :ok, state |> reconcile(tasks) |> changed()}
  end

  def handle_call({:subscribe, pid, ref}, _from, state) do
    watchers = HalC2.Watchers.add(state.watchers, pid, ref)
    {:reply, {:ok, merged_view(state)}, %{state | watchers: watchers}}
  end

  # A flow's own record follows its flow, whose change is already saved: only a
  # page's, kept nowhere but in the file, waits until the file can be read and written.
  def handle_call({:delete, id}, _from, state) do
    state = if flow_record?(state, id), do: state, else: rechecked(state)

    case Map.pop(state.tasks, id) do
      {nil, _} ->
        {:reply, not_found(state, id), state}

      {_, tasks} ->
        # Its webhook request counts go with it: a task made again gets a new timer id.
        next = %{
          state
          | tasks: tasks,
            webhook_hits: Map.delete(state.webhook_hits, id),
            webhook_logged: Map.delete(state.webhook_logged, id)
        }

        kept(state, next, id, %{"id" => id}, &stop_runs(&1, id))
    end
  end

  def handle_call({:set_enabled, id, enabled}, _from, state) do
    state = if flow_record?(state, id), do: state, else: rechecked(state)

    case state.tasks[id] do
      nil ->
        {:reply, not_found(state, id), state}

      task ->
        apply_set_enabled(task, enabled, state)
    end
  end

  def handle_call({:prune_disable, id}, _from, state) do
    case state.tasks[id] do
      nil ->
        {:reply, error(@not_found, id), state}

      %{"enabled" => true, "flowEnablePending" => true} = task ->
        {:reply, {:ok, %{"task" => task}}, state}

      %{"enabled" => false} = task ->
        {:reply, {:ok, %{"task" => task}}, state}

      task ->
        apply_set_enabled(task, false, state)
    end
  end

  def handle_call({:deliver, id, info}, _from, state) do
    # Keys in a file that can be read again are taken in before this one is looked up.
    state = if (info.key || info.window) && state.file_error, do: rechecked(state), else: state
    at = now()
    ms = DateTime.to_unix(at, :millisecond)
    task = state.tasks[id]
    hits = recent(state.webhook_hits[id], ms)
    keys = recent_keys(task && task["webhookKeys"], ms)

    cond do
      task == nil ->
        {:reply, {:refused, 404, "Not found."}, state}

      not info.signed ->
        {:reply, {:refused, 401, "The signature did not match."},
         ignored(state, task, "rejected", "The signature did not match.", at)}

      info.filtered ->
        {state, delivery} = ignored_entry(state, task, "filtered", info.filtered, at)
        {:reply, {:ignored, "filtered", delivery}, state}

      not info.enabled ->
        {state, delivery} = ignored_entry(state, task, "paused", "The task is paused.", at)
        {:reply, {:ignored, "paused", delivery}, state}

      # The same switch that keeps timed tasks from firing (`handle_info(:tick)`).
      not Application.get_env(:hal_c2, :auto_actions, true) ->
        {state, delivery} = ignored_entry(state, task, "paused", @no_auto_actions, at)
        {:reply, {:ignored, "paused", delivery}, state}

      length(hits) >= @webhook_rate ->
        {:reply, {:refused, 429, "This task takes #{@webhook_rate} requests a minute."},
         ignored(state, task, "rateLimited", "Over #{@webhook_rate} requests a minute.", at)}

      info.key != nil and is_map_key(keys, info.key) ->
        state = put_in(state.webhook_hits[id], [ms | hits])

        {state, delivery} =
          ignored_entry(state, task, "duplicate", "Its duplicate request key was seen.", at)

        {:reply, {:ignored, "duplicate", delivery}, state}

      # A key is kept its whole week: a full store turns new keys away rather than
      # forgetting one early, which would let its request run twice.
      info.key != nil and map_size(keys) >= webhook_keys() ->
        state = put_in(state.webhook_hits[id], [ms | hits])
        message = "This task holds #{webhook_keys()} duplicate request keys. Send it again later."
        {:reply, {:refused, 429, message}, ignored(state, task, "rateLimited", message, at)}

      info.window != nil ->
        grouped(put_in(state.webhook_hits[id], [ms | hits]), task, info, keys, at)

      running?(state, id) ->
        state = put_in(state.webhook_hits[id], [ms | hits])
        message = "The task is still running its last request. Send it again later."
        {:reply, {:refused, 503, message}, ignored(state, task, "busy", message, at)}

      true ->
        delivery = HalC2.Environment.uuid4()

        keys = if info.key, do: Map.put(keys, info.key, ms), else: keys

        task =
          task
          |> Map.put("webhookKeys", keys)
          |> logged(delivery, "webhook", at)

        state = put_in(state.webhook_hits[id], [ms | hits])
        extras = %{prompt: info.prompt, delivery: delivery, key: info.key}
        started = start_run(state, task, "webhook", nil, extras)

        if running?(started, id),
          do: {:reply, {:accepted, delivery}, started},
          else:
            {:reply, {:refused, 500, @not_kept},
             announced(%{state | file_error: started.file_error})}
    end
  end

  def handle_call({:run_now, id}, from, state) do
    cond do
      state.tasks[id] == nil -> {:reply, not_found(state, id), state}
      running?(state, id) -> {:reply, error(@already_running, id), state}
      true -> {:noreply, start_run(state, state.tasks[id], "manual", from)}
    end
  end

  @impl true
  def handle_cast({:unsubscribe, pid, ref}, state) do
    watchers = HalC2.Watchers.remove(state.watchers, pid, ref)
    {:noreply, %{state | watchers: watchers}}
  end

  def handle_cast(:tell, state) do
    tell(state)
    {:noreply, state}
  end

  # How a run's prompt ended, when it did not complete (`run_ended/2`). A task still
  # running reads it as that run ends; one that ran since, or that already failed,
  # keeps what it shows.
  def handle_cast({:outcome, task_id, sent, reason}, state) do
    tasks =
      for task <- Map.values(state.tasks),
          task["id"] == task_id or get_in(task, ["flow", "flowId"]) == task_id,
          do: task

    state =
      Enum.reduce(tasks, state, fn task, state ->
        case Enum.find(state.runs, fn {_, run} -> run.id == task["id"] end) do
          {pid, run} ->
            if sent_since?(sent, run[:sent_after]),
              do: put_in(state, [Access.key(:runs), pid, :outcome], reason),
              else: state

          nil ->
            if task["lastRunStatus"] == "succeeded" and
                 sent_since?(sent, task["lastRunSentAfter"]),
               do:
                 state
                 |> put(
                   Map.merge(task, %{
                     "lastRunStatus" => "failed",
                     "lastRunError" => reason,
                     "updatedAt" => iso(now())
                   })
                 )
                 |> changed(),
               else: state
        end
      end)

    {:noreply, state}
  end

  @impl true
  def handle_info(:tick, state) do
    at = now()
    %{tasks: before, file_error: file_error} = state
    state = if file_error, do: save(state), else: state
    state = settle_unanswered(%{state | timer: nil, silent: MapSet.new()})

    state =
      state.tasks
      |> Map.values()
      |> Enum.filter(&due?(&1, at))
      |> Enum.reduce(state, fn task, state ->
        cond do
          running?(state, task["id"]) ->
            state

          not Application.get_env(:hal_c2, :auto_actions, true) ->
            put(state, Map.put(task, "nextRunAt", next_run(task["schedule"], at)))

          missed?(task, at) ->
            put(state, missed(task, at))

          true ->
            start_run(state, task, "scheduled", nil)
        end
      end)

    state = Enum.reduce(Map.keys(state.tasks), state, &close_window(&2, &1, at))

    # A tick that starts nothing (a due task still running) saves nothing, but writes what
    # a stream did not take before, and re-arms the timer.
    same? = state.tasks == before and state.file_error == file_error
    {:noreply, if(same?, do: state |> show_pages() |> schedule(), else: changed(state))}
  end

  # The flow took a window's run, so its key starts no other: the window is done with,
  # and its request goes.
  def handle_info({:run_taken, pid}, %{runs: runs} = state) when is_map_key(runs, pid) do
    %{id: id, window: window} = runs[pid]
    task = state.tasks[id]
    {:noreply, if(task, do: state |> put(Windows.drop(task, window)) |> save(), else: state)}
  end

  # The prompt a window's run is filled in from, as it was saved when the window closed.
  def handle_info({:run_prompt, pid, prompt}, %{runs: runs} = state) when is_map_key(runs, pid) do
    %{id: id, log: log} = runs[pid]
    shown = if String.length(prompt) > @logged_prompt, do: "…", else: ""
    entry = %{"prompt" => String.slice(prompt, 0, @logged_prompt) <> shown}

    {:noreply,
     case state.tasks[id] do
       nil -> state
       task -> put(state, update_delivery(task, log, &Map.merge(&1, entry)))
     end}
  end

  # A run finished: record it, and answer a waiting "run now".
  def handle_info({:run_done, pid, result}, %{runs: runs} = state) when is_map_key(runs, pid) do
    Process.demonitor(runs[pid].ref, [:flush])
    {state, _task} = complete(state, pid, result)
    {:noreply, changed(state)}
  end

  def handle_info({:DOWN, _ref, :process, pid, reason}, %{runs: runs} = state)
      when is_map_key(runs, pid) do
    # A run that dies because what it was waiting on stopped — the MC going
    # down around it, its flow's processes first — is the run the next start
    # would have found still running and marked in the same words.
    stopping? = match?(:shutdown, reason) or match?({:shutdown, _}, reason)

    message =
      if stopping?,
        do: @cut_off,
        else: "The run stopped: #{inspect(reason)}"

    trigger = runs[pid][:trigger]
    # A window's run its flow had not taken waits again: the next start runs it.
    untaken? = stopping? and untaken?(state, runs[pid])
    {state, task} = complete(state, pid, if(untaken?, do: :held, else: {:error, message}))

    # Its next run is aimed from now, but the MC may be down long past it: marked,
    # the next start aims it from there instead (`init/1`), as it would a run
    # still marked running.
    state =
      if stopping? and task != nil and trigger == "scheduled",
        do: put(state, Map.put(task, "cutShort", true)),
        else: state

    {:noreply, changed(state)}
  end

  # A run outlived its hour: stop it, interrupt the turn it was starting, and
  # record it like any other failed run (which also answers a waiting "run now").
  # A timeout for a run the table no longer holds falls through to the ignore
  # below, as a timer can fire as its run finishes.
  def handle_info({:run_timeout, pid}, %{runs: runs} = state) when is_map_key(runs, pid) do
    run = runs[pid]
    Process.demonitor(run.ref, [:flush])
    Process.exit(pid, :kill)
    interrupt_turn(pid, run)
    cancel_flow_run(pid, run)
    {state, _task} = complete(state, pid, {:error, "The run timed out."})
    {:noreply, changed(state)}
  end

  def handle_info({:DOWN, _ref, :process, pid, _}, state),
    do: {:noreply, %{state | watchers: Map.delete(state.watchers, pid)}}

  def handle_info(_other, state), do: {:noreply, state}

  # A scheduler updated in place by a release upgrade does not run `init/1` again, and one
  # from before runs were linked does not trap exits yet, nor is linked to the runs it
  # started then. A run that ended meanwhile is answered by its DOWN.
  @impl true
  def code_change(_old, state, _extra) do
    Process.flag(:trap_exit, true)

    # Runs from before runs were linked are linked now, and ones from before the
    # run cap get a timer of their own for the time they have left, so none is
    # left running for good nor given a fresh hour on top of the time it has
    # already had. They also gain the thread and message their cleanup needs:
    # the thread their task names, and the deterministic message id `fire/3`
    # built from their start. One limit: a pre-upgrade run of a task that
    # starts a new thread each run launched under an id nothing recorded, so
    # its thread cannot be recovered here — the run still times out, fails
    # its task and frees it to run again; only the orphan-thread interrupt
    # is skipped.
    runs =
      Map.new(state.runs, fn {pid, run} ->
        Process.link(pid)

        run =
          if run[:timer],
            do: run,
            else: Map.put(run, :timer, arm_timeout(pid, remaining_ms(run)))

        run =
          Map.put_new_lazy(run, :thread_id, fn ->
            state.tasks[run.id]["threadId"] || view_thread(state, state.tasks[run.id] || %{})
          end)

        run = Map.put_new_lazy(run, :message_id, fn -> message_id(run) end)
        {pid, run}
      end)

    state =
      state
      |> Map.put_new(:unsettled, MapSet.new())
      |> Map.put_new(:silent, MapSet.new())
      |> Map.put_new(:view, [])
      |> Map.put_new(:view_generation, 0)
      |> Map.put_new(:webhook_hits, %{})
      |> Map.put_new(:webhook_logged, %{})
      |> Map.put_new_lazy(:window_files, &Windows.stored/0)
      |> Map.put_new(:unreadable, [])
      |> Map.put_new(:file_error, nil)
      |> Map.put_new(:loaded, true)

    {:ok, %{state | runs: runs}}
  end

  # A delivery's message holds its request, which no crash log shows.
  @impl true
  def format_status(status) do
    Map.new(status, fn
      {:message, {:deliver, id, _info}} -> {:message, {:deliver, id}}
      kept -> kept
    end)
  end

  # --- runs --------------------------------------------------------------------

  # Starts a run, saved before it does anything. A webhook request whose duplicate key
  # cannot be saved starts none (`deliver/3`).
  # `extras` are a webhook run's: the prompt its request filled in, which goes to
  # the run and not the record, and the delivery and duplicate key it ran for, or the
  # grouping window (`start_window/3`), whose opening names the run.
  # A timed or manual run logs itself here (a webhook's delivery already did).
  defp start_run(state, task, trigger, from, extras \\ %{}) do
    at = now()
    delivery = extras[:delivery]
    log = if delivery, do: delivery, else: HalC2.Environment.uuid4()
    task = if delivery, do: task, else: logged(task, log, trigger, at)

    fire_key =
      "#{task["id"]}:#{DateTime.to_unix(extras[:opened] || at, :millisecond)}:#{trigger}" <>
        if(delivery, do: ":#{delivery}", else: "")

    running =
      task
      |> Map.delete("cutShort")
      |> Map.merge(%{"lastRunStatus" => "running", "updatedAt" => iso(at)})

    # The thread this run's prompt lands in, for a run stopped mid-send: a flow
    # run's own cleanup finds it on its run record, but a prompt sent in the
    # flow's place (a test's fake) is cleaned up here, in the thread the task
    # names — read from the view this process already keeps, not the flow's
    # stream. A record that writes a page has no thread. A prompt record an
    # upgrade left (it becomes a flow at the next start) is never fired (`due?/2`).
    thread_id =
      task["threadId"] || view_thread(state, task) ||
        if(!task["page"] and !task["flow"], do: HalC2.Environment.uuid4())

    run = %{
      id: task["id"],
      started: at,
      from: from,
      trigger: trigger,
      thread_id: thread_id,
      message_id: message_id(fire_key),
      # The threads' clock, not the schedule's: a prompt this run sends is made after
      # it, and one an earlier run sent before (`run_ended/2`).
      sent_after: HalC2.Orchestration.Entities.now(),
      flow: task["flow"],
      fire_key: fire_key,
      delivery: delivery,
      log: log,
      key: extras[:key],
      window: extras[:window],
      # What the record showed before the run, for a run flows were down for.
      before: %{"lastRunStatus" => task["lastRunStatus"], "updatedAt" => task["updatedAt"]}
    }

    state = state |> put(running) |> save()

    if run.key && state.file_error,
      do: state,
      else: state |> spawn_run(run, running, extras) |> announced()
  end

  # Linked, so a scheduler that dies takes its runs with it, and monitored, so a run
  # that exits fails its task.
  defp spawn_run(state, %{fire_key: fire_key, thread_id: thread_id} = run, task, extras) do
    parent = self()
    extras = Map.put(extras, :scheduler, parent)

    {pid, ref} =
      :erlang.spawn_opt(
        fn ->
          result =
            if waiting?(run.trigger, task, thread_id),
              do: :waiting,
              else: fire_run(task, extras, fire_key)

          send(parent, {:run_done, self(), result})
        end,
        [:link, :monitor]
      )

    run = Map.merge(run, %{ref: ref, timer: arm_timeout(pid)})
    Map.update!(state, :runs, &Map.put(&1, pid, run))
  end

  # A webhook run fills its prompt in from its request here, in the run, so a
  # request turned away never pays for it; a prompt over its size fails the run.
  defp fire_run(task, %{prompt: {template, request}} = extras, fire_key) do
    case Webhook.render(template, request) do
      {:ok, prompt} ->
        task =
          task
          |> Map.put("webhookPrompt", prompt)
          |> then(
            &if(is_binary(extras[:key]), do: Map.put(&1, "webhookKey", extras[:key]), else: &1)
          )

        fire(task, fire_key)

      {:error, _message} = failed ->
        failed
    end
  end

  # A window's run reads the prompt as it is saved now, and its request from the disk. A
  # run its flow took before the MC stopped is that run, and is not started again.
  defp fire_run(task, %{window: window, scheduler: scheduler}, fire_key) do
    flow_id = task["flow"]["flowId"]

    with :ok <- Flows.started(),
         nil <- Live.receipt(flow_id, "schedule:" <> fire_key),
         %{"config" => %{"prompt" => template}} <- flow_send_node(flow_id),
         _ = send(scheduler, {:run_prompt, self(), template}),
         %{} = request <- Windows.request(window),
         {:ok, prompt} <- Webhook.render(template, request) do
      task
      |> Map.put("webhookPrompt", prompt)
      |> fire(fire_key, {scheduler, {:run_taken, self()}})
    else
      {:error, :not_started} -> :held
      run_id when is_binary(run_id) -> {:error, @cut_off}
      {:error, _over_budget} -> :too_long
      nil -> {:error, "The request this run was for is no longer there."}
      _ -> {:error, @not_found}
    end
  end

  defp fire_run(task, _extras, fire_key), do: fire(task, fire_key)

  # Whether a scheduled run's thread still holds, queued, the prompt the task sent
  # it last (held or not, edited or not): the run then sends nothing, rather than
  # pile copies up behind a busy turn or a held queue (#2722). A copy the user
  # cancelled or steered with is no longer queued, so the next run sends again.
  # Only the timer's own runs wait: "Run now" and a webhook ask for this run.
  # A task that starts a thread each run names none here. Read in the run, never
  # the scheduler, so a slow thread stream holds up only this run; a read that
  # fails sends as before.
  defp waiting?("scheduled", task, thread_id) when is_binary(thread_id) do
    task_id = get_in(task, ["flow", "flowId"]) || task["id"]
    state = HalC2.Streams.state(thread_id)
    messages = HalC2.StreamState.get(state, "message")

    state
    |> HalC2.StreamState.list("run")
    |> Enum.any?(
      &(&1["status"] == "queued" and
          get_in(messages, [&1["userMessageId"], "scheduledTaskId"]) == task_id)
    )
  catch
    _kind, _reason -> false
  end

  # A flow's run whose thread the scheduler's view did not name — a scheduler
  # that restarted rebuilds its view in a process of its own, and a tick can
  # come first — reads it from the flow, or it would send a second copy.
  defp waiting?("scheduled", %{"flow" => %{"flowId" => flow_id}} = task, nil) do
    case flow_thread(flow_id) do
      thread_id when is_binary(thread_id) -> waiting?("scheduled", task, thread_id)
      _ -> false
    end
  catch
    _kind, _reason -> false
  end

  defp waiting?(_trigger, _task, _thread_id), do: false

  defp arm_timeout(pid, delay \\ nil),
    do: Process.send_after(self(), {:run_timeout, pid}, delay || run_timeout_ms())

  # The deterministic id of the message a run sends, from its fire key. A run
  # from before runs carried it rebuilds its key from its start.
  defp message_id(fire_key) when is_binary(fire_key), do: "scheduled-task-message:#{fire_key}"

  defp message_id(%{id: id, started: started} = run),
    do:
      message_id(
        "#{id}:#{DateTime.to_unix(started, :millisecond)}:#{run[:trigger] || "scheduled"}"
      )

  defp message_id(_run), do: nil

  # How much of its hour a run started at `run.started` has left. The cap
  # above means a host clock that moved backwards never extends a run past
  # its hour, matching the monotonic timer the normal path arms.
  defp remaining_ms(%{started: %DateTime{} = started}),
    do:
      (run_timeout_ms() - DateTime.diff(now(), started, :millisecond))
      |> max(0)
      |> min(run_timeout_ms())

  defp remaining_ms(_run), do: run_timeout_ms()

  @doc """
  How long a run gets to send its prompt; `:scheduled_tasks_run_timeout_ms`
  lets tests shorten the hour. The transports that wait on a manual run size
  their own deadlines from this.
  """
  def run_timeout_ms do
    case Application.get_env(:hal_c2, :scheduled_tasks_run_timeout_ms) do
      ms when is_integer(ms) and ms > 0 -> ms
      _ -> @run_timeout_ms
    end
  end

  @active_statuses ~w(preparing starting running waiting)

  # Cleans up exactly the run a timed-out run's own prompt started, in its
  # thread: interrupted while active, cancelled while queued, left alone when
  # the prompt never landed — never another turn in that thread. The cleanup
  # runs in a process of its own (one per timed-out run): the wedged thread
  # that stalled the run must not wedge the scheduler too, and waiting on that
  # thread's stream is what lets the lookup run after a dispatch that was
  # still in the stream's mailbox when its sender was killed commits, so the
  # late prompt is cleaned up instead of running unattended. It is bounded:
  # a stream that never answers gives the cleanup up after
  # `@cleanup_timeout_ms`, so one wedged stream leaks at most one cleanup for
  # that long, and a cleanup that fails or gives up is logged — a prompt
  # left running unattended leaves a trace.
  defp interrupt_turn(pid, run) do
    with thread_id when is_binary(thread_id) <- run[:thread_id],
         message_id when is_binary(message_id) <- run[:message_id] || message_id(run) do
      spawn(fn ->
        # The run process is dead before anyone decides its prompt's run is
        # undriven: while it lived, it alone would have begun that turn.
        outcome = bounded_cleanup(pid, fn -> clean_up_prompt(thread_id, message_id) end)

        case outcome do
          {:ok, :ok} ->
            :ok

          {:ok, {:error, reason}} ->
            Logger.warning(
              "scheduled run cleanup failed for thread #{thread_id} message #{message_id}: #{reason}"
            )

          {:exit, reason} ->
            Logger.warning(
              "scheduled run cleanup exited for thread #{thread_id} message #{message_id}: #{inspect(reason)}"
            )

          nil ->
            Logger.warning(
              "scheduled run cleanup gave up after #{@cleanup_timeout_ms} ms for thread #{thread_id} message #{message_id}"
            )

          :still_running ->
            Logger.warning(
              "scheduled run cleanup gave up waiting for its run to stop for thread #{thread_id} message #{message_id}"
            )
        end
      end)
    else
      _ -> :ok
    end
  end

  # Ends the flow run a stopped timer run was waiting on (its hour ran out, or its
  # record was deleted): cancelling it stops the turn its prompt started, through
  # the thread its sending node named on the run. A prompt a test's fake sent in
  # the flow's place never made a flow run, so its turn is cleaned up as a
  # prompt run's always was, in the thread the task names. In its own process,
  # bounded like `interrupt_turn/2`'s, for the same wedged-stream reasons; a
  # cleanup that fails or gives up is logged.
  defp cancel_flow_run(pid, run) do
    with %{"flowId" => flow_id} <- run[:flow],
         fire_key when is_binary(fire_key) <- run[:fire_key] do
      spawn(fn ->
        outcome = bounded_cleanup(pid, fn -> cancel_scheduled_run(flow_id, fire_key, run) end)

        case outcome do
          {:ok, :ok} ->
            :ok

          {:ok, {:error, reason}} ->
            Logger.warning("scheduled flow run cleanup failed for flow #{flow_id}: #{reason}")

          {:exit, reason} ->
            Logger.warning(
              "scheduled flow run cleanup exited for flow #{flow_id}: #{inspect(reason)}"
            )

          nil ->
            Logger.warning(
              "scheduled flow run cleanup gave up after #{@cleanup_timeout_ms} ms for flow #{flow_id}"
            )

          :still_running ->
            Logger.warning(
              "scheduled flow run cleanup gave up waiting for its run to stop for flow #{flow_id}"
            )
        end
      end)
    else
      _ -> :ok
    end
  end

  # A cleanup's outcome, as `Task.yield/2` answers it: `fun` runs bounded
  # in a task of its own, and only once `pid` — the run its caller just
  # killed — is dead. A killed run that is somehow still going after the
  # same bound answers `:still_running` and the cleanup does not run: the
  # waits here end, one way or the other.
  defp bounded_cleanup(pid, fun) do
    case await_dead(pid) do
      :timeout ->
        :still_running

      :ok ->
        cleanup =
          Task.async(fn ->
            try do
              fun.()
              :ok
            catch
              kind, reason when kind in [:exit, :throw, :error] ->
                {:error, Exception.format(kind, reason, __STACKTRACE__)}
            end
          end)

        Task.yield(cleanup, @cleanup_timeout_ms) || Task.shutdown(cleanup, :brutal_kill)
    end
  end

  defp await_dead(pid) do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, ^pid, _} -> :ok
    after
      @cleanup_timeout_ms -> :timeout
    end
  end

  defp cancel_scheduled_run(flow_id, fire_key, run) do
    state = HalC2.Streams.state(Flows.stream_id(flow_id))

    active =
      Enum.find(HalC2.StreamState.list(state, "flowRun"), fn flow_run ->
        flow_run["trigger"]["key"] == "schedule:" <> fire_key and
          flow_run["status"] in ~w(queued running waiting)
      end)

    if active do
      Flows.cancel_run(%{"flowId" => flow_id, "runId" => active["id"]})

      # A prompt the run sent into a thread that is not its own is cleaned up
      # by its message's id, exactly as a prompt run's was: cancelling the
      # flow run stops turns only on threads a node named as its own, and a
      # dispatch killed mid-flight can still land in its thread's stream
      # after its sender is gone (`clean_up_prompt/2` reads after it there).
      sends =
        for {_id, node} <- Flows.graph(state).nodes,
            node["type"] == "agent.send",
            (node["config"] || %{})["scheduledTask"] == true,
            do: node

      for node <- sends do
        thread_id =
          get_in(active, ["nodes", node["id"], "threadId"]) || run[:thread_id]

        if is_binary(thread_id),
          do: clean_up_prompt(thread_id, "flow-message:#{active["id"]}:#{node["id"]}")
      end
    end

    :ok
  end

  # The thread the task a timer record belongs to sends into, as the view this
  # process keeps last heard it; nil for a record that is no task's.
  defp view_thread(state, %{"flow" => %{"flowId" => id}}) do
    case Enum.find(state.view, &(&1["id"] == id)) do
      %{"threadId" => thread_id} -> thread_id
      _ -> nil
    end
  end

  defp view_thread(_state, _task), do: nil

  defp clean_up_prompt(thread_id, message_id) do
    case prompt_run(thread_id, message_id) do
      %{"id" => run_id, "status" => "queued"} ->
        _ =
          Orchestration.dispatch(%{
            "type" => "queued-run.cancel",
            "threadId" => thread_id,
            "runId" => run_id
          })

        # The cancel only takes a run that is still queued; one promoted
        # between the read above and the cancel is handled as active now.
        case prompt_run(thread_id, message_id) do
          %{"status" => status} when status in @active_statuses ->
            clean_up_prompt(thread_id, message_id)

          _ ->
            :ok
        end

      %{"id" => run_id, "status" => status} when status in @active_statuses ->
        _ =
          Orchestration.dispatch(%{
            "type" => "run.interrupt",
            "threadId" => thread_id,
            "runId" => run_id,
            "holdQueue" => false
          })

        # A run still only starting (or preparing) after that, with nothing
        # driving it, is one whose dispatch committed after its sender was
        # killed: `begin_turn` will never run for it, so end it here.
        case prompt_run(thread_id, message_id) do
          %{"id" => ^run_id, "status" => left} when left in ~w(starting preparing) ->
            unless HalC2.Orchestration.TurnWatch.driven?(run_id),
              do: HalC2.Orchestration.TurnWriter.abandon(thread_id, run_id, "interrupted", nil)

          _ ->
            :ok
        end

      _ ->
        :ok
    end
  end

  # The run whose user message is `message_id`, read inside the thread's
  # stream so the read is ordered after the (possibly wedged) dispatch that
  # created it, however long that stream takes to answer.
  defp prompt_run(thread_id, message_id) do
    HalC2.Streams.transact(thread_id, :thread, fn state ->
      run =
        state
        |> HalC2.StreamState.list("run")
        |> Enum.find(&(&1["userMessageId"] == message_id))

      {[], run}
    end)
  end

  # A deleted task's runs end with it, so a task created later under the same id does
  # not take the result of a run that was not its own. Killing a run mid-dispatch
  # has the timeout's late-commit hazard, so a deleted run's own prompt is
  # cleaned up the same way (`interrupt_turn/2`): a prompt that lands after
  # its sender was killed does not run, or sit undriven, for a deleted task.
  # That cleanup cannot tell landed-before from landed-after the kill, and
  # does not try: deleting a task during its run ends that run's turn too,
  # even one already running in its thread (pinned in
  # `features/settings/scheduled-tasks.feature`).
  defp stop_runs(state, id) do
    {gone, runs} = Enum.split_with(state.runs, fn {_, run} -> run.id == id end)

    for {pid, %{ref: ref, from: from} = run} <- gone do
      if run[:timer], do: Process.cancel_timer(run.timer)
      Process.demonitor(ref, [:flush])
      Process.exit(pid, :kill)
      interrupt_turn(pid, run)
      cancel_flow_run(pid, run)
      if from, do: GenServer.reply(from, error(@not_found, id))
    end

    %{state | runs: Map.new(runs)}
  end

  defp complete(state, pid, result) do
    # A completed run comes with the id of the flow's run it was.
    {result, run_id} =
      case result do
        {:ok, run_id} -> {:ok, run_id}
        result -> {result, nil}
      end

    {%{id: id, started: started, from: from} = run, runs} = Map.pop(state.runs, pid)
    if run[:timer], do: Process.cancel_timer(run.timer)
    state = %{state | runs: runs}
    # A webhook run is never held: its sender was answered, so one flows were
    # down for fails, and lets its duplicate key go so the sender's retry runs. A
    # window's is: its request is kept.
    held? =
      result == :held and is_map_key(run, :before) and
        (run[:trigger] not in ["manual", "webhook"] or run[:window] != nil)

    case state.tasks[id] do
      # Deleted while it ran.
      nil ->
        if from, do: GenServer.reply(from, error(@not_found, id))
        {state, nil}

      # Flows were down as a scheduled run went to start: it never began, so the
      # record is as it was and still due. Flows arm the timer again as they start
      # (`{:refresh_view, _, _}`), and it fires then.
      task when held? ->
        task =
          task
          |> Map.merge(run.before)
          |> unlogged(run[:log])
          |> Windows.wait_again(run[:window])

        {put(state, task), task}

      # Its last prompt still waits in the thread (`waiting?/3`): no run, so the
      # record is as it was, aimed at its next time, and the skip is logged.
      task when result == :waiting ->
        at = now()

        task =
          task
          |> Map.merge(run.before)
          |> Map.put("nextRunAt", if(task["enabled"], do: next_run(task["schedule"], at)))
          |> unlogged(run[:log])

        # Saved and told by the caller (`changed/1`), once, with the skip logged.
        {_, state, _} = skipped(put(state, task), task["id"], "busy", @still_queued, at)
        {state, state.tasks[id]}

      task ->
        task = if result == :held, do: release_key(task, run[:key]), else: task
        result = if result == :held, do: {:error, @flows_down}, else: result
        task = if result == :too_long, do: too_long(task, run[:log]), else: task
        result = if result == :too_long, do: {:error, @prompt_too_long}, else: result
        # Its prompt already ended without completing (`run_ended/2`).
        result = if result == :ok and run[:outcome], do: {:error, run.outcome}, else: result

        task =
          task
          |> finished(result, started, run[:trigger])
          |> delivered(run[:log] || run[:delivery], result)
          |> Map.put("lastRunSentAfter", run[:sent_after])
          |> Windows.drop(run[:window])

        answer = if run_id, do: %{"task" => task, "runId" => run_id}, else: %{"task" => task}
        if from, do: GenServer.reply(from, {:ok, answer})
        {put(state, task), task}
    end
  end

  # --- grouping windows --------------------------------------------------------

  # A delivery with a grouping key: into the window open for it, or a new one. Its request
  # is stored before the window that names it is, so a stop between the two leaves a
  # request the next save sweeps and never a window without one.
  defp grouped(state, task, %{window: {key, seconds, request}} = info, keys, at) do
    open = Windows.joinable(task, key)

    cond do
      state.file_error != nil ->
        {:reply, {:refused, 500, @not_kept}, state}

      # Its flow is on and its record is not yet: a window would be dropped as a paused task's.
      task["enabled"] != true ->
        message = "The task is still being turned on. Send it again later."
        {:reply, {:refused, 503, message}, ignored(state, task, "busy", message, at)}

      open == nil and length(Windows.waiting(task)) >= @webhook_windows ->
        message =
          "This task has #{@webhook_windows} groups of requests open. Send it again later."

        {:reply, {:refused, 429, message}, ignored(state, task, "rateLimited", message, at)}

      true ->
        window = open || Windows.new(key, seconds, at)
        window = Map.update!(window, "replayKeys", &(List.wrap(info.key) ++ &1))

        keys =
          if info.key, do: Map.put(keys, info.key, DateTime.to_unix(at, :millisecond)), else: keys

        task = task |> Map.put("webhookKeys", keys) |> Windows.put(window)

        if Windows.keep(window["id"], request) == :ok,
          do: state |> stored(window["id"]) |> grouped_reply(task, window, open != nil, at),
          else: {:reply, {:refused, 500, @not_kept}, state |> stored(window["id"]) |> save()}
    end
  end

  defp stored(state, id), do: Map.update!(state, :window_files, &MapSet.put(&1, id))

  # Answered once the window is on disk. One that cannot be saved is taken back, and its
  # sender told to send it again.
  defp grouped_reply(state, task, window, joined?, at) do
    next = put(state, task)

    {next, answer} =
      if joined? do
        into = %{"coalescedInto" => window["id"]}
        detail = "Grouped into the run of an earlier request."
        {_, next, delivery} = skipped(next, task["id"], "duplicate", detail, at, into)
        {next, {:ignored, "coalesced", delivery}}
      else
        {next, {:accepted, window["id"]}}
      end

    saved = save(next)

    if saved.file_error == nil,
      do: {:reply, answer, announced(saved)},
      else:
        {:reply, {:refused, 500, @not_kept},
         announced(swept(%{state | file_error: saved.file_error}))}
  end

  # Starts the run of the task's window that is due first. One at a time: the next waits
  # for it to end, as it does for any other run of the task.
  defp close_window(state, id, at) do
    task = state.tasks[id]

    due =
      if armed?(task) and not running?(state, id),
        do: Enum.filter(Windows.waiting(task), &before?(&1["closesAt"], at, 0)),
        else: []

    cond do
      due == [] ->
        state

      # Requests answered before the policy came start nothing either.
      blocked = Limits.switched_off("webhookTasks") ->
        put(state, turned_away(task, due, blocked))

      not Application.get_env(:hal_c2, :auto_actions, true) ->
        put(state, turned_away(task, due, @no_auto_actions))

      true ->
        start_window(state, task, hd(due))
    end
  end

  defp start_window(state, task, %{"id" => id} = window) do
    {:ok, opened, _} = DateTime.from_iso8601(window["openedAt"])
    task = task |> Windows.starting(window) |> logged(id, "webhook", opened)
    start_run(state, task, "webhook", nil, %{window: id, delivery: id, opened: opened})
  end

  defp untaken?(state, %{id: id, window: window}) when is_binary(window),
    do: match?(%{"id" => ^window}, Windows.started(state.tasks[id] || %{}))

  defp untaken?(_state, _run), do: false

  # A task switched off, or no longer a webhook, starts nothing for its open windows.
  defp settled(task) do
    why =
      cond do
        not webhook?(task["schedule"]) -> "The task stopped running on a webhook."
        task["enabled"] != true -> "The task was paused before this group of requests ran."
        true -> nil
      end

    if why, do: turned_away(task, Windows.waiting(task), why), else: task
  end

  # Drops the windows, saying why in the log, and lets go of their duplicate keys: those
  # requests ran nothing, so one sent again counts.
  defp turned_away(task, windows, why) do
    Enum.reduce(windows, task, fn window, task ->
      entry = ignored_entry(window["id"], window["openedAt"], "paused", why)

      task
      |> Windows.drop(window["id"])
      |> Map.update("webhookKeys", %{}, &Map.drop(&1, window["replayKeys"]))
      |> put_ignored(entry)
    end)
  end

  # The requests of windows no task has any more go. Until the records are read, any may.
  defp swept(%{loaded: false} = state), do: state

  defp swept(state),
    do: Map.update!(state, :window_files, &Windows.swept(&1, Map.values(state.tasks)))

  # --- the webhook log ---------------------------------------------------------

  defp recent(nil, _ms), do: []
  defp recent(times, ms), do: Enum.filter(times, &(ms - &1 < 60_000))

  defp recent_keys(%{} = keys, ms),
    do: Map.filter(keys, fn {_, seen} -> ms - seen < @webhook_key_ms end)

  defp recent_keys(_keys, _ms), do: %{}

  # How many duplicate keys a task holds; `:scheduled_tasks_webhook_keys` lowers it for
  # the property test, which cannot send 2000 requests.
  defp webhook_keys,
    do: Application.get_env(:hal_c2, :scheduled_tasks_webhook_keys, @webhook_keys)

  # How many runs a task's log keeps; `:scheduled_tasks_logged_runs` lowers it for
  # the property test, so a few commands fill it.
  defp logged_runs,
    do: Application.get_env(:hal_c2, :scheduled_tasks_logged_runs, @webhook_deliveries)

  defp release_key(task, nil), do: task
  defp release_key(task, key), do: Map.update(task, "webhookKeys", %{}, &Map.delete(&1, key))

  # The deliveries whose run a stopped MC cut short, failed as their run is.
  defp stopped_deliveries(%{"webhookDeliveries" => [_ | _] = deliveries} = task) do
    deliveries =
      Enum.map(deliveries, fn
        %{"status" => "running"} = entry ->
          Map.merge(entry, %{
            "status" => "failed",
            "error" => @cut_off
          })

        entry ->
          entry
      end)

    %{task | "webhookDeliveries" => Enum.take(deliveries, logged_runs())}
  end

  defp stopped_deliveries(task), do: task

  # A run that started, logged as running until it ends (`delivered/3`). The log is
  # cut to its cap only once the run is kept, so a run that never began
  # (`unlogged/2`) cannot push out the oldest one that did.
  defp logged(task, id, trigger, at) do
    entry = %{
      "id" => id,
      "receivedAt" => iso(at),
      "outcome" => "accepted",
      "trigger" => trigger,
      "detail" => nil,
      "status" => "running",
      "error" => nil
    }

    Map.put(task, "webhookDeliveries", [entry | task["webhookDeliveries"] || []])
  end

  # A run that never began (flows down, or its last prompt still queued) leaves no entry.
  defp unlogged(task, nil), do: task

  defp unlogged(task, id),
    do: Map.update(task, "webhookDeliveries", [], &Enum.reject(&1, fn e -> e["id"] == id end))

  defp delivered(task, nil, _result), do: task

  defp delivered(task, delivery, result) do
    task
    |> Map.update("webhookDeliveries", [], &Enum.take(&1, logged_runs()))
    |> update_delivery(delivery, fn entry ->
      case result do
        :ok -> %{entry | "status" => "succeeded"}
        {:error, message} -> %{entry | "status" => "failed", "error" => message}
      end
    end)
  end

  defp update_delivery(task, id, fun) do
    Map.update(task, "webhookDeliveries", [], fn entries ->
      Enum.map(entries, &if(&1["id"] == id, do: fun.(&1), else: &1))
    end)
  end

  # A window's run whose prompt came out too long sent nothing, so it is logged with the
  # requests turned away: however many there are, those that ran stay in the log.
  defp too_long(task, id) do
    entries = for %{"id" => ^id} = entry <- task["webhookDeliveries"] || [], do: entry

    Enum.reduce(entries, unlogged(task, id), fn entry, task ->
      put_ignored(task, Map.merge(entry, %{"status" => "failed", "error" => @prompt_too_long}))
    end)
  end

  # Logs a delivery the task turned away, saves it and tells watchers: an open
  # editor reads the task's log again on each telling, so it lists the entry as
  # it happens (#2849). At most 10 are logged a minute, which also bounds how often
  # a flood of turned-away requests tells; one past them tells nothing.
  defp ignored(state, task, outcome, detail, at),
    do: elem(ignored_entry(state, task, outcome, detail, at), 0)

  defp ignored_entry(state, task, outcome, detail, at) do
    case skipped(state, task["id"], outcome, detail, at) do
      {:logged, state, delivery} ->
        state = save(state)
        tell(state)
        {state, delivery}

      {:capped, state, delivery} ->
        {state, delivery}
    end
  end

  # Adds a turned-away entry to the task's log, kept apart from the runs so a flood
  # of them cannot push those out, unless 10 were logged this minute. Neither saves
  # nor tells; the caller does.
  defp skipped(state, id, outcome, detail, at, more \\ %{}) do
    ms = DateTime.to_unix(at, :millisecond)
    logged = recent(state.webhook_logged[id], ms)
    delivery = HalC2.Environment.uuid4()

    if length(logged) >= @webhook_ignored_rate do
      {:capped, state, delivery}
    else
      entry = delivery |> ignored_entry(iso(at), outcome, detail) |> Map.merge(more)

      state = %{
        put(state, put_ignored(state.tasks[id], entry))
        | webhook_logged: Map.put(state.webhook_logged, id, [ms | logged])
      }

      {:logged, state, delivery}
    end
  end

  defp ignored_entry(id, received_at, outcome, detail) do
    %{
      "id" => id,
      "receivedAt" => received_at,
      "outcome" => outcome,
      "detail" => detail,
      "status" => nil,
      "error" => nil
    }
  end

  defp put_ignored(task, entry),
    do: Map.update(task, "webhookIgnored", [entry], &Enum.take([entry | &1], @webhook_ignored))

  # A scheduled run aims the next one afresh; a run asked for by hand ("manual")
  # leaves the schedule where it was, so the pending run still fires when due.
  # A one-time task is aimed from the run's start: a run by hand that started
  # before its time does not use it up, and its own run does. A run that found
  # flows down never began, so it uses up no run: a one-time task keeps its time.
  defp finished(task, result, started, trigger \\ "scheduled") do
    at = now()
    from = if match?(%{"type" => "once"}, task["schedule"]), do: started, else: at

    next =
      cond do
        not task["enabled"] -> nil
        trigger == "manual" and task["nextRunAt"] != nil -> task["nextRunAt"]
        result == {:error, @flows_down} and task["nextRunAt"] != nil -> task["nextRunAt"]
        true -> next_run(task["schedule"], from)
      end

    Map.merge(task, %{
      "updatedAt" => iso(at),
      "lastRunAt" => iso(started),
      "lastRunStatus" => if(result == :ok, do: "succeeded", else: "failed"),
      "lastRunError" =>
        case result do
          :ok -> nil
          {:error, message} -> message
        end,
      "runCount" => (task["runCount"] || 0) + 1,
      "nextRunAt" => next
    })
  end

  # What a due record does: a page's writes its page, a flow's starts its flow
  # and waits out the run. A prompt is a flow's to send
  # (`HalC2.Flows.Nodes.AgentSend`), never this process's.
  defp fire(task, fire_key, tell \\ nil) do
    result =
      cond do
        # Tests fire into a fake of their own.
        fake = Application.get_env(:hal_c2, :scheduled_tasks_fire) ->
          fake.(task, fire_key)

        task["page"] ->
          HalC2.Space.Schedule.run(task)

        task["flow"] ->
          HalC2.Flows.scheduled(task, fire_key, tell)

        true ->
          {:error, "The scheduled task is still becoming a flow."}
      end

    case result do
      {:ok, run_id} when is_binary(run_id) -> {:ok, run_id}
      {:ok, _} -> :ok
      # Flows are down: the run never began (`complete/3` holds it).
      {:error, :not_started} -> :held
      {:error, %{"message" => message}} -> {:error, message}
      {:error, reason} when is_binary(reason) -> {:error, reason}
      other -> {:error, inspect(other)}
    end
  rescue
    exception -> {:error, Exception.message(exception)}
  end

  # --- tasks -------------------------------------------------------------------

  defp build(input, existing, at) do
    base =
      existing ||
        %{
          "id" => input["id"] || HalC2.Environment.uuid4(),
          "createdAt" => iso(at),
          "lastRunAt" => nil,
          "lastRunStatus" => "never",
          "lastRunError" => nil,
          "runCount" => 0
        }

    task =
      base
      |> Map.merge(
        Map.take(
          input,
          ~w(title prompt enabled schedule projectId workspaceStrategy modelSelection runtimeMode interactionMode)
        )
      )
      |> Map.merge(%{
        "threadId" => input["threadId"],
        "createdBy" => input["createdBy"] || base["createdBy"] || "user",
        "creationSource" => input["creationSource"] || base["creationSource"] || "web",
        "updatedAt" => iso(at)
      })

    # An unchanged schedule keeps its pending run; a new one is aimed afresh.
    keep =
      existing && existing["enabled"] && same_schedule?(existing["schedule"], task["schedule"])

    next =
      cond do
        not task["enabled"] -> nil
        keep && existing["nextRunAt"] -> existing["nextRunAt"]
        true -> next_run(task["schedule"], at)
      end

    Map.put(task, "nextRunAt", next)
  end

  # Whether two schedules fire at the same times: "9:00" is "09:00", and no weekdays
  # is every weekday.
  defp same_schedule?(%{"type" => "fixed_time"} = a, %{"type" => "fixed_time"} = b) do
    time_of_day(a["timeOfDay"]) != nil and
      time_of_day(a["timeOfDay"]) == time_of_day(b["timeOfDay"]) and
      weekday_key(a["weekdays"]) == weekday_key(b["weekdays"])
  end

  defp same_schedule?(%{"type" => "once"} = a, %{"type" => "once"} = b) do
    # Compared as instants: `Z` and `.000Z` differ in precision, not in time.
    with %DateTime{} = at <- HalC2.Flows.Nodes.Schedule.run_at(a["runAt"]),
         %DateTime{} = other <- HalC2.Flows.Nodes.Schedule.run_at(b["runAt"]) do
      DateTime.compare(at, other) == :eq
    else
      _ -> false
    end
  end

  defp same_schedule?(a, b), do: a == b

  defp weekday_key(weekdays) do
    case weekdays |> List.wrap() |> Enum.uniq() |> Enum.sort() do
      days when length(days) in [0, 7] -> :daily
      days -> days
    end
  end

  # Rearming a record an older MC saved under the minute floor, at the very
  # interval it was saved with, is not a new sub-minute schedule: it is
  # allowed, and `next_run/2` still aims it no sooner than a minute out. A
  # new record, or a changed interval, keeps the floor.
  defp legacy_rearm?(input, existing) do
    match?(
      %{"type" => "interval", "everyMs" => ms} when is_integer(ms) and ms > 0,
      input["schedule"]
    ) and
      existing != nil and
      same_schedule?(existing["schedule"], input["schedule"])
  end

  defp invalid_schedule?(%{"type" => "interval", "everyMs" => ms}),
    do: not (is_integer(ms) and ms >= @min_interval)

  defp invalid_schedule?(%{"type" => "fixed_time", "timeOfDay" => time}),
    do: time_of_day(time) == nil

  defp invalid_schedule?(%{"type" => "once", "runAt" => run_at}),
    do: HalC2.Flows.Nodes.Schedule.run_at(run_at) == nil

  defp invalid_schedule?(%{"type" => "webhook"} = schedule), do: Webhook.refused(schedule) != nil
  defp invalid_schedule?(_), do: true

  @doc false
  # The first run after `from` (a UTC `DateTime`), as an ISO string, or nil.
  def next_run(%{"type" => "interval", "everyMs" => ms}, from),
    do: from |> DateTime.add(max(ms, @min_interval), :millisecond) |> iso()

  def next_run(%{"type" => "fixed_time", "timeOfDay" => time} = schedule, from) do
    weekdays = MapSet.new(schedule["weekdays"] || [])

    local =
      from
      |> DateTime.to_naive()
      |> NaiveDateTime.to_erl()
      |> :calendar.universal_time_to_local_time()

    today = local |> NaiveDateTime.from_erl!() |> NaiveDateTime.to_date()

    with {hour, minute} <- time_of_day(time) do
      Enum.find_value(0..7, fn offset ->
        date = Date.add(today, offset)
        weekday = rem(Date.day_of_week(date), 7)

        with true <- MapSet.size(weekdays) == 0 or MapSet.member?(weekdays, weekday),
             [utc | _] <-
               :calendar.local_time_to_universal_time_dst({Date.to_erl(date), {hour, minute, 0}}),
             at = DateTime.from_naive!(NaiveDateTime.from_erl!(utc), "Etc/UTC"),
             :gt <- DateTime.compare(at, from) do
          iso(at)
        else
          _ -> nil
        end
      end)
    end
  end

  # A one-time run is its time until that has passed, then nothing.
  def next_run(%{"type" => "once", "runAt" => run_at}, from) do
    with %DateTime{} = at <- HalC2.Flows.Nodes.Schedule.run_at(run_at),
         :gt <- DateTime.compare(at, from) do
      iso(at)
    else
      _ -> nil
    end
  end

  def next_run(_schedule, _from), do: nil

  defp time_of_day(time) when is_binary(time) do
    case Regex.run(~r/^([01]?\d|2[0-3]):([0-5]\d)$/, String.trim(time)) do
      [_, hour, minute] -> {String.to_integer(hour), String.to_integer(minute)}
      _ -> nil
    end
  end

  defp time_of_day(_), do: nil

  # A prompt record saved before tasks were flows is due to become one, never
  # to fire: the flows' boot makes its flow before its slot can be aimed.
  defp due?(task, at), do: armed?(task) and before?(task["nextRunAt"], at, 0)

  # The timer starts before flows do, and flows can restart under it. A flow's record
  # waits while they are down rather than fire into a run that fails: flows arm the
  # timer again as they start, so a run missed meanwhile (a one-time run's only one)
  # still goes. One that saw them up and found them down as it started is held
  # (`complete/3`) and waits the same way.
  defp armed?(task),
    do:
      task["enabled"] and
        (task["page"] != nil or (task["flow"] != nil and HalC2.Flows.started() == :ok))

  defp missed?(%{"schedule" => %{"type" => "fixed_time"}} = task, at),
    do: before?(task["nextRunAt"], at, @missed_grace)

  defp missed?(_task, _at), do: false

  # A fixed-time slot the MC was down or asleep through is skipped, and shows as a
  # failed run that did not count (upstream #34815).
  defp missed(task, at),
    do:
      Map.merge(task, %{
        "nextRunAt" => next_run(task["schedule"], at),
        "lastRunStatus" => "failed",
        "lastRunError" =>
          "Skipped the missed fixed-time slot due at #{task["nextRunAt"]}: the server was stopped or asleep then.",
        "updatedAt" => iso(at)
      })

  # Whether a prompt made at `sent` came from a run that started at `since` or after.
  defp sent_since?(sent, since) when is_binary(sent) and is_binary(since) do
    with {:ok, sent, _} <- DateTime.from_iso8601(sent),
         {:ok, since, _} <- DateTime.from_iso8601(since) do
      DateTime.compare(sent, since) != :lt
    else
      _ -> false
    end
  end

  defp sent_since?(_sent, _since), do: false

  # Whether `iso` is at least `margin` ms before `at`.
  defp before?(nil, _at, _margin), do: false

  defp before?(iso, at, margin) do
    case DateTime.from_iso8601(iso) do
      {:ok, time, _} -> DateTime.diff(at, time, :millisecond) > margin - 1
      _ -> false
    end
  end

  defp running?(state, id), do: Enum.any?(state.runs, fn {_, run} -> run.id == id end)

  # A run the MC's stop cut short aimed its next run from the stop; one that
  # passed while the MC was down is aimed from the start instead.
  defp reaimed(%{"nextRunAt" => next} = task, at) when is_binary(next) do
    if before?(next, at, 0) and task["enabled"] == true,
      do: Map.put(task, "nextRunAt", next_run(task["schedule"], at)),
      else: task
  end

  defp reaimed(task, _at), do: task

  defp put(state, task),
    do: %{state | tasks: Map.put(state.tasks, task["id"], task |> settled() |> aim())}

  # A held task has no next run, whatever else just aimed it.
  defp aim(%{"held" => true} = task), do: Map.put(task, "nextRunAt", nil)
  defp aim(task), do: task

  defp sorted(state), do: state.tasks |> Map.values() |> Enum.sort_by(& &1["createdAt"])

  defp page_tasks(state), do: state |> sorted() |> Enum.filter(& &1["page"])

  # The tasks the watchers are told: each view entry with its timer record's next
  # run and history merged in, which move faster than flows are edited.
  defp merged_view(state) do
    timers =
      Map.new(
        Enum.filter(sorted(state), & &1["flow"]),
        &{{&1["flow"]["flowId"], &1["flow"]["nodeId"]}, &1}
      )

    Enum.map(state.view, fn entry ->
      record = state.tasks[entry["id"]]
      timer = timers[{entry["id"], entry["_scheduleNodeId"]}]
      entry = Map.delete(entry, "_scheduleNodeId")

      cond do
        # A task becoming its flow (`HalC2.Flows.migrate_scheduled_tasks/0`)
        # shows as it was saved, not as the flow half built.
        record && !record["flow"] && !record["page"] ->
          Map.merge(entry, Map.take(record, ["enabled" | @run_fields]))

        timer ->
          entry
          |> Map.merge(Map.take(timer, @run_fields))
          |> Map.put("updatedAt", latest(entry["updatedAt"], timer["updatedAt"]))
          |> Map.update!("enabled", &(&1 or turning_on?(timer)))
          |> paused_without_next_run()

        true ->
          entry
      end
      |> zoned()
      |> unsaved(state.file_error)
    end)
  end

  # A task while the saved ones cannot be read or written (`message` says why): shown where a
  # client shows why a task could not arm, unless its flow already says that.
  defp unsaved(task, message) when task == nil or message == nil, do: task
  defp unsaved(task, message), do: Map.put_new(task, "triggerError", message)

  # A paused task's flow is saved before its timer record is turned off with
  # it, so for a moment the record still holds a run the task will not make.
  defp paused_without_next_run(%{"enabled" => false} = task), do: Map.put(task, "nextRunAt", nil)
  defp paused_without_next_run(task), do: task

  defp apply_set_enabled(task, enabled, state) do
    at = now()

    task =
      Map.merge(task, %{
        "enabled" => enabled,
        "updatedAt" => iso(at),
        "nextRunAt" =>
          cond do
            not enabled -> nil
            # Enabling a task that is already on keeps its pending run.
            task["enabled"] and task["nextRunAt"] -> task["nextRunAt"]
            true -> next_run(task["schedule"], at)
          end
      })
      |> then(&if(enabled, do: &1, else: Map.delete(&1, "flowEnablePending")))

    kept(state, state |> heard(task) |> put(task), task["id"], %{"task" => task})
  end

  # Answers a change to record `id` that makes `state` into `next`. A flow's record
  # follows a flow already saved, so it is made even if the file cannot be written. Any
  # other is only in the file: it is refused then, and `state` stays. `after_save` is
  # what cannot be taken back.
  defp kept(state, next, id, reply, after_save \\ & &1) do
    saved = save(next)

    if saved.file_error == nil or flow_record?(state, id) do
      {:reply, {:ok, reply}, saved |> after_save.() |> announced()}
    else
      # Its page is shown again: a removal took the update off it first.
      state = Map.update(state, :shown, %{}, &Map.delete(&1, id))
      state = announced(%{state | file_error: saved.file_error})
      {:reply, error(state.file_error, id), state}
    end
  end

  # A converted record still marked is a move about to turn its flow on (and
  # one an MC stop cut in two is finished at the next start), so it shows on.
  defp turning_on?(%{"flowEnablePending" => true, "enabled" => true}), do: true
  defp turning_on?(_timer), do: false

  defp tell(state),
    do:
      HalC2.Watchers.notify(state.watchers, {:hal_c2_scheduled_tasks, node(), merged_view(state)})

  # Saves, tells watchers, shows page tasks on their pages, and re-arms the timer.
  defp changed(state), do: state |> save() |> announced()

  defp announced(state) do
    tell(state)
    state |> show_pages() |> schedule()
  end

  # Writes each page task that changed since it was last shown, and clears the page of
  # one that is gone. One the Space's stream refused stays unshown, for the next tick, and
  # one in a Space that did not answer waits for it without being asked.
  #
  # A file unreadable from the start leaves its pages without their tasks: each says so,
  # and is shown its task, or cleared of it, once the file is taken in.
  defp show_pages(%{loaded: false} = state) do
    {told, state} =
      by_space(state, space_ids(), & &1, fn [space] ->
        HalC2.Space.Schedule.show_unread(space, state.file_error)
      end)

    Map.update(state, :shown, told, &Map.merge(&1, told))
  end

  defp show_pages(state) do
    current = Map.new(page_tasks(state), &{&1["id"], {&1["page"], HalC2.Space.Schedule.view(&1)}})
    shown = Map.get(state, :shown, %{})

    cleared =
      for {id, {page, _}} <- shown, not is_map_key(current, id), into: %{}, do: {id, {page, nil}}

    pending =
      for {id, {page, _} = entry} <- Map.merge(cleared, current),
          shown[id] != entry,
          page["spaceId"] not in state.silent,
          do: {id, entry}

    {answered, state} =
      by_space(state, pending, fn {_id, {page, _view}} -> page["spaceId"] end, fn entries ->
        for {id, {page, view} = entry} <- entries,
            HalC2.Space.Schedule.show(page, view) == :ok,
            into: %{},
            do: {id, entry}
      end)

    kept =
      Enum.reduce(answered, shown, fn
        {id, {_page, nil}}, shown -> Map.delete(shown, id)
        {id, entry}, shown -> Map.put(shown, id, entry)
      end)

    Map.put(state, :shown, kept)
  end

  defp space_ids do
    HalC2.Space.ids()
  catch
    :exit, _ -> []
  end

  # Settles page tasks by what became of their pages. A page this MC cannot read just
  # now leaves its task as it is.
  defp reconcile(state, tasks) do
    {fates, state} =
      by_space(state, tasks, & &1["page"]["spaceId"], fn tasks ->
        Map.new(tasks, &{&1["id"], HalC2.Space.Schedule.fate(&1)})
      end)

    state =
      Enum.reduce(tasks, state, fn task, state ->
        case Map.get(fates, task["id"], :unknown) do
          :gone -> %{stop_runs(state, task["id"]) | tasks: Map.delete(state.tasks, task["id"])}
          :held -> put(state, Map.put(task, "held", true))
          :live -> put(state, let_go(task))
          :unknown -> state
        end
      end)

    # A held task has no next run to look again at its page, so this has to.
    unanswered = Enum.filter(tasks, &(Map.get(fates, &1["id"], :unknown) == :unknown))

    unsettled =
      state.unsettled
      |> MapSet.difference(MapSet.new(tasks, & &1["page"]["spaceId"]))
      |> MapSet.union(MapSet.new(unanswered, & &1["page"]["spaceId"]))

    %{state | unsettled: unsettled}
  end

  defp settle_unanswered(state) do
    if MapSet.size(state.unsettled) == 0 do
      state
    else
      tasks = Enum.filter(page_tasks(state), &(&1["page"]["spaceId"] in state.unsettled))
      reconcile(%{state | unsettled: MapSet.new()}, tasks)
    end
  end

  # A Space's stream waits as long as it must, and every task on this MC waits on this
  # process, so reading or writing streams gets one limit. Each Space works apart, so one
  # that does not answer loses only its own items, and goes `silent`: `show_pages/1` does
  # not wait on it again until a tick, a reconcile or `heard/2`. `fun` turns a Space's
  # items into a map; the result merges the maps of the Spaces that answered in time, with
  # the state that knows which did not.
  defp by_space(state, items, space_id, fun) do
    timeout = Application.get_env(:hal_c2, :scheduled_tasks_pages_timeout_ms, @pages_timeout_ms)

    {spaces, tasks} =
      items
      |> Enum.group_by(space_id)
      |> Enum.map(fn {space, items} -> {space, Task.async(fn -> fun.(items) end)} end)
      |> Enum.unzip()

    spaces
    |> Enum.zip(Task.yield_many(tasks, timeout))
    |> Enum.reduce({%{}, state}, fn {space, {task, result}}, {answered, state} ->
      case result || Task.shutdown(task, :brutal_kill) do
        {:ok, part} ->
          {Map.merge(answered, part), %{state | silent: MapSet.delete(state.silent, space)}}

        _ ->
          {answered, %{state | silent: MapSet.put(state.silent, space)}}
      end
    end)
  end

  # Whoever changes a page's task has just read the page from its stream, so it answers.
  defp heard(state, %{"page" => %{"spaceId" => space}}),
    do: %{state | silent: MapSet.delete(state.silent, space)}

  defp heard(state, _task), do: state

  defp let_go(%{"held" => true} = task) do
    task
    |> Map.delete("held")
    |> Map.put("nextRunAt", if(task["enabled"], do: next_run(task["schedule"], now())))
  end

  defp let_go(task), do: task

  defp schedule(state) do
    if state.timer, do: Process.cancel_timer(state.timer)
    at = now()

    delay =
      state.tasks
      |> Map.values()
      |> Enum.filter(&(armed?(&1) and not running?(state, &1["id"])))
      |> Enum.flat_map(
        &[&1["nextRunAt"] | Enum.map(Windows.waiting(&1), fn w -> w["closesAt"] end)]
      )
      |> Enum.flat_map(fn due ->
        case due && DateTime.from_iso8601(due) do
          {:ok, time, _} -> [max(DateTime.diff(time, at, :millisecond), 0)]
          _ -> []
        end
      end)
      |> Enum.min(fn -> @max_sleep end)
      |> min(@max_sleep)

    %{state | timer: Process.send_after(self(), :tick, delay)}
  end

  # --- the file ----------------------------------------------------------------

  # The records the file holds. One that is not there, or is empty, holds none.
  defp read(path) do
    with {:ok, text} <- File.read(path),
         false <- String.trim(text) == "",
         {:ok, tasks} when is_list(tasks) <- JSON.decode(text) do
      {:ok, Enum.filter(tasks, &is_map/1)}
    else
      {:error, :enoent} -> {:ok, []}
      true -> {:ok, []}
      {:error, reason} when is_atom(reason) -> {:error, "#{:file.format_error(reason)}"}
      _ -> {:error, "it is not a list of tasks in JSON"}
    end
  end

  # Reads the file: `:ok` with its records taken in if they never were, or `:error`
  # with why it cannot be read.
  defp checked(state) do
    case read(state.path) do
      {:ok, records} ->
        # Unreadable since this process started: flows went on without its records.
        if state.file_error && !state.loaded, do: rejoin_flows()
        {:ok, if(state.loaded, do: state, else: adopted(state, records))}

      {:error, reason} ->
        {:error,
         failing(
           state,
           "HAL-C2 could not read #{state.path} (#{reason}), so changes to scheduled tasks are not saved. " <>
             "Fix the file, or move it elsewhere to start without the tasks in it."
         )}
    end
  end

  # Logged once for each reason, however often it is met again.
  defp failing(state, message) do
    if message != state.file_error, do: Logger.error(message)
    %{state | file_error: message}
  end

  # The file looked at again for a user's change, and saved if it could not be last,
  # telling the watchers if that changed.
  defp rechecked(state) do
    now = if state.file_error, do: save(state), else: elem(checked(state), 1)
    if now.file_error == state.file_error, do: now, else: announced(now)
  end

  # Takes in the file's records under those already armed, which keep their schedule
  # and what they ran. Their pages may have gone meanwhile: the next tick asks.
  defp adopted(state, records) do
    {stored, unreadable} = Enum.split_with(records, &readable?/1)
    stored = Map.new(stored, &{&1["id"], recovered(&1)})

    spaces = for {_, %{"page" => page}} when is_map(page) <- stored, do: page["spaceId"]

    state = %{
      state
      | tasks: Map.merge(stored, state.tasks, fn _, old, armed -> with_history(armed, old) end),
        unreadable: Enum.map(unreadable, &released/1),
        unsettled: MapSet.union(state.unsettled, MapSet.new(spaces)),
        loaded: true
    }

    state = Enum.reduce(Map.values(state.tasks), state, &put(&2, &1))
    Enum.reduce(Map.keys(state.tasks), state, &healed(&2, &1))
  end

  # A record as the MC starts: a run it was in the middle of when it stopped did not
  # finish. A window's that its flow may not have taken is started again, which finds out
  # (`fire_run/3`).
  defp recovered(%{"lastRunStatus" => "running"} = task) do
    case Windows.started(task) do
      nil -> task |> stopped_deliveries() |> finished({:error, @cut_off}, now())
      %{"id" => id} -> task |> Windows.wait_again(id) |> unlogged(id)
    end
  end

  defp recovered(%{"cutShort" => cut} = task) when cut not in [nil, false],
    do: task |> Map.delete("cutShort") |> reaimed(now())

  defp recovered(task), do: task

  # The freshly armed record `armed` with the history of the one saved before it,
  # and its pending run if the schedule is the same and no run came due since: one that
  # was skipped (`waiting?/3`) leaves no last run, only its entry in the log. A
  # request turned away is logged there too, but only while the schedule is a webhook
  # (`webhook/2`), which has no next run, and a change of schedule aims the task afresh.
  defp with_history(armed, saved) do
    ran? = armed["lastRunStatus"] != "never"
    last = if ran?, do: [], else: ~w(lastRunAt lastRunStatus lastRunError lastRunSentAfter)

    skipped? = armed["webhookIgnored"] not in [nil, []]

    pending? =
      not ran? and not skipped? and armed["enabled"] and saved["enabled"] == true and
        saved["nextRunAt"] != nil and
        same_schedule?(saved["schedule"], armed["schedule"])

    armed =
      armed
      |> Map.merge(Map.take(saved, ["createdAt" | last]))
      |> Map.put("runCount", (armed["runCount"] || 0) + (saved["runCount"] || 0))
      |> then(&if(pending?, do: Map.put(&1, "nextRunAt", saved["nextRunAt"]), else: &1))

    armed =
      if saved["webhookKeys"],
        do:
          Map.update(
            armed,
            "webhookKeys",
            saved["webhookKeys"],
            &Map.merge(saved["webhookKeys"], &1 || %{})
          ),
        else: armed

    windows = (armed["webhookWindows"] || []) ++ (saved["webhookWindows"] || [])
    armed = if windows == [], do: armed, else: Map.put(armed, "webhookWindows", windows)

    for {log, cap} <- [{"webhookDeliveries", logged_runs()}, {"webhookIgnored", @webhook_ignored}],
        saved[log] not in [nil, []],
        reduce: armed do
      armed -> Map.put(armed, log, Enum.take((armed[log] || []) ++ saved[log], cap))
    end
  end

  # Once task `id` has a record again, the unreadable one it had goes, leaving it the
  # run count and last run that could still be read.
  defp healed(state, id) do
    {replaced, unreadable} = Enum.split_with(state.unreadable, &(&1["id"] == id))

    Enum.reduce(replaced, %{state | unreadable: unreadable}, fn record, state ->
      update_in(state.tasks[id], &with_history(&1, readable_history(record)))
    end)
  end

  defp readable_history(record) do
    count = record["runCount"]
    at = record["lastRunAt"]
    error = record["lastRunError"]
    sent = record["lastRunSentAfter"]

    last =
      if record["lastRunStatus"] in ~w(succeeded failed) and (at == nil or iso?(at)),
        do: %{
          "lastRunAt" => at,
          "lastRunStatus" => record["lastRunStatus"],
          "lastRunError" => if(is_binary(error), do: error),
          "lastRunSentAfter" => if(iso?(sent), do: sent)
        },
        else: %{}

    if is_integer(count) and count >= 0, do: Map.put(last, "runCount", count), else: last
  end

  defp iso?(text), do: is_binary(text) and match?({:ok, _, _}, DateTime.from_iso8601(text))

  # Arms the flows that are on again and settles what the records taken in name, as
  # the MC's start would have; when flows have yet to start, their start does it. In
  # a process of its own, as it reads the flows' streams and calls this one.
  defp rejoin_flows do
    spawn(fn ->
      if Flows.started() == :ok do
        Flows.boot()
        for flow <- Flows.list(), flow["enabled"], do: Live.rearm(flow["id"])
      end
    end)
  end

  defp flow_record?(state, id), do: match?(%{"flow" => %{}}, state.tasks[id])

  # A task not among those held, which while the file cannot be read may be in it.
  defp not_found(state, id), do: error(unread(state) || @not_found, id)

  defp unread(state), do: if(!state.loaded, do: state.file_error)

  # A record whose fields the scheduler cannot work with: hand-edited, or written by
  # a broken build. One such record must not take the others down with it.
  defp readable?(task) do
    is_binary(task["id"]) and is_boolean(task["enabled"]) and is_map(task["schedule"]) and
      Enum.all?(~w(nextRunAt lastRunStatus threadId), &(task[&1] == nil or is_binary(task[&1]))) and
      (task["runCount"] == nil or is_integer(task["runCount"])) and
      (task["flow"] == nil or
         (is_map(task["flow"]) and is_binary(task["flow"]["flowId"]) and
            is_binary(task["flow"]["nodeId"]))) and
      (task["page"] == nil or is_map(task["page"])) and
      Enum.all?(~w(webhookDeliveries webhookIgnored), &list_of_maps?(task[&1])) and
      Windows.readable?(task["webhookWindows"]) and
      (task["webhookKeys"] == nil or is_map(task["webhookKeys"]))
  end

  defp list_of_maps?(nil), do: true
  defp list_of_maps?(list) when is_list(list), do: Enum.all?(list, &is_map/1)
  defp list_of_maps?(_), do: false

  defp released(%{"lastRunStatus" => "running"} = task),
    do:
      Map.merge(task, %{
        "lastRunStatus" => "failed",
        "lastRunError" => @cut_off
      })

  defp released(task), do: task

  # The readable records, then each unreadable one that no readable record has
  # replaced (`healed/2`). Nothing is written over a file that cannot be read.
  # What was last saved stays whole when a write fails; the next save tries again.
  defp save(state) do
    case checked(state) do
      {:ok, state} ->
        state |> written(write(state.path, sorted(state) ++ state.unreadable)) |> swept()

      {:error, state} ->
        state
    end
  end

  defp written(state, :ok) do
    if state.file_error, do: Logger.info("#{state.path} is saved again")
    %{state | file_error: nil}
  end

  defp written(state, {:error, reason}) do
    failing(
      state,
      "HAL-C2 could not write #{state.path} (#{:file.format_error(reason)}), so changes to scheduled tasks are not saved. " <>
        "Check that its folder can be written to and that the disk is not full."
    )
  end

  defp write(path, tasks) do
    tmp = path <> ".tmp"

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(tmp, JSON.encode!(tasks)),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      error ->
        File.rm(tmp)
        error
    end
  end

  defp error(message, id),
    do:
      {:error,
       %{"_tag" => "ScheduledTaskError", "message" => message}
       |> then(&if(id, do: Map.put(&1, "taskId", id), else: &1))}

  # The time runs are aimed and fired by; `:scheduled_tasks_clock` (a zero-arity
  # function returning a UTC `DateTime`) lets tests move it.
  defp now do
    clock = Application.get_env(:hal_c2, :scheduled_tasks_clock) || (&DateTime.utc_now/0)
    clock.() |> DateTime.truncate(:millisecond)
  end

  # Millisecond precision like `Date#toISOString`, whatever the source.
  defp iso(%DateTime{microsecond: {us, _}} = at),
    do: DateTime.to_iso8601(%{at | microsecond: {div(us, 1000) * 1000, 3}})
end
