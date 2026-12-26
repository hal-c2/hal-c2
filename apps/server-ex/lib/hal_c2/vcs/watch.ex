defmodule HalC2.Vcs.Watch do
  @moduledoc """
  One checkout's status for the clients watching it (`subscribeVcsStatus`).

  A watcher starts with its first subscriber and stops with its last. Subscribers
  get `{:hal_c2_vcs, cwd, event}` messages shaped as `VcsStatusStreamEvent`, only when
  something changed. Local status is read again when told (`refresh/1`: a turn
  ended, a git action ran); remote status is fetched on the background activity
  settings' `automaticGitFetchInterval` (never at 0) while a client in front shows
  this checkout (`HalC2.BackgroundPolicy`), less often from a remote that keeps failing
  (`HalC2.Vcs.Fetches`), and a clean checkout of its default branch
  that fell behind is fast-forwarded when the project says `defaultAutoPull`; the local
  status is read again after, so it is never older than the counts beside it. An MC
  without automatic actions
  (`HAL_C2_MC_NO_AUTO_ACTIONS`) only fetches when asked (`vcs.refreshStatus`).

  The status is read in several places at once (a turn's end looks the pull request up
  off this process, `vcs.refreshStatus` in `HalC2.Vcs.Refreshes`), so each read is
  stamped when it begins (`stamp/0`). One that began before the status held was read
  leaves its local status and counts out, and one that began before the pull request
  held was read leaves the pull request: a slow read cannot put back a branch switched
  away from, nor hide a pull request a later one found.

  A refresh reads HEAD first and publishes a branch it moved to at once; the full read
  (the working tree's diff, the counts) runs off this process, one at a time, and lands
  only if no read began after it. The timed fetch is such a read too, so neither a slow
  diff in a large checkout nor a slow remote holds back the branch or the next refresh
  (upstream #36072).

  The threads working in the checkout follow the branch its status names: when the
  watcher starts (it may have moved while nobody watched) and each time a read shows
  another branch, whatever checked it out (an agent, a terminal, another client), every
  thread whose worktree is this checkout, by any path to it, takes that branch (upstream
  #31599, #23422). A detached HEAD names no branch and moves none. Each time is a
  receipt, `[:hal_c2, :vcs, :branch_followed]` telemetry with `%{cwd:, branch:}`.

  Every git the watcher reads with has a time limit, so a git that hangs (a stuck credential
  helper, an fsmonitor, a network filesystem) holds neither the watcher nor its subscribers
  (hal-c2#3312). Each read, the first one included, gets git status's limit as a whole
  (`Vcs.status_timeout/0`), and HEAD, read on this process, a few seconds. A read that runs
  past it is dropped: the status held stands until the next refresh or timed fetch reads
  the checkout again. The automatic pull, off this process, gets a checkout's limit
  (`Vcs.pull/1`, hal-c2#3394): one past it is stopped and logged as failed, and the read
  goes on with the counts from before it.

  A checkout whose folder or git directory is gone (its worktree was removed) closes the
  watch: it shows no repository, its timer stops and no git runs for it any more
  (upstream #34774).
  The process stays for the subscribers it has, who would otherwise hear nothing of a
  worktree made at the same path again: the next subscription or refresh that finds a
  repository there starts afresh, with a first read and a timer.
  """

  use GenServer, restart: :temporary

  alias HalC2.Git
  alias HalC2.Vcs

  @registry HalC2.Vcs.Registry
  @supervisor HalC2.Vcs.Supervisor
  @followed [:hal_c2, :vcs, :branch_followed]

  @doc "Adds `pid` as a subscriber under `ref` (`HalC2.Watchers`); returns the snapshot event."
  def subscribe(cwd, pid, ref \\ nil) do
    case DynamicSupervisor.start_child(@supervisor, {__MODULE__, cwd}) do
      {:ok, watch} -> call_subscribe(watch, pid, ref)
      {:error, {:already_started, watch}} -> call_subscribe(watch, pid, ref)
    end
  end

  # A new watcher answers once its first read, bounded by the status limit, is done.
  defp call_subscribe(watch, pid, ref),
    do: GenServer.call(watch, {:subscribe, pid, ref}, Vcs.status_timeout() + 5_000)

  def unsubscribe(cwd, pid, ref \\ nil) do
    if watch = lookup(cwd), do: GenServer.cast(watch, {:unsubscribe, pid, ref})
    :ok
  end

  @doc """
  Reads the checkout's status again if anyone watches it. Whatever changed the checkout
  (a branch switched, a pull, a turn) may have changed the files Space pages are of, so
  they look again too (`HalC2.Space.Files`).
  """
  def refresh(cwd) do
    HalC2.Space.Files.changed(cwd)
    if watch = lookup(cwd), do: GenServer.cast(watch, :refresh)
    :ok
  end

  @doc """
  Like `refresh/1` after a branch switch, but returns once the watcher, if any, has
  published the new branch: a client told the switch is done never sees the old one
  again (upstream #28575).
  """
  def switched(cwd) do
    HalC2.Space.Files.changed(cwd)

    if watch = lookup(cwd) do
      try do
        GenServer.call(watch, :refresh, 5_000)
      catch
        # A watcher held up elsewhere still reads the branch next; nothing waits on it.
        :exit, _ -> :ok
      end
    end

    :ok
  end

  @doc """
  A client came back to a window showing `cwd` (`HalC2.BackgroundPolicy`): its local
  status is read again if anyone watches it. Nothing is fetched or pulled.
  """
  def came_back(cwd) do
    if watch = lookup(cwd), do: GenServer.cast(watch, :refresh)
    :ok
  end

  @doc """
  A turn in `cwd` ended: like `refresh/1`, and the branch's pull request is looked up
  again at once (someone may have opened one meanwhile). Only for the turn's thread's
  own branch: not when the checkout is on no branch or its default branch, when
  `own_branch?` (asked with the checked-out branch, when the lookup is due) says it is
  not the thread's or a newer turn of it runs, or when background work is paused for it.
  """
  def turn_ended(cwd, own_branch?) when is_function(own_branch?, 1) do
    HalC2.Space.Files.changed(cwd)
    if watch = lookup(cwd), do: GenServer.cast(watch, {:turn_ended, own_branch?})
    :ok
  end

  @doc """
  Hands freshly read status to the watcher, if any, to publish. `read_at` is the
  `stamp/0` taken before the status was read.
  """
  def publish(cwd, local, remote, read_at) do
    if watch = lookup(cwd), do: GenServer.cast(watch, {:publish, local, remote, read_at})
    :ok
  end

  @doc "Orders reads of the status: take one before reading, for `publish/4`."
  def stamp, do: System.unique_integer([:monotonic])

  def start_link(cwd),
    do: GenServer.start_link(__MODULE__, cwd, name: {:via, Registry, {@registry, cwd}})

  # Nil also when the registry is not running (an MC started without watchers).
  defp lookup(cwd) do
    case Registry.lookup(@registry, cwd) do
      [{pid, _}] -> pid
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  # The first read runs after `init/1`, so the supervisor starting watchers for other
  # checkouts is not held behind it.
  @impl true
  def init(cwd) do
    read = stamp()

    {:ok,
     %{
       cwd: cwd,
       subscribers: %{},
       local: nil,
       remote: nil,
       timer: schedule_fetch(),
       # When the timed fetch last fired: that is when it was due, however long it waits
       # behind a read (`HalC2.Vcs.Fetches`).
       ticked: nil,
       pr_branch: nil,
       read: read,
       pr_read: read,
       lookup: nil,
       reading: nil,
       followed: nil,
       git_dir: nil,
       closed: false
     }, {:continue, :read}}
  end

  @impl true
  def handle_continue(:read, state), do: {:noreply, first_read(state)}

  @impl true
  def handle_call({:subscribe, pid, ref}, _from, state) do
    state = check_open(state)
    subscribers = HalC2.Watchers.add(state.subscribers, pid, ref)

    {:reply, %{"_tag" => "snapshot", "local" => state.local, "remote" => state.remote},
     %{state | subscribers: subscribers}}
  end

  def handle_call(:refresh, _from, state) do
    {:noreply, state} = handle_cast(:refresh, state)
    {:reply, :ok, state}
  end

  @impl true
  def handle_cast({:unsubscribe, pid, ref}, state) do
    case HalC2.Watchers.remove(state.subscribers, pid, ref) do
      same when same == state.subscribers -> {:noreply, state}
      subscribers -> stop_if_idle(%{state | subscribers: subscribers})
    end
  end

  # HEAD is read here and a new branch published at once; the rest is read off this
  # process (`start_read/2`). Every read that began before this one loses to it. A HEAD
  # git does not give in time leaves what is held to the full read.
  def handle_cast(:refresh, state) do
    case check_open(state) do
      %{closed: true} = state ->
        {:noreply, state}

      state ->
        state = if(state.git_dir, do: state, else: %{state | git_dir: git_dir(state.cwd)})

        case head(state.cwd) do
          {:ok, branch} -> {:noreply, read(on_head(state, branch), :read)}
          :error -> {:noreply, read(state, :read)}
        end
    end
  end

  # The full read lands when nothing began after it. A local change keeps the pull
  # request last looked up while the checkout stays on the branch it was looked up for
  # (`pr_branch`); the timer refreshes it.
  def handle_cast({:read, read_at, local, remote}, state) when read_at > state.read do
    local = if match?({:ok, _}, local), do: elem(local, 1), else: state.local
    branch = local["refName"]
    same? = branch == state.pr_branch
    pr = if(same?, do: state.remote && state.remote["pr"])
    pr_read = if same?, do: state.pr_read, else: read_at
    state = %{state | pr_branch: branch, read: read_at, pr_read: pr_read}
    {:noreply, state |> update(local, remote && Map.put(remote, "pr", pr)) |> recount(remote)}
  end

  def handle_cast({:read, _read_at, _local, _remote}, state), do: {:noreply, state}

  # The timed fetch's read lands as a stamped one (`publish/4`). Its remote half was read on
  # `branch`, HEAD when the read began: with the branch switched meanwhile it is not the
  # local status's, whose own is read next. A status git cannot give now keeps the last
  # one, on HEAD.
  def handle_cast({:fetched, read_at, branch, {:ok, %{"refName" => now} = local}, remote}, state)
      when now != branch and not state.closed do
    remote = remote && Vcs.empty_remote()
    handle_cast({:publish, local, remote, read_at}, read(state, :read))
  end

  def handle_cast({:fetched, read_at, branch, local, remote}, state) do
    local = if match?({:ok, _}, local), do: elem(local, 1), else: on_branch(state.local, branch)
    handle_cast({:publish, local, remote, read_at}, state)
  end

  # A turn's end looks the pull request up afresh, off this process so subscribers are not
  # held behind the host; turns ending meanwhile share the lookup that follows it.
  def handle_cast({:turn_ended, own_branch?}, state) do
    {:noreply, state} = handle_cast(:refresh, state)
    scope = %{"type" => "vcs-status", "cwd" => state.cwd}
    branch = state.pr_branch

    cond do
      is_nil(branch) or Vcs.default_ref?(branch, state.local["defaultRefName"]) or
        not HalC2.BackgroundPolicy.run_scope_work?(scope) or not own_branch?.(branch) ->
        {:noreply, state}

      state.lookup ->
        {:noreply, %{state | lookup: put_elem(state.lookup, 1, true)}}

      true ->
        {:noreply, start_lookup(state)}
    end
  end

  # Only the pull request is the lookup's: counts a refresh published meanwhile stay.
  def handle_cast({:pr_found, branch, found, read_at}, %{pr_branch: branch} = state)
      when read_at > state.pr_read do
    counted = state.remote || found
    remote = Map.put(counted, "pr", found["pr"])
    {:noreply, %{state | pr_read: read_at} |> update(state.local, remote) |> recount(counted)}
  end

  def handle_cast({:pr_found, _branch, _remote, _read_at}, state), do: {:noreply, state}

  # A read that began before the status held was read keeps that local status and those
  # counts, and one that began before the pull request held was read keeps that pull
  # request. An older read's pull request is taken only for the branch it is held for.
  # The newest read's pull request is its branch's, so a refresh there keeps it; a pull
  # request held from a newer read stays only while the branch does. A closed watch takes
  # none of it: it reads the checkout itself once that is back.
  def handle_cast({:publish, _local, _remote, _read_at}, %{closed: true} = state),
    do: {:noreply, check_open(state)}

  def handle_cast({:publish, local, remote, read_at}, state) do
    newer_pr? = read_at > state.pr_read

    cond do
      read_at > state.read ->
        branch = local["refName"]

        pr =
          cond do
            newer_pr? -> remote && remote["pr"]
            branch == state.pr_branch -> state.remote && state.remote["pr"]
            true -> nil
          end

        state = %{
          state
          | pr_branch: branch,
            read: read_at,
            pr_read: max(read_at, state.pr_read)
        }

        {:noreply, state |> update(local, remote && Map.put(remote, "pr", pr)) |> recount(remote)}

      newer_pr? and state.remote != nil and local["refName"] == state.pr_branch ->
        counted = state.remote
        remote = Map.put(counted, "pr", remote && remote["pr"])
        {:noreply, %{state | pr_read: read_at} |> update(state.local, remote) |> recount(counted)}

      true ->
        {:noreply, state}
    end
  end

  # Casts queued across a hot upgrade, from before reads were stamped: their read began
  # before the upgrade, so before any read this code stamps, and loses to what is held.
  def handle_cast({:pr_found, branch, found}, state),
    do: handle_cast({:pr_found, branch, found, state.pr_read}, state)

  def handle_cast({:publish, local, remote}, state),
    do: handle_cast({:publish, local, remote, min(state.read, state.pr_read)}, state)

  # From before a turn's end said whose it was: looked up as it was then.
  def handle_cast(:turn_ended, state), do: handle_cast({:turn_ended, fn _ -> true end}, state)

  @impl true
  def code_change(_old, state, _extra) do
    {:ok,
     state
     |> Map.put_new(:pr_read, stamp())
     |> Map.put_new(:read, stamp())
     |> Map.put_new(:followed, nil)
     |> Map.put_new(:reading, nil)
     |> Map.put_new(:git_dir, nil)
     |> Map.put_new(:closed, false)
     |> Map.put_new(:ticked, nil)}
  end

  # The fetch runs off this process like a refresh's full read (`start_read/2`), so a
  # refresh meanwhile still shows HEAD at once.
  @impl true
  def handle_info(tick, state) when tick in [:fetch, :fetch_off] do
    # Read before the next one is armed, so two are never less than the interval apart.
    at = Vcs.now()

    if state.closed or gone?(state),
      do: {:noreply, check_open(state)},
      else: {:noreply, tick(tick, %{state | ticked: at, timer: schedule_fetch()})}
  end

  def handle_info({:DOWN, ref, :process, _pid, _}, %{lookup: {ref, again?, _}} = state) do
    state = %{state | lookup: nil}
    {:noreply, if(again?, do: start_lookup(state), else: state)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _}, %{reading: {ref, next, _}} = state) do
    state = %{state | reading: nil}

    case next do
      false -> {:noreply, state}
      true -> {:noreply, start_read(state, :read)}
      :fetch -> {:noreply, start_read(state, :fetch)}
    end
  end

  def handle_info({:DOWN, ref, :process, pid, _}, state) do
    case HalC2.Watchers.down(state.subscribers, ref, pid) do
      same when same == state.subscribers -> {:noreply, state}
      subscribers -> stop_if_idle(%{state | subscribers: subscribers})
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp tick(:fetch_off, state), do: state

  defp tick(:fetch, state) do
    scope = %{"type" => "vcs-status", "cwd" => state.cwd}

    if Application.get_env(:hal_c2, :auto_actions, true) and
         HalC2.BackgroundPolicy.run_scope_work?(scope),
       do: read(state, :fetch),
       else: state
  end

  # One that runs past the limit shows the checkout as one whose status cannot be read
  # (`Vcs.local_status/1`) until the next refresh or timed fetch reads it.
  defp first_read(%{cwd: cwd} = state) do
    {git_dir, local, remote, branch} =
      case bounded(fn ->
             {git_dir(cwd), Vcs.read_halves(cwd, pr: true, check_lock: false),
              Git.current_branch(cwd)}
           end) do
        {:ok, {git_dir, {{:ok, local}, remote}, branch}} -> {git_dir, local, remote, branch}
        {:ok, {git_dir, {_error, remote}, branch}} -> {git_dir, Vcs.not_a_repo(), remote, branch}
        _ -> {nil, Vcs.not_a_repo(), nil, nil}
      end

    update(%{state | git_dir: git_dir || state.git_dir, pr_branch: branch}, local, remote)
  end

  # Closes the watch once the checkout is gone, and opens a closed one again when a
  # repository is back at its path.
  defp check_open(%{closed: false} = state),
    do: if(gone?(state), do: state |> close() |> check_open(), else: state)

  defp check_open(state) do
    case File.dir?(state.cwd) && git_dir(state.cwd) do
      dir when is_binary(dir) ->
        read = stamp()

        first_read(%{
          state
          | closed: false,
            git_dir: dir,
            timer: schedule_fetch(),
            read: read,
            pr_read: read
        })

      _ ->
        state
    end
  end

  # Every read under way began before this one, so none of them lands, and none follows.
  defp close(state) do
    cancel_fetch(state.timer)
    read = stamp()

    update(
      %{
        state
        | closed: true,
          git_dir: nil,
          timer: nil,
          pr_branch: nil,
          followed: nil,
          read: read,
          pr_read: read,
          reading: state.reading && put_elem(state.reading, 1, false),
          lookup: state.lookup && put_elem(state.lookup, 1, false)
      },
      Vcs.not_a_repo(),
      nil
    )
  end

  # A worktree whose folder was deleted keeps its git directory until git prunes, and a
  # folder made anew at a removed worktree's path is no checkout, so both have to be there.
  # A checkout in no repository, or whose git never said, has only its folder to go by.
  # Raw, so a folder that does not answer holds up this watch alone, not the file server.
  defp gone?(state),
    do: not Enum.all?([state.cwd, state.git_dir || state.cwd], &File.dir?(&1, [:raw]))

  # Nil for a folder in no repository, or a git that does not answer in time.
  defp git_dir(cwd) do
    case Git.ok(cwd, ~w(rev-parse --absolute-git-dir), timeout: head_limit()) do
      {:ok, dir} -> String.trim(dir)
      _ -> nil
    end
  end

  # A watched checkout that fell behind is fast-forwarded when its project says
  # `defaultAutoPull` and it is safe: on its default branch, clean, with nothing of its
  # own to push (the same rule as `HalC2.Projects.auto_pull/0` at boot).
  defp maybe_auto_pull(cwd, remote) do
    # The counts first: the working tree is read only for a branch that fell behind.
    with %{"hasUpstream" => true, "aheadCount" => 0, "behindCount" => behind} when behind > 0 <-
           remote,
         {:ok, %{"isRepo" => true, "isDefaultRef" => true, "hasWorkingTreeChanges" => false}} <-
           bounded(fn -> Vcs.local_status(cwd) end),
         id when is_binary(id) <- HalC2.Projects.at(cwd),
         true <- HalC2.Settings.for_project(id)["defaultAutoPull"] == true,
         pulled <- Vcs.pull(%{"cwd" => cwd}, unattended: true) do
      case pulled do
        {:error, error} ->
          require Logger
          Logger.warning("automatic pull of #{cwd} failed: #{inspect(error)}")
          remote

        # The pre-pull status is stale (still behind): read the repository again.
        _ ->
          case bounded(fn -> Vcs.remote_status(cwd, pr: true) end) do
            {:ok, %{} = pulled} -> pulled
            _ -> remote
          end
      end
    else
      _ -> remote
    end
  end

  defp start_lookup(state) do
    watcher = self()
    {cwd, branch, read_at} = {state.cwd, state.pr_branch, stamp()}

    {pid, ref} =
      spawn_monitor(fn ->
        with {:ok, %{} = remote} <- bounded(fn -> Vcs.remote_status(cwd, pr: :fresh) end),
             do: GenServer.cast(watcher, {:pr_found, branch, remote, read_at})
      end)

    %{state | lookup: {ref, false, pid}}
  end

  # A merged pull request's commits are not counted as ahead (`Vcs.remote_status/2`), so
  # counts read beside another pull request (`counted`'s) than the one now held are read
  # again when either is merged. That read is given the one held, so it is the last.
  defp recount(state, counted) do
    prs = [counted && counted["pr"], state.remote && state.remote["pr"]]

    if counted != nil and match?([_, _], Enum.uniq(prs)) and
         Enum.any?(prs, &match?(%{"state" => "merged"}, &1)),
       do: read(state, :read),
       else: state
  end

  # Counts name the pull request their read was given, whatever branch it found: a read
  # that cannot finish (a locked index) then never asks for itself again.
  defp given(nil, _held), do: nil
  defp given(remote, {_branch, pr}), do: Map.put(remote, "pr", pr)

  # One full read at a time, `kind` `:read` or `:fetch`; those asked for meanwhile share
  # the one that follows it, a fetch when any of them was.
  defp read(%{reading: {ref, next, pid}} = state, kind),
    do: %{state | reading: {ref, if(:fetch in [next, kind], do: :fetch, else: true), pid}}

  defp read(state, kind), do: start_read(state, kind)

  defp start_read(state, :read) do
    watcher = self()
    {cwd, read_at} = {state.cwd, stamp()}
    held = {state.pr_branch, state.remote && state.remote["pr"]}

    {pid, ref} =
      spawn_monitor(fn ->
        with {:ok, {local, remote}} <- bounded(fn -> Vcs.read_halves(cwd, held: held) end),
             do: GenServer.cast(watcher, {:read, read_at, local, given(remote, held)})
      end)

    %{state | reading: {ref, false, pid}}
  end

  # Fetched first, then stamped: the fetch can move the base the Changes totals are
  # counted against, and a read that began while it ran is older (upstream #28600). The
  # automatic pull is a git action, not a read: it gets its own, longer limit (`Vcs.pull/1`).
  defp start_read(state, :fetch) do
    watcher = self()
    cwd = state.cwd
    {at, interval} = {state.ticked || Vcs.now(), fetch_interval()}

    {pid, ref} =
      spawn_monitor(fn ->
        Vcs.fetch_upstream_timed(cwd, at, interval)
        read_at = stamp()

        with {:ok, {branch, remote}} <-
               bounded(fn -> {Git.current_branch(cwd), Vcs.remote_status(cwd, pr: true)} end),
             remote = maybe_auto_pull(cwd, remote),
             {:ok, local} <- bounded(fn -> Vcs.read_status(cwd) end),
             do: GenServer.cast(watcher, {:fetched, read_at, branch, local, remote})
      end)

    %{state | reading: {ref, false, pid}}
  end

  defp on_head(state, branch) do
    read_at = stamp()
    same? = branch == state.pr_branch

    # Nothing of a switched branch's remote half is read yet, and what is held (the
    # upstream, the counts, the pull request) is the branch's that was left.
    pr_read = if same?, do: state.pr_read, else: read_at
    state = %{state | pr_branch: branch, read: read_at, pr_read: pr_read}

    case on_branch(state.local, branch) do
      same when same == state.local -> state
      local -> update(state, local, state.remote && Vcs.empty_remote())
    end
  end

  # HEAD's branch, nil when detached; `:error` when git did not answer within the few
  # seconds the index lock check gets (`:vcs_status_limits` overrides them).
  defp head(cwd) do
    case Git.ok(cwd, ~w(symbolic-ref -q HEAD), timeout: head_limit()) do
      {:ok, "refs/heads/" <> branch} -> {:ok, String.trim(branch)}
      {:ok, _} -> {:ok, nil}
      {:error, {_status, _err}} -> {:ok, nil}
      {:error, _not_answered} -> :error
    end
  end

  defp head_limit, do: Application.get_env(:hal_c2, :vcs_status_limits, [])[:timeout] || 5_000

  # Runs one of the watcher's reads within git status's time limit (`Git.within/2`).
  defp bounded(fun), do: Git.within(Vcs.status_timeout(), fun)

  # The status held, naming `branch` (HEAD, read alone) as the one checked out.
  defp on_branch(%{"isRepo" => true, "refName" => shown} = local, branch)
       when is_binary(branch) and branch != shown do
    default? = Vcs.default_ref?(branch, local["defaultRefName"])
    %{local | "refName" => branch} |> Map.put("isDefaultRef", default?)
  end

  defp on_branch(local, _branch), do: local

  defp update(state, local, remote) do
    if local != state.local, do: broadcast(state, %{"_tag" => "localUpdated", "local" => local})

    if remote != state.remote,
      do: broadcast(state, %{"_tag" => "remoteUpdated", "remote" => remote})

    follow(%{state | local: local, remote: remote})
  end

  # The threads in this checkout take the branch its status names, once per change.
  defp follow(%{local: %{"refName" => branch}, followed: followed} = state)
       when is_binary(branch) and branch != followed do
    canonical = canonical(state.cwd)

    for {{_mc, id}, {"thread", %{"worktreePath" => path} = row}} <-
          HalC2.Shell.query(mc: :local, kind: "thread", present: "worktreePath"),
        row["deletedAt"] == nil and row["branch"] != branch,
        path == state.cwd or canonical(path) == canonical do
      # Rejected (the thread moved to another worktree meanwhile), it is left as it is.
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.metadata.update",
        "threadId" => id,
        "branch" => branch,
        "expectedWorktreePath" => path
      })
    end

    :telemetry.execute(@followed, %{}, %{cwd: state.cwd, branch: branch})
    %{state | followed: branch}
  end

  defp follow(state), do: state

  defp canonical(path), do: HalC2.Paths.canonical(path) || Path.expand(path)

  defp broadcast(state, event) do
    HalC2.Watchers.notify(state.subscribers, {:hal_c2_vcs, state.cwd, event})
  end

  defp stop_if_idle(%{subscribers: subscribers} = state) when map_size(subscribers) == 0,
    do: {:stop, :normal, state}

  defp stop_if_idle(state), do: {:noreply, state}

  # Checked again every 30 s while fetching is off, so turning it on takes effect.
  # The timer is kept as `{message, ref}`: what fires next, and when.
  defp schedule_fetch do
    case fetch_interval() do
      0 -> {:fetch_off, Process.send_after(self(), :fetch_off, 30_000)}
      ms -> {:fetch, Process.send_after(self(), :fetch, ms)}
    end
  end

  # 0 for never.
  defp fetch_interval do
    case HalC2.BackgroundPolicy.settings()["automaticGitFetchInterval"] do
      ms when is_integer(ms) and ms > 0 -> ms
      _ -> 0
    end
  end

  # A tick already sent goes with its timer, so a watch opened again has only its own.
  defp cancel_fetch({message, timer}) do
    if Process.cancel_timer(timer) == false do
      receive do
        ^message -> :ok
      after
        0 -> :ok
      end
    end
  end
end
