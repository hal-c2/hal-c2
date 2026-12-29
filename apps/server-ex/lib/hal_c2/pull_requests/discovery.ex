defmodule HalC2.PullRequests.Discovery do
  @moduledoc """
  Finds the pull request each thread's branch opened and keeps the thread's
  `branchPullRequest` on it (`thread.pull-request.sync`). A thread whose only link is a
  `linkedPullRequest` from an older payload that merged or closed moves to its branch's
  open one.

  A thread is looked at when it appears, changes branch, worktree or title, or is
  unarchived, and with a fresh answer when it is unsettled or a run ends. Unsettled,
  unarchived threads are swept at start and then every minute while a client is in the
  foreground (`HalC2.BackgroundPolicy.run_work?/0`); at start, settled threads that never
  found theirs get a few sweeps to, and a settled thread discovery could not decide for
  (its branch or its pull request's summary could not be read) is swept until it can,
  across restarts too (`HalC2.Store` meta). A subagent's thread is only looked at when it
  changes, or until it could be decided. GitHub checkouts are asked through `gh`, and those
  of a Forgejo server there is an `fj` or `tea` login for as that login; no others.

  A pull request merged or closed before a thread was made is not the thread's, though it
  is its branch's (a long-lived `develop` had many): the thread shows it only when it
  already did, or when HAL-C2 checked that pull request out onto the branch
  (`HalC2.PullRequests.Checkout.checked_out?/3`).

  Each repository is asked once for its open pull requests, which every thread,
  worktree and reader in it shares (`HalC2.PullRequests.Branches`), and branches and
  commits are matched to them here. A branch is asked about on its own (for a merged or
  closed pull request) only when it shows no open one and its threads have not had that
  answer since their branch, worktree or pull requests last changed: a thread seen
  first, or one whose pull request left the open set. Answers are believed for a while
  and failures back off; a rate limit pauses every call to its host
  (`HalC2.GitHub`). `sweep/0` runs a sweep now and returns when it is done.

  Not every Forgejo can look one branch up (its list's `head` filter is new), so the
  repository's list, in every state, is the answer for each of them. Past the pages of it
  that are read, a branch it does not name may still have a pull request, so a thread
  there keeps what it shows, unless the list says that is another branch's.

  A thread in its own worktree whose branch shows no open pull request may have pushed
  its commit under another name (`git push origin HEAD:fix/x`). The open pull requests
  whose head is the worktree's commit are linked as ones the thread created
  (`HalC2.PullRequests.Opened`), not as its branch pull request: a worktree split into
  several pull requests keeps each, and one the user unlinked stays unlinked.

  A sweep of threads nothing happened to runs no git. What git said of a project's remote
  and of a worktree's own commit is kept with a mark of the files it came from
  (`HalC2.PullRequests.GitMarks`), and read again once they change; a finished pull request
  is decided on again once the repository's default branch changes. Only a remote whose
  configuration has an `includeIf` is asked for every sweep, once a project: what holds
  there can change with no file of it changing. A finished pull request never stops a
  thread from being looked at: its branch can open a second one, and its next commit can be
  pushed under another name.
  """

  use GenServer

  require Logger

  alias HalC2.Orchestration
  alias HalC2.Orchestration.SideChat
  alias HalC2.Projection.PullRequests, as: Links
  alias HalC2.PullRequests.{Branches, Checkout, GitMarks, Opened}
  alias HalC2.SourceControl.{ChangeRequests, Forgejo}

  @interval 60_000
  @backfill_attempts 5
  @watched ~w(branch worktreePath title archivedAt settledOverride latestRunCompletedAt)
  @retry_prefix "pr-discovery-retry:"
  # The kinds of host a Forgejo login is looked for: one its name does not tell can be one.
  @forgejo ~w(forgejo unknown)

  @doc "Options: `interval`, the sweep period in ms, or nil for no timer and no first sweep."
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Sweeps every unsettled thread but the subagents' now."
  def sweep, do: GenServer.call(__MODULE__, :sweep, :infinity)

  @impl true
  def init(opts) do
    :ok = HalC2.Shell.subscribe(self())
    interval = Keyword.get(opts, :interval, @interval)
    if interval, do: send(self(), :backfill)

    {:ok,
     %{
       interval: interval,
       seen: Map.new(threads(), &{&1["id"], Map.take(&1, @watched)}),
       pending: %{},
       backfill: %{},
       retry: load_retry(),
       asked: %{},
       reads: %{}
     }}
  end

  @impl true
  def handle_call(:sweep, _from, state),
    do: {:reply, :ok, synchronize(state, nil, false), :hibernate}

  # The periodic sweeps are this MC asking the host on its own: an MC without
  # automatic actions (`HAL_C2_MC_NO_AUTO_ACTIONS`) asks nothing until a
  # thread changes or `sweep/0` is called.
  @impl true
  def handle_info(:backfill, state),
    do: {:noreply, state |> sweep_unless_no_auto(true) |> tick(), :hibernate}

  # Only the minute's own look waits for a client in the foreground.
  def handle_info(:tick, state) do
    state =
      if HalC2.BackgroundPolicy.run_work?(), do: sweep_unless_no_auto(state, false), else: state

    {:noreply, tick(state), :hibernate}
  end

  def handle_info(:run, state),
    do: {:noreply, synchronize(%{state | pending: %{}}, state.pending, false), :hibernate}

  def handle_info({:hal_c2_shell, {:rows, mc, rows}}, state) when mc == node() do
    {seen, pending} =
      for {id, {"thread", row}} <- rows, reduce: {state.seen, state.pending} do
        {seen, pending} ->
          now = Map.take(row, @watched)
          seen = Map.put(seen, id, now)

          case trigger(state.seen[id], now) do
            nil -> {seen, pending}
            fresh? -> {seen, Map.update(pending, id, fresh?, &(&1 or fresh?))}
          end
      end

    if state.pending == %{} and pending != %{}, do: send(self(), :run)
    {:noreply, %{state | seen: seen, pending: pending}, :hibernate}
  end

  def handle_info(_other, state), do: {:noreply, state}

  # A process from before the retry set (#2634) had no undecided threads to keep. The
  # store is not read here: it may be suspended in the same release upgrade. Nor had one
  # from before #4023 kept what git answered.
  @impl true
  def code_change(_old, state, _extra),
    do: {:ok, state |> Map.put_new(:retry, MapSet.new()) |> Map.put_new(:reads, %{})}

  defp sweep_unless_no_auto(state, backfill?) do
    if Application.get_env(:hal_c2, :auto_actions, true),
      do: synchronize(state, nil, backfill?),
      else: state
  end

  defp tick(state) do
    Process.send_after(self(), :tick, state.interval)
    state
  end

  # nil when the change says nothing about the branch, else whether to ask fresh.
  defp trigger(nil, _now), do: false

  defp trigger(before, now) do
    cond do
      (now["settledOverride"] == "active" and before["settledOverride"] != "active") or
          now["latestRunCompletedAt"] != before["latestRunCompletedAt"] ->
        true

      Map.take(now, ~w(branch worktreePath title)) !=
        Map.take(before, ~w(branch worktreePath title)) or
          (before["archivedAt"] != nil and now["archivedAt"] == nil) ->
        false

      true ->
        nil
    end
  end

  # A side chat's branch is its parent's, which finds the pull request.
  defp threads do
    for {{_mc, _}, {"thread", row}} <- HalC2.Shell.query(mc: :local, kind: "thread"),
        row["deletedAt"] == nil and not SideChat.side_chat?(row),
        do: row
  end

  defp settled?(row), do: row["settledOverride"] == "settled" or row["settledAt"] != nil

  defp subagent?(row), do: get_in(row, ["lineage", "relationshipToParent"]) == "subagent"

  # `targets` is nil for every unsettled thread but the subagents', else
  # `%{thread_id => fresh?}`.
  defp synchronize(state, targets, backfill?) do
    synchronized =
      HalC2.CommandTurns.background(fn -> pass(state, targets, backfill?) end)

    persist_retry(state.retry, synchronized.retry)
    synchronized
  end

  defp pass(state, targets, backfill?) do
    rows = threads()

    backfill =
      if backfill?,
        do:
          Map.merge(
            state.backfill,
            for(
              row <- rows,
              settled?(row) and row["branchPullRequest"] == nil and not subagent?(row),
              into: %{},
              do: {row["id"], @backfill_attempts}
            )
          ),
        else: state.backfill

    ids = Enum.map(rows, & &1["id"])

    state = %{
      state
      | backfill: Map.take(backfill, ids),
        retry: MapSet.intersection(state.retry, MapSet.new(ids)),
        asked: Map.take(state.asked, ids),
        reads: Map.take(state.reads, read_keys(rows))
    }

    rows
    |> Enum.filter(fn row ->
      row["archivedAt"] == nil and (targets == nil or Map.has_key?(targets, row["id"])) and
        (not (settled?(row) or subagent?(row)) or targets != nil or
           Map.has_key?(state.backfill, row["id"]) or MapSet.member?(state.retry, row["id"])) and
        (row["branch"] != nil or row["branchPullRequest"] != nil)
    end)
    |> Enum.group_by(&{&1["projectId"], &1["worktreePath"], &1["branch"]})
    |> Map.values()
    |> Enum.map(fn group -> {group, targets != nil and Enum.any?(group, &targets[&1["id"]])} end)
    |> discover(state)
  rescue
    error ->
      Logger.warning("thread pull request discovery failed: #{Exception.message(error)}")
      state
  end

  # What git may have been asked for the threads still worked in: `reads` holds an answer
  # for each project's remote and each worktree's commit, and drops it with the last of
  # them settled, archived or deleted.
  defp read_keys(rows) do
    live = Enum.reject(rows, &(settled?(&1) or &1["archivedAt"] != nil))

    remotes =
      for id <- live |> Enum.map(& &1["projectId"]) |> Enum.uniq(),
          %{"workspaceRoot" => root} <- [project(id)],
          do: {:remote, root}

    remotes ++ Enum.map(live, &{:head, &1["worktreePath"]})
  end

  defp discover(groups, state) do
    since = Branches.now()
    {projects, state} = projects(groups, state)

    {placed, state} =
      Enum.flat_map_reduce(groups, state, fn {[first | _] = group, fresh?}, state ->
        with {%{"workspaceRoot" => root} = project, remote} <- projects[first["projectId"]],
             true <-
               first["branch"] == nil or
                 (remote != nil and remote.kind in ["github" | @forgejo]) do
          worktree = first["worktreePath"]
          cwd = if worktree && checkout?(worktree), do: worktree, else: root

          p = %{group: group, project: project, remote: remote, cwd: cwd, fresh?: fresh?}
          {[Map.put(p, :since, since)], state}
        else
          _ -> {[], Enum.reduce(group, state, &finish(&2, &1))}
        end
      end)

    open = open_pulls(placed)
    placed = for p <- placed, p <- apart(p, open), do: source(p, open, state)
    asked = branches(for %{source: :ask} = p <- placed, do: p)

    {placed, state} =
      Enum.map_reduce(placed, state, fn p, state ->
        p = answered(p, asked, state)
        p = Map.put(p, :detected, detected(p, p.answer))
        {heads, state} = heads(p, open, state)
        {Map.merge(p, %{heads: heads, found: found(p)}), state}
      end)

    summaries = previous_summaries(placed, open)
    # Remembered first, so a plan that cannot confirm its answer can forget it again.
    state = Enum.reduce(placed, state, &remember/2)
    state = Enum.reduce(placed, state, &plan(&1, &2, summaries))
    Enum.each(placed, &link_heads/1)
    state
  end

  # Each live project the groups are of with its remote, looked at once for all of them:
  # `%{id => {project, remote or nil}}`.
  defp projects(groups, state) do
    for id <- groups |> Enum.map(fn {[row | _], _} -> row["projectId"] end) |> Enum.uniq(),
        %{"workspaceRoot" => root} = project <- [project(id)],
        reduce: {%{}, state} do
      {projects, state} ->
        {remote, state} = known_remote(state, root)
        {Map.put(projects, id, {project, remote}), state}
    end
  end

  defp branch(p), do: hd(p.group)["branch"]

  # A Forgejo remote's name has no port, and who reads it is the checkout's own; two that
  # come to the same server and login share its list (`Branches`).
  defp repository(%{remote: %{kind: kind, url: url}} = p) when kind in @forgejo,
    do: {p.project["workspaceRoot"], url}

  defp repository(%{remote: remote}),
    do: {String.downcase(remote.host), String.downcase(remote.repository)}

  # The open pull requests of each repository a branch or a worktree's commit is looked
  # for in (a Forgejo one's of every state, as Forgejo gives them), read once for all of
  # them, fresh when any thread there wants it fresh: `%{repository(p) => {answer, read?}}`.
  defp open_pulls(placed) do
    placed
    |> Enum.filter(
      &(branch(&1) != nil or (match?(%{kind: "github"}, &1.remote) and own_worktree?(&1)))
    )
    |> Enum.group_by(&repository/1)
    |> Task.async_stream(
      fn {key, [p | _] = ps} -> {key, repository_pulls(p, fresh: Enum.any?(ps, & &1.fresh?))} end,
      max_concurrency: 8,
      timeout: :infinity
    )
    |> Map.new(fn {:ok, pair} -> pair end)
  end

  defp repository_pulls(%{remote: %{kind: kind} = remote} = p, opts) when kind in @forgejo do
    root = p.project["workspaceRoot"]

    if HalC2.PullRequests.host_plugin_on?("forgejo") do
      with {{:ok, reader}, _read?} <- Branches.repository_reader(root, remote, opts),
           do: Branches.repository_pull_requests(root, reader, opts)
    else
      {{:error, {:missing, "The Forgejo plugin is off."}}, false}
    end
  end

  defp repository_pulls(p, opts) do
    {host, repository} = repository(p)
    Branches.open_pull_requests(p.project["workspaceRoot"], host, repository, opts)
  end

  # A list cut short may let one thread of a group go and say nothing of the next: those are
  # decided on apart.
  defp apart(%{remote: %{kind: kind}} = p, open) when kind in @forgejo do
    with {{:ok, %{pulls: pulls, complete: false}}, _read?} <- open[repository(p)],
         {[_ | _] = moved, [_ | _] = rest} <- Enum.split_with(p.group, &moved_off?(&1, pulls)),
         do: [%{p | group: moved}, %{p | group: rest}],
         else: (_ -> [p])
  end

  defp apart(p, _open), do: [p]

  # What a Forgejo repository's list says of the group's branch: its pull request, nil,
  # the read's error, or `:unasked` where the list cannot say, nobody is signed in to the
  # server, or its plugin is off.
  defp in_list({:ok, %{pulls: pulls, complete: complete?}}, p) do
    case ChangeRequests.forgejo_branch_pull(pulls, branch(p)) do
      nil ->
        if complete? or Enum.all?(p.group, &moved_off?(&1, pulls)), do: {:ok, nil}, else: :unasked

      pr ->
        {:ok, pr}
    end
  end

  defp in_list({:error, {reason, _}}, _p) when reason in [:unauthenticated, :missing],
    do: :unasked

  defp in_list(error, _p), do: error

  # Whether a thread shows no pull request, or one the list says is of another branch.
  defp moved_off?(%{"branchPullRequest" => %{"url" => url}} = row, pulls),
    do: Enum.any?(pulls, &(&1["html_url"] == url and Forgejo.head_branch(&1) != row["branch"]))

  defp moved_off?(_row, _pulls), do: true

  # Where a group's branch answer comes from: the repository's open pull requests
  # (`:open`), a look-up of the branch alone (`:ask`), or nowhere (`:skip`, its threads
  # had the answer and nothing changed since; `:none`, no branch). A branchless group
  # whose repository could not be read keeps the failure, so a branch pull request it
  # still shows is not cleared, and it is swept again, before its commit could be
  # matched (`heads/2`).
  defp source(%{remote: %{kind: kind}, group: [%{"branch" => <<_::binary>>} | _]} = p, open, _)
       when kind in @forgejo do
    {answer, read?} = open[repository(p)]
    Map.merge(p, %{source: :open, answer: in_list(answer, p), fetched?: read?})
  end

  defp source(p, open, state) do
    case branch(p) && open[repository(p)] do
      nil ->
        answer =
          case branch(p) == nil and p.remote != nil and open[repository(p)] do
            {{:error, _} = error, _} -> error
            _ -> nil
          end

        Map.merge(p, %{source: :none, answer: answer, fetched?: false})

      {{:ok, %{pulls: pulls, complete: complete?}}, read?} ->
        case Branches.open_pull(pulls, branch(p)) do
          %{} = pr ->
            Map.merge(p, %{source: :open, answer: {:ok, pr}, fetched?: read?})

          nil ->
            # A fresh answer (a run ended) may be a pull request opened and merged
            # between sweeps, which the open set never showed.
            answered? = fn row -> asked_answer(state, row, p.cwd) != nil end
            skip? = complete? and not p.fresh? and Enum.all?(p.group, answered?)
            source = if skip?, do: :skip, else: :ask
            Map.merge(p, %{source: source, answer: {:ok, nil}, fetched?: false})
        end

      {error, read?} ->
        Map.merge(p, %{source: :open, answer: error, fetched?: read?})
    end
  end

  # What a thread's branch answer was decided from; the same again needs no new ask.
  defp asked_key(row),
    do: Map.take(row, ~w(branch worktreePath branchPullRequest linkedPullRequest))

  # `{:answer, answer}` a thread was decided from, while it is as it was then, else nil.
  defp asked_answer(state, row, cwd) do
    key = asked_key(row)

    with {^key, answer, default} <- state.asked[row["id"]],
         ^default <- default_mark(answer, cwd),
         do: {:answer, answer},
         else: (_ -> nil)
  end

  # A finished pull request is decided on by the repository's default branch too
  # (`detected/2`).
  defp default_mark({:ok, %{}}, cwd), do: GitMarks.default_branch(cwd)
  defp default_mark(_answer, _cwd), do: nil

  # A group with the answer it asked for. In a repository with more open pull requests
  # than are read at once its branch is asked about every sweep; told the same of a branch
  # without an open one, its threads are decided already.
  defp answered(%{source: :ask} = p, asked, state) do
    {answer, fetched?} = asked[{p.cwd, branch(p)}]

    same? =
      not p.fresh? and not match?({:ok, %{"state" => "open"}}, answer) and
        Enum.all?(p.group, &(asked_answer(state, &1, p.cwd) == {:answer, answer}))

    if same?,
      do: %{p | source: :skip},
      else:
        Map.merge(p, %{
          answer: answer,
          fetched?: fetched?,
          default: default_mark(answer, p.cwd)
        })
  end

  defp answered(p, _asked, _state), do: p

  # A branch asked about alone is not asked again until its threads change; one found
  # open is asked about again once its pull request leaves the open set.
  defp remember(%{source: :ask, detected: detected} = p, state) when detected != :error,
    do: %{
      state
      | asked:
          Enum.reduce(
            p.group,
            state.asked,
            &Map.put(&2, &1["id"], {asked_key(&1), p.answer, p.default})
          )
    }

  defp remember(%{source: :open, detected: {:ok, _}} = p, state),
    do: %{state | asked: Map.drop(state.asked, Enum.map(p.group, & &1["id"]))}

  defp remember(_p, state), do: state

  # Each branch asked about alone, fresh when any thread on it wants it fresh, a few at a
  # time: `%{{cwd, branch} => {answer, read?}}`. The branch's answer is held for every
  # reader (`HalC2.PullRequests.Branches`).
  defp branches(asked) do
    asked
    |> Enum.group_by(&{&1.cwd, branch(&1)}, & &1.fresh?)
    |> Task.async_stream(
      fn {{cwd, branch} = key, fresh} ->
        {key, Branches.lookup(cwd, branch, fresh: Enum.any?(fresh))}
      end,
      max_concurrency: 8,
      timeout: :infinity
    )
    |> Map.new(fn {:ok, pair} -> pair end)
  end

  # The URLs of the repository's open pull requests whose head is the commit of the
  # thread's own worktree (`head/2`), which is looked at only for one its threads do not
  # all link already.
  defp heads(p, open, state) do
    with %{kind: "github"} <- p.remote,
         {{:ok, %{pulls: pulls}}, _} <- open[repository(p)],
         [_ | _] = unlinked <- Enum.reject(pulls, &linked?(p, &1)),
         {{:head, sha}, state} <- head(p, state) do
      {for(pr <- unlinked, pr["headSha"] == sha, own?(p, pr["url"]), do: pr["url"]), state}
    else
      {nil, state} -> {[], state}
      _ -> {[], state}
    end
  end

  defp linked?(p, pr) do
    Enum.all?(p.group, fn row ->
      Enum.any?(row["pullRequests"] || [], &(&1["url"] == pr["url"]))
    end)
  end

  defp open?(%{"state" => "open"}), do: true
  defp open?(_found), do: false

  # `{:head, sha}` of the thread's own worktree when its branch shows no open pull
  # request and HEAD is a commit made in that worktree, else nil. Threads in the project
  # folder share its checkout, so its commit says nothing about them; nor does a commit
  # the worktree only moved onto (where it started, a fast-forward, a reset), which is
  # someone else's, such as a stacked worktree's parent pull request. HEAD's reflog
  # tells them apart: a commit made here has an entry that created it.
  #
  # `{answer, state}`: the answer is kept until HEAD or its reflog changes. One git could
  # not give is not kept.
  defp head(%{group: [%{"worktreePath" => worktree} | _], detected: {:ok, found}} = p, state)
       when is_binary(worktree) do
    if not open?(found) and own_worktree?(p) do
      key = {:head, worktree}
      mark = GitMarks.head(worktree)

      case state.reads[key] do
        {^mark, head} ->
          {head, state}

        _ ->
          case read_head(worktree) do
            {:ok, head} -> {head, keep(state, key, mark, head)}
            _ -> {nil, state}
          end
      end
    else
      {nil, state}
    end
  end

  defp head(_p, state), do: {nil, state}

  defp read_head(worktree) do
    with {:ok, log} <-
           HalC2.Git.ok(worktree, ["reflog", "show", "--format=%H %gs", "HEAD", "--"]) do
      with [<<sha::binary-size(40), _::binary>> | _] = moves <-
             String.split(log, "\n", trim: true),
           true <- Enum.any?(moves, &made?(&1, sha)),
           do: {:ok, {:head, sha}},
           else: (_ -> {:ok, nil})
    end
  end

  # An answer whose files could not be marked is not kept: git is asked again.
  defp keep(state, key, mark, _answer) when mark in [nil, false],
    do: %{state | reads: Map.delete(state.reads, key)}

  defp keep(state, key, mark, answer),
    do: %{state | reads: Map.put(state.reads, key, {mark, answer})}

  # `{remote, state}` of the project's folder (`remote/1`), kept until git's configuration
  # there changes. Where that has conditions, all that is kept is that git must be asked.
  defp known_remote(state, root) do
    key = {:remote, root}

    with {mark, kept} <- state.reads[key], true <- GitMarks.config?(root, mark) do
      case kept do
        {:ok, _url} -> {known(kept), state}
        :ask -> {remote(root), state}
      end
    else
      _ ->
        read = read_remote(root)

        # Marked only where git named a remote. One read before the mark is no answer to
        # keep with it, so it is read again.
        case match?({:ok, _}, read) && GitMarks.config(root) do
          {:conditional, mark} ->
            {known(read), keep(state, key, mark, :ask)}

          {:ok, mark} ->
            read = read_remote(root)
            {known(read), keep(state, key, match?({:ok, _}, read) && mark, read)}

          _ ->
            {known(read), keep(state, key, nil, nil)}
        end
    end
  end

  # The address is what is kept: whose server it is follows the GitHub sign-ins.
  # Whose Forgejo server it is, the address itself says (`HalC2.SourceControl.Forgejo`).
  defp known({:ok, url}) do
    case HalC2.PullRequests.parse_remote(url) do
      %{kind: kind} = remote when kind in @forgejo -> Map.put(remote, :url, String.trim(url))
      remote -> remote
    end
  end

  defp known(_failed), do: nil

  # Whether `worktree` is still a checkout: a worktree folder left without its `.git`
  # reads as no repository, or as whatever repository holds it.
  defp checkout?(worktree), do: File.exists?(Path.join(worktree, ".git"))

  # Whether the group's threads work in a worktree of their own that is there.
  defp own_worktree?(p) do
    worktree = hd(p.group)["worktreePath"]
    is_binary(worktree) and p.cwd == worktree and worktree != p.project["workspaceRoot"]
  end

  # A reflog entry that created commit `sha`: a commit, a cherry-pick or revert, a
  # rebase replaying it, or a merge that made a merge commit.
  @made ~r/^(?:commit|cherry-pick|revert)\b|\((?:pick|reword|edit|squash|fixup|continue)\):|: Merge made by /
  defp made?(<<sha::binary-size(40), " ", subject::binary>>, sha),
    do: Regex.match?(@made, subject)

  defp made?(_entry, _sha), do: false

  # Links the open pull requests headed by the worktree's commit to each thread in it.
  defp link_heads(%{heads: [_ | _] = urls} = p),
    do: Enum.each(p.group, &Opened.link(&1["id"], urls, &1))

  defp link_heads(_p), do: :ok

  # Whether `url` is a pull request of the project's own repository. What a Forgejo
  # repository lists is its own, at whatever address the server gives itself.
  defp own?(p, url) do
    case Links.parse_change_request_url(url) do
      nil ->
        false

      _ when p.remote.kind in @forgejo ->
        true

      parsed ->
        Map.get(parsed, :authority, parsed.host) == p.remote.host and
          parsed.repository == HalC2.RepositoryKey.path(p.remote.repository)
    end
  end

  # `{:ok, pull request or nil}` when the branch's answer belongs to the project's own
  # repository, `:mismatch` when it does not or says nothing of the branch, `:error` when
  # there is none. A fork's
  # branch of the same name is not the branch. A default branch counts only while its
  # pull request is open: merged ones there are reverse merges.
  defp detected(%{group: [%{"branch" => nil} | _]}, {:error, _}), do: :error
  defp detected(%{group: [%{"branch" => nil} | _]}, _answer), do: {:ok, nil}

  defp detected(%{group: [%{"branch" => branch} | _]} = p, answer) do
    case answer do
      {:ok, %{} = pr} ->
        cond do
          pr["crossRepository"] == true ->
            {:ok, nil}

          not own?(p, pr["url"]) ->
            :mismatch

          pr["state"] != "open" and default_branch?(p.cwd, branch) ->
            {:ok, nil}

          true ->
            {:ok,
             pr
             |> Map.take(~w(number url state mergedAt closedAt))
             |> Map.merge(%{
               "projectId" => p.project["id"],
               "repository" => named(p.remote, pr["url"])
             })}
        end

      {:ok, nil} ->
        {:ok, nil}

      :unasked ->
        :mismatch

      _ ->
        :error
    end
  end

  # The repository as the remote names it, or as `url` does where they differ: an SSH
  # remote leaves out the path its Forgejo is served from.
  defp named(%{kind: kind} = remote, url) when kind in @forgejo do
    %{repository: repository} = Links.parse_change_request_url(url)

    if HalC2.RepositoryKey.path(remote.repository) == repository,
      do: remote.repository,
      else: repository
  end

  defp named(remote, _url), do: remote.repository

  defp default_branch?(cwd, branch) do
    case HalC2.Git.ok(cwd, ~w(symbolic-ref --short refs/remotes/origin/HEAD)) do
      {:ok, ref} -> branch == ref |> String.trim() |> String.replace_prefix("origin/", "")
      _ -> branch in ["main", "master"]
    end
  end

  # The branch's pull request as each thread of the group takes it, by thread id: one that
  # finished before the thread was made is not the thread's, unless it already shows it or
  # it was checked out onto the branch.
  defp found(%{detected: {:ok, found}} = p) do
    Map.new(p.group, fn row ->
      theirs? =
        not finished_before?(found, row["createdAt"]) or
          same?(row["branchPullRequest"], reference(found)) or
          Checkout.checked_out?(p.cwd, row["branch"], found["url"])

      {row["id"], if(theirs?, do: found)}
    end)
  end

  defp found(_p), do: %{}

  # A pull request the host gave no finish time for is not known to have finished before.
  defp finished_before?(%{"state" => state} = found, created_at) when state != "open" do
    with {:ok, finished, _} <- DateTime.from_iso8601(found["mergedAt"] || found["closedAt"] || ""),
         {:ok, created, _} <- DateTime.from_iso8601(created_at || ""),
         do: DateTime.before?(finished, created),
         else: (_ -> false)
  end

  defp finished_before?(_found, _created_at), do: false

  # What a thread in a group would move off, and so needs the host's word on: a
  # branch pull request its branch no longer finds, and an older-payload link an open branch
  # pull request would replace. One batch per host, but for what a Forgejo list already said.
  defp previous_summaries(placed, open) do
    refs =
      for %{detected: {:ok, _}} = p <- placed,
          p.source != :skip,
          row <- p.group,
          candidate <- [&kept_candidate/2, &replaced_candidate/2],
          previous = candidate.(row, p.found[row["id"]]),
          uniq: true,
          do: summary_ref(previous)

    listed = if refs == [], do: %{}, else: placed |> listed(open) |> Map.take(refs)

    case refs -- Map.keys(listed) do
      [] -> listed
      refs -> refs |> HalC2.PullRequests.summaries(checks: false) |> Map.merge(listed)
    end
  end

  defp listed(placed, open) do
    for %{remote: %{kind: kind}} = p when kind in @forgejo <- placed,
        {{:ok, %{pulls: pulls}}, _read?} <- [open[repository(p)]],
        # Forgejo gives null for one it failed to read.
        %{} = pull <- pulls,
        %{"url" => url} = pr <- [ChangeRequests.forgejo_pull(pull)],
        Links.parse_change_request_url(url) != nil,
        into: %{},
        do: {summary_ref(pr), %{"state" => pr["state"], "headBranch" => pr["headRef"]}}
  end

  defp kept_candidate(row, nil) do
    if row["branch"] != nil and row["worktreePath"] == nil, do: row["branchPullRequest"]
  end

  defp kept_candidate(_row, _found), do: nil

  # A legacy link no reader can read (`Links.legacy_link/1`) is kept, not replaced.
  defp replaced_candidate(row, %{"state" => "open"} = found) do
    if (row["pullRequests"] || []) == [] and Links.legacy_link(row["linkedPullRequest"]) != nil and
         not same?(row["linkedPullRequest"], reference(found)),
       do: row["linkedPullRequest"]
  end

  defp replaced_candidate(_row, _found), do: nil

  defp summary_ref(linked),
    do: linked |> Links.legacy_key() |> Map.take(~w(host repository number))

  # The host's summary of `linked`: nil when it said nothing, `{:error, _}` when it could
  # not be read (`HalC2.PullRequests.summaries/1`).
  defp summary(_summaries, nil), do: nil
  defp summary(summaries, linked), do: summaries[summary_ref(linked)]

  # A finished branch pull request a thread in the project folder keeps while its branch
  # shows none: one of the branch it is on now, not one the folder moved off.
  defp kept?(summaries, kept, branch) do
    summary = summary(summaries, kept)
    terminal?(summary) and summary["headBranch"] in [nil, branch]
  end

  defp terminal?(%{"state" => state}), do: state in ["merged", "closed"]
  defp terminal?(_summary), do: false

  defp reference(nil), do: nil
  defp reference(found), do: Map.drop(found, ~w(state mergedAt closedAt))

  defp plan(%{source: :skip} = p, state, _), do: Enum.reduce(p.group, state, &finish(&2, &1))
  defp plan(%{detected: :error} = p, state, _), do: Enum.reduce(p.group, state, &fail(&2, &1))

  defp plan(%{detected: :mismatch} = p, state, _),
    do: Enum.reduce(p.group, state, &finish(&2, &1))

  defp plan(p, state, summaries) do
    # A thread whose pull request's summary could not be read shows what it showed and
    # is asked about again next sweep: only the host's answer lets it go.
    {unread, rows} =
      Enum.split_with(
        p.group,
        &match?({:error, _}, summary(summaries, kept_candidate(&1, p.found[&1["id"]])))
      )

    state = %{state | asked: Map.drop(state.asked, Enum.map(unread, & &1["id"]))}
    state = Enum.reduce(unread, state, &fail(&2, &1))

    {current, changed} =
      rows
      |> Enum.map(fn row ->
        found = p.found[row["id"]]
        reference = reference(found)
        kept = kept_candidate(row, found)
        replaced = replaced_candidate(row, found)
        branch_pr = reference || if(kept?(summaries, kept, row["branch"]), do: kept)
        {row, branch_pr, if(terminal?(summary(summaries, replaced)), do: reference)}
      end)
      |> Enum.split_with(fn {row, branch_pr, replacement} ->
        same?(row["branchPullRequest"], branch_pr) and replacement == nil
      end)

    state = Enum.reduce(current, state, fn {row, _, _}, state -> finish(state, row) end)

    if Enum.any?(changed, fn {row, _, _} -> p.found[row["id"]] end) and not confirmed?(p) do
      # Not written, so not answered: the next sweep asks again.
      state = %{state | asked: Map.drop(state.asked, Enum.map(p.group, & &1["id"]))}
      Enum.reduce(changed, state, fn {row, _, _}, state -> fail(state, row) end)
    else
      Enum.reduce(changed, state, &write(&2, p, &1))
    end
  end

  # A cached answer is asked for again before anything is written from it, once a pass:
  # a read since the pass began confirms every group it covers.
  defp confirmed?(%{fetched?: true}), do: true

  defp confirmed?(%{group: [%{"branch" => branch} | _], detected: {:ok, found}} = p) do
    fresh =
      if p.source == :open do
        case repository_pulls(p, fresh: p.since) do
          {answer, _} when p.remote.kind in @forgejo -> in_list(answer, p)
          {{:ok, %{pulls: pulls}}, _} -> {:ok, Branches.open_pull(pulls, branch)}
          {error, _} -> error
        end
      else
        Branches.pull_request(p.cwd, branch, fresh: p.since)
      end

    case fresh do
      {:ok, %{} = fresh} ->
        Map.take(fresh, ~w(number url state)) == Map.take(found, ~w(number url state))

      _ ->
        false
    end
  end

  defp write(state, p, {row, branch_pr, replacement}) do
    command =
      Map.merge(
        %{
          "type" => "thread.pull-request.sync",
          "commandId" => "server:thread-pull-request:#{row["id"]}:#{HalC2.Environment.uuid4()}",
          "threadId" => row["id"],
          "projectId" => p.project["id"],
          "expected" => %{
            "workspaceRoot" => p.project["workspaceRoot"],
            "branch" => row["branch"],
            "worktreePath" => row["worktreePath"],
            "linkedPullRequest" => row["linkedPullRequest"],
            "branchPullRequest" => row["branchPullRequest"]
          },
          "branchPullRequest" => branch_pr
        },
        if(replacement, do: %{"linkedPullRequest" => replacement}, else: %{})
      )

    case Orchestration.dispatch(command) do
      {:ok, _} ->
        state |> wrote(row, branch_pr, replacement) |> finish(row)

      {:error, reason} ->
        Logger.warning("thread pull request update skipped for #{row["id"]}: #{inspect(reason)}")
        # Not written, so not answered: the next sweep asks again.
        fail(%{state | asked: Map.delete(state.asked, row["id"])}, row)
    end
  end

  # The answer a thread was asked about holds for what was written from it.
  defp wrote(state, row, branch_pr, replacement) do
    case state.asked[row["id"]] do
      {_key, answer, default} ->
        written = Map.put(row, "branchPullRequest", branch_pr)

        written =
          if replacement, do: Map.put(written, "linkedPullRequest", replacement), else: written

        %{state | asked: Map.put(state.asked, row["id"], {asked_key(written), answer, default})}

      _ ->
        state
    end
  end

  defp same?(nil, nil), do: true
  defp same?(nil, _), do: false
  defp same?(_, nil), do: false

  defp same?(left, right),
    do:
      left["projectId"] == right["projectId"] and
        downcase(left["repository"]) == downcase(right["repository"]) and
        left["number"] == right["number"] and left["url"] == right["url"]

  # A legacy link's repository can be missing: such a link is no other.
  defp downcase(repository) when is_binary(repository), do: String.downcase(repository)
  defp downcase(repository), do: repository

  # The rows still undecided are kept in the store: a settled one is otherwise not looked
  # at again after a restart until it changes.
  defp load_retry do
    if Process.whereis(HalC2.Store),
      do:
        HalC2.Store.path()
        |> HalC2.Store.metas(@retry_prefix)
        |> MapSet.new(fn {@retry_prefix <> id, _} -> id end),
      else: MapSet.new()
  end

  defp persist_retry(same, same), do: :ok

  defp persist_retry(before, now) do
    if Process.whereis(HalC2.Store) do
      for id <- MapSet.difference(now, before),
          do: :ok = HalC2.Store.put_meta(@retry_prefix <> id, "1")

      for id <- MapSet.difference(before, now),
          do: :ok = HalC2.Store.delete_meta(@retry_prefix <> id)
    end

    :ok
  end

  defp finish(state, row),
    do: %{
      state
      | backfill: Map.delete(state.backfill, row["id"]),
        retry: MapSet.delete(state.retry, row["id"])
    }

  # A row not decided this pass is swept again: a startup backfill one for its few
  # attempts, any other (a settled one included) until it is decided.
  defp fail(state, row) do
    case state.backfill[row["id"]] do
      nil -> %{state | retry: MapSet.put(state.retry, row["id"])}
      left when left <= 1 -> %{state | backfill: Map.delete(state.backfill, row["id"])}
      left -> %{state | backfill: Map.put(state.backfill, row["id"], left - 1)}
    end
  end

  @doc """
  The pull request of `branch` as discovery would record it, read from checkout `cwd` of
  `project` (a sidebar project row), whose remote is `remote` (`remote/1`), through
  `HalC2.PullRequests.Branches` with `opts`: the repository's open one, else the
  branch's own look-up. With `fresh:` it is the branch's own look-up alone, which gives
  its newest pull request, open or not, in one call rather than the repository's whole
  open list (Forgejo has only the list, and an open one there comes first):
  `{:ok, %{"projectId", "repository", "number", "url", "state", "mergedAt",
  "closedAt"} | nil}`, `:mismatch` when it belongs to another repository, or `:error`.
  Only GitHub checkouts and those of a Forgejo server are asked; any other answers
  `{:ok, nil}`, and a Forgejo with no login or its plugin off `:mismatch`.
  """
  def branch_pull_request(project, remote, cwd, branch, opts \\ []) do
    case remote do
      %{kind: "github"} ->
        p = %{group: [%{"branch" => branch}], project: project, remote: remote, cwd: cwd}
        {host, repository} = repository(p)
        root = project["workspaceRoot"]

        {answer, _read?} =
          Branches.lookup_pooled(
            cwd,
            host,
            repository,
            branch,
            Keyword.put(opts, :open_cwd, root)
          )

        detected(p, answer)

      %{kind: kind} when kind in @forgejo ->
        p = %{group: [%{"branch" => branch}], project: project, remote: remote, cwd: cwd}
        {answer, _read?} = repository_pulls(p, Keyword.take(opts, [:fresh]))
        detected(p, in_list(answer, p))

      _ ->
        {:ok, nil}
    end
  end

  defp project(id) do
    case HalC2.Shell.row(node(), id) do
      {"project", row} -> if row["deletedAt"] == nil, do: row
      _ -> nil
    end
  end

  @doc "The remote of the checkout at `root`, as `HalC2.PullRequests.parse_remote/1` reads it, or nil."
  def remote(root), do: root |> read_remote() |> known()

  # `{:ok, url}`, or what git answered instead of one.
  defp read_remote(root) do
    with remote when is_binary(remote) <- HalC2.Git.primary_remote(root),
         do: HalC2.Git.ok(root, ["remote", "get-url", "--", remote])
  end
end
