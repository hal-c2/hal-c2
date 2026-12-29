defmodule HalC2.StorageCleanup do
  @moduledoc """
  Removes what the user's storage settings say may go:
  thread worktrees under `<home>/worktrees` (after days idle, days after their
  thread settled, once merged, once their thread is deleted, or when their branch
  is already in the default branch), browser artifacts and rotated logs (`*.log.N`,
  `*.ndjson.N` under `<home>/logs`) past their age, and threads' temp folders
  (`HalC2.Scratch`), the one rule on by default, since nothing in them is anyone's
  to keep.

  A sweep runs an hour apart, when the cleanup settings change, and when an agent
  session stops while a deleted thread's worktree waits on it (`session_stopped/1`),
  released, crashed or exited by itself (`watch_session/1`). It is deliberately
  timid: a worktree goes only when one thread owns it (alone, or with
  the subagents it delegated to on its branch), all of them idle, nothing (a
  terminal, a provider session, another project, unpublished submodule work)
  lives in it, it is a linked checkout on the thread's branch with nothing to lose,
  and all of that still holds, with the same rules, just before removal. What there
  is to lose is the rules' `worktreeKeepWhen`: "any-local-files" (the default)
  counts changed, untracked and ignored files besides `node_modules`;
  "uncommitted-changes" leaves out ignored files; "tracked-changes" counts only
  edits to tracked files, and the removal cleans away the untracked ones first. A
  repository nested in the worktree, outside `node_modules`, keeps it under every
  choice. Any other choice counts as "any-local-files".
  The last look and the removal hold the worktree's `HalC2.WorkspaceLease`, which
  terminals take while they start. The branch and path stay on the thread, so it
  can check the worktree out again.

  `branchOnMerge` also deletes the thread's local branch, with its worktree or once that
  is gone, when its pull request merged with the branch at that commit and no other
  thread and no checkout is on it (`HalC2.Vcs.delete_merged_branch/3`, which keeps the
  commit for the thread to come back to). The remote's branch is left alone.

  Each sweep's worktree results, removed, kept or failed and why, are its report
  (`report/0`).
  """

  use GenServer

  require Logger

  alias HalC2.Git
  alias HalC2.Orchestration.LimitRecovery
  alias HalC2.Orchestration.SettleAction
  alias HalC2.Projection.PullRequests
  alias HalC2.RepositoryKey
  alias HalC2.SourceControl.RemoteHost
  alias HalC2.Workspace.NetworkPath

  @day_ms 86_400_000
  # Gives a project's settle script time to open the terminal that protects its worktree.
  @settle_grace_ms 60_000
  @measure_ms 30_000
  @report_limit 200
  @unused_after_ms 3_600_000
  @idle ~w(idle failed completed interrupted cancelled rolled_back)
  @session_registries [
    HalC2.Codex.Registry,
    HalC2.Claude.Registry,
    HalC2.Acp.Registry,
    HalC2.Pi.Registry,
    HalC2.Muse.Registry
  ]
  # A pull request's address on any host: its repository's, then its number.
  @change_request ~r"\A(https?://.+)(?<!/-)/(?:pulls?|(?:-/)?merge_requests|pull-requests|pullrequest)/\d+(?:[/?#]|\z)"i
  @off %{
    "worktreeKeepWhen" => "any-local-files",
    "worktreeAfterDays" => nil,
    "worktreeSettledAfterDays" => nil,
    "worktreeOnMerge" => false,
    "worktreeOnDelete" => false,
    "worktreeUnchanged" => false,
    "branchOnMerge" => false
  }

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Runs a sweep now and waits for it."
  def sweep, do: GenServer.call(__MODULE__, :sweep, :timer.minutes(5))

  @doc """
  Storage settings' Delete now: a sweep now, after the one under way if any (the
  sweeps take turns in this process), answered with its `report/0` as `"entries"`
  and the space the removals recovered as `"bytesRecovered"`.
  """
  def delete_now do
    report = GenServer.call(__MODULE__, :sweep_report, :timer.minutes(5))
    removed = for %{"outcome" => "removed", "bytes" => bytes} <- report, do: bytes || 0
    %{"entries" => report, "bytesRecovered" => Enum.sum(removed)}
  end

  @doc """
  Removes what the rules allow of one project's worktrees and merged branches, now, after
  the sweep under way if any: its entries as `report/0` has them, without the unused
  folders, failures and removals first. The report and the sweep's schedule stay as they
  are. `timeout` bounds the wait, not the removal, which goes on past it.
  """
  def clean_project(project_id, timeout),
    do: GenServer.call(__MODULE__, {:clean_project, project_id}, timeout)

  @doc """
  What `clean_project/2` would do, without doing it or changing a thread: `{entries,
  total}`, `limit` of the project's `total` worktrees from `offset` on, by path. An entry
  is as in `report/0`, but its `"outcome"` is `"remove"` or `"keep"`. The sweep's own
  looks decide (`judge/3`), those it takes just before a removal included. Runs in the
  caller and may ask the project's host about pull requests.
  """
  def preview(project_id, offset, limit) do
    HalC2.CommandTurns.background(fn ->
      {candidates, context} = project_candidates(project_id)
      context = Map.put(context, :preview, true)

      {present, memo} =
        candidates
        |> Enum.sort_by(fn {thread, _group} -> {path(thread), thread["id"]} end)
        |> Enum.flat_map_reduce(%{}, fn {thread, group}, memo ->
          {entry, look} = look(thread, group, context)
          {left, memo} = if left?(look), do: left_branch(look, context, memo), else: {nil, memo}
          {if(File.exists?(look.path) or left, do: [{entry, look}], else: []), memo}
        end)

      {entries, _memo} =
        present
        |> Enum.slice(offset, limit)
        |> Enum.map_reduce(memo, fn {entry, look}, memo ->
          foretell(entry, look, context, memo)
        end)

      {entries, length(present)}
    end)
  end

  # Whether only a gone worktree's branch is left for the rules.
  defp left?(look), do: look.rules["branchOnMerge"] and not File.exists?(look.path)

  # `clean/4` without the removal.
  defp foretell(entry, look, context, memo) do
    kept = &Map.merge(entry, %{"outcome" => "keep", "reason" => &1})

    try do
      case judge(look, context, memo) do
        {:remove, reason, head, memo} ->
          case changed_since(look) || lost_with(look) do
            nil ->
              {branch_kept, memo} = branch_verdict(look, look.path, head, memo)
              reason = reason <> branch_words(look, branch_kept)
              {Map.merge(entry, %{"outcome" => "remove", "reason" => reason}), memo}

            reason ->
              {kept.(reason), memo}
          end

        {:branch, head, memo} ->
          repo = Path.expand(look.project["workspaceRoot"])
          {reason, memo} = idle_branch_verdict(look, repo, head, memo)
          outcome = if reason, do: "keep", else: "remove"
          {entry |> branch_entry(look, reason) |> Map.put("outcome", outcome), memo}

        {:keep, reason, memo} ->
          {kept.(reason), memo}

        {nil, memo} ->
          {kept.("No rules apply"), memo}
      end
    rescue
      error -> {kept.(error |> Exception.message() |> String.split("\n") |> hd()), memo}
    end
  end

  # What the last look finds besides the local changes `decide/3` has seen.
  defp lost_with(look) do
    with {:ok, _force, submodules} <- submodules(look.path, look.rules["worktreeKeepWhen"]),
         nil <- unmentioned(look.path, submodules) do
      nil
    else
      {:keep, reason} -> reason
      {:error, _} -> "Worktree repository could not be inspected"
      reason -> reason
    end
  end

  @doc """
  The last sweep's worktree results, nil before the first: a list of
  `%{"kind" => "worktree", "outcome" => "removed" | "kept" | "failed", "reason",
  "path", "projectPath", "threadId", "threadTitle", "bytes"}`, a merged branch whose
  worktree was gone already as `"kind" => "branch"`, and folders no
  thread uses as `"kind" => "unused"`, kept: failures and removals first, then
  the unused folders, at most #{@report_limit}.
  """
  def report, do: GenServer.call(__MODULE__, :report)

  @doc """
  A thread's agent session stopped. Sweeps when a deleted thread's worktree may have
  waited on it: the last sweep kept one the thread's worktree is in, or a thread
  was deleted since the last sweep began under a rule that removes its worktree.
  Any other stop leaves the sweep to its schedule. A built-in runtime's own exit
  says this already (`watch_session/1`); this is for a stop that ended none.
  """
  def session_stopped(thread_id), do: GenServer.cast(__MODULE__, {:session_stopped, thread_id})

  @doc """
  Called by a built-in provider runtime from its own process as it starts: its exit,
  a release, a crash or the process ending by itself, is the thread's session
  stopping (`session_stopped/1`), once per runtime. A runtime that started while
  this process was down is found in its registry when this one starts again.
  """
  def watch_session(thread_id), do: GenServer.cast(__MODULE__, {:watch, self(), thread_id})

  @doc "The worktree rules for a project: its override, else the environment's."
  def rules(settings, project_id) do
    case HalC2.Settings.resolve(settings, project_id)["worktreeCleanup"] do
      %{"mode" => "custom", "rules" => rules} -> Map.merge(@off, rules)
      %{"mode" => "off"} -> @off
      _ -> Map.merge(@off, Map.take(settings["storageCleanup"] || %{}, Map.keys(@off)))
    end
    |> Map.update!("worktreeKeepWhen", &keep_when/1)
  end

  # A choice this MC does not know (a typo, a newer client's) keeps the most.
  defp keep_when(choice) when choice in ["uncommitted-changes", "tracked-changes"], do: choice
  defp keep_when(_), do: "any-local-files"

  @impl true
  def init(nil) do
    HalC2.Settings.watch(self())
    timer = schedule(Application.get_env(:hal_c2, :storage_cleanup_first_ms, 60_000))
    # `sizes` holds the unused folders measured, `waiting` the deleted threads'
    # worktrees the last sweep kept, `swept_at` when that sweep began, and
    # `sessions` the live runtimes watched, pid => thread id.
    sessions =
      for registry <- @session_registries,
          Process.whereis(registry) != nil,
          {thread_id, pid} <-
            Registry.select(registry, [{{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}]),
          reduce: %{},
          do: (sessions -> watch(sessions, pid, thread_id))

    {:ok,
     %{
       policy: current_policy(),
       timer: timer,
       report: nil,
       sizes: %{},
       waiting: MapSet.new(),
       swept_at: nil,
       sessions: sessions
     }}
  end

  @impl true
  def handle_call(:sweep, _from, state), do: {:reply, :ok, run(state), :hibernate}

  def handle_call(:sweep_report, _from, state) do
    state = run(state)
    {:reply, state.report, state, :hibernate}
  end

  def handle_call(:report, _from, state), do: {:reply, state.report, state}

  def handle_call({:clean_project, project_id}, _from, state) do
    entries =
      HalC2.CommandTurns.background(fn ->
        {candidates, context} = project_candidates(project_id)
        candidates |> clean_each(context) |> Enum.sort_by(&order/1)
      end)

    {:reply, entries, state, :hibernate}
  end

  @impl true
  def handle_cast({:session_stopped, thread_id}, state), do: stopped(thread_id, state)

  def handle_cast({:watch, pid, thread_id}, state),
    do: {:noreply, %{state | sessions: watch(state.sessions, pid, thread_id)}}

  @impl true
  def handle_info(:tick, state) do
    {:noreply, %{run(state) | timer: schedule(:timer.hours(1))}, :hibernate}
  end

  # A changed policy is applied at once; other settings changes are not a reason to sweep.
  def handle_info({:hal_c2_settings, _mc, settings}, state) do
    policy = policy(settings)

    state =
      if state.policy != nil and policy != state.policy,
        do: run(state),
        else: state

    {:noreply, %{state | policy: policy}, :hibernate}
  end

  # A watched runtime is gone, however it ended: one stop per runtime.
  def handle_info({:DOWN, _ref, :process, pid, _reason}, state)
      when is_map_key(state.sessions, pid) do
    {thread_id, sessions} = Map.pop!(state.sessions, pid)
    stopped(thread_id, %{state | sessions: sessions})
  end

  def handle_info(_other, state), do: {:noreply, state}

  # Its receipt, `[:hal_c2, :storage_cleanup, :session_stopped]` with the thread and
  # whether it swept, is sent once the sweep it started is done.
  defp stopped(thread_id, state) do
    sweep? = waits_on?(thread_id, state)
    state = if sweep?, do: run(state), else: state
    receipt = %{thread_id: thread_id, swept: sweep?}
    :telemetry.execute([:hal_c2, :storage_cleanup, :session_stopped], %{}, receipt)
    if sweep?, do: {:noreply, state, :hibernate}, else: {:noreply, state}
  end

  # A runtime both found at start and announcing itself is watched once.
  defp watch(sessions, pid, _thread_id) when is_map_key(sessions, pid), do: sessions

  defp watch(sessions, pid, thread_id) do
    Process.monitor(pid)
    Map.put(sessions, pid, thread_id)
  end

  defp schedule(nil), do: nil
  defp schedule(ms), do: Process.send_after(self(), :tick, ms)

  # Held from the start, so the first change after it sweeps too.
  defp current_policy do
    policy(HalC2.Settings.settings())
  catch
    :exit, _ -> nil
  end

  defp policy(settings) do
    overrides =
      for {id, %{"worktreeCleanup" => rule}} <- settings["projectSettingsOverrides"] || %{},
          do: {id, rule}

    {settings["storageCleanup"], settings["worktreeCleanup"], Map.new(overrides)}
  end

  # Upstream #26038: a sweep on every stopped session ran back to back on busy machines.
  defp waits_on?(thread_id, state),
    do: in_waiting?(thread_id, state.waiting) or deleted_since?(state.swept_at)

  defp in_waiting?(thread_id, waiting) do
    case HalC2.Shell.query(mc: :local, kind: "thread", id: thread_id) do
      [{_, {"thread", %{"worktreePath" => path}}}] when is_binary(path) ->
        Enum.any?(waiting, &within?(Path.expand(path), &1))

      _ ->
        false
    end
  end

  defp deleted_since?(swept_at) do
    settings = HalC2.Settings.settings()

    Enum.any?(
      HalC2.Shell.query(mc: :local, kind: "thread", present: "worktreePath"),
      fn {_, {"thread", thread}} ->
        deleted = millis(thread["deletedAt"])

        deleted != nil and (swept_at == nil or deleted >= swept_at) and
          rules(settings, thread["projectId"])["worktreeOnDelete"]
      end
    )
  end

  defp run(state), do: HalC2.CommandTurns.background(fn -> sweep(state) end)

  defp sweep(state) do
    settings = HalC2.Settings.settings()
    now = System.system_time(:millisecond)

    # Each step runs whatever another did (upstream: independent steps). A worktree
    # sweep that failed has not seen the deletions since the last.
    {report, sizes, waiting, swept_at} =
      step("worktree", {[], state.sizes, state.waiting, state.swept_at}, fn ->
        {report, sizes, waiting} = worktrees(settings, now, state.sizes)
        {report, sizes, waiting, now}
      end)

    step("temporary files", nil, fn ->
      HalC2.Scratch.clear_leftovers()

      # An empty sidebar has not been read yet, and every folder would look like nobody's.
      if HalC2.Shell.query(limit: 1) != [],
        do: HalC2.Scratch.sweep(scratch_threads(), HalC2.Scratch.idle_days(settings), now)
    end)

    step("checkpoint ref", :ok, &prune_checkpoints/0)
    step("registered directory", :ok, &HalC2.ThreadDirectories.sweep/0)

    for {name, dir, key} <- [
          {"browser capture", Path.join(HalC2.Paths.data_dir(), "browser-artifacts"),
           "browserArtifactsAfterDays"},
          {"rotated log", Path.join(HalC2.Paths.state_dir(), "logs"), "logsAfterDays"}
        ],
        do:
          step(name, :ok, fn ->
            files(dir, key, get_in(settings, ["storageCleanup", key]), now)
          end)

    %{state | report: report, sizes: sizes, waiting: waiting, swept_at: swept_at}
  end

  # One cleanup step: its result, or `fallback` once its failure is logged.
  defp step(name, fallback, fun) do
    fun.()
  rescue
    error ->
      Logger.warning("#{name} cleanup failed: #{Exception.message(error)}")
      fallback
  end

  # Upstream #24140: the checkpoint refs of deleted threads stay in their repository
  # until no standing thread forked from them reads them (`HalC2.Checkpoint.prunable_scopes/1`).
  defp prune_checkpoints do
    threads =
      for {{_mc, id}, {"thread", thread}} <- HalC2.Shell.query(mc: :local, kind: "thread"),
          do: Map.put(thread, "id", id)

    case HalC2.Checkpoint.prunable_scopes(threads) do
      [] ->
        :ok

      scopes ->
        roots =
          for {{_mc, _id}, {"project", project}} <-
                HalC2.Shell.query(mc: :local, kind: "project"),
              into: %{},
              do: {project["id"], project["workspaceRoot"]}

        # Refs live in the repository every worktree of it shares.
        dirs =
          for %{"deletedAt" => deleted} = thread <- threads,
              deleted != nil,
              dir <- [thread["worktreePath"], roots[thread["projectId"]]],
              is_binary(dir) and File.dir?(dir),
              uniq: true,
              do: dir

        for dir <- dirs, do: HalC2.Checkpoint.prune(dir, scopes)
        :ok
    end
  end

  # This MC's threads as `HalC2.Scratch.stale/4` reads them, a live session or a
  # background task keeping a thread running however long ago its last turn was.
  defp scratch_threads do
    for {{_mc, id}, {"thread", thread}} <- HalC2.Shell.query(mc: :local, kind: "thread"),
        thread["deletedAt"] == nil do
      running? =
        thread["activeRunId"] != nil or running_background?(thread) or
          session?(id)

      {id, activity_at(thread), running?}
    end
  end

  # --- worktrees -----------------------------------------------------------------

  # `{report, sizes, waiting}`: the unused folders' sizes for the next sweep, and
  # the deleted threads' worktrees it kept (not for want of a rule).
  defp worktrees(settings, now, sizes) do
    {projects, threads} = local_rows()
    roots = managed_roots()

    if roots != [] do
      hook(:sweeping, hd(roots))

      # An empty sidebar has not been read yet, and every folder would look unused.
      {unused, sizes} =
        if HalC2.Shell.query(limit: 1) != [],
          do: unused(roots, threads, projects, now, sizes),
          else: {[], sizes}

      entries = threads(settings, roots, projects, threads, now)
      deleted = for thread <- threads, deleted?(thread), into: MapSet.new(), do: thread["id"]

      waiting =
        for %{"kind" => "worktree", "outcome" => outcome, "reason" => reason} = entry <- entries,
            outcome != "removed" and reason != "No rules apply",
            MapSet.member?(deleted, entry["threadId"]),
            into: MapSet.new(),
            do: entry["path"]

      # Upstream #20211: each result names the machine it is from.
      machine = %{
        "environmentId" => HalC2.Environment.id(),
        "machine" => HalC2.Environment.label()
      }

      report =
        (entries ++ unused)
        |> Enum.sort_by(&order/1)
        |> Enum.take(@report_limit)
        |> Enum.map(&Map.merge(&1, machine))

      {report, sizes, waiting}
    else
      {[], %{}, MapSet.new()}
    end
  end

  # The default folder, the worktree location and the ones used before it: an
  # unmounted drive only leaves out its own worktrees, and one reached through a
  # link that turns out to be a filesystem root is no managed folder.
  defp managed_roots do
    for root <- HalC2.WorktreeLocation.roots(),
        File.dir?(root),
        {:ok, real} <- [real(root)],
        not HalC2.WorktreeLocation.filesystem_root?(real),
        uniq: true,
        do: real
  end

  defp order(%{"kind" => "unused"}), do: 2

  defp order(entry),
    do: Map.fetch!(%{"failed" => 0, "removed" => 1, "kept" => 3}, entry["outcome"])

  defp threads(settings, roots, projects, threads, now) do
    if any_policy?(settings, projects) do
      context = %{settings: settings, projects: projects, roots: roots, now: now}

      settings
      |> candidates(threads)
      |> clean_each(context)
    else
      []
    end
  end

  defp clean_each(candidates, context) do
    {entries, _memo} =
      Enum.flat_map_reduce(candidates, %{}, fn {thread, group}, memo ->
        {entry, memo} = clean(thread, group, context, memo)
        {List.wrap(entry), memo}
      end)

    entries
  end

  # Each worktree's `{thread, group}`: the thread that answers for it, and the live
  # threads in it. A deleted thread still owns the worktree its remaining subagents
  # share, but only its deletion rule acts on it; otherwise the live threads' owner does.
  defp candidates(settings, threads) do
    {deleted, live} = Enum.split_with(threads, &deleted?/1)
    groups = Enum.group_by(live, &key/1)
    deleted_by_path = Enum.group_by(deleted, &key/1)

    shared =
      for {key, group} <- groups do
        owner =
          Enum.find(deleted_by_path[key] || [], fn thread ->
            rules(settings, thread["projectId"])["worktreeOnDelete"] and
              owner([thread | group]) == thread
          end)

        {owner || owner(group) || hd(group), group}
      end

    shared ++ for thread <- deleted, not Map.has_key?(groups, key(thread)), do: {thread, []}
  end

  # The same for one project's worktrees, with what `clean/4` judges them by.
  defp project_candidates(project_id) do
    settings = HalC2.Settings.settings()
    {projects, threads} = local_rows()

    context = %{
      settings: settings,
      projects: projects,
      roots: managed_roots(),
      now: System.system_time(:millisecond)
    }

    candidates =
      for {thread, _group} = candidate <- candidates(settings, threads),
          thread["projectId"] == project_id,
          do: candidate

    {candidates, context}
  end

  # Folders under `<root>/<repository>/` for each of `roots` that no thread (archived,
  # deleted or a subagent's)
  # and no project uses, changed over an hour ago: reported, never removed, as
  # nothing says whose they are. `{entries, sizes}`; see `sizes/2` for the sizes.
  defp unused(roots, threads, projects, now, sizes) do
    used =
      Enum.map(threads, & &1["worktreePath"]) ++
        Enum.map(Map.values(projects), & &1["workspaceRoot"])

    used =
      for path <- used,
          is_binary(path),
          spelling <- [Path.expand(path), canonical(path)],
          into: MapSet.new(),
          do: fold(spelling)

    registered = registered_worktrees(projects, roots)

    paths =
      for root <- roots,
          repository <- children(root),
          match?({:ok, %File.Stat{type: :directory}}, File.lstat(repository)),
          folder <- unused_in(repository, used, now),
          path <- nested_worktrees(folder, registered, used) do
        path
      end
      |> Enum.take(@report_limit)

    sizes = sizes(paths, sizes)

    entries =
      for path <- paths do
        worktree? =
          match?({:ok, %File.Stat{type: :regular}}, File.lstat(Path.join(path, ".git")))

        %{
          "kind" => "unused",
          "outcome" => "kept",
          "reason" =>
            if(worktree?,
              do: "No thread uses this worktree",
              else: "No thread uses this folder, and it isn't a git worktree"
            ),
          "path" => path,
          "projectPath" => nil,
          "threadId" => nil,
          "threadTitle" => nil,
          "bytes" => elem(sizes[path], 1)
        }
      end

    {entries, sizes}
  end

  # The unused folders' sizes as `%{path => {mtime, bytes}}`, measured on one budget
  # per sweep (nil past it, or where a folder could not be read). A size measured
  # before stands while its folder's modification time does: nothing uses the
  # folder, and a change deep inside it, which that time does not show, is rare.
  # Folders the last budget did not finish go last, so one too large to measure
  # does not keep the rest from being measured.
  defp sizes(paths, previous) do
    deadline = System.monotonic_time(:millisecond) + measure_ms()

    paths
    |> Enum.sort_by(&match?({_, nil}, previous[&1]))
    |> Map.new(fn path ->
      stamp =
        case File.lstat(path, time: :posix) do
          {:ok, %File.Stat{mtime: mtime}} -> mtime
          _ -> nil
        end

      case previous[path] do
        {^stamp, bytes} when stamp != nil and bytes != nil -> {path, {stamp, bytes}}
        _ -> {path, {stamp, walk([path], 0, deadline)}}
      end
    end)
  end

  # The linked worktrees the projects' repositories list under `roots`, by their real
  # path, read once a sweep.
  defp registered_worktrees(projects, roots) do
    for %{"workspaceRoot" => repo} when is_binary(repo) <- Map.values(projects),
        {:ok, out} <- [Git.ok(Path.expand(repo), ~w(worktree list --porcelain -z))],
        "worktree " <> path <- String.split(out, <<0>>, trim: true),
        Enum.any?(roots, &within?(path, &1)),
        uniq: true,
        do: path
  end

  # Upstream #25883: a plain folder can hold linked worktrees deeper down, like
  # `<repository>/replay/<n>`; those are reported instead of it. The repositories
  # are asked rather than the folder walked, as it may hold large trees. A listed
  # worktree counts only while its path is still a worktree (a locked registration
  # outlives its folder) and is no project's or thread's.
  defp nested_worktrees(folder, registered, used) do
    if File.exists?(Path.join(folder, ".git")) do
      [folder]
    else
      nested =
        for path <- registered,
            path != folder and within?(path, folder),
            not MapSet.member?(used, fold(path)),
            not Enum.any?(used, &within?(path, &1)),
            real_or_self(path) == path,
            match?({:ok, %File.Stat{type: :regular}}, File.lstat(Path.join(path, ".git"))),
            do: path

      if nested == [], do: [folder], else: Enum.sort(nested)
    end
  end

  # A folder holding one in use is looked into instead.
  defp unused_in(dir, used, now) do
    Enum.flat_map(children(dir), fn path ->
      cond do
        MapSet.member?(used, fold(path)) -> []
        Enum.any?(used, &within?(&1, path)) -> unused_in(path, used, now)
        idle_folder?(path, now) -> [path]
        true -> []
      end
    end)
  end

  defp children(dir) do
    case File.ls(dir) do
      {:ok, names} -> names |> Enum.sort() |> Enum.map(&Path.join(dir, &1))
      _ -> []
    end
  end

  # A real folder (not a link), readable, last changed over an hour ago.
  defp idle_folder?(path, now) do
    match?({:ok, %File.Stat{type: :directory}}, File.lstat(path)) and
      match?({:ok, _}, File.ls(path)) and
      match?(
        {:ok, %File.Stat{mtime: at}} when at * 1000 < now - @unused_after_ms,
        File.lstat(path, time: :posix)
      )
  end

  defp local_rows do
    projects =
      for {{_mc, _id}, {"project", project}} <-
            HalC2.Shell.query(mc: :local, kind: "project"),
          into: %{},
          do: {project["id"], project}

    threads =
      for {{_mc, _id}, {"thread", thread}} <-
            HalC2.Shell.query(mc: :local, kind: "thread", present: "worktreePath"),
          is_binary(thread["worktreePath"]),
          do: thread

    {projects, threads}
  end

  defp path(thread), do: Path.expand(thread["worktreePath"])

  # The worktree threads share: their path as the platform compares it.
  defp key(thread), do: fold(canonical(path(thread)))

  defp any_policy?(settings, projects) do
    ids = [nil | Map.keys(settings["projectSettingsOverrides"] || %{}) ++ Map.keys(projects)]
    Enum.any?(ids, &any_rule?(rules(settings, &1)))
  end

  @doc "Whether any of a project's `rules/2` removes something, a worktree or a merged branch."
  def any_rule?(rules), do: enabled?(rules) or rules["branchOnMerge"]

  # Whether a rule removes worktrees; `branchOnMerge` alone never does.
  defp enabled?(rules) do
    rules["worktreeAfterDays"] != nil or rules["worktreeSettledAfterDays"] != nil or
      rules["worktreeOnMerge"] or rules["worktreeOnDelete"] or rules["worktreeUnchanged"]
  end

  @doc """
  The one thread that owns a worktree `threads` share: the only one, or the top of
  a chain of subagents (or side chats) under one root. Nil when they are not that.
  """
  def owner([thread]), do: thread

  def owner(threads) do
    by_id = Map.new(threads, &{&1["id"], &1})
    lineage = &(&1["lineage"] || %{})

    case Enum.reject(threads, &Map.has_key?(by_id, lineage.(&1)["parentThreadId"])) do
      [top] ->
        root = lineage.(top)["rootThreadId"]

        chained? = fn chained?, thread, seen ->
          line = lineage.(thread)
          parent = by_id[line["parentThreadId"]]

          thread["id"] == top["id"] or
            (thread["id"] not in seen and
               (line["relationshipToParent"] == "subagent" or line["sideChat"] == true) and
               line["rootThreadId"] == root and parent != nil and
               chained?.(chained?, parent, [thread["id"] | seen]))
        end

        if Enum.all?(threads, &chained?.(chained?, &1, [])), do: top

      _ ->
        nil
    end
  end

  # One worktree: `{entry | nil, memo}`, nil when there was nothing to look at. `memo`
  # holds what was asked of each repository this sweep: its default branch, whether that
  # was fetched, and its branches.
  defp clean(thread, group, context, memo) do
    {entry, look} = look(thread, group, context)

    try do
      case judge(look, context, memo) do
        {:remove, reason, head, memo} ->
          {branch_kept, memo} = branch_verdict(look, look.path, head, memo)

          case HalC2.WorkspaceLease.with_lease(look.path, fn ->
                 with {:removed, bytes, repo} <- remove(look, head),
                      do: {:removed, bytes, branch_kept || delete_branch(look, repo, head)}
               end) do
            {:removed, bytes, branch_kept} ->
              Logger.info("storage cleanup removed the worktree of #{thread["id"]}")
              reason = reason <> branch_words(look, branch_kept)

              {Map.merge(entry, %{"outcome" => "removed", "bytes" => bytes, "reason" => reason}),
               forget_heads(memo, look)}

            {:keep, reason} ->
              {Map.put(entry, "reason", reason), memo}
          end

        {:branch, head, memo} ->
          clean_branch(entry, look, head, memo)

        {:keep, reason, memo} ->
          {Map.put(entry, "reason", reason), memo}

        {nil, memo} ->
          {nil, memo}
      end
    rescue
      error ->
        reason = error |> Exception.message() |> String.split("\n") |> hd()
        Logger.warning("storage cleanup failed for #{thread["id"]}: #{reason}")
        {Map.merge(entry, %{"outcome" => "failed", "reason" => reason}), memo}
    end
  end

  # A worktree's entry in the report, kept until said otherwise, and what the looks at it
  # share.
  defp look(thread, group, context) do
    path = path(thread)
    project = context.projects[thread["projectId"]]

    entry = %{
      "kind" => "worktree",
      "outcome" => "kept",
      "path" => path,
      "projectPath" => project && project["workspaceRoot"],
      "threadId" => thread["id"],
      "threadTitle" => thread["title"],
      "bytes" => nil
    }

    look = %{
      thread: thread,
      group: group,
      rules: rules(context.settings, thread["projectId"]),
      path: path,
      project: project,
      # When the thread settled, or inherited settlement through its subagent lineage.
      settled_at: if(not deleted?(thread), do: settled_at(thread)),
      # The rule a deleted thread's worktree or branch goes by.
      deleted_rule: "worktreeOnDelete"
    }

    {entry, look}
  end

  # What the rules say of the worktree: `decide/3`'s answer, `{:branch, head, memo}` when
  # it is gone and only its merged branch is left to judge, or `{nil, memo}`.
  defp judge(look, context, memo) do
    cond do
      File.exists?(look.path) ->
        if enabled?(look.rules), do: decide(look, context, memo), else: {nil, memo}

      look.rules["branchOnMerge"] ->
        case left_branch(look, context, memo) do
          {nil, memo} -> {nil, memo}
          {head, memo} -> {:branch, head, memo}
        end

      true ->
        {nil, memo}
    end
  end

  # The first look, outside the lease: `{:remove, reason, head, memo}` or
  # `{:keep, reason, memo}`.
  defp decide(%{thread: thread, group: group, rules: rules, path: path} = look, context, memo) do
    deleted = deleted?(thread)
    members = if deleted, do: [thread | group], else: group

    keep =
      cond do
        deleted and not rules["worktreeOnDelete"] ->
          "No rules apply"

        length(members) > 1 and owner(members) == nil ->
          "Shared by #{length(members)} threads"

        look.project == nil ->
          "Project is unavailable"

        thread["branch"] == nil or
            not Enum.all?(
              group,
              &(idle?(&1) and not LimitRecovery.pending?(&1, context.settings, context.now))
            ) ->
          "Thread is running or has pending work"

        Enum.any?(group, &(&1["branch"] != thread["branch"])) ->
          "A subagent thread's branch differs from this worktree's branch"

        reason = busy(path) ->
          reason

        reason = checkout(path, context.roots, thread["branch"], Map.values(context.projects)) ->
          # A preview changes nothing, a thread's branch included.
          if not deleted and reason == "Repository or branch changed" and
               not Map.get(context, :preview, false),
             do: follow_branch(path, members)

          reason

        reason = local_changes(path, rules["worktreeKeepWhen"]) ->
          reason

        settled_moments_ago?(group, look.settled_at, context.now) or
            settle_action_due?(group, context.now) ->
          "Settled moments ago"

        true ->
          nil
      end

    if keep do
      {:keep, keep, memo}
    else
      {:ok, head} = git(path, ~w(rev-parse HEAD))
      eligible(look, head, context.now, memo)
    end
  end

  defp deleted?(thread), do: thread["deletedAt"] != nil

  # Idle with nothing pending; a live session is checked separately (`busy/1`).
  defp idle?(thread) do
    thread["activeRunId"] == nil and thread["status"] in @idle and
      not running_background?(thread) and thread["pendingRuntimeRequest"] == nil
  end

  # A row stored before `runningBackgroundTasks` listed all of it as pending.
  defp running_background?(thread),
    do: (thread["runningBackgroundTasks"] || thread["pendingBackgroundTasks"] || []) != []

  defp settled_moments_ago?(group, inherited, now) do
    activity = Enum.max(Enum.map(group, &activity_at/1), fn -> 0 end)

    (inherited != nil and now - max(inherited, activity) < @settle_grace_ms) or
      Enum.any?(group, fn thread ->
        at = millis(thread["settledAt"])
        at != nil and now - max(at, activity_at(thread)) < @settle_grace_ms
      end)
  end

  # A thread that settles by itself counts as settled since its last activity, long before
  # its action opens its terminal: that one gets its time from when the row was written,
  # and as long as the action takes to get there.
  defp settle_action_due?(group, now) do
    settle_action_pending?(group) or
      Enum.any?(group, fn thread ->
        thread["settledAt"] != nil and
          now - (millis(thread["updatedAt"]) || 0) < @settle_grace_ms and
          match?({:run, _, _}, SettleAction.script(thread))
      end)
  end

  defp settle_action_pending?(group), do: Enum.any?(group, &SettleAction.pending?(&1["id"]))

  # When `thread` counts as settled, in ms, or nil. A subagent's thread settles with the
  # thread that started it and stays settled when that one is active again
  # (`HalC2.Orchestration.Settlement`), which may still use its work: it counts as settled
  # while every thread above it does, since the last of them settled (upstream #30026). One
  # the user settled by hand reads the same, so it waits for them too. The climb goes
  # through idle subagents that never settled themselves; a thread pinned, kept active or
  # woken since it settled stops it, and so does a deleted one. A subagent whose parent is
  # not on this MC goes by its own settlement, as any other thread.
  defp settled_at(thread, seen \\ []) do
    line = thread["lineage"] || %{}
    parent = line["relationshipToParent"] == "subagent" && line["parentThreadId"]
    own = millis(thread["settledAt"])

    case parent && HalC2.Shell.row(node(), parent) do
      {"thread", row} ->
        woken? = own == nil and thread["unsettledAt"] != nil

        with false <-
               thread["pinnedAt"] != nil or thread["settledOverride"] == "active" or woken?,
             true <- row["deletedAt"] == nil and parent not in seen and idle?(row),
             at when at != nil <- settled_at(row, [thread["id"] | seen]) do
          max(own || at, at)
        else
          _ -> nil
        end

      _ ->
        own
    end
  end

  # The worktree's branch was renamed or switched while nobody looked at the thread
  # (upstream #34984): the threads in it take its branch now, so the next sweep can
  # judge it by the rules. A detached HEAD names no branch and changes nothing.
  defp follow_branch(path, threads) do
    with {:ok, "refs/heads/" <> branch} <- git(path, ~w(symbolic-ref --quiet HEAD)) do
      for thread <- threads, thread["branch"] != branch do
        HalC2.Orchestration.dispatch(%{
          "type" => "thread.metadata.update",
          "threadId" => thread["id"],
          "branch" => branch,
          "expectedWorktreePath" => thread["worktreePath"]
        })
      end
    end
  end

  # Why the worktree is in use: a running terminal, or a provider session of a
  # thread, working in it, under either spelling of its path. Nil when nothing is.
  defp busy(path) do
    paths = Enum.uniq([path, real_or_self(path)])

    inside? = fn other ->
      expanded = Path.expand(other)
      Enum.any?(paths, &within?(expanded, &1)) or within?(canonical(expanded), List.last(paths))
    end

    terminal? =
      Enum.any?(HalC2.Terminal.Hub.summaries(), fn t ->
        t["status"] in ["starting", "running"] and
          ((is_binary(t["worktreePath"]) and
              inside?.(t["worktreePath"])) or
             inside?.(t["cwd"] || "/"))
      end)

    session? =
      Enum.any?(
        HalC2.Shell.query(mc: :local, kind: "thread", present: "worktreePath"),
        fn
          {{_mc, id}, {"thread", %{"worktreePath" => wt}}} when is_binary(wt) ->
            session?(id) and inside?.(wt)

          _ ->
            false
        end
      )

    cond do
      terminal? -> "Open terminal"
      session? -> "Provider session is still open"
      true -> nil
    end
  end

  @doc "Whether a provider session of `thread_id` is open."
  def session?(thread_id) do
    Enum.any?(
      @session_registries,
      fn registry ->
        # A stopped runtime's entry can outlive it until the Registry sees it go.
        Process.whereis(registry) != nil and
          Enum.any?(Registry.lookup(registry, thread_id), fn {pid, _} -> Process.alive?(pid) end)
      end
    )
  end

  # Why `path` is not a linked checkout of `branch` of its own under one of the
  # worktrees `roots`, holding no project. Nil when it is. The roots are real paths, so
  # `path` is placed by its real one: a home reached through a link still holds its
  # worktrees.
  defp checkout(path, roots, branch, projects) do
    {:ok, parent} = real(Path.dirname(path))
    real_path = Path.join(parent, Path.basename(path))
    resolved = with {:ok, real} <- real(path), do: real, else: (_ -> nil)

    cond do
      resolved == nil or not same?(resolved, real_path) ->
        "Worktree is a symbolic link"

      not Enum.any?(roots, &(within?(real_path, &1) and not same?(real_path, &1))) ->
        "Outside the managed worktree folder"

      holds_project?([path, real_path], projects) ->
        "Contains a project checkout"

      not match?({:ok, %File.Stat{type: :regular}}, File.stat(Path.join(path, ".git"))) ->
        "Not a linked worktree"

      git(path, ~w(symbolic-ref --quiet HEAD)) != {:ok, "refs/heads/#{branch}"} ->
        "Repository or branch changed"

      true ->
        nil
    end
  end

  # A project root within the worktree, under either spelling of each.
  defp holds_project?(paths, projects) do
    Enum.any?(projects, fn %{"workspaceRoot" => root} ->
      root = Path.expand(root)
      Enum.any?(paths, &(within?(root, &1) or within?(canonical(root), &1)))
    end)
  end

  # Why the checkout at `path` has something to lose under `keep_when`: changed or
  # staged files, untracked ones (whatever the repository's own status settings
  # hide) unless only tracked edits count, and, for "any-local-files", ignored
  # files besides installed dependencies, which can be secrets or local data. Nil
  # when it has none. One that holds an MC's own files always does, and is asked no
  # more: the reasons below name files. A submodule with nothing but an MC's files counts
  # as changed here, unlike in a status: they would go with the worktree.
  defp local_changes(path, keep_when) do
    cond do
      HalC2.Workspace.own_scope(path).held != [] -> "Holds the MC's own files"
      HalC2.Workspace.other_homes(path) != [] -> "Holds another MC's files"
      true -> other_changes(path, keep_when)
    end
  end

  defp other_changes(path, keep_when) do
    untracked = if keep_when == "tracked-changes", do: "no", else: "all"
    status = ~w(status --porcelain=v1 -z --ignore-submodules=none --untracked-files=#{untracked})

    case listed(path, status, 64 * 1024) do
      {:ok, _some, false} ->
        "Local changes exceed the inspection limit"

      {:ok, changes, true} ->
        case changed_files(changes, 0) do
          0 -> hidden_changes(path) || if keep_when == "any-local-files", do: ignored_files(path)
          1 -> "Has uncommitted changes (1 file)"
          count -> "Has uncommitted changes (#{count} files)"
        end

      :error ->
        "Local changes could not be read"
    end
  end

  # What a git command lists, each entry ended by a NUL, read as it arrives:
  # `{:ok, entries, all?}`, or `:error`. Git is stopped once it printed `max` bytes, and
  # the entry cut short there is left out.
  defp listed(path, args, max) do
    caller = self()
    ref = make_ref()
    result = Git.run(path, args, max_bytes: max, on_stdout: &send(caller, {ref, &1}))
    entries = ref |> received([]) |> String.split(<<0>>)

    case result do
      {:ok, %{truncated: true}} -> {:ok, Enum.drop(entries, -1), false}
      {:ok, %{status: 0}} -> {:ok, Enum.reject(entries, &(&1 == "")), true}
      _ -> :error
    end
  end

  defp received(ref, chunks) do
    receive do
      {^ref, chunk} -> received(ref, [chunks, chunk])
    after
      0 -> IO.iodata_to_binary(chunks)
    end
  end

  # Neither status nor worktree remove sees edits behind assume-unchanged or
  # skip-worktree. Compare the files still on disk to their index blobs.
  defp hidden_changes(path) do
    case Git.run(path, ~w(ls-files --sparse -svz)) do
      {:ok, %{status: 0, truncated: false, out: out}} ->
        flags = ~r/(?:\A|\x00)[a-zS] (?!160000|040000)(\d+) ([0-9a-f]+) 0\t([^\x00]+)/
        entries = Regex.scan(flags, out, capture: :all_but_first)

        if length(entries) > 10_000 do
          "Hidden tracked files exceed the inspection limit"
        else
          entries |> Enum.chunk_every(32) |> Enum.find_value(&hidden_batch(path, &1))
        end

      {:ok, %{truncated: true}} ->
        "Hidden tracked files exceed the inspection limit"

      _ ->
        "Hidden tracked files could not be inspected"
    end
  end

  defp hidden_batch(path, entries) do
    files =
      Enum.reject(entries, fn [_, _, name] ->
        match?(
          {:error, reason} when reason in [:enoent, :enotdir],
          File.lstat(Path.join(path, name))
        )
      end)

    {links, regular} = Enum.split_with(files, fn [mode, _, _] -> mode == "120000" end)

    Enum.find_value(links, fn [_, id, name] ->
      with {:ok, target} <- File.read_link(Path.join(path, name)),
           {:ok, hash} <- Git.ok(path, ~w(hash-object --stdin), input: target),
           true <- String.trim(hash) == id do
        nil
      else
        _ -> hidden_reason(name)
      end
    end) || hidden_regular(path, regular)
  end

  defp hidden_regular(_path, []), do: nil

  defp hidden_regular(path, entries) do
    names = Enum.map(entries, &List.last/1)

    special =
      Enum.find(names, fn name ->
        not match?({:ok, %{type: :regular}}, File.lstat(Path.join(path, name)))
      end)

    with nil <- special,
         {:ok, out} <- Git.ok(path, ~w(hash-object --) ++ names),
         hashes = String.split(out),
         true <- length(hashes) == length(entries) do
      Enum.zip(entries, hashes)
      |> Enum.find_value(fn {[_, id, name], hash} -> if id != hash, do: hidden_reason(name) end)
    else
      name when is_binary(name) -> hidden_reason(name)
      _ -> "Hidden tracked files could not be inspected"
    end
  end

  defp hidden_reason(name), do: "Has uncommitted changes hidden from git status (#{name})"

  # A rename or copy record is followed by the path it came from.
  defp changed_files([], count), do: count

  defp changed_files([record | rest], count) do
    rest = if Regex.match?(~r/^([RC].|.[RC]) /, record), do: Enum.drop(rest, 1), else: rest
    changed_files(rest, count + 1)
  end

  defp ignored_files(path) do
    ignored = ~w(ls-files --others --ignored --exclude-standard --directory -z)

    # Only installed dependencies are passed over, so a list this long holds thousands
    # of packages' own.
    case listed(path, ignored, 1024 * 1024) do
      {:ok, entries, all?} ->
        case Enum.find(entries, &(not dependencies?(&1))) do
          nil when all? -> nil
          nil -> "Ignored files exceed the inspection limit"
          file -> "Has ignored files (#{file})"
        end

      :error ->
        "Ignored files could not be read"
    end
  end

  defp eligible(%{thread: thread, group: group, rules: rules} = look, head, now, memo) do
    deleted = deleted?(thread)
    activity = Enum.max(Enum.map([thread | group], &activity_at/1))
    days = rules["worktreeAfterDays"]
    settled_days = rules["worktreeSettledAfterDays"]
    settled_at = look.settled_at
    settled_for = settled_at && now - max(settled_at, activity)
    old = not deleted and days != nil and activity < now - days * @day_ms
    settled = settled_for != nil and settled_days != nil and settled_for >= settled_days * @day_ms
    # A thread with no commits yet may still be at work: the unchanged rule waits for it
    # to settle or be archived (upstream #35941).
    waiting = rules["worktreeUnchanged"] == true
    unchanged = waiting and (settled_at != nil or thread["archivedAt"] != nil)

    cond do
      deleted ->
        {:remove, "Thread was deleted", head, memo}

      old ->
        {:remove, "Inactive for #{div(now - activity, @day_ms)} days", head, memo}

      settled ->
        {:remove, "Settled for #{div(settled_for, @day_ms)} days", head, memo}

      unchanged or rules["worktreeOnMerge"] ->
        repo = Path.expand(look.project["workspaceRoot"])

        case default_branch(repo, memo) do
          # Without a remote the project's own checkout is what the work goes back to.
          {:none, memo} ->
            case unchanged && checkout_branch(repo, thread["branch"]) do
              base when is_binary(base) ->
                if ancestor?(look.path, head, "refs/heads/#{base}"),
                  do: {:remove, "No commits beyond #{base}", head, memo},
                  else: {:keep, not_yet(rules, unchanged, activity, settled_for, now), memo}

              _ when waiting and not unchanged ->
                {:keep, not_yet(rules, unchanged, activity, settled_for, now), memo}

              _ ->
                {:keep, "No remote is configured for merged-worktree cleanup", memo}
            end

          {{remote, nil}, memo} when is_binary(remote) ->
            {:keep, "Default branch is unavailable", memo}

          {{remote, branch}, memo} ->
            memo = fetch_once(memo, repo, remote, branch)
            {:ok, base} = git(look.path, ["rev-parse", "refs/remotes/#{remote}/#{branch}"])

            integrated = ancestor?(look.path, head, base)

            cond do
              integrated and unchanged ->
                {:remove, "No commits beyond the default branch", head, memo}

              rules["worktreeOnMerge"] and merged?(look, branch, head, integrated) ->
                {:remove, "Pull request was merged", head, memo}

              true ->
                {:keep, not_yet(rules, unchanged, activity, settled_for, now), memo}
            end
        end

      true ->
        {:keep, not_yet(rules, unchanged, activity, settled_for, now), memo}
    end
  end

  # A pull request merged with the branch's commits in the default branch, or, when
  # it was squashed, merged into the default branch from this branch at this head. Only
  # the remote's own repository can say so: a fork or a copy has the same branches and
  # commits, and a host's tool may answer for one of those.
  defp merged?(look, default, head, integrated) do
    branch = look.thread["branch"]

    case HalC2.Vcs.branch_pull_request(look.path, branch) do
      %{"state" => "merged"} = pr ->
        own?(look.path, pr["url"]) and
          (integrated or
             (pr["headRef"] == branch and pr["baseRef"] == default and pr["headSha"] == head))

      _ ->
        false
    end
  end

  # Whether a pull request's address is in the repository the checkout's remote names.
  # What cannot be told is not.
  defp own?(path, url) when is_binary(url) do
    with remote when is_binary(remote) <- Git.primary_remote(path),
         {:ok, address} <- Git.ok(path, ["remote", "get-url", "--", remote]),
         %{host: host, repository: repository} <- RemoteHost.remote(String.trim(address)),
         [_, web] <- Regex.run(@change_request, url) do
      repository_key(web) == repository_key("https://#{host}/#{repository}")
    else
      _ -> false
    end
  end

  defp own?(_path, _url), do: false

  defp repository_key(address),
    do: address |> RepositoryKey.of() |> PullRequests.canonical_repository_key()

  defp not_yet(rules, unchanged, activity, settled_for, now) do
    cond do
      rules["worktreeAfterDays"] != nil ->
        "Inactive for #{div(now - activity, @day_ms)} of #{rules["worktreeAfterDays"]} days"

      rules["worktreeSettledAfterDays"] != nil and settled_for == nil ->
        "Not settled"

      rules["worktreeSettledAfterDays"] != nil ->
        "Settled for #{div(settled_for, @day_ms)} of #{rules["worktreeSettledAfterDays"]} days"

      rules["worktreeOnMerge"] ->
        "Not merged"

      unchanged ->
        "Has commits beyond the default branch"

      true ->
        "Not settled"
    end
  end

  defp ancestor?(path, head, base),
    do: match?({:ok, %{status: 0}}, Git.run(path, ["merge-base", "--is-ancestor", head, base]))

  # The branch the project's checkout is on, unless it is the thread's own; nil when
  # detached, as then nothing says which work the worktree's commits went back to.
  defp checkout_branch(repo, own) do
    case git(repo, ~w(symbolic-ref --quiet HEAD)) do
      {:ok, "refs/heads/" <> branch} when branch != own -> branch
      _ -> nil
    end
  end

  # `{{remote, branch | nil}, memo}`, or `{:none, memo}` without a remote. With no
  # local record of the remote's default branch only the remote can say it, asked
  # once a sweep: "main" may be a feature branch.
  defp default_branch(repo, memo) do
    remote =
      case git(repo, ~w(remote)) do
        {:ok, remotes} ->
          names = String.split(remotes, "\n", trim: true)
          if "origin" in names, do: "origin", else: List.first(names)

        _ ->
          nil
      end

    key = {:default, repo, remote}

    cond do
      remote == nil ->
        {:none, memo}

      Map.has_key?(memo, key) ->
        {{remote, memo[key]}, memo}

      true ->
        branch =
          case git(repo, ["symbolic-ref", "refs/remotes/#{remote}/HEAD"]) do
            {:ok, "refs/remotes/" <> rest} -> rest |> String.split("/", parts: 2) |> List.last()
            _ -> remote_default(repo, remote)
          end

        {{remote, branch}, Map.put(memo, key, branch)}
    end
  end

  defp remote_default(repo, remote) do
    with {:ok, out} <-
           Git.ok(repo, ["ls-remote", "--symref", "--", remote, "HEAD"],
             timeout: 20_000,
             unattended: true
           ),
         [_, branch] <- Regex.run(~r/^ref: refs\/heads\/(.+)\tHEAD\r?$/m, out) do
      branch
    else
      _ -> nil
    end
  end

  defp fetch_once(memo, repo, remote, branch) do
    key = {:fetched, repo, remote, branch}

    if Map.has_key?(memo, key) do
      memo
    else
      _ = Git.run(repo, ["fetch", "--", remote, branch], unattended: true)
      Map.put(memo, key, true)
    end
  end

  # --- merged branches ---------------------------------------------------------------

  # The commit of the branch a gone worktree left behind, or nil: `{head | nil, memo}`.
  # Only a worktree that would have been judged counts, one in a managed folder whose
  # threads are idle, and only the repository's own branches are read to tell.
  defp left_branch(%{thread: thread, project: project} = look, context, memo) do
    placed? = fn ->
      real = canonical(look.path)
      Enum.any?(context.roots, &(within?(real, &1) and not same?(real, &1)))
    end

    if project != nil and is_binary(thread["branch"]) and placed?.() and
         Enum.all?(look.group, &(&1["branch"] == thread["branch"])) do
      {heads, memo} = heads(Path.expand(project["workspaceRoot"]), memo)
      {heads[thread["branch"]], memo}
    else
      {nil, memo}
    end
  end

  # A repository's branches and their commits, read once a sweep.
  defp heads(repo, memo) do
    list = ["for-each-ref", "--format=%(objectname) %(refname:lstrip=2)", "refs/heads"]

    memo =
      Map.put_new_lazy(memo, {:heads, repo}, fn ->
        out = with {:error, _} <- Git.ok(repo, list), do: {:ok, ""}

        for line <- String.split(elem(out, 1), "\n", trim: true),
            [head, branch] <- [String.split(line, " ", parts: 2)],
            into: %{},
            do: {branch, head}
      end)

    {memo[{:heads, repo}], memo}
  end

  # After a deletion, for another thread that was on the same branch.
  defp forget_heads(memo, %{project: project}),
    do: Map.delete(memo, {:heads, Path.expand(project["workspaceRoot"])})

  # The branch a gone worktree left, judged from the project's checkout and deleted: its
  # entry in the report. Holds the lease of the path the worktree would come back at.
  defp clean_branch(entry, look, head, memo) do
    repo = Path.expand(look.project["workspaceRoot"])

    {kept, memo} = idle_branch_verdict(look, repo, head, memo)

    kept =
      kept ||
        HalC2.WorkspaceLease.with_lease(look.path, fn ->
          if File.exists?(look.path),
            do: "Worktree was made again since check",
            else: delete_branch(look, repo, head)
        end)

    {branch_entry(entry, look, kept), forget_heads(memo, look)}
  end

  defp branch_entry(entry, look, nil) do
    Map.merge(entry, %{
      "kind" => "branch",
      "outcome" => "removed",
      "reason" => "Pull request was merged" <> branch_words(look, nil)
    })
  end

  defp branch_entry(entry, look, reason),
    do:
      Map.merge(entry, %{
        "kind" => "branch",
        "reason" => "Branch #{look.thread["branch"]} is kept: #{reason}"
      })

  # `branch_verdict/4` for a worktree already gone, whose threads nothing has looked at.
  defp idle_branch_verdict(look, repo, head, memo) do
    now = System.system_time(:millisecond)

    cond do
      reason = changed_since(%{look | deleted_rule: "branchOnMerge"}) -> {reason, memo}
      settled_moments_ago?(look.group, look.settled_at, now) -> {"Settled moments ago", memo}
      true -> branch_verdict(look, repo, head, memo)
    end
  end

  # Why the thread's branch stays although its worktree goes, asked in `dir`, a checkout
  # of its repository: `{nil | reason, memo}`, nil when its pull request merged with it at
  # `head` (`merged?/4`). Nil too while the rule is off (`delete_branch/3` reads it again).
  defp branch_verdict(%{rules: %{"branchOnMerge" => true}} = look, dir, head, memo) do
    branch = look.thread["branch"]
    repo = Path.expand(look.project["workspaceRoot"])

    case default_branch(repo, memo) do
      {:none, memo} ->
        {"No remote is configured", memo}

      {{_remote, nil}, memo} ->
        {"Default branch is unavailable", memo}

      {{remote, default}, memo} ->
        memo = fetch_once(memo, repo, remote, default)

        reason =
          cond do
            branch in [default, "main", "master"] ->
              "It is a default branch"

            shared_branch?(look) ->
              "Another thread is on it"

            not merged?(
              %{look | path: dir},
              default,
              head,
              ancestor?(dir, head, "refs/remotes/#{remote}/#{default}")
            ) ->
              "Not merged"

            true ->
              nil
          end

        {reason, memo}
    end
  end

  defp branch_verdict(_look, _dir, _head, memo), do: {nil, memo}

  # Whether a thread of this MC outside the worktree is on its branch, by name alone,
  # whatever its project: two projects can be one repository.
  defp shared_branch?(%{thread: thread, group: group}) do
    own = [thread["id"] | Enum.map(group, & &1["id"])]
    on_it = %{"branch" => thread["branch"]}

    Enum.any?(
      HalC2.Shell.query(mc: :local, kind: "thread", where: on_it),
      fn {{_mc, id}, {"thread", row}} -> not deleted?(row) and id not in own end
    )
  end

  # Inside the lease of the worktree's path, the worktree gone: deletes its branch when
  # the rule and the threads are still as they were. Nil when it did, or the rule is off;
  # else why the branch stays.
  defp delete_branch(%{rules: %{"branchOnMerge" => true}} = look, repo, head) do
    hook(:branch, look.path)
    branch = look.thread["branch"]

    cond do
      reason = changed_since(%{look | deleted_rule: "branchOnMerge"}) ->
        reason

      rules(HalC2.Settings.settings(), look.thread["projectId"]) != look.rules ->
        "Settings changed since check"

      shared_branch?(look) ->
        "Another thread is on it"

      true ->
        case HalC2.Vcs.delete_merged_branch(repo, branch, head) do
          :ok -> nil
          {:error, reason} -> reason
        end
    end
  end

  defp delete_branch(_look, _repo, _head), do: nil

  defp branch_words(%{rules: %{"branchOnMerge" => true}} = look, nil),
    do: ", and branch #{look.thread["branch"]} was deleted"

  defp branch_words(%{rules: %{"branchOnMerge" => true}} = look, reason),
    do: " (branch #{look.thread["branch"]} is kept: #{reason})"

  defp branch_words(_look, _reason), do: ""

  # --- removal -----------------------------------------------------------------------

  # Inside the worktree's lease: everything checked again against fresh rows and
  # settings, so a new turn, session, terminal, thread or rule change cancels the
  # removal, measured, checked once more, then removed. `{:removed, bytes, repo}`, with
  # the repository it belonged to, or `{:keep, reason}`.
  defp remove(%{thread: thread, path: path, rules: rules} = look, head) do
    with nil <- changed_since(look),
         _ = hook(:measuring, path),
         bytes = measure(path),
         nil <- changed_since(look),
         nil <-
           if(checkout_head(path, thread["branch"]) != head, do: "Commit changed since check"),
         nil <- local_changes(path, rules["worktreeKeepWhen"]),
         nil <-
           if(rules(HalC2.Settings.settings(), thread["projectId"]) != rules,
             do: "Settings changed since check"
           ),
         {:ok, force, submodules} <- submodules(path, rules["worktreeKeepWhen"]),
         {:ok, common} <- git_path(path, ~w(--path-format=absolute --git-common-dir)),
         _ = hook(:removing, path),
         nil <- last_look(path, rules["worktreeKeepWhen"], force, submodules) do
      # The project can move to a new clone while the original still owns this checkout.
      repo = if Path.basename(common) == ".git", do: Path.dirname(common), else: common

      # Git requires force for submodules; the checks above are what keeps them safe.
      case HalC2.Vcs.remove_worktree(%{"cwd" => repo, "path" => path, "force" => force}) do
        {:ok, _} -> {:removed, bytes, repo}
        {:error, error} -> raise error["message"] || inspect(error)
      end
    else
      {:keep, reason} -> {:keep, reason}
      {:error, _} -> {:keep, "Worktree repository could not be inspected"}
      reason when is_binary(reason) -> {:keep, reason}
    end
  end

  # Right before removal: what Git deletes with the worktree without a word
  # (`unmentioned/2`), then the local changes `keep_when` counts, again, so that only
  # the removal itself is left to race. Nil when the worktree may go.
  defp last_look(path, keep_when, force, submodules) do
    with nil <- unmentioned(path, submodules),
         nil <- local_changes(path, keep_when) do
      if keep_when == "tracked-changes" and not force, do: clean_untracked(path)
    end
  end

  # Under "tracked-changes" untracked files may go too, but Git refuses to remove a
  # worktree that has them, so they are cleaned first; no other choice ever cleans.
  # One `-f` never lets the clean delete a nested repository, and anything made
  # meanwhile, a tracked edit or a file left after the clean, keeps the worktree
  # rather than failing or going with a forced removal.
  defp clean_untracked(path) do
    with {:ok, _} <- Git.ok(path, ~w(clean -fdxq)),
         _ = hook(:cleaned, path),
         nil <- local_changes(path, "tracked-changes"),
         {:ok, left, all?} <-
           listed(path, ~w(ls-files --others --directory -z), 1024 * 1024) do
      case Enum.find(left, &(not dependencies?(&1))) do
        nil when all? -> nil
        nil -> "Untracked files exceed the inspection limit"
        entry -> "Has untracked files (#{entry})"
      end
    else
      reason when is_binary(reason) -> reason
      _ -> "Untracked files could not be cleaned"
    end
  end

  # A repository nested in the worktree, whose commits may be nowhere else, or a folder
  # that cannot be read; `submodules/2` has judged those in `submodules`.
  defp unmentioned(path, submodules) do
    # Links resolved, as in the submodules' paths.
    with {:ok, root} <- git_path(path, ["--show-toplevel"]),
         do: unseen_by_git([root], root, [root | submodules])
  end

  # Looks through `dirs`, but not into installed dependencies. The folders are walked
  # rather than Git asked: it takes a repository in a tracked folder and a bare one for
  # part of a clean worktree, and `clean -ndx` leaves out one at the worktree's top
  # without a word (#1183).
  defp unseen_by_git([], _root, _known), do: nil

  defp unseen_by_git([dir | rest], root, known) do
    case entries(dir) do
      {:ok, names, folders} ->
        if (".git" in names and dir not in known) or bare_repository?(dir, names, root) do
          "Has a nested repository (#{Path.relative_to(dir, root)}/)"
        else
          inside = for name <- folders -- [".git", "node_modules"], do: Path.join(dir, name)
          unseen_by_git(inside ++ rest, root, known)
        end

      {:error, :enoent} ->
        unseen_by_git(rest, root, known)

      {:error, _} ->
        "Has a folder that cannot be read (#{Path.relative_to(dir, root)}/)"
    end
  end

  # One committed whole, as a test's fixture is, loses nothing with the worktree.
  defp bare_repository?(dir, names, root) do
    ["HEAD", "objects", "refs"] -- names == [] and
      Git.ok(
        root,
        ~w(--literal-pathspecs ls-files --others --directory --no-empty-directory --) ++ [dir]
      ) != {:ok, ""}
  end

  # The names in `dir` and those of them that are folders, not links to one. A folder
  # that may be listed but not entered cannot be read either.
  defp entries(dir) do
    with {:ok, names} <- File.ls(dir) do
      Enum.reduce_while(names, {:ok, names, []}, fn name, {:ok, names, folders} ->
        case File.lstat(Path.join(dir, name)) do
          {:ok, %File.Stat{type: :directory}} -> {:cont, {:ok, names, [name | folders]}}
          {:error, :eacces} -> {:halt, {:error, :eacces}}
          _file_or_gone -> {:cont, {:ok, names, folders}}
        end
      end)
    end
  end

  defp dependencies?(entry), do: Regex.match?(~r{(^|/)node_modules/$}, entry)

  defp checkout_head(path, branch) do
    with {:ok, "refs/heads/" <> ^branch} <- git(path, ~w(symbolic-ref --quiet HEAD)),
         {:ok, head} <- git(path, ~w(rev-parse HEAD)),
         do: head,
         else: (_ -> nil)
  end

  # Why the worktree may no longer go, from fresh rows. Nil when it still may.
  defp changed_since(%{thread: thread, group: group, path: path} = look) do
    {projects, threads} = local_rows()
    deleted = deleted?(thread)
    identity = key(thread)
    latest = Enum.filter(threads, &(not deleted?(&1) and key(&1) == identity))
    owner = owner(if deleted, do: [thread | latest], else: latest)
    previous = Map.new(group, &{&1["id"], &1})

    cond do
      holds_project?([path, real_or_self(path)], Map.values(projects)) ->
        "Contains a project checkout"

      # Asked before the terminals: once it lets go, its terminal is open.
      settle_action_pending?(latest) ->
        "Settled moments ago"

      reason = busy(path) ->
        reason

      deleted and not rules(HalC2.Settings.settings(), thread["projectId"])[look.deleted_rule] ->
        "Thread or cleanup settings changed since check"

      deleted and deletion_pending?(thread["id"]) ->
        "Thread deletion is still pending"

      length(latest) != length(group) or owner == nil or owner["id"] != thread["id"] or
        Enum.any?(latest, &changed?(&1, previous[&1["id"]], look)) or
          (not deleted and
             {settled_at(owner), owner["archivedAt"]} != {look.settled_at, thread["archivedAt"]}) ->
        "Thread activity or shared worktree changed since check"

      Enum.any?(
        latest,
        &LimitRecovery.pending?(&1, HalC2.Settings.settings(), System.system_time(:millisecond))
      ) ->
        "Thread is running or has pending work"

      true ->
        nil
    end
  end

  defp changed?(latest, nil, _look), do: latest != nil

  defp changed?(latest, previous, look) do
    latest["branch"] != look.thread["branch"] or latest["settledAt"] != previous["settledAt"] or
      not idle?(latest) or activity_at(latest) != activity_at(previous)
  end

  # A deleted thread's own cleanup (its terminals, attachments) still waits or runs:
  # its worktree waits for it. Finished effects are deleted, and failed ones (any
  # type, kept a week for diagnosis) will not run again, so neither holds it.
  defp deletion_pending?(thread_id) do
    HalC2.Orchestration.Effects.effects(thread_id)
    |> Enum.any?(
      &(&1["type"] in ["terminal.cleanup", "attachment.cleanup"] and
          &1["status"] in ["pending", "running"])
    )
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  # The bytes a removal frees: files in the worktree, not those reached through a
  # link or still held by another hard link, counted for at most #{@measure_ms}ms.
  # Nil when it ran out of time or could not read a folder.
  # pnpm's virtual store is left out when it shares its blocks with pnpm's store.
  defp measure(path) do
    deadline = System.monotonic_time(:millisecond) + measure_ms()
    walk([path], 0, deadline, shared_pnpm_store(path))
  end

  # Tests shorten the budget; scenarios use the real one.
  defp measure_ms, do: Application.get_env(:hal_c2, :storage_cleanup_measure_ms, @measure_ms)

  # Upstream #22713: pnpm clones or reflinks (or hardlinks) its store's files into
  # `node_modules/.pnpm` when the store is on the same disk, so they have one link
  # yet removing them frees next to nothing; a store on another disk forces real
  # copies, which count. The virtual store to leave out, or nil. pnpm writes
  # `.modules.yaml` as JSON since 11, as YAML before.
  # Reads a manifest inside a worktree the sweep is already measuring. An agent can write
  # it, so a store it names on a share is not looked up (`HalC2.Workspace.NetworkPath`).
  # sobelow_skip ["Traversal.FileModule"]
  defp shared_pnpm_store(root) do
    modules = Path.join(root, "node_modules")

    with {:ok, text} <- File.read(Path.join(modules, ".modules.yaml")),
         %{"storeDir" => store} = manifest when is_binary(store) <- pnpm_manifest(text),
         false <- NetworkPath.network?(store) or NetworkPath.network?(manifest["virtualStoreDir"]),
         virtual = Path.expand(manifest["virtualStoreDir"] || ".pnpm", modules),
         {:ok, device} <- device(Path.expand(store, modules)),
         {:ok, ^device} <- device(virtual) do
      virtual
    else
      _ -> nil
    end
  end

  defp pnpm_manifest(text) do
    case JSON.decode(text) do
      {:ok, manifest} when is_map(manifest) ->
        manifest

      _ ->
        for key <- ~w(storeDir virtualStoreDir),
            [_, value] <- [Regex.run(~r/^#{key}:\s*(.+?)\s*$/m, text)],
            into: %{},
            do: {key, String.trim(value, "'") |> String.trim("\"")}
    end
  end

  # The disk a path is on; tests place a path on another with
  # `:storage_cleanup_device`, `{m, f, a}` called with the path and its device.
  defp device(path) do
    with {:ok, %File.Stat{major_device: device}} <- File.stat(path) do
      case Application.get_env(:hal_c2, :storage_cleanup_device) do
        {m, f, a} -> {:ok, apply(m, f, a ++ [path, device])}
        nil -> {:ok, device}
      end
    end
  end

  defp walk(paths, bytes, deadline, skip \\ nil)

  defp walk([], bytes, _deadline, _skip), do: bytes

  defp walk([path | rest], bytes, deadline, skip) do
    cond do
      System.monotonic_time(:millisecond) >= deadline ->
        nil

      path == skip ->
        walk(rest, bytes, deadline, skip)

      true ->
        case File.lstat(path) do
          {:ok, %File.Stat{type: :directory}} ->
            case File.ls(path) do
              {:ok, names} ->
                walk(Enum.map(names, &Path.join(path, &1)) ++ rest, bytes, deadline, skip)

              _ ->
                nil
            end

          {:ok, %File.Stat{type: :regular, links: 1, size: size}} ->
            walk(rest, bytes + size, deadline, skip)

          _ ->
            walk(rest, bytes, deadline, skip)
        end
    end
  end

  # Whether the worktree's submodules hold work found nowhere else (a commit no
  # remote has, a local change): `{:keep, reason}`; else `{:ok, force?, paths}`, force
  # when it has submodules, which Git will not remove without it, and where they are.
  defp submodules(path, keep_when) do
    {:ok, git_dir} = git_path(path, ~w(--absolute-git-dir))
    modules = Path.join(git_dir, "modules")
    stored = File.dir?(modules)

    if stored or File.exists?(Path.join(path, ".gitmodules")) do
      script = ~S(printf "%s\0" "$toplevel/$sm_path")

      case Git.ok(path, ["submodule", "foreach", "--recursive", "--quiet", script]) do
        {:ok, out} ->
          paths = String.split(out, <<0>>, trim: true)

          case Enum.find_value(paths, &submodule_loss(&1, keep_when)) || stored_loss(modules) do
            nil -> {:ok, stored or paths != [], paths}
            reason -> {:keep, reason}
          end

        {:error, _} ->
          {:keep, "Submodules could not be inspected"}
      end
    else
      {:ok, false, []}
    end
  end

  # foreach skips deinitialized submodules. Their repositories, including
  # nested ones, disappear with the linked worktree's administration directory.
  defp stored_loss(modules) do
    case File.ls(modules) do
      {:ok, names} -> Enum.find_value(names, &stored_repo_loss(Path.join(modules, &1)))
      {:error, :enoent} -> nil
      _ -> "Submodules could not be inspected"
    end
  end

  defp stored_repo_loss(dir) do
    case File.lstat(dir) do
      {:ok, %{type: :directory}} ->
        if File.exists?(Path.join(dir, "config")) or File.exists?(Path.join(dir, "HEAD")) do
          unpublished(dir, ["--git-dir", dir]) || stored_loss(Path.join(dir, "modules"))
        else
          # A module name may itself contain directory separators.
          stored_loss(dir)
        end

      _ ->
        "Submodules could not be inspected"
    end
  end

  # A checkpoint (`HalC2.Checkpoint`) puts a ref of its own into each populated submodule,
  # to the commit checked out there or, with edits, to a parentless one of its own. That
  # is no one's work, so those refs are left out; the user's own refs and logs still say
  # which commits are theirs.
  defp unpublished(path, args) do
    excluded = for prefix <- HalC2.Checkpoint.ref_prefixes(), do: "--exclude=#{prefix}/*"

    case git(
           path,
           args ++
             ~w(rev-list --max-count=1 HEAD) ++
             excluded ++ ~w(--all --reflog --not --remotes)
         ) do
      {:ok, ""} -> nil
      {:ok, _} -> "Submodule has commits not on a remote-tracking ref"
      {:error, _} -> "Submodule repository could not be inspected"
    end
  end

  defp submodule_loss(path, keep_when) do
    with nil <- unpublished(path, []) do
      with reason when is_binary(reason) <- local_changes(path, keep_when),
           do:
             "Submodule " <>
               String.downcase(String.first(reason)) <> String.slice(reason, 1..-1//1)
    end
  end

  # Tests pause a sweep at a stage: `:sweeping` the worktrees root, `:measuring` or
  # `:removing` a worktree, `:branch` its branch (before the last look at who is on it),
  # `:deleting` an old file (before its rule is read again): `{module, function, args}`,
  # called with the stage and the path.
  defp hook(stage, path) do
    case Application.get_env(:hal_c2, :storage_cleanup_hook) do
      {m, f, a} -> apply(m, f, a ++ [stage, path])
      nil -> :ok
    end
  end

  # PR refreshes must not reset the clock, so only messages and runs count.
  defp activity_at(thread) do
    ~w(createdAt latestUserMessageAt latestRunRequestedAt latestRunStartedAt latestRunCompletedAt)
    |> Enum.map(&millis(thread[&1]))
    |> Enum.reject(&is_nil/1)
    |> Enum.max(fn -> 0 end)
  end

  defp millis(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, time, _} -> DateTime.to_unix(time, :millisecond)
      _ -> nil
    end
  end

  defp millis(_at), do: nil

  # --- files -----------------------------------------------------------------------

  # Files past `days` old under `dir`; for logs only rotated ones, in any subfolder.
  # The setting is read again before each removal.
  defp files(_dir, _key, nil, _now), do: :ok

  defp files(dir, key, days, now) do
    # The folder itself must not be a link; one above it (the home on another disk) is fine.
    with {:ok, %File.Stat{type: :directory}} <- File.lstat(dir),
         {:ok, names} <- File.ls(dir) do
      for name <- names,
          path = Path.join(dir, name),
          {:ok, stat} <- [File.lstat(path, time: :posix)] do
        cond do
          stat.type == :directory and key == "logsAfterDays" ->
            files(path, key, days, now)

          stat.type == :regular and stat.mtime * 1000 < now - days * @day_ms and
            (key != "logsAfterDays" or Regex.match?(~r/\.(log|ndjson)\.\d+$/, name)) and
              still?(key, days, path) ->
            File.rm(path)

          true ->
            :ok
        end
      end
    end

    :ok
  end

  # The rule still deletes files `days` old, read again right before `path` goes.
  defp still?(key, days, path) do
    hook(:deleting, path)
    get_in(HalC2.Settings.settings(), ["storageCleanup", key]) == days
  end

  # --- paths -----------------------------------------------------------------------

  defp git(cwd, args) do
    with {:ok, out} <- Git.ok(cwd, args), do: {:ok, String.trim(out)}
  end

  defp git_path(cwd, args) do
    with {:ok, out} <- Git.ok(cwd, ["rev-parse" | args]), do: {:ok, Git.path(out)}
  end

  defp within?(path, root) do
    {path, root} = {fold(path), fold(root)}
    path == root or String.starts_with?(path, root <> "/")
  end

  defp same?(path, other), do: fold(path) == fold(other)

  # Windows names a folder whatever the case of its path (upstream #21545).
  defp fold(path) do
    if match?({:win32, _}, Application.get_env(:hal_c2, :os_type, :os.type())),
      do: String.downcase(path),
      else: path
  end

  defp real(path), do: HalC2.Paths.real(path)

  defp canonical(path), do: HalC2.Paths.canonical(path) || Path.expand(path)

  defp real_or_self(path), do: with({:ok, real} <- real(path), do: real, else: (_ -> path))
end
