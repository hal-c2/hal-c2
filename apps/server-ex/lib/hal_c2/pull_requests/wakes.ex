defmodule HalC2.PullRequests.Wakes do
  @moduledoc """
  Wakes a thread's agent when a pull request it owns needs attention, the way a
  delegated task's result does (`HalC2.Orchestration.Delegation`): a `message.dispatch`
  from the server with a `notification`, which the timeline shows in place of its text
  and which starts a turn.

  A thread owns the links it shows while it is neither settled nor archived. A
  delegated task's child owns them only while it works on its task: once it is quiet
  its task ends and its links pass to its caller with what it heard of them
  (`HalC2.Orchestration.Delegation.hand_over_pull_requests/1`, which a check also
  calls, so a handover cut short completes), so it is not woken beside whoever took
  the work over. Each link
  remembers what the thread was last told of it (`heard`); a snapshot from
  `HalC2.PullRequests.Sync` that differs from it in a way worth acting on is news
  (`changes/2`). A link's first snapshot is its baseline. A settled or archived thread
  hears nothing, and what it heard stays as it was, so bringing it back tells it what
  changed meanwhile in one message. The user can turn the wakes off for the whole MC
  (the `pullRequestWakesEnabled` setting, read for every thread checked
  through `HalC2.Settings.try_get/0`): while off, a check hears as a settled
  thread's does — a new link's baseline only, the news itself not marked
  heard — so turning them back on delivers what changed in one message (this
  process watches settings and sweeps then). Between restarts of the settings
  process its heir keeps the last settings published, which this process reads
  as usual. With no settings at all (no table) the read reports `:unavailable`
  and this process holds what it last heard and wakes nothing; `HalC2.Settings`
  keeps its watchers across restarts (`HalC2.Heir`) and pushes the document it
  reads on start, which sweeps any held news once settings are back and wakes
  are on, so nothing is lost. Each link's host plugin (`HalC2.PullRequests.host_plugin_on?/1`) gates
  it the same way, link by link: while that host's bundled plugin is off, the
  link's news — news recorded before it was turned off included — wakes nothing
  and is not marked heard; the link and its subscription stay. This process
  follows the plugin host and sweeps once such a plugin runs again, which tells
  it. Sync is not gated by the wakes switch: links stay fresh for the UI, and a
  delegated child's handover still runs. A host whose plugin is off answers no
  summaries, so its links are not synced then
  (`HalC2.PullRequests.summaries/1`); this gate is what stops the news synced
  before it went off.
  Unlinking drops the link and what it heard.
  The user's Stop ends the watches until the thread's next run (`stopped?/2`): it hears
  nothing meanwhile, as a settled one does. So does a thread whose provider is at its
  usage limit (`HalC2.Orchestration.LimitRecovery.spent?/2`), which is checked again at the
  reset.
  A link's `notify` (`subscribed/1`) names the kinds of news that wake its thread;
  news of another kind is heard without telling, so subscribing again later does
  not bring it back.

  News is delivered only when the thread is idle: while it has a run working or
  queued, nothing new is marked heard, so everything that lands meanwhile shares the
  one wake its run's end brings. The message and the new `heard` commit in one
  transaction, so a restart neither loses nor repeats news. A thread that settles on
  its own once its pull requests are done (`HalC2.Orchestration.Settlement`) takes
  the news as heard and is left to settle instead of being woken; a close it is
  subscribed to is told first (`untold_close?/2`), and the thread settles after.

  A watch the host kept refusing (the link's `accessRefused`, from
  `HalC2.PullRequests.Sync`) is told once, as `:refused`, to a thread subscribed to
  any of its news, which is told to watch it again only if it is still open; that
  holds for a pull request never read too, whose snapshot stays null.

  Two more things end a watch, each told as it does. A merge or a close told to the
  thread: comments and reviews posted after it are heard without telling, until the pull
  request is open again or the thread subscribes again. One that was merged or closed when
  the thread began to watch it told nothing, so its comments still wake. And ten wakes in a
  row that brought nothing but comments: the tenth says so (`:only_comments`), and the link
  wakes for nothing until the thread subscribes again. Both ends are marks in `heard`, never
  a change to `notify`: a release that does not know them goes on waking.

  Each sidebar row whose links may hold something to hear is checked, and every
  thread once at start. `sweep/0` checks every thread now and returns when it is done.
  While a sync pass writes one host's links (`hold/0` to `release/0`), rows are held
  and checked once it is done, so pull requests changed in one pass share one wake
  rather than waking with whichever was written before a row went out (upstream
  #35109).
  """

  use GenServer

  require Logger

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Orchestration.{ContinuationRetry, Delegation, LimitRecovery, Settlement}
  alias HalC2.Projection.JS
  alias HalC2.Projection.PullRequests, as: Links

  @busy ~w(preparing starting running waiting queued)
  # A month: longer than any limit's window, within what a timer takes.
  @longest_timer 30 * 24 * 60 * 60_000
  # The wakes in a row with nothing but comments that end a watch.
  @comment_wakes 10
  @comment_marks ~w(commentWakes onlyComments)

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Checks every thread now."
  def sweep, do: GenServer.call(__MODULE__, :sweep, :infinity)

  @doc """
  Holds row checks until the caller calls `release/0` or exits: a sync pass about to
  write several links. Does nothing while this process is not running.
  """
  def hold, do: GenServer.cast(__MODULE__, {:hold, self()})

  @doc "Ends the caller's `hold/0`; the rows held meanwhile are checked now."
  def release, do: GenServer.cast(__MODULE__, {:release, self()})

  @impl true
  def init(_opts) do
    :ok = HalC2.Shell.subscribe(self())
    :ok = HalC2.Settings.watch(self())
    # What the wakes were last known to be, so a settings change sweeps only
    # for an off-to-on turn (or from not knowing, when one may have been
    # missed or rows were held while Settings was down), never for an
    # unrelated write while they are on.
    {:ok, %{wakes_enabled: known_wakes(), holds: %{}, hosts: MapSet.new()}, {:continue, :sweep}}
  end

  # Before the settings watch was kept in Settings itself, older releases held
  # either nil or a monitor of `HalC2.Settings` (`:settings`). Settings may
  # be suspended for the same upgrade, so watching a release that never
  # watched waits for the next message (`HalC2.ProviderUsageLimits.code_change/3`).
  @impl true
  def code_change(_old_vsn, nil, _extra) do
    send(self(), :watch_settings)
    send(self(), :watch_plugins)
    {:ok, %{wakes_enabled: nil, holds: %{}, hosts: MapSet.new()}}
  end

  def code_change(_old_vsn, state, _extra) do
    {monitor, state} = Map.pop(state, :settings)
    if is_reference(monitor), do: Process.demonitor(monitor, [:flush])
    # An older release did not follow the plugin host. It may be suspended for the same
    # upgrade, so that waits for the next message too.
    unless is_map_key(state, :hosts), do: send(self(), :watch_plugins)

    {:ok,
     state
     |> Map.put_new(:wakes_enabled, nil)
     |> Map.put_new(:holds, %{})
     |> Map.put_new(:hosts, MapSet.new())}
  end

  @impl true
  def handle_continue(:sweep, state) do
    {:noreply, state |> watch_plugins() |> check_all(), :hibernate}
  end

  @impl true
  def handle_call(:sweep, _from, state) do
    {:reply, :ok, check_all(state), :hibernate}
  end

  @impl true
  def handle_cast({:hold, pid}, state) do
    if Map.has_key?(state.holds, pid),
      do: {:noreply, state},
      else: {:noreply, %{state | holds: Map.put(state.holds, pid, Process.monitor(pid))}}
  end

  def handle_cast({:release, pid}, state) do
    case state.holds[pid] do
      nil ->
        {:noreply, state}

      ref ->
        Process.demonitor(ref, [:flush])
        {:noreply, unhold(state, pid), :hibernate}
    end
  end

  # The last hold ended: the rows held meanwhile are checked, the latest of each.
  defp unhold(state, pid) do
    state = %{state | holds: Map.delete(state.holds, pid)}

    if map_size(state.holds) == 0 do
      {held, state} = Map.pop(state, :held, %{})
      check_rows(Map.values(held), state)
    else
      state
    end
  end

  @impl true
  def handle_info({:hal_c2_settings, mc, settings}, state) when mc == node() do
    # Wakes turned (back) on: what changed while they were off (or while
    # Settings was down) was not marked heard, and no row changes to say so,
    # so sweep now and tell it in one message per thread. Only that turn
    # sweeps (from not knowing counts, once): an unrelated settings write
    # while the wakes are on has no news a row change would not bring, and
    # must not walk every thread.
    enabled = settings["pullRequestWakesEnabled"] != false
    next = Map.put(state, :wakes_enabled, enabled)
    next = if enabled and state[:wakes_enabled] != true, do: check_all(next), else: next
    {:noreply, next, :hibernate}
  end

  # A host plugin that runs (again): the news of its links was not marked heard while it
  # did not, and no row changes to say so. The list comes on every change of any plugin.
  def handle_info({:hal_c2_plugins, mc, list}, state) when mc == node() do
    hosts = running_hosts(list)
    known = Map.get(state, :hosts, MapSet.new())
    next = Map.put(state, :hosts, hosts)
    next = if MapSet.subset?(hosts, known), do: next, else: check_all(next)
    {:noreply, next, :hibernate}
  end

  def handle_info(:watch_plugins, state),
    do: {:noreply, state |> watch_plugins() |> check_all(), :hibernate}

  def handle_info({:hal_c2_shell, {:rows, mc, rows}}, state) when mc == node() do
    if map_size(state.holds) == 0 do
      {:noreply, check_rows(rows, state), :hibernate}
    else
      held =
        Enum.reduce(rows, Map.get(state, :held, %{}), fn {id, _} = row, held ->
          Map.put(held, id, row)
        end)

      {:noreply, Map.put(state, :held, held)}
    end
  end

  def handle_info({:usage_limit_reset, id}, state) do
    rows =
      for {{_mc, id}, entry} <- HalC2.Shell.query(mc: :local, id: id, kind: "thread"),
          do: {id, entry}

    state = Map.update(state, :resets, %{}, &Map.delete(&1, id))
    handle_info({:hal_c2_shell, {:rows, node(), rows}}, state)
  end

  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    if state.holds[pid] == ref,
      do: {:noreply, unhold(state, pid), :hibernate},
      else: {:noreply, state}
  end

  # Deferred watch from `code_change/3` on an ancient release (or a timer
  # queued before upgrading off the old monitor).
  def handle_info(:watch_settings, state) do
    :ok = HalC2.Settings.watch(self())
    enabled = known_wakes()
    next = Map.put(state, :wakes_enabled, enabled)
    next = if enabled and state[:wakes_enabled] != true, do: check_all(next), else: next
    {:noreply, next, :hibernate}
  end

  def handle_info(_other, state), do: {:noreply, state}

  # The plugin host's first scan is over once it answers, so a sweep after this reads the
  # gates of the plugins as the user left them.
  defp watch_plugins(state) do
    if Process.whereis(HalC2.Plugins),
      do: Map.put(state, :hosts, running_hosts(HalC2.Plugins.subscribe(self()))),
      else: state
  end

  defp running_hosts(list) do
    MapSet.new(
      for %{"id" => id, "status" => "running", "kinds" => kinds} <- list,
          "gitHost" in kinds,
          do: id
    )
  end

  # Whether a thread may be woken now, read again for every thread: what this
  # process last heard of the user's switch (`known`, its `wakes_enabled`)
  # with the settings' word now. A last-known off holds outright until the
  # settings say otherwise to this process, whose hearing it sweeps. Anything
  # else takes the settings' word now, so turning the wakes off while a sweep
  # or a batch of rows is under way stops it at the next thread, whose news
  # then waits unheard. While the settings cannot say (no table: no settings
  # process and no heir holding the last one's) the gate is off, never their
  # defaults, which read as on: `check_rows/2` then marks `wakes_enabled` nil so
  # the settings message pushed on restart sweeps, and news kept unheard is not
  # lost.
  # Returns `{enabled?, unavailable?}` for one thread check. Only unavailable
  # when the switch was not already known off and auto actions are enabled —
  # i.e., when Settings being down actually held a wake back.
  defp gate_status(false), do: {false, false}

  defp gate_status(_known) do
    if Application.get_env(:hal_c2, :auto_actions, true) do
      case known_wakes() do
        true -> {true, false}
        false -> {false, false}
        nil -> {false, true}
      end
    else
      {false, false}
    end
  end

  @doc """
  Whether the wakes are on: the MC acts on its own and the user has not turned them
  off. Settings that cannot say (`known_wakes/0`) have not.
  """
  def on?,
    do: Application.get_env(:hal_c2, :auto_actions, true) and known_wakes() != false

  @doc """
  Whether the user's Stop ended the watches of `thread`, whose latest run is
  `latest_run`, and no run began since: one that failed before it started began when it
  was asked for. A sidebar `row` says by itself. The links keep their subscriptions, and
  what they miss is told after the thread's next run.
  """
  def stopped?(row),
    do:
      stopped?(row, %{
        "startedAt" => row["latestRunStartedAt"],
        "requestedAt" => row["latestRunRequestedAt"]
      })

  def stopped?(thread, latest_run) do
    began = JS.get(latest_run, "startedAt") || JS.get(latest_run, "requestedAt")

    case JS.epoch_ms(thread["watchesStoppedAt"]) do
      nil -> false
      stopped -> (JS.epoch_ms(began) || 0) <= stopped
    end
  end

  # What the settings say the wakes are now, or nil while they cannot say.
  defp known_wakes do
    case HalC2.Settings.try_get() do
      {:ok, {settings, _version}} -> settings["pullRequestWakesEnabled"] != false
      :unavailable -> nil
    end
  end

  defp check_all(state) do
    rows =
      for {{_mc, id}, entry} <-
            HalC2.Shell.query(mc: :local, kind: "thread", present: "pullRequests"),
          do: {id, entry}

    check_rows(rows, state)
  end

  defp check_rows(rows, state) do
    known = state[:wakes_enabled]

    held? =
      Enum.reduce(rows, false, fn
        {id, {"thread", row}}, held? ->
          {enabled?, unavailable?} = gate_status(known)
          held_in_check? = if due?(row, enabled?), do: safe_check(id, known), else: false
          held? or unavailable? or held_in_check?

        _, held? ->
          held?
      end)

    state = Enum.reduce(rows, state, &check_at_reset/2)
    if held?, do: Map.put(state, :wakes_enabled, nil), else: state
  end

  # A usage limit's reset changes no row, so a thread with links stopped on one is checked
  # again then. One timer per reset a row names.
  defp check_at_reset({id, {"thread", %{"usageLimitResetAt" => reset} = row}}, state) do
    wait = (JS.epoch_ms(reset) || 0) - System.system_time(:millisecond)
    resets = Map.get(state, :resets, %{})

    if wait > 0 and row["pullRequests"] not in [nil, []] and resets[id] != reset do
      Process.send_after(self(), {:usage_limit_reset, id}, min(wait, @longest_timer))
      Map.put(state, :resets, Map.put(resets, id, reset))
    else
      state
    end
  end

  defp check_at_reset(_row, state), do: state

  defp safe_check(id, known) do
    elem(do_check(id, known), 1)
  rescue
    error ->
      Logger.warning("pull request wake check for #{id} failed: #{Exception.message(error)}")
      false
  end

  # A quick look at a sidebar row before its stream decides: whether a link has a
  # snapshot it has not heard. A busy thread waits for its run's end, which changes the
  # row again. A delegated child put away with links left has a handover to finish,
  # whatever it heard: an archived one hears no news. Its row seldom changes; an
  # active child's news completes the handover too.
  defp due?(row, enabled?) do
    away? = row["archivedAt"] != nil or row["settledAt"] != nil

    waiting? =
      away? or row["activityRunStatus"] != nil or stopped?(row)

    handing_over? = away? and row["activityRunStatus"] == nil and delegated?(row)
    # While the user has wakes off (or the settings cannot say), news is
    # never due (a new link's baseline and a handover still are): it
    # waits, unheard, for them to come back on. A link whose host plugin
    # is off is due the same way, for its host to come back on.
    links = Links.visible(row["pullRequests"] || [])
    gates = host_gates_of(links)

    row["deletedAt"] == nil and
      Enum.any?(links, fn link ->
        host_off? = not host_on?(gates, link)

        heard = link["heard"]
        snapshot = link["snapshot"]
        refused? = refused?(link)

        cond do
          snapshot == nil and not refused? ->
            false

          snapshot != nil and not is_map_key(heard || %{}, "state") ->
            true

          handing_over? ->
            true

          waiting? or not enabled? or host_off? ->
            false

          refused? or snapshot == nil ->
            true

          true ->
            advance(heard, snapshot, []) != heard or
              changes(heard, snapshot, [], passing?(link)) != []
        end
      end)
  end

  @doc """
  Marks what thread `thread_id` hears of its links' snapshots, and wakes it when that
  is news. Returns `:woken`, `:quiet` (nothing to tell) or `{:error, reason}` when the
  wake was refused; what needed no telling is marked heard either way. The user's
  switch is read for this check (`gate_status/1`): a caller without the wakes process
  takes the settings' word now, the wakes process itself checks with what it
  last heard, and while the settings cannot say either way nothing is woken,
  so a settings restart cannot briefly turn the wakes on. Each link's host
  plugin gate is read for this check too (`host_gates/1`).
  """
  def check(thread_id), do: elem(do_check(thread_id, nil), 0)

  defp do_check(thread_id, known) do
    # Read inside this thread's check, not once for the sweep or batch it came
    # with: a switch turned off meanwhile applies from this thread on.
    {enabled?, unavailable?} = gate_status(known)
    gates = host_gates(thread_id)

    result =
      HalC2.Streams.transact(thread_id, :thread, fn state ->
        case StreamState.get(state, "thread")[thread_id] do
          nil -> {[], :quiet}
          thread -> decide(state, thread_id, thread, enabled?, gates)
        end
      end)
      |> case do
        {:woken, command, sent} ->
          Orchestration.dispatched(thread_id, command, sent)
          :woken

        other ->
          # A delegated child done with its task kept what it heard for its caller.
          Delegation.hand_over_pull_requests(thread_id)
          other
      end

    {result, unavailable?}
  end

  # The host plugin gate for each served kind among a thread's links, read
  # before its transact as the user's switch is (`gate_status/1`), so the decision
  # itself stays pure. The peek only names the kinds to ask for: a link added
  # after it is absent from the map and heard as on (`host_on?/2`), and its
  # first snapshot is only a baseline, so no news of it can be told until a
  # later check reads the gate with the link there.
  defp host_gates(thread_id) do
    HalC2.Streams.read(thread_id, fn state ->
      case StreamState.get(state, "thread")[thread_id] do
        nil -> %{}
        thread -> host_gates_of(Links.of(thread))
      end
    end)
  end

  @doc """
  The host plugin gate for each served kind among `links`, as
  `HalC2.PullRequests.host_plugin_gates/1` has it: one plugin read per kind, so a
  caller checking many links (`untold_close?/2`) reads them once, outside any stream
  transaction.
  """
  def host_gates_of(links),
    do: HalC2.PullRequests.host_plugin_gates(Enum.map(links, &%{kind: link_kind(&1)}))

  # A kind absent from a `host_plugin_gates/1` map has no plugin serving
  # it, so it stays always-on.
  defp host_on?(gates, link), do: Map.get(gates, link_kind(link), true)

  # The host kind a link's gate is asked for: its host's kind, with a Forgejo
  # server `host_kind/1` cannot name from the hostname alone read off the
  # link's `/pulls/` URL, as `forgejo?/2` has it. A link that names no host
  # (an old stored one) takes it from its URL; one that names neither is
  # no package's, and always on.
  defp link_kind(link) do
    host = link_host(link)
    if forgejo?(host, link["url"]), do: "forgejo", else: HalC2.PullRequests.host_kind(host)
  end

  defp link_host(%{"host" => host}) when is_binary(host) and host != "", do: host

  defp link_host(link) do
    case Links.parse_change_request_url(link["url"]) do
      %{host: host} -> host
      _ -> link["host"]
    end
  end

  defp decide(state, thread_id, thread, enabled?, gates) do
    links = Links.of(thread)
    runs = StreamState.list(state, "run")
    idle? = not Enum.any?(runs, &(&1["status"] in @busy))
    # Wakes off (or unknown) hears as a settled thread's check does:
    # baselines only, the news itself left unheard for when they come back on. So does a
    # thread whose provider is at its usage limit: news would only start a run into it
    # (upstream #21314). And a child waiting to continue again: the news would take the
    # place of its task.
    away? =
      away?(thread) or not enabled? or
        stopped?(thread, HalC2.Projection.Shell.latest_run(runs)) or
        LimitRecovery.spent?(state, System.system_time(:millisecond)) or
        (delegated?(thread) and
           (Delegation.quiet?(state) or ContinuationRetry.waiting?(state)))

    {quiet, told, news} = hear_links(links, away?, idle?, runs, gates)

    cond do
      news == [] ->
        {heard(state, thread_id, quiet), :quiet}

      Settlement.settles_now?(HalC2.Projection.Shell.thread_shell(state), gates) ->
        {heard(state, thread_id, Enum.zip_with(links, told, &still_subscribed/2)), :quiet}

      true ->
        command = wake(thread_id, news)

        case Orchestration.decide_dispatch(state, thread_id, command) do
          {changes, {:ok, _} = sent} ->
            {heard(state, thread_id, told) ++ changes, {:woken, command, sent}}

          {_, error} ->
            {heard(state, thread_id, quiet), error}
        end
    end
  end

  # `heard` watched as `link` was: a wake that is not sent neither ends a watch nor counts.
  defp still_subscribed(link, %{"heard" => heard} = told) when is_map(heard) do
    before = link["heard"] || %{}
    heard = heard |> Map.drop(@comment_marks) |> Map.merge(Map.take(before, @comment_marks))

    if before["endTold"] == heard["endTold"],
      do: %{told | "heard" => heard},
      else: %{told | "heard" => Map.delete(heard, "endTold")}
  end

  defp still_subscribed(_link, told), do: told

  defp delegated?(thread),
    do: get_in(thread, ["lineage", "relationshipToParent"]) == "subagent"

  defp away?(thread),
    do:
      thread["archivedAt"] != nil or thread["deletedAt"] != nil or
        thread["settledOverride"] == "settled" or thread["settledAt"] != nil

  @doc """
  What a thread hears of `links`: `{quiet, told, news}`, the links as they are with
  everything heard that needs no telling, as they are once the news is told too, and
  the news as `[{link, changes}]`. Away (settled or archived), a thread hears nothing
  but a new link's baseline; busy, news waits; a link whose host plugin is off
  hears nothing but its baseline either, its news left unheard for when the
  plugin is on again. `runs` are the thread's, for `changes/3`.
  """
  def hear(links, away?, idle?, runs \\ []),
    do: hear_links(links, away?, idle?, runs, host_gates_of(links))

  defp hear_links(links, away?, idle?, runs, gates) do
    {quiet, told, news} =
      Enum.reduce(links, {[], [], []}, fn link, {quiet, told, news} ->
        case hear_link(link, away?, idle?, runs, gates) do
          {link, []} -> {[link | quiet], [link | told], news}
          {next, changes} -> {[link | quiet], [next | told], [{link, changes} | news]}
        end
      end)

    {Enum.reverse(quiet), Enum.reverse(told), Enum.reverse(news)}
  end

  defp hear_link(link, away?, idle?, runs, gates) do
    link
    |> hear_snapshot(away?, idle?, runs, gates)
    |> hear_refusal(away?, idle?, gates)
    |> hear_comments()
  end

  defp hear_snapshot(link, away?, idle?, runs, gates) do
    heard = link["heard"]
    snapshot = link["snapshot"]

    cond do
      snapshot == nil or link["source"] == "stack-dismissed" ->
        {link, []}

      # A first snapshot is a baseline, after any refusal heard before it was read.
      not is_map_key(heard || %{}, "state") ->
        {Map.put(link, "heard", advance(baseline_from(heard), snapshot, [])), []}

      away? or only_comments?(link) or not host_on?(gates, link) ->
        {link, []}

      true ->
        # Comment activity is stamped when it last changed, so an edit counts.
        # A link heard under the creation-time stamp has no `commentEditAt`:
        # its first read of an edit-stamped snapshot only re-baselines comment
        # news, so edits from before it are not woken for.
        changes =
          heard
          |> changes(snapshot, runs, passing?(link))
          |> then(fn changes ->
            if Map.has_key?(heard, "commentEditAt") or snapshot["commentStamp"] != "edited",
              do: changes,
              else: Enum.reject(changes, &(event(&1) == "comments"))
          end)
          |> Enum.reject(&(match?({:activity, _}, &1) and over?(link)))

        # News of a kind the thread is not subscribed to is heard without telling.
        told = Enum.filter(changes, &(event(&1) in subscribed(link)))

        if told != [] and not idle?,
          do: {link, []},
          else: {Map.put(link, "heard", advance(heard, snapshot, changes, told)), told}
    end
  end

  # A watch the host refused until it ended (`refused?/1`) is told after the rest of
  # its news, once, to a thread subscribed to anything of it; one subscribed to nothing,
  # or whose watch is over (`over?/1`), hears it without telling. Busy, it waits as
  # subscribed news does.
  defp hear_refusal({link, told}, away?, idle?, gates) do
    cond do
      not refused?(link) or link["source"] == "stack-dismissed" or away? or
        only_comments?(link) or not host_on?(gates, link) ->
        {link, told}

      subscribed(link) == [] or over?(link) ->
        {heard_refusal(link), told}

      idle? ->
        {heard_refusal(link), told ++ [:refused]}

      true ->
        {link, told}
    end
  end

  # Whether the thread was told that the pull request merged or closed (`endTold`), and it
  # still is: its watch is over. A thread that hears of neither, or that found it so when it
  # began to watch, was not told and keeps hearing of the rest.
  defp over?(%{"heard" => %{"endTold" => state}, "snapshot" => %{"state" => now}}),
    do: now == state

  defp over?(_link), do: false

  # `commentWakes` counts the wakes in a row that told nothing of the pull request but
  # comments; the one that reaches `@comment_wakes` ends the watch, which `onlyComments`
  # says: until it is subscribed again the link hears nothing more. Its `notify` stays, for
  # `handed_over/1`.
  defp hear_comments({link, []}), do: {link, []}

  defp hear_comments({%{"heard" => heard} = link, told}) do
    count = (heard["commentWakes"] || 0) + 1

    cond do
      not Enum.all?(told, &(is_tuple(&1) and event(&1) == "comments")) ->
        {forget_comments(link), told}

      count < @comment_wakes ->
        {put_in(link, ["heard", "commentWakes"], count), told}

      true ->
        {link
         |> forget_comments()
         |> put_in(["heard", "onlyComments"], true), told ++ [:only_comments]}
    end
  end

  defp forget_comments(%{"heard" => heard} = link) when is_map(heard),
    do: %{link | "heard" => Map.drop(heard, @comment_marks)}

  defp forget_comments(link), do: link

  defp forget_end(%{"heard" => heard} = link) when is_map(heard),
    do: %{link | "heard" => Map.delete(heard, "endTold")}

  defp forget_end(link), do: link

  defp only_comments?(link), do: (link["heard"] || %{})["onlyComments"] == true

  @doc """
  `link` as a finished task's child hands it to its caller: a watch that ended by itself,
  for bringing only comments, is the caller's to have again, with what came since
  untold. One the child's agent ended stays ended.
  """
  def handed_over(link), do: if(only_comments?(link), do: forget_comments(link), else: link)

  defp heard_refusal(link),
    do:
      Map.put(
        link,
        "heard",
        Map.put(link["heard"] || %{}, "accessRefused", link["accessRefused"])
      )

  # What a first snapshot is heard over: the refusal heard before it, if one was.
  defp baseline_from(heard),
    do: Map.merge(%{"checksFailed" => false}, Map.take(heard || %{}, ["accessRefused"]))

  @events ~w(reviews comments checks conflicts merge_queue merged closed)

  @doc """
  The kinds of news a link can wake its thread with, the `notify` a subscription
  keeps (`subscribed/1`): a review or a comment from someone the repository trusts,
  checks that start failing (or pass again after failing) or wait for a maintainer's
  approval, a conflict with the base branch or a rebase onto it that is needed, leaving
  the merge queue, a merge and a close.
  """
  def events, do: @events

  @doc """
  Whether `link` closed without merging since its thread last heard it, and that close
  is still to wake the thread: the link is subscribed to closes and its host plugin is
  on by `gates` (`host_gates_of/1`, read by the caller before any transaction).
  Settlement waits for it (`HalC2.Orchestration.Settlement`), so the agent hears of the
  close before the thread settles over it (upstream #26395). Whether the wakes are on
  at all is the caller's to read.
  """
  def untold_close?(link, gates) do
    heard = link["heard"]
    snapshot = link["snapshot"]

    is_map(heard) and is_map_key(heard, "state") and is_map(snapshot) and
      link["source"] != "stack-dismissed" and
      :closed in changes(heard, snapshot) and "closed" in subscribed(link) and
      host_on?(gates, link)
  end

  # The host refused the pull request until its watch ended (`HalC2.PullRequests.Sync`)
  # since the thread last heard it.
  defp refused?(link),
    do:
      is_binary(link["accessRefused"]) and
        link["accessRefused"] != (link["heard"] || %{})["accessRefused"]

  @doc """
  The kinds of news `link` wakes its thread with: its `notify`, or every kind; none once
  its watch ended for bringing only comments.
  """
  def subscribed(link), do: if(only_comments?(link), do: [], else: asked(link))

  defp asked(%{"notify" => notify}) when is_list(notify), do: notify
  defp asked(_link), do: @events

  @doc """
  Whether `link` wakes its thread each time its checks pass, not only when they pass
  again after failing: its `notifyPassing`, which only a link subscribed to checks has.
  """
  def passing?(link), do: link["notifyPassing"] == true and not only_comments?(link)

  # What `advance/3` moves past for each kind of news.
  @heard_fields %{
    "merged" => ~w(state),
    "closed" => ~w(state),
    "checks" => ~w(checksState checksFailed noChecksHead checksPassed approvalHead),
    "conflicts" => ~w(mergeability conflictHead rebaseHead),
    "merge_queue" => ~w(mergeQueueRemovalAt),
    "reviews" => ~w(reviewActivityAt),
    "comments" => ~w(commentActivityAt)
  }

  # A link heard before the kinds were kept apart holds only `activityAt`.
  defp held(heard, key) when key in ~w(reviewActivityAt commentActivityAt),
    do: Map.get(heard, key, heard["activityAt"])

  defp held(heard, key), do: heard[key]

  @doc """
  `link` subscribed to `notify` (nil is every kind) in place of what it was. News of a
  kind it now hears for the first time, already in its snapshot, is heard without
  telling: it arrived while that kind was muted. News of a kind it was already
  subscribed to stays to be told. With `passing?`, and checks among its kinds, it wakes
  for passing checks too (`passing?/1`), those of now included unless it was told of them.
  The wakes that brought only comments are counted anew, and a watch that ended goes on.
  """
  def resubscribe(link, notify, passing? \\ false) do
    before = subscribed(link)
    link = link |> forget_comments() |> forget_end()
    link = if notify == nil, do: Map.delete(link, "notify"), else: Map.put(link, "notify", notify)

    link =
      if passing? and "checks" in subscribed(link),
        do: Map.put(link, "notifyPassing", true),
        else: Map.delete(link, "notifyPassing")

    heard = link["heard"]
    snapshot = link["snapshot"]
    enabled = subscribed(link) -- before

    if is_map(heard) and is_map_key(heard, "state") and is_map(snapshot) and enabled != [] do
      {consumed, pending} =
        heard
        |> changes(snapshot, [], passing?(link))
        |> Enum.split_with(&(event(&1) in enabled and &1 != :checks_passed))

      kept =
        pending
        |> Enum.flat_map(&Map.fetch!(@heard_fields, event(&1)))
        |> Map.new(&{&1, held(heard, &1)})

      # A conflict heard before heads were kept has no head to restore, and a thread never
      # told that checks pass, wait for approval or need a rebase has none of those.
      next =
        heard
        |> advance(snapshot, consumed)
        |> Map.merge(kept)
        |> Map.reject(fn {key, value} ->
          key in ~w(conflictHead checksPassed approvalHead rebaseHead) and value == nil
        end)

      # Restoring a pending comment's marker on a link heard before comment
      # edits were stamped must not stamp it from that edit: the marker goes
      # with the baselined comment time, or the historical edit wakes later.
      next =
        if not Map.has_key?(heard, "commentEditAt") and
             Map.has_key?(kept, "commentActivityAt") do
          Map.delete(next, "commentEditAt")
        else
          next
        end

      Map.put(link, "heard", next)
    else
      link
    end
  end

  @doc """
  `link` without the kinds in `drop` (nil is every kind) among what wakes its thread. A
  watch that ended stays ended: one that brought only comments loses them from what
  `handed_over/1` gives its caller, and is the agent's own end once none is left.
  """
  def unsubscribe(link, drop) do
    left = asked(link) -- (drop || @events)
    link = Map.put(link, "notify", left)
    link = if "checks" in left, do: link, else: Map.delete(link, "notifyPassing")
    if only_comments?(link) and left != [], do: link, else: forget_comments(link)
  end

  @doc "`{:ok, notify}` for a list of `events/0` (nil is every kind), or `{:error, message}`."
  def notify(nil), do: {:ok, nil}

  def notify(events) when is_list(events) do
    case Enum.reject(events, &(&1 in @events)) do
      [] ->
        {:ok, Enum.filter(@events, &(&1 in events))}

      unknown ->
        {:error, "Unknown events #{Enum.join(unknown, ", ")}; use #{Enum.join(@events, ", ")}."}
    end
  end

  def notify(_events), do: {:error, "events must be a list of #{Enum.join(@events, ", ")}."}

  @doc "The kind of news (`events/0`) a change from `changes/3` is."
  def event(:merged), do: "merged"
  def event(:closed), do: "closed"
  def event(:checks_failing), do: "checks"
  def event(:checks_passing), do: "checks"
  def event(:checks_passed), do: "checks"
  def event(:no_checks), do: "checks"
  def event(:awaiting_approval), do: "checks"
  def event(:conflicting), do: "conflicts"
  def event(:needs_rebase), do: "conflicts"
  def event({:left_merge_queue, _reason}), do: "merge_queue"
  def event({:activity, %{"kind" => "review"}}), do: "reviews"
  def event({:activity, _comment}), do: "comments"

  # The link list as the thread keeps it; host state is not activity.
  # `links` are the thread's readable ones (`Links.of/1`); the rest stay as stored.
  defp heard(state, thread_id, links) do
    put = &Map.put(&1, "pullRequests", Links.store(&1, links))

    case Orchestration.upsert(state, "thread", thread_id, put) do
      nil -> []
      {kind, id, patch} -> [{kind, id, Map.put(patch, "q", true)}]
    end
  end

  @doc "What a thread hears of a pull request it has just linked: the snapshot, as no news."
  def baseline(snapshot), do: advance(%{"checksFailed" => false}, snapshot, [])

  @doc """
  What a thread has heard once it heard `snapshot` with its `changes`, of which it was
  `told` some, which only `checksPassed` and `endTold` mind. A snapshot that
  does not say (no checks, mergeability unknown) keeps what was heard; the review and
  comment marker and the merge-queue removal marker are kept only once snapshots carry
  them, so links synced before they did are not woken for their whole history.
  """
  def advance(heard, snapshot, changes, told \\ []) do
    checks = snapshot["checksState"] || heard["checksState"]

    mergeability =
      if snapshot["mergeability"] in [nil, "unknown"],
        do: heard["mergeability"],
        else: snapshot["mergeability"]

    failed =
      cond do
        :checks_failing in changes -> true
        checks == "passing" -> false
        true -> heard["checksFailed"] == true
      end

    %{
      "state" => snapshot["state"] || heard["state"],
      "checksState" => checks,
      "mergeability" => mergeability,
      "checksFailed" => failed
    }
    |> advance_activity(heard, snapshot)
    |> advance_removal(heard, snapshot)
    |> advance_conflict(heard, snapshot, mergeability)
    |> advance_no_checks(heard, snapshot)
    |> advance_passed(heard, snapshot, told)
    |> advance_end(heard, told)
    |> advance_head(heard, "approvalHead", snapshot["checksAwaitingApproval"])
    |> advance_head(heard, "rebaseHead", snapshot["needsRebase"])
    |> advance_kept(heard)
  end

  # `approvalHead` and `rebaseHead`: the last head the thread heard waits for approval of
  # its checks, or needs a rebase. A snapshot that names none keeps it, so one head is
  # told once.
  defp advance_head(next, heard, key, head) do
    case head || heard[key] do
      nil -> next
      head -> Map.put(next, key, head)
    end
  end

  # `checksPassed` is the head, and how many checks, the thread was last told pass, with
  # `rest` when they were only the required ones and others had not finished
  # (`checksAllPassed` nil). A snapshot naming no head tells of the one already known.
  defp advance_passed(next, heard, snapshot, told) do
    before = heard["checksPassed"]

    passed =
      if Enum.any?(told, &(&1 in [:checks_passing, :checks_passed])),
        do:
          %{
            "head" => snapshot["headSha"] || (before || %{})["head"],
            "count" => snapshot["checksPassed"]
          }
          |> then(
            &if(Map.has_key?(snapshot, "checksAllPassed") and snapshot["checksAllPassed"] == nil,
              do: Map.put(&1, "rest", true),
              else: &1
            )
          ),
        else: before

    if passed, do: Map.put(next, "checksPassed", passed), else: next
  end

  # `endTold` is the end, `merged` or `closed`, the thread was told of, kept while the pull
  # request stays as it was told (`over?/1`).
  defp advance_end(%{"state" => state} = next, heard, told) do
    if :merged in told or :closed in told or (state != nil and heard["endTold"] == state),
      do: Map.put(next, "endTold", state),
      else: next
  end

  # `accessRefused` is when the last watch the thread heard the host refuse ended
  # (`hear_refusal/4`) and `commentWakes` counts wakes (`hear_comments/1`): a snapshot
  # leaves both as they were.
  defp advance_kept(next, heard),
    do: Map.merge(next, Map.take(heard, ~w(accessRefused commentWakes)))

  # `noChecksHead` is the last head the thread heard had no checks past the deadline
  # (the snapshot's `noChecks`, `HalC2.PullRequests.Sync`), kept only once snapshots
  # carry it, so a link synced before is not told of a head long without checks.
  defp advance_no_checks(next, heard, snapshot) do
    cond do
      Map.has_key?(snapshot, "noChecks") ->
        Map.put(next, "noChecksHead", snapshot["noChecks"] || heard["noChecksHead"])

      Map.has_key?(heard, "noChecksHead") ->
        Map.put(next, "noChecksHead", heard["noChecksHead"])

      true ->
        next
    end
  end

  # `conflictHead` is the head the heard conflict was on, kept only while the
  # pull request is heard as conflicting; a snapshot whose mergeability the host
  # has not worked out yet keeps the old one, so the new head's conflict is news
  # once the host says it.
  defp advance_conflict(next, heard, snapshot, "conflicting") do
    head =
      if snapshot["mergeability"] == "conflicting" and is_binary(snapshot["headSha"]),
        do: snapshot["headSha"],
        else: heard["conflictHead"]

    if head, do: Map.put(next, "conflictHead", head), else: next
  end

  defp advance_conflict(next, _heard, _snapshot, _mergeability), do: next

  # `activityAt` is the newest review or comment heard; `reviewActivityAt` and
  # `commentActivityAt` the newest of each kind, so news of one kind heard without
  # telling (a subscription to the other) never hides the other's. A link heard
  # before the kinds were kept apart starts both at `activityAt`. `commentEditAt`
  # only marks that the comment marker was written under the edit-time stamp:
  # present (a time or nil) once a snapshot carrying that stamp (its
  # `commentStamp`) advanced it. A snapshot synced before the stamp existed
  # still holds creation times, so advancing over it writes no mark: a boot
  # check over stored rows must not re-baseline before the first new sync.
  defp advance_activity(next, heard, snapshot) do
    cond do
      Map.has_key?(snapshot, "activity") or Map.has_key?(snapshot, "activities") ->
        all = activities(snapshot)
        newest = fn activities, from -> Enum.reduce(activities, from, &latest(&2, &1["at"])) end

        advanced =
          Enum.reduce(
            ~w(review comment),
            Map.put(next, "activityAt", newest.(all, heard["activityAt"])),
            fn kind, next ->
              key = kind_key(kind)
              of_kind = Enum.filter(all, &(kind_key(&1) == key))
              Map.put(next, key, newest.(of_kind, Map.get(heard, key, heard["activityAt"])))
            end
          )

        cond do
          snapshot["commentStamp"] == "edited" ->
            Map.put(advanced, "commentEditAt", advanced["commentActivityAt"])

          Map.has_key?(heard, "commentEditAt") ->
            Map.put(advanced, "commentEditAt", heard["commentEditAt"])

          true ->
            advanced
        end

      Map.has_key?(heard, "activityAt") ->
        Map.merge(
          next,
          Map.take(heard, ~w(activityAt reviewActivityAt commentActivityAt commentEditAt))
        )

      true ->
        next
    end
  end

  # The newest trusted review and comment, then the signed-in account's own; a snapshot
  # synced before the kinds were kept apart carries only the newest of either.
  defp activities(snapshot), do: trusted_activities(snapshot) ++ own_activities(snapshot)
  defp trusted_activities(snapshot), do: activities(snapshot, "activities", "activity")
  defp own_activities(snapshot), do: activities(snapshot, "ownActivities", "ownActivity")

  defp activities(snapshot, key, fallback) do
    case snapshot[key] do
      list when is_list(list) -> list
      _ -> List.wrap(snapshot[fallback])
    end
    |> Enum.filter(&is_map/1)
    |> Enum.sort_by(&(JS.epoch_ms(&1["at"]) || 0))
  end

  defp kind_key(%{"kind" => kind}), do: kind_key(kind)
  defp kind_key("review"), do: "reviewActivityAt"
  defp kind_key(_comment), do: "commentActivityAt"

  defp heard_at(heard, activity), do: Map.get(heard, kind_key(activity), heard["activityAt"])

  defp advance_removal(next, heard, snapshot) do
    cond do
      Map.has_key?(snapshot, "mergeQueueRemoval") ->
        Map.put(
          next,
          "mergeQueueRemovalAt",
          latest(heard["mergeQueueRemovalAt"], get_in(snapshot, ["mergeQueueRemoval", "at"]))
        )

      Map.has_key?(heard, "mergeQueueRemovalAt") ->
        Map.put(next, "mergeQueueRemovalAt", heard["mergeQueueRemovalAt"])

      true ->
        next
    end
  end

  @doc """
  The news in `snapshot` for a thread that heard `heard`, oldest kind first: a merge
  or a close; while open, checks that went to failing, checks that pass again after
  the thread heard they failed (`:checks_passing`), or with `passing?` checks that pass
  at all (`:checks_passed`), once for a head and again when more of its checks have
  passed, when the ones not required have too, or when they failed meanwhile, a conflict
  with the base branch, and leaving the
  merge queue (`{:left_merge_queue, reason}`) later than any removal it heard; once per
  head, no checks 15 minutes on (`:no_checks`), checks that wait for a maintainer's
  approval (`:awaiting_approval`) and a rebase that is needed (`:needs_rebase`); and the
  newest review and the newest comment each newer than any of its kind it heard
  (`{:activity, activity}`). One by the signed-in account counts only when none of the
  thread's `runs` was going as it was posted: that one is the agent's own. A removal is open-only news, so one whose pull
  request then merged or closed is told as that, not as a queue failure.
  """
  def changes(heard, snapshot, runs \\ [], passing? \\ false) do
    state = snapshot["state"]
    open? = state == "open"
    removal = snapshot["mergeQueueRemoval"]

    [
      state == "merged" and heard["state"] != "merged" and :merged,
      state == "closed" and heard["state"] != "closed" and :closed,
      open? and snapshot["checksState"] == "failing" and heard["checksState"] != "failing" and
        :checks_failing,
      open? and snapshot["checksState"] == "passing" and
        passed(heard, snapshot, passing?),
      open? and snapshot["mergeability"] == "conflicting" and
        (heard["mergeability"] != "conflicting" or new_head?(heard, snapshot)) and :conflicting,
      open? and Map.has_key?(heard, "mergeQueueRemovalAt") and is_map(removal) and
        later?(removal["at"], heard["mergeQueueRemovalAt"]) and
        {:left_merge_queue, removal["reason"]},
      open? and Map.has_key?(heard, "noChecksHead") and is_binary(snapshot["noChecks"]) and
        snapshot["noChecks"] == snapshot["headSha"] and
        heard["noChecksHead"] != snapshot["noChecks"] and :no_checks,
      open? and news_of_head?(heard["approvalHead"], snapshot["checksAwaitingApproval"]) and
        :awaiting_approval,
      open? and news_of_head?(heard["rebaseHead"], snapshot["needsRebase"]) and :needs_rebase
    ]
    |> Enum.filter(& &1)
    |> Kernel.++(activity_changes(heard, snapshot, runs))
  end

  defp news_of_head?(heard, head), do: is_binary(head) and head != heard

  defp passed(%{"checksFailed" => true}, _snapshot, passing?),
    do: if(passing?, do: :checks_passed, else: :checks_passing)

  defp passed(heard, snapshot, passing?) do
    told = heard["checksPassed"]
    head = snapshot["headSha"]

    # As with a conflict's head, a read that names none says nothing of a push.
    pushed? =
      is_map(told) and is_binary(head) and is_binary(told["head"]) and head != told["head"]

    passing? and
      (told == nil or pushed? or (snapshot["checksPassed"] || 0) > (told["count"] || 0) or
         (told["rest"] == true and is_integer(snapshot["checksAllPassed"]))) and
      :checks_passed
  end

  # A head pushed since the conflict was heard that conflicts too: the push did not
  # fix it (upstream #29767). A snapshot naming no head, or a conflict heard before
  # heads were kept, says nothing of a push.
  defp new_head?(heard, snapshot) do
    head = snapshot["headSha"]
    is_binary(head) and is_binary(heard["conflictHead"]) and head != heard["conflictHead"]
  end

  defp activity_changes(heard, snapshot, runs) do
    if Map.has_key?(heard, "activityAt") do
      new? = &later?(&1["at"], heard_at(heard, &1))
      others = Enum.filter(trusted_activities(snapshot), new?)

      own =
        Enum.filter(own_activities(snapshot), &(new?.(&1) and not during_run?(&1["at"], runs)))

      Enum.map(others ++ own, &{:activity, &1})
    else
      []
    end
  end

  defp during_run?(at, runs) do
    at = JS.epoch_ms(at)

    Enum.any?(runs, fn run ->
      start = JS.epoch_ms(run["requestedAt"] || run["startedAt"])
      done = JS.epoch_ms(run["completedAt"])
      start != nil and start <= at and (done == nil or at <= done)
    end)
  end

  defp later?(at, nil), do: JS.epoch_ms(at) != nil
  defp later?(at, heard), do: (JS.epoch_ms(at) || 0) > (JS.epoch_ms(heard) || 0)

  defp latest(a, b), do: if(later?(b, a), do: b, else: a)

  # --- the message --------------------------------------------------------------------

  @doc "The `message.dispatch` that tells thread `thread_id` the news, `[{link, changes}]`."
  def wake(thread_id, news) do
    summary =
      Enum.map_join(news, "; ", fn {link, changes} ->
        "#{Links.name(link)}: #{Enum.map_join(changes, ", ", &label/1)}"
      end)

    ended = Enum.group_by(news, fn {_link, changes} -> ending(changes) end)

    text =
      Enum.map_join(news, "\n\n", fn {link, changes} -> describe(link, changes) end) <>
        "\n\n" <>
        Enum.map_join([nil, :refused, :only_comments, :merged, :closed], fn ending ->
          footer(ended[ending] || [], watch(ending))
        end) <>
        "list_thread_pull_requests lists every pull request this thread owns. " <>
        "unsubscribe_pull_request stops some or all of these messages for one; " <>
        "unlinking it (unlink_pull_request) or settling the thread stops them all."

    id = HalC2.Environment.uuid4()

    %{
      "type" => "message.dispatch",
      "commandId" => "command:pr-wake:#{thread_id}:#{id}",
      "threadId" => thread_id,
      "messageId" => "message:pr-wake:" <> id,
      "text" => text,
      "attachments" => [],
      "createdBy" => "system",
      "creationSource" => "server",
      "dispatchMode" => %{"type" => "queue_after_active"},
      "notification" => %{
        "source" => %{
          "kind" => "pull_request",
          "pullRequests" => Enum.map(news, fn {link, _} -> Links.key(link) end)
        },
        "outcome" => outcome(Enum.flat_map(news, &elem(&1, 1))),
        "summary" => summary
      }
    }
  end

  # What among the changes told of a pull request ended its watch, nil for nothing.
  defp ending(changes),
    do: Enum.find([:refused, :only_comments, :merged, :closed], &(&1 in changes))

  defp watch(nil), do: "linked and watched: do not link, watch or list ~s again. "

  defp watch(:refused),
    do:
      "linked, but no longer watched: call subscribe_pull_request on ~s again " <>
        "only if it is still open. "

  defp watch(:only_comments),
    do:
      "linked, but no longer watched: call subscribe_pull_request on ~s again " <>
        "only if you still need its news. "

  defp watch(:merged),
    do: "linked, but no longer watched: do not link, watch or list ~s again. "

  defp watch(:closed),
    do: "linked, but no longer watched unless reopened: do not link, watch or list ~s again. "

  # Upstream #24781: woken agents linked, watched or listed the pull request again.
  # Upstream #27953: a watch that ended told the agent to watch it again, closed or not.
  defp footer([], _says), do: ""

  defp footer(news, says) do
    names = Enum.map(news, fn {link, _} -> Links.name(link) end)
    {stays, them} = if length(names) == 1, do: {"stays", "it"}, else: {"stay", "them"}
    "#{Enum.join(names, ", ")} #{stays} " <> String.replace(says, "~s", them)
  end

  defp describe(link, changes) do
    %{"host" => host, "repository" => repository, "number" => number} = Links.normalize(link)
    url = link["url"]

    cond do
      forgejo?(host, url) -> describe_forgejo(link, changes)
      host == "dev.azure.com" -> describe_azure(link, changes, repository, number)
      Links.gitlab?(link) -> describe_gitlab(link, changes, host, repository, number)
      HalC2.PullRequests.host_kind(host) == "bitbucket" -> describe_bitbucket(link, changes)
      true -> describe_github(link, changes, host, repository, number, url)
    end
  end

  defp forgejo?(host, url),
    do:
      HalC2.PullRequests.host_kind(host) == "forgejo" or
        String.match?(url || "", ~r{/pulls/\d+(?:[/?#]|$)})

  defp describe_github(link, changes, host, repository, number, url) do
    api = if host == "github.com", do: "gh api", else: "gh api --hostname #{host}"

    lines =
      Enum.map(changes, fn
        :checks_failing ->
          "- Checks are failing. #{failing_checks(link)}See which with `gh pr checks #{url}`."

        {:left_merge_queue, reason} ->
          "- " <> left_merge_queue(link, repository, number, reason)

        change ->
          plain_change(link, change)
      end)

    """
    Pull request #{Links.name(link)} #{url} needs your attention:
    #{Enum.join(lines, "\n")}
    #{review_state(link)}Read its reviews and comments with `#{api} repos/#{repository}/pulls/#{number}/reviews`, \
    `#{api} repos/#{repository}/pulls/#{number}/comments` and \
    `#{api} repos/#{repository}/issues/#{number}/comments`, and its checks with \
    `gh pr checks #{url}`.\
    """
  end

  # Forgejo has no `gh`. The pull request's page shows it all to anyone; its API answers
  # a request carrying fj's token. Every path names the link's server: `tea api` would
  # ask whichever server tea's active login is for, which may hold another pull request
  # of the same repository and number (fj has no `api` command).
  defp describe_forgejo(link, changes) do
    %{"host" => host, "repository" => repository, "number" => number} = Links.normalize(link)
    pull = "repos/#{repository}/pulls/#{number}"
    api = "https://#{HalC2.RepositoryKey.url_host(host)}/api/v1"

    lines =
      Enum.map(changes, fn
        :checks_failing ->
          "- Checks are failing. #{failing_checks(link)}Each failing status's `target_url` links its job's log."

        change ->
          plain_change(link, change)
      end)

    """
    Pull request #{Links.name(link)} #{link["url"]} needs your attention:
    #{Enum.join(lines, "\n")}
    #{review_state(link)}Its page #{link["url"]} shows them. Over its API, with the token `fj` signs in \
    to #{host} with as `Authorization: token <token>`, read its reviews at \
    `#{api}/#{pull}/reviews` (a review's inline comments at \
    `#{api}/#{pull}/reviews/<id>/comments`), its comments at \
    `#{api}/repos/#{repository}/issues/#{number}/comments`, and its checks at \
    `#{api}/repos/#{repository}/commits/<head sha>/status`, the head sha being `head.sha` \
    in `#{api}/#{pull}`.\
    """
  end

  # GitLab has no `gh`: `glab` reads it, sent to the link's host with GITLAB_HOST as the
  # MC's own reads are (`HalC2.SourceControl.Cli`), so a self-managed one is not
  # confused with gitlab.com. `glab api` names the project in its path.
  defp describe_gitlab(link, changes, host, repository, number) do
    glab =
      if host == "gitlab.com",
        do: "glab",
        else: "GITLAB_HOST=#{HalC2.RepositoryKey.url_host(host)} glab"

    mr = "projects/#{URI.encode(repository, &URI.char_unreserved?/1)}/merge_requests/#{number}"

    lines =
      Enum.map(changes, fn
        :checks_failing ->
          "- Checks are failing. #{failing_checks(link)}Each failing job's link opens its log."

        change ->
          plain_change(link, change)
      end)

    """
    Merge request #{Links.name(link)} #{link["url"]} needs your attention:
    #{Enum.join(lines, "\n")}
    #{review_state(link)}Read it with `#{glab} mr view #{number} -R #{repository}`, its \
    discussions with `#{glab} api #{mr}/discussions` and its notes with \
    `#{glab} api #{mr}/notes`, and its checks with `#{glab} api #{mr}/pipelines` (a \
    pipeline's jobs at `#{glab} api projects/<project_id>/pipelines/<id>/jobs`).\
    """
  end

  # Bitbucket Cloud has no `gh`, and the MC reads it over its REST API, with no CLI.
  defp describe_bitbucket(link, changes) do
    %{"repository" => repository, "number" => number} = Links.normalize(link)
    pull = "https://api.bitbucket.org/2.0/repositories/#{repository}/pullrequests/#{number}"

    lines =
      Enum.map(changes, fn
        :checks_failing ->
          "- Checks are failing. #{failing_checks(link)}Each failing status's link opens its log."

        change ->
          plain_change(link, change)
      end)

    """
    Pull request #{Links.name(link)} #{link["url"]} needs your attention:
    #{Enum.join(lines, "\n")}
    #{review_state(link)}Its page #{link["url"]} shows them. Over Bitbucket's REST API, \
    signed in with a Bitbucket API token, read it at `#{pull}`, its comments at \
    `#{pull}/comments` and its checks at `#{pull}/statuses`.\
    """
  end

  # A change's line where the host's own tools do not come into it.
  defp plain_change(_link, :checks_passing), do: "- Checks pass again."
  defp plain_change(link, :checks_passed), do: checks_passed(link)
  defp plain_change(link, :no_checks), do: no_checks(link)
  defp plain_change(_link, :conflicting), do: "- It conflicts with its base branch."

  defp plain_change(_link, :needs_rebase),
    do: "- It needs a rebase onto its base branch before it can merge."

  defp plain_change(_link, :awaiting_approval),
    do:
      "- Its checks are held for approval: the workflows of its latest commit run only once a " <>
        "maintainer gives it. Nothing says they passed."

  defp plain_change(_link, :refused), do: refused_line()

  defp plain_change(_link, :only_comments),
    do:
      "- HAL-C2 stopped watching it: its last #{@comment_wakes} messages in a row brought " <>
        "nothing but comments."

  defp plain_change(_link, :merged), do: "- It was merged."
  defp plain_change(_link, :closed), do: "- It was closed without merging."
  defp plain_change(_link, {:left_merge_queue, _reason}), do: "- It left the merge queue."
  defp plain_change(_link, {:activity, activity}), do: "- " <> said(activity)

  # Azure DevOps has no `gh`: `az` reads it, told the link's organization rather than
  # left to detect one from whatever checkout it runs in.
  defp describe_azure(link, changes, repository, number) do
    lines =
      Enum.map(changes, fn
        :checks_failing ->
          "- Checks are failing. #{failing_checks(link)}Each failing build's link opens its log."

        :closed ->
          "- It was abandoned."

        change ->
          plain_change(link, change)
      end)

    """
    Pull request #{Links.name(link)} #{link["url"]} needs your attention:
    #{Enum.join(lines, "\n")}
    #{review_state(link)}Its page #{link["url"]} shows them.#{az_reads(repository, number)}\
    """
  end

  # A repository Azure names without a project (`org/_git/repo`) is its project's own.
  defp az_reads(repository, number) do
    case String.split(repository, "/") do
      [org, project, "_git", repo] -> az_reads(org, project, repo, number)
      [org, "_git", repo] -> az_reads(org, repo, repo, number)
      _ -> ""
    end
  end

  defp az_reads(org, project, repo, number) do
    org = "--org https://dev.azure.com/#{org}"

    " Read it with `az repos pr show --id #{number} #{org}`, its checks with " <>
      "`az repos pr policy list --id #{number} #{org}`, and its comments with " <>
      "`az devops invoke --area git --resource pullRequestThreads --route-parameters " <>
      "project=#{project} repositoryId=#{repo} pullRequestId=#{number} #{org}`."
  end

  # The queue's checks run on its own commit, so the head stays green: name the queue
  # run the agent should read, found by the queue branch's prefix.
  defp left_merge_queue(link, repository, number, "failed_checks") do
    base = get_in(link, ["snapshot", "baseBranch"]) || "main"

    "It left the merge queue: its checks failed there. See the queue's run with " <>
      "`gh run list --repo #{repository} --event merge_group --limit 100 " <>
      "--json databaseId,headBranch,status,conclusion,url " <>
      "--jq '.[] | select(.headBranch | startswith(\"gh-readonly-queue/#{base}/pr-#{number}-\"))'`, " <>
      "then `gh run view <databaseId> --repo #{repository} --log-failed`."
  end

  defp left_merge_queue(_link, _repository, _number, reason) when is_binary(reason) do
    "It left the merge queue (#{String.replace(reason, "_", " ")})."
  end

  defp left_merge_queue(_link, _repository, _number, _reason), do: "It left the merge queue."

  defp refused_line,
    do:
      "- The host kept refusing access to it, so it is no longer watched. " <>
        "Check it yourself, and call subscribe_pull_request only if it is still open."

  # Not a pass: nothing reported, which a workflow that skips the change (a docs-only
  # one) also looks like (upstream #23863).
  defp no_checks(link) do
    head = get_in(link, ["snapshot", "noChecks"])
    commit = if is_binary(head), do: " (#{String.slice(head, 0, 12)})", else: ""

    "- No checks have reported on its latest commit#{commit} for over 15 minutes. " <>
      "None may be set to run for this change; nothing says they passed."
  end

  # How many passed is said when the read counted them (the snapshot's
  # `checksPassed`, and `checksAllPassed` with the ones the branch does not require).
  defp checks_passed(link) do
    snapshot = link["snapshot"] || %{}

    case snapshot["checksAllPassed"] || snapshot["checksPassed"] do
      count when is_integer(count) and count > 1 -> "- All #{count} checks passed."
      _ -> "- All checks passed."
    end
  end

  # The checks that failed, named with their links when the snapshot carries
  # them (the sync's summary read names them), so the wake itself says what
  # broke instead of sending the agent to ask the host. Ends with a space for
  # the sentence that follows it; empty when the snapshot does not name them.
  defp failing_checks(link) do
    case get_in(link, ["snapshot", "failedChecks"]) do
      checks when is_list(checks) and checks != [] ->
        named =
          Enum.map_join(checks, ", ", fn check ->
            if check["url"], do: "#{check["name"]} (#{check["url"]})", else: check["name"]
          end)

        "Failing checks: #{named}. "

      _ ->
        ""
    end
  end

  # Where its reviews stand overall, as the snapshot's summary read reported
  # it; its own line, or nothing when the snapshot does not say.
  defp review_state(link) do
    case get_in(link, ["snapshot", "reviewDecision"]) do
      "approved" -> "Review: approved.\n"
      "changes-requested" -> "Review: changes requested.\n"
      "review-required" -> "Review: review required.\n"
      _ -> ""
    end
  end

  defp said(%{"kind" => "review"} = activity) do
    state = activity["state"] && String.replace(activity["state"], "_", " ")
    "New review from #{activity["author"]}#{if state, do: " (#{state})"}.#{quoted(activity)}"
  end

  defp said(activity), do: "New comment from #{activity["author"]}.#{quoted(activity)}"

  defp quoted(%{"excerpt" => excerpt}) when is_binary(excerpt) and excerpt != "",
    do: ~s( "#{excerpt}")

  defp quoted(_activity), do: ""

  # Upstream's snippet length (`SNIPPET_LENGTH` in its pullRequestWatch.ts), which
  # counts the "..." of a cut quote.
  @excerpt_length 200

  @doc """
  What a wake quotes of a review's or comment's `body` (`said/1`), kept on the
  snapshot's activity as `"excerpt"` by the host reads: its Markdown with HTML comments
  and the HTML tags of its prose dropped (`without_markup/1`) and whitespace run
  together, and past 200 characters cut to 197 and "..."; nil when nothing is left.
  Dropping the tags comes before the cut, so a review bot's leading badge does not use
  up the quote (upstream #37032). Characters are graphemes, so a cut keeps a flag, a joined or
  skin-toned emoji and a combining accent whole (upstream #29633: half an emoji in
  the quote made Codex and the Anthropic API refuse the wake). No provider limits the
  length; the quote stays short because the agent reads the whole of it with `gh`.
  """
  def excerpt(body) when is_binary(body) do
    text =
      if String.valid?(body),
        do:
          body
          |> String.replace(~r/<!--.*?-->/s, " ")
          |> without_markup()
          |> String.replace(~r/\s+/u, " ")
          |> String.trim(),
        else: ""

    cond do
      text == "" -> nil
      String.length(text) <= @excerpt_length -> text
      true -> String.slice(text, 0, @excerpt_length - 3) <> "..."
    end
  end

  def excerpt(_body), do: nil

  # The HTML tags of Markdown prose, which the host renders, so they are presentation
  # and not what the reviewer said; fenced and indented code blocks pass through as
  # written. A fence opens on three or more backticks or tildes (an info string with
  # a backtick is no fence) and closes on a line of at least as many of its own;
  # indented code needs a blank line before it, as after text the indent continues
  # the paragraph.
  defp without_markup(body) do
    {parts, prose, _fence, _after_text} =
      body
      |> String.split("\n")
      |> Enum.reduce({[], [], nil, false}, fn line, {parts, prose, fence, after_text} ->
        opener = Regex.run(~r/^ {0,3}(`{3,}|~{3,})(.*)$/s, line, capture: :all_but_first)

        cond do
          fence != nil ->
            closer = String.trim(line)

            fence =
              if byte_size(closer) >= byte_size(fence) and
                   String.replace(closer, binary_part(fence, 0, 1), "") == "",
                 do: nil,
                 else: fence

            {[line | flush_prose(parts, prose)], [], fence, false}

          match?([_, _], opener) and
              not (String.starts_with?(hd(opener), "`") and
                       String.contains?(List.last(opener), "`")) ->
            {[line | flush_prose(parts, prose)], [], hd(opener), false}

          not after_text and Regex.match?(~r/^(?: {4}| {0,3}\t)\s*\S/, line) ->
            {[line | flush_prose(parts, prose)], [], nil, false}

          true ->
            {parts, [line | prose], nil, String.trim(line) != ""}
        end
      end)

    parts |> flush_prose(prose) |> Enum.reverse() |> Enum.join("\n")
  end

  defp flush_prose(parts, []), do: parts

  defp flush_prose(parts, prose),
    do: [prose |> Enum.reverse() |> Enum.join("\n") |> without_tags() | parts]

  # A code span comes first, so the tags in it stay as written; it cannot cross a blank
  # line. A tag is one of the lowercase names a host renders (`Promise<T>` is a type
  # argument) and stops at the next `<`, so an unclosed one does not rescan the rest.
  # Groups: 1 the span's backticks, 2 a closing tag's "/", 3 the tag's name.
  defp prose_markup,
    do:
      ~r/(?<!`)(`+)(?!`)(?:(?!\n[ \t\r]*\n)[\s\S])*?(?<!`)\1(?!`)|<(\/?)(a|abbr|b|blockquote|br|caption|cite|code|dd|del|details|div|dl|dt|em|h[1-6]|hr|i|img|ins|kbd|li|mark|ol|p|picture|pre|q|s|samp|small|source|span|strike|strong|sub|summary|sup|table|tbody|td|tfoot|th|thead|tr|tt|ul|var)(?=[\s\/>])(?:[^<>"']|"[^"]*"|'[^']*')*>/

  # Each tag becomes a space; an opener glued to a word (`Vec<code>`) is a type
  # argument, which stays with its closer.
  defp without_tags(prose) do
    {text, from, _kept} =
      prose_markup()
      |> Regex.scan(prose, return: :index)
      |> Enum.reduce({[], 0, %{}}, fn
        [{at, length} | groups], {text, from, kept} ->
          case groups do
            [_ticks, {_, closing_length}, {name_at, name_length}] when name_at >= 0 ->
              name = binary_part(prose, name_at, name_length)
              held = Map.get(kept, name, 0)

              cond do
                closing_length > 0 and held > 0 ->
                  {text, from, Map.put(kept, name, held - 1)}

                closing_length == 0 and at > 0 and
                    word_byte?(:binary.at(prose, at - 1)) ->
                  {text, from, Map.put(kept, name, held + 1)}

                true ->
                  {[" ", binary_part(prose, from, at - from) | text], at + length, kept}
              end

            # A code span.
            _ ->
              {text, from, kept}
          end
      end)

    IO.iodata_to_binary([Enum.reverse(text), binary_part(prose, from, byte_size(prose) - from)])
  end

  defp word_byte?(byte),
    do: byte in ?a..?z or byte in ?A..?Z or byte in ?0..?9 or byte == ?_

  defp label(:checks_failing), do: "checks failing"
  defp label(:no_checks), do: "no checks reported"
  defp label(:checks_passing), do: "checks pass"
  defp label(:checks_passed), do: "checks passed"
  defp label(:awaiting_approval), do: "checks await approval"
  defp label(:conflicting), do: "merge conflict"
  defp label(:needs_rebase), do: "needs a rebase"
  defp label(:merged), do: "merged"
  defp label(:closed), do: "closed"
  defp label(:refused), do: "stopped watching, access refused"
  defp label(:only_comments), do: "stopped watching, only comments"
  defp label({:left_merge_queue, _}), do: "left merge queue"
  defp label({:activity, %{"kind" => "review"}}), do: "new review"
  defp label({:activity, _}), do: "new comment"

  defp outcome(changes) do
    failed_queue? = {:left_merge_queue, "failed_checks"} in changes

    cond do
      failed_queue? or
          Enum.any?(changes, &(&1 in [:checks_failing, :conflicting, :needs_rebase, :refused])) ->
        "failed"

      :closed in changes ->
        "cancelled"

      Enum.any?(changes, &(&1 in [:merged, :checks_passing, :checks_passed])) ->
        "completed"

      true ->
        "updated"
    end
  end
end
