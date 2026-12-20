defmodule HalC2.Vcs.Watch do
  @moduledoc """
  One checkout's status for the clients watching it (`subscribeVcsStatus`).

  A watcher starts with its first subscriber and stops with its last. Subscribers
  get `{:hal_c2_vcs, cwd, event}` messages shaped as `VcsStatusStreamEvent`, only when
  something changed. Local status is read again when told (`refresh/1`: a turn
  ended, a git action ran); remote status is fetched on the background activity
  settings' `automaticGitFetchInterval` (never at 0) while a client in front shows
  this checkout (`HalC2.BackgroundPolicy`), and a clean checkout of its default branch
  that fell behind is fast-forwarded when the project says `defaultAutoPull`; the local
  status is read again after, so it is never older than the counts beside it. An MC
  without automatic actions
  (`HAL_C2_MC_NO_AUTO_ACTIONS`) only fetches when asked (`vcs.refreshStatus`).

  The status is read in several places at once (a turn's end looks the pull request up
  off this process, `vcs.refreshStatus` reads it all in its caller), so each read is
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
      {:ok, watch} -> GenServer.call(watch, {:subscribe, pid, ref}, 30_000)
      {:error, {:already_started, watch}} -> GenServer.call(watch, {:subscribe, pid, ref}, 30_000)
    end
  end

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

  @impl true
  def init(cwd) do
    read = stamp()

    {:ok,
     %{
       cwd: cwd,
       subscribers: %{},
       local: Vcs.local_status(cwd),
       remote: Vcs.remote_status(cwd, pr: true),
       timer: schedule_fetch(),
       pr_branch: Git.current_branch(cwd),
       read: read,
       pr_read: read,
       lookup: nil,
       reading: nil,
       followed: nil
     }, {:continue, :follow}}
  end

  @impl true
  def handle_continue(:follow, state), do: {:noreply, follow(state)}

  @impl true
  def handle_call({:subscribe, pid, ref}, _from, state) do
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
  # process (`start_read/1`). Every read that began before this one loses to it.
  def handle_cast(:refresh, state) do
    read_at = stamp()
    branch = Git.current_branch(state.cwd)
    same? = branch == state.pr_branch

    # A switched branch has no pull request yet; none read before the switch is its.
    pr_read = if same?, do: state.pr_read, else: read_at
    state = %{state | pr_branch: branch, read: read_at, pr_read: pr_read}

    state =
      case on_branch(state.local, branch) do
        same when same == state.local -> state
        local -> update(state, local, state.remote && Map.put(state.remote, "pr", nil))
      end

    {:noreply, read(state, :read)}
  end

  # The full read lands when nothing began after it. A local change keeps the pull
  # request last looked up while the checkout stays on the branch it was looked up for
  # (`pr_branch`); the timer refreshes it.
  def handle_cast({:read, read_at, local, remote}, state) when read_at > state.read do
    local = if match?({:ok, _}, local), do: elem(local, 1), else: state.local
    branch = local["refName"]
    same? = branch == state.pr_branch
    remote = remote && Map.put(remote, "pr", if(same?, do: state.remote && state.remote["pr"]))
    pr_read = if same?, do: state.pr_read, else: read_at
    state = %{state | pr_branch: branch, read: read_at, pr_read: pr_read}
    {:noreply, update(state, local, remote)}
  end

  def handle_cast({:read, _read_at, _local, _remote}, state), do: {:noreply, state}

  # The timed fetch's read lands as a stamped one (`publish/4`). Its pull request was
  # looked up on `branch`, HEAD when the read began: one read on a branch left meanwhile is
  # not the local status's, and a status git cannot give now keeps the last one, on HEAD.
  def handle_cast({:fetched, read_at, branch, local, remote}, state) do
    {local, remote} =
      case local do
        {:ok, %{"refName" => ^branch} = local} -> {local, remote}
        {:ok, local} -> {local, remote && Map.put(remote, "pr", nil)}
        {:error, _} -> {on_branch(state.local, branch), remote}
      end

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
    remote = Map.put(state.remote || found, "pr", found["pr"])
    {:noreply, update(%{state | pr_read: read_at}, state.local, remote)}
  end

  def handle_cast({:pr_found, _branch, _remote, _read_at}, state), do: {:noreply, state}

  # A read that began before the status held was read keeps that local status and those
  # counts, and one that began before the pull request held was read keeps that pull
  # request. An older read's pull request is taken only for the branch it is held for.
  # The newest read's pull request is its branch's, so a refresh there keeps it; a pull
  # request held from a newer read stays only while the branch does.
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

        {:noreply, update(state, local, remote && Map.put(remote, "pr", pr))}

      newer_pr? and state.remote != nil and local["refName"] == state.pr_branch ->
        remote = Map.put(state.remote, "pr", remote && remote["pr"])
        {:noreply, update(%{state | pr_read: read_at}, state.local, remote)}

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
     |> Map.put_new(:reading, nil)}
  end

  # The fetch runs off this process like a refresh's full read (`start_read/2`), so a
  # refresh meanwhile still shows HEAD at once.
  @impl true
  def handle_info(:fetch, state) do
    scope = %{"type" => "vcs-status", "cwd" => state.cwd}
    state = %{state | timer: schedule_fetch()}

    if Application.get_env(:hal_c2, :auto_actions, true) and
         HalC2.BackgroundPolicy.run_scope_work?(scope),
       do: {:noreply, read(state, :fetch)},
       else: {:noreply, state}
  end

  def handle_info(:fetch_off, state), do: {:noreply, %{state | timer: schedule_fetch()}}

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

  # A watched checkout that fell behind is fast-forwarded when its project says
  # `defaultAutoPull` and it is safe: on its default branch, clean, with nothing of its
  # own to push (the same rule as `HalC2.Projects.auto_pull/0` at boot).
  defp maybe_auto_pull(cwd, remote) do
    # The counts first: the working tree is read only for a branch that fell behind.
    with %{"hasUpstream" => true, "aheadCount" => 0, "behindCount" => behind} when behind > 0 <-
           remote,
         %{"isRepo" => true, "isDefaultRef" => true, "hasWorkingTreeChanges" => false} <-
           Vcs.local_status(cwd),
         id when is_binary(id) <- HalC2.Projects.at(cwd),
         true <- HalC2.Settings.for_project(id)["defaultAutoPull"] == true,
         pulled <- Vcs.pull(%{"cwd" => cwd}) do
      case pulled do
        {:error, error} ->
          require Logger
          Logger.warning("automatic pull of #{cwd} failed: #{inspect(error)}")
          remote

        # The pre-pull status is stale (still behind): read the repository again.
        _ ->
          Vcs.remote_status(cwd, pr: true) || remote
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
        if remote = Vcs.remote_status(cwd, pr: :fresh),
          do: GenServer.cast(watcher, {:pr_found, branch, remote, read_at})
      end)

    %{state | lookup: {ref, false, pid}}
  end

  # One full read at a time, `kind` `:read` or `:fetch`; those asked for meanwhile share
  # the one that follows it, a fetch when any of them was.
  defp read(%{reading: {ref, next, pid}} = state, kind),
    do: %{state | reading: {ref, if(:fetch in [next, kind], do: :fetch, else: true), pid}}

  defp read(state, kind), do: start_read(state, kind)

  defp start_read(state, :read) do
    watcher = self()
    {cwd, read_at} = {state.cwd, stamp()}

    {pid, ref} =
      spawn_monitor(fn ->
        remote = Vcs.remote_status(cwd)
        GenServer.cast(watcher, {:read, read_at, Vcs.read_status(cwd), remote})
      end)

    %{state | reading: {ref, false, pid}}
  end

  # Fetched first, then stamped: the fetch can move the base the Changes totals are
  # counted against, and a read that began while it ran is older (upstream #28600).
  defp start_read(state, :fetch) do
    watcher = self()
    cwd = state.cwd

    {pid, ref} =
      spawn_monitor(fn ->
        Vcs.fetch_upstream(cwd, Git.current_branch(cwd))
        read_at = stamp()
        branch = Git.current_branch(cwd)
        remote = maybe_auto_pull(cwd, Vcs.remote_status(cwd, pr: true))
        GenServer.cast(watcher, {:fetched, read_at, branch, Vcs.read_status(cwd), remote})
      end)

    %{state | reading: {ref, false, pid}}
  end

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
    case HalC2.BackgroundPolicy.settings()["automaticGitFetchInterval"] do
      ms when is_integer(ms) and ms > 0 -> {:fetch, Process.send_after(self(), :fetch, ms)}
      _ -> {:fetch_off, Process.send_after(self(), :fetch_off, 30_000)}
    end
  end
end
