defmodule HalC2.Vcs do
  @moduledoc """
  Git for the Version Control panel: status (`vcs.refreshStatus`, and the stream in
  `HalC2.Vcs.Watch`), refs (`vcs.listRefs`, `vcs.switchRef`, `vcs.createRef`),
  `vcs.init`, `vcs.pull`, and worktrees (`vcs.createWorktree`,
  `vcs.removeWorktree`), in the shapes of `packages/contracts/src/git.ts`.

  Every change to a checkout refreshes its watched status, a failed one too: git can
  fail with files already changed (upstream #19686).
  """

  alias HalC2.Git
  alias HalC2.HomeMarker
  alias HalC2.Vcs.CheckoutLock
  alias HalC2.Vcs.Submodules
  alias HalC2.Vcs.UntrackedFailures
  alias HalC2.Workspace

  # A big repository's checkout or removal takes minutes.
  @worktree_timeout 300_000

  @refs_limit 100

  # --- status ---------------------------------------------------------------------

  @doc """
  `VcsStatusLocalResult` for a directory; a non-repository, and a checkout whose
  status cannot be read, report `isRepo: false`.
  """
  def local_status(cwd) do
    # A held `index.lock` does not stop `git status`, so a locked checkout is still one.
    case read_local_status(cwd, false) do
      {:ok, status, _out} -> status
      {:error, _reason} -> not_a_repo()
    end
  end

  # `git status` gets 30 seconds, and its output a bound: one cut short would be
  # parsed as a different working tree.
  @status_timeout 30_000
  @status_max_bytes 50_000_000

  # How long a read waits on the host for a default branch the remote does not record
  # (`HalC2.SourceControl.AzureDefaultBranch`); the ask goes on to answer a later read.
  @host_default_wait 1_000

  @index_locked "Git index is locked. Status will resume when the index lock is removed."

  @doc """
  `{:ok, status}`, or `{:error, reason}` when the index is locked by another git, git ran
  past its time limit or printed more than the limit (`:vcs_status_limits` overrides
  them). A folder that is no repository, or a machine without git, is `{:ok, not a repo}`.
  """
  def read_status(cwd) do
    with {:ok, status, _out} <- read_local_status(cwd, true), do: {:ok, status}
  end

  @doc """
  Both halves of the status from one `git status`: `{read, remote}`, as `read_status/1`
  and `remote_status/2` (given `opts`) answer. `check_lock: false` reads a checkout whose
  index another git holds, as `local_status/1` does.
  """
  def read_halves(cwd, opts \\ []) do
    case read_local_status(cwd, Keyword.get(opts, :check_lock, true)) do
      {:ok, local, status} -> {{:ok, local}, remote_status(cwd, [status: status] ++ opts)}
      {:error, _reason} = error -> {error, remote_status(cwd, opts)}
    end
  end

  @doc "The message for a checkout whose index another git holds, or nil."
  def lock_error(cwd) do
    if File.dir?(cwd) and index_locked?(cwd, 5_000), do: @index_locked
  end

  @doc """
  Git status's time limit in ms (`:vcs_status_limits`). The status watcher's reads get it
  too, and so does each git the status, branch list and pull read with (`bounded/1`).
  """
  def status_timeout,
    do: Application.get_env(:hal_c2, :vcs_status_limits, [])[:timeout] || @status_timeout

  # Runs `fun` with every git in it that names no limit of its own given git status's
  # (`Git.bounded/2`): one that hangs (a stuck credential helper, a network filesystem)
  # ends the read, `{:error, "git <command> timed out after <ms> ms"}` (hal-c2#3394).
  defp bounded(fun), do: Git.bounded(status_timeout(), fun)

  # `bounded/1` for a `vcs.*` call whose `fun` returns its reply: a git past its limit
  # is the call's `GitCommandError`, naming the git.
  defp bounded(cwd, operation, fun) do
    case bounded(fun) do
      {:ok, reply} -> reply
      {:error, reason} -> {:error, git_error(cwd, operation, reason)}
    end
  end

  defp read_local_status(cwd, check_lock?) do
    with {:ok, read} <- bounded(fn -> read_local(cwd, check_lock?) end), do: read
  end

  defp read_local(cwd, check_lock?) do
    limits = Application.get_env(:hal_c2, :vcs_status_limits, [])
    max = limits[:max_bytes] || @status_max_bytes

    result =
      if File.dir?(cwd) do
        if check_lock? and index_locked?(cwd, limits[:timeout] || 5_000) do
          {:error, @index_locked}
        else
          git_status(cwd, timeout: status_timeout(), max_bytes: max)
        end
      end

    case result do
      # No git on this machine: a folder with no `.git` in it is no repository, and
      # says so; one that has it is a checkout git cannot be started for.
      {:error, "git could not be started" <> _} = error ->
        if git_marker?(cwd), do: error, else: {:ok, not_a_repo(), nil}

      {:ok, %{truncated: true}} ->
        {:error, "git status produced too much output (more than #{max} bytes)"}

      {:ok, %{status: 0, out: status, unchanged: unchanged}} ->
        {:ok, local_status(cwd, status, unchanged), status}

      {:error, reason} ->
        {:error, reason}

      _not_a_repository ->
        {:ok, not_a_repo(), nil}
    end
  end

  # Untracked files are listed one by one (`--untracked-files=all`, always given: a
  # `status.showUntrackedFiles` in git config must not hide them, upstream #23134). A
  # listing past the output or time limit falls back to their collapsed roots
  # (`normal`), and is not tried again until `HalC2.Vcs.UntrackedFailures` says so or
  # the roots change (upstream #34460). Collapsed roots do not show another MC's directory
  # inside them, so its marker is looked for once with the failure: after a listing that
  # ran past its time that would too, and only a root that is such a directory is known, or
  # one the failure before found.
  defp git_status(cwd, opts) do
    now = now()

    case UntrackedFailures.held(cwd, now) do
      nil ->
        list_untracked(cwd, opts, now, {nil, UntrackedFailures.markers(cwd)})

      {roots, markers} ->
        collapsed = status_with(cwd, "normal", opts, markers)

        case collapsed do
          {:ok, %{status: 0, truncated: false, out: out}} ->
            if Enum.sort(untracked_paths(out)) == roots,
              do: collapsed,
              else: list_untracked(cwd, opts, now, {collapsed, markers})

          other ->
            other
        end
    end
  end

  # `known` is the collapsed status already read, if any, and the markers it was read with.
  defp list_untracked(cwd, opts, now, {_collapsed, markers} = known) do
    case status_with(cwd, "all", opts, []) do
      {:ok, %{truncated: true}} ->
        # None may be a look that failed; a marker that is gone leaves nothing out.
        found = with [] <- Workspace.other_markers(cwd, timeout: opts[:timeout]), do: markers
        collapse(cwd, opts, now, found, known)

      {:error, "git status timed out" <> _} ->
        collapse(cwd, opts, now, markers, known)

      {:ok, %{status: 0}} = listed ->
        tap(listed, fn _ -> UntrackedFailures.listed(cwd) end)

      other ->
        other
    end
  end

  defp collapse(cwd, opts, now, markers, {collapsed, read_with}) do
    collapsed = if markers == read_with, do: collapsed

    case collapsed || status_with(cwd, "normal", opts, markers) do
      {:ok, %{status: 0, truncated: false, out: out}} = read ->
        UntrackedFailures.failed(cwd, untracked_paths(out), markers, now)
        read

      other ->
        other
    end
  end

  # `unchanged` are the submodules left out of `out`, for having no change but an MC's own
  # files. The other MCs' directories with `markers` are left out of what git is asked, and
  # those the untracked files show of the listing after: all of them do when listed one by
  # one, and collapsed the roots that are one.
  defp status_with(cwd, untracked, opts, markers) do
    scope = Workspace.git_scope(cwd, markers)
    args = ~w(status --porcelain=2 --branch -z --untracked-files=#{untracked} --) ++ scope.all

    with {:ok, %{status: 0, truncated: false, out: out} = read} <- Git.run(cwd, args, opts) do
      records = String.split(out, <<0>>, trim: true)
      top = Workspace.repository_top(Workspace.real(cwd))
      paths = untracked_paths(out)
      shown = if untracked == "all", do: paths, else: root_markers(top, paths)
      homes = if shown == [], do: [], else: Workspace.other_homes(cwd, markers ++ shown)
      unchanged = Submodules.unchanged(top, records)

      out = if homes == [] and unchanged == [], do: out, else: without(records, homes, unchanged)
      {:ok, Map.merge(read, %{out: out, unchanged: unchanged})}
    end
  end

  # The markers of the collapsed untracked `roots` that have one.
  defp root_markers(nil, _roots), do: []

  defp root_markers(top, roots) do
    for root <- roots,
        String.ends_with?(root, "/"),
        HomeMarker.in?(Path.join(top, root)),
        do: root <> HomeMarker.name()
  end

  # Status `records` without the untracked files in `homes` and the `unchanged` submodules.
  defp without(records, homes, unchanged) do
    records
    |> Enum.chunk_while(
      nil,
      fn
        "2 " <> _ = renamed, nil -> {:cont, renamed}
        record, nil -> {:cont, [record], nil}
        old, renamed -> {:cont, [renamed, old], nil}
      end,
      &{:cont, &1}
    )
    |> Enum.reject(fn
      ["? " <> path] -> Enum.any?(homes, &Workspace.within?(&1, path))
      ["1 " <> _ = record] -> unchanged != [] and hd(parse_changed([record], [])) in unchanged
      _ -> false
    end)
    |> Enum.map_join(fn records -> Enum.map_join(records, &(&1 <> <<0>>)) end)
  end

  @doc "The time, in ms, that status's waits are counted in; `:vcs_clock` stands in for it."
  def now do
    case Application.get_env(:hal_c2, :vcs_clock) do
      clock when is_function(clock, 0) -> clock.()
      _ -> System.monotonic_time(:millisecond)
    end
  end

  defp git_marker?(dir) do
    File.exists?(Path.join(dir, ".git")) or
      (Path.dirname(dir) != dir and git_marker?(Path.dirname(dir)))
  end

  # Another git holds the index while its `index.lock` exists.
  defp index_locked?(cwd, timeout) do
    case Git.ok(cwd, ~w(rev-parse --git-path index.lock), timeout: timeout) do
      {:ok, path} -> File.exists?(Path.expand(Git.path(path), cwd))
      _ -> false
    end
  end

  # Reading untracked files stops for good once 500 of them or 8 MB have been read (upstream
  # #16771: counting thousands of untracked files pegged the CPU).
  @untracked_budget {500, 8_000_000}

  # Untracked files of more than this together are not read at all, and leave the Changes
  # totals unknown (upstream #34916). A diff shows as many (`HalC2.Review`).
  @untracked_max 256 * 1024 * 1024

  defp local_status(cwd, status, unchanged) do
    branch = parse_branch(status, cwd)
    changed = changed_paths(status)
    # What the listing left out of `status` is left out of the counts too. Git has no file
    # in another MC's directory to count.
    scope = Workspace.own_scope(cwd).all
    stats = cwd |> numstat(scope) |> Map.drop(unchanged)
    default = default_branch(cwd, @host_default_wait)

    # Status lists paths from the repository's top, which a project nested in its
    # repository is not (upstream #20175): clients resolve them against `rootPath`.
    {root, merging?} = top_and_merge(cwd)

    # Untracked and binary files have no line counts but are still changes.
    untracked = MapSet.new(untracked_paths(status))

    # The copy a `git rm --cached` left is untracked too, but has the counts of its deletion:
    # it is not read, so it is no part of the budget or of the size.
    uncounted = Enum.reject(changed, &Map.has_key?(stats, &1))

    oversized? =
      uncounted |> Enum.filter(&MapSet.member?(untracked, &1)) |> oversized?(root || cwd)

    # Reading untracked files is bounded (`@untracked_budget`): past it they count none.
    {others, _spent} =
      Enum.map_reduce(
        uncounted,
        if(oversized?, do: @untracked_budget, else: {0, 0}),
        fn path, budget ->
          untracked_file(root || cwd, path, MapSet.member?(untracked, path), budget)
        end
      )

    files =
      (for({path, {ins, del, previous}} <- stats, do: file(path, ins, del, previous)) ++ others)
      |> Enum.sort_by(& &1["path"])

    working_tree =
      %{
        "files" => files,
        "insertions" => Enum.sum_by(files, & &1["insertions"]),
        "deletions" => Enum.sum_by(files, & &1["deletions"])
      }
      |> then(&if(root, do: Map.put(&1, "rootPath", root), else: &1))

    remotes = Git.remote_urls(cwd)
    host = HalC2.SourceControl.RemoteHost.of_checkout(remotes)

    %{
      "isRepo" => true,
      "hasPrimaryRemote" => remotes != [],
      "isDefaultRef" => default_ref?(branch.head, default),
      "defaultRefName" => default,
      "refName" => branch.head,
      "hasWorkingTreeChanges" => changed != [],
      "workingTree" => working_tree
    }
    |> Map.merge(
      if oversized?,
        do: %{"branchChangesUnavailable" => true},
        else: %{
          "branchChanges" =>
            branch_changes(cwd, {scope, unchanged}, branch.head, untracked, working_tree)
        }
    )
    |> then(&if(merging?, do: Map.put(&1, "mergeInProgress", true), else: &1))
    |> then(&if(host, do: Map.put(&1, "sourceControlProvider", host), else: &1))
  end

  # The repository's top, and whether a merge is in progress: one resolved to HEAD's
  # tree leaves the working tree clean, and committing still concludes it (upstream
  # #35778). Only a merge in progress sets `mergeInProgress`, so a status without one
  # is unchanged on the wire.
  # The git directory is asked for absolute: a relative path is from the physical
  # folder, and expands wrongly from a subfolder opened through a symlink.
  # sobelow_skip ["Traversal.FileModule"]
  defp top_and_merge(cwd) do
    with {:ok, out} <- Git.ok(cwd, ~w(rev-parse --show-toplevel --absolute-git-dir)),
         [top, git_dir] <- String.split(out, "\n", trim: true) do
      {top, File.regular?(Path.join(git_dir, "MERGE_HEAD"))}
    else
      _ -> {nil, false}
    end
  end

  # The Changes totals: the branch's own work, from where it left its base (the merge
  # base of `Git.compared_base/2` and HEAD) to the working tree, untracked files included.
  # Without a base (no branch, unrelated history) they are the working tree's, against no
  # base. So are they when the branch is gone by the time its base is known: renamed
  # under the read (a new thread's temporary branch), its base would be a guess, the
  # remote's default branch (upstream #26125).
  defp branch_changes(cwd, {scope, unchanged}, head, untracked, working_tree) do
    base = head && Git.compared_base(cwd, head)

    with base when is_binary(base) <- base,
         true <- branch?(cwd, head),
         {:ok, merge_base} <- Git.ok(cwd, ["merge-base", "--end-of-options", base, "HEAD"]) do
      diff = ["diff", String.trim(merge_base), "--numstat", "-z"]
      tracked = cwd |> numstat_of(diff ++ ["--" | scope]) |> Map.drop(unchanged)

      # The branch may have moved an unchanged submodule to another commit.
      moved =
        if unchanged == [],
          do: %{},
          else:
            numstat_of(
              cwd,
              diff ++
                ["--ignore-submodules=dirty", "--" | Enum.map(unchanged, &":(top,literal)#{&1}")]
            )

      tracked = Map.merge(tracked, moved)

      new = Enum.filter(working_tree["files"], &MapSet.member?(untracked, &1["path"]))

      %{
        "baseRef" => base,
        "insertions" =>
          Enum.sum(for {_, {ins, _, _}} <- tracked, do: ins) +
            Enum.sum_by(new, & &1["insertions"]),
        "deletions" => Enum.sum(for {_, {_, del, _}} <- tracked, do: del)
      }
    else
      _ ->
        %{
          "baseRef" => nil,
          "insertions" => working_tree["insertions"],
          "deletions" => working_tree["deletions"]
        }
    end
  end

  defp file(path, ins, del, nil), do: %{"path" => path, "insertions" => ins, "deletions" => del}

  defp file(path, ins, del, previous),
    do: file(path, ins, del, nil) |> Map.put("previousPath", previous)

  # Whether the `untracked` files under `root` come to more than `@untracked_max` bytes. Read
  # past the file server (`:raw`), as there may be thousands. A link is not followed.
  # sobelow_skip ["Traversal.FileModule"]
  defp oversized?(untracked, root) do
    Enum.reduce_while(untracked, 0, fn path, bytes ->
      bytes =
        with {:ok, info} <- :file.read_link_info(Path.join(root, path), [:raw]),
             %{type: :regular, size: size} <- File.Stat.from_record(info),
             do: bytes + size,
             else: (_ -> bytes)

      if bytes > @untracked_max, do: {:halt, :oversized}, else: {:cont, bytes}
    end) == :oversized
  end

  # An untracked text file counts its lines as all inserted; other changes without line
  # counts (binary, mode only) count none. Files past a megabyte are not read.
  # `path` is one git listed under the repository's top, and a link is never
  # followed (`lstat`). `budget` is the `{files, bytes}` spent of `@untracked_budget`.
  @untracked_read_limit 1_000_000
  # sobelow_skip ["Traversal.FileModule"]
  defp untracked_file(cwd, path, true, {files, bytes} = budget) do
    {max_files, max_bytes} = @untracked_budget
    full = Path.join(cwd, path)

    with true <- files < max_files and bytes < max_bytes,
         {:ok, %{type: :regular, size: size}} when size <= @untracked_read_limit <-
           File.lstat(full),
         {:ok, data} <- File.read(full) do
      # A binary file was read as much as a text one: it spends the budget too.
      budget = {files + 1, bytes + byte_size(data)}
      untracked_lines(path, data, budget)
    else
      _ -> {file(path, 0, 0, nil), budget}
    end
  end

  defp untracked_file(_cwd, path, false, budget), do: {file(path, 0, 0, nil), budget}

  defp untracked_lines(path, data, budget) do
    if String.contains?(data, <<0>>) do
      {file(path, 0, 0, nil), budget}
    else
      lines =
        data
        |> :binary.matches("\n")
        |> length()
        |> Kernel.+(if data == "" or String.ends_with?(data, "\n"), do: 0, else: 1)

      {file(path, lines, 0, nil), budget}
    end
  end

  @doc """
  Whether the branch `head` is the default one, `default` (`defaultRefName`); without a
  known default branch, main and master count as it.
  """
  def default_ref?(nil, _default), do: false
  def default_ref?(head, nil), do: head in ["main", "master"]
  def default_ref?(head, default), do: head == default

  @doc "The local status of a folder that is no repository, or whose status cannot be read."
  def not_a_repo,
    do: %{
      "isRepo" => false,
      "hasPrimaryRemote" => false,
      "isDefaultRef" => false,
      "defaultRefName" => nil,
      "refName" => nil,
      "hasWorkingTreeChanges" => false,
      "workingTree" => %{"files" => [], "insertions" => 0, "deletions" => 0}
    }

  @status_fetch_wait 4_000
  @status_budget 5_000

  @doc """
  How long in ms something the user waits for waits on a remote: branch status for a
  background fetch of its upstream, before it answers from the refs it has (upstream
  #22107: within 5 s in all), and a launch for whether its base is still there
  (`HalC2.WorktreeSetup.check_remote_base/2`).
  """
  def status_fetch_wait,
    do: Application.get_env(:hal_c2, :vcs_status_fetch_wait, @status_fetch_wait)

  @doc """
  `VcsStatusRemoteResult`, or nil outside a repository and when a git it reads with runs
  past git status's time limit. With `fetch: true` the
  upstream is fetched first so the behind count is current, waiting on that fetch
  `:fetch_wait` ms at most (a few seconds by default); with `pr: true` the
  branch's change request is looked up on its host (otherwise `pr` is nil), GitHub's
  answered from what the MC already holds of it (`HalC2.PullRequests.Branches`) unless
  `pr: :fresh`, which still waits out a failed read, or `pr: :hand`, for a refresh the
  user asked for, which does not. `:status` is a `git status --porcelain=2 --branch -z`
  output already read, so git status is not read again. Without `pr:`, `:held` is
  `{branch, pr}`, the change request a caller has of a branch: it is answered as `pr`
  while that branch is checked out, and the host is not asked. The commits of a branch
  whose change request was merged as they stand are not ahead of its base, though a
  squash or a rebase put others there (upstream #28494). `upstreamRef` names the upstream
  the counts are against as git does ("main" for a local branch, "origin/main" for a
  remote's); it is left out when the branch tracks nothing, or an upstream whose ref is
  gone.
  """
  def remote_status(cwd, opts \\ []) do
    case bounded(fn -> read_remote(cwd, opts) end) do
      {:ok, remote} -> remote
      {:error, _timed_out} -> nil
    end
  end

  defp read_remote(cwd, opts) do
    started = System.monotonic_time(:millisecond)

    with true <- File.dir?(cwd),
         {:ok, status} <- branch_status(cwd, opts[:status]) do
      branch = parse_branch(status, cwd)

      branch =
        if opts[:fetch] && branch.upstream do
          ref = upstream_ref(cwd, branch.head)
          fetch_upstream(cwd, branch.head, opts[:fetch_wait] || status_fetch_wait())

          # Only the counts can have moved: they are counted again, not the whole status
          # read again (upstream #29155).
          ahead_behind(cwd, branch, ref)
        else
          branch
        end

      # What is left of the budget, at most `@host_default_wait`, for asking the host.
      left = @status_budget - (System.monotonic_time(:millisecond) - started)
      default = default_branch(cwd, left |> min(@host_default_wait) |> max(0))
      # The commits a pull request would have, so against the branch it would merge into.
      base = branch.head && Git.base_branch(cwd, branch.head)
      default? = default_ref?(branch.head, default)
      pr = status_pull_request(cwd, branch.head, default?, opts)

      ahead_of_base =
        if base && not merged_into?(pr, branch.oid, base),
          do: count(cwd, "#{base}..HEAD"),
          else: 0

      %{
        "hasUpstream" => branch.upstream != nil,
        "aheadCount" => if(branch.upstream, do: branch.ahead, else: ahead_of_base),
        "behindCount" => if(branch.upstream, do: branch.behind, else: 0),
        "aheadOfDefaultCount" => if(branch.head && not default?, do: ahead_of_base, else: 0),
        "pr" => pr
      }
      |> then(&if(branch.counted?, do: Map.put(&1, "upstreamRef", branch.upstream), else: &1))
    else
      _ -> nil
    end
  end

  defp status_pull_request(_cwd, nil, _default?, _opts), do: nil

  defp status_pull_request(cwd, branch, default?, opts) do
    case {opts[:pr] || false, opts[:held]} do
      {false, {^branch, pr}} -> pr
      {false, _} -> nil
      # As `HalC2.PullRequests.Branches` takes `fresh:`.
      {:hand, _} -> pull_request(cwd, branch, default?, :hand, true)
      {pr, _} -> pull_request(cwd, branch, default?, pr == :fresh, true)
    end
  end

  # Whether `pr` was merged into `base` (perhaps remote-qualified) with `oid` as its
  # head. Bitbucket shortens the hash it gives.
  defp merged_into?(
         %{
           "state" => "merged",
           "baseRef" => into,
           "headSha" => <<_::binary-size(12), _::binary>> = sha
         },
         oid,
         base
       )
       when is_binary(into) and is_binary(oid),
       do:
         String.starts_with?(oid, sha) and (base == into or String.ends_with?(base, "/" <> into))

  defp merged_into?(_pr, _oid, _base), do: false

  # The branch lines of `git status`: those of a status already read (`:status`), or a
  # read of its own that leaves untracked files out, as only the branch is wanted.
  defp branch_status(_cwd, status) when is_binary(status), do: {:ok, status}

  defp branch_status(cwd, nil) do
    case Git.run(cwd, ~w(status --porcelain=2 --branch -z --untracked-files=no)) do
      {:ok, %{status: 0, out: status}} -> {:ok, status}
      _ -> :error
    end
  end

  @doc """
  Fetches the upstream of `branch` in `cwd` (`HalC2.Vcs.Fetches`), waiting `wait` ms at
  most (a few seconds by default): a fetch still running past it goes on, and the refs
  are as fetched so far. A branch tracking nothing, or a local branch, has no remote to
  fetch. `opts` are `HalC2.Vcs.Fetches.fetch/4`'s.
  """
  def fetch_upstream(cwd, branch, wait \\ status_fetch_wait(), opts \\ []) do
    # Read within git status's time limit: a git that hangs is not fetched for, and is
    # left to the status read, which reports it.
    limit = [timeout: status_timeout()]

    with true <- is_binary(branch),
         %{remote: remote} when is_binary(remote) <- Git.upstream(cwd, branch, limit) do
      HalC2.Vcs.Fetches.fetch(cwd, remote, wait, limit ++ opts)
    end

    :ok
  end

  @doc """
  `fetch_upstream/2` for the branch checked out in `cwd`, read within git status's time
  limit. Before a status read: the fetch can move the base the Changes totals are counted
  against while the ahead and behind counts stay (upstream #28600).
  """
  def fetch_upstream(cwd), do: fetch_checked_out(cwd, [])

  @doc """
  `fetch_upstream/1` on the timer, due at `at` (`now/0`) and each `interval` ms: a remote
  that keeps failing is asked less and less often (`HalC2.Vcs.Fetches`).
  """
  def fetch_upstream_timed(cwd, at, interval),
    do: fetch_checked_out(cwd, tick: {at, interval})

  defp fetch_checked_out(cwd, opts) do
    if File.dir?(cwd) do
      branch = Git.current_branch(cwd, timeout: status_timeout())
      fetch_upstream(cwd, branch, status_fetch_wait(), opts)
    else
      :ok
    end
  end

  # The full name of the ref `branch` tracks, there or not. The short one git status shows
  # is for reading: a branch called by 40 hex digits is a commit's id wherever git takes a
  # revision. Empty when the branch tracks nothing.
  defp upstream_ref(cwd, branch) do
    case Git.ok(cwd, ["for-each-ref", "--format=%(upstream)", "refs/heads/#{branch}"]) do
      {:ok, ref} -> String.trim(ref)
      _ -> ""
    end
  end

  # The branch's ahead and behind counts against `ref`, the upstream it was read with, as
  # the refs stand now: by its name, so the counts are never another upstream's than the
  # one named. The fetch can have pruned its ref, or made it.
  defp ahead_behind(_cwd, branch, ""), do: %{branch | counted?: false}

  defp ahead_behind(cwd, branch, ref) do
    range = "HEAD...#{ref}"

    with {:ok, counts} <- Git.ok(cwd, ["rev-list", "--left-right", "--count", range, "--"]),
         [ahead, behind] <- String.split(counts),
         {ahead, ""} <- Integer.parse(ahead),
         {behind, ""} <- Integer.parse(behind) do
      %{branch | ahead: ahead, behind: behind, counted?: true}
    else
      _ -> %{branch | counted?: false}
    end
  end

  @doc """
  `vcs.refreshStatus`: both halves, fetched fresh; watchers are told too. A status
  git could not give (it would not start, ran too long, printed too much) is an error,
  as is any git of either half that runs past git status's time limit, named in it.
  The read begins after this is called, and is shared with whoever else asked by then.
  """
  def refresh_status(%{"cwd" => cwd}) do
    case HalC2.Vcs.Refreshes.read(cwd) do
      {:stopped, detail} -> {:error, git_error(cwd, "vcs.refreshStatus", detail)}
      read -> read
    end
  end

  @doc """
  One read for `refresh_status/1`, in the process that calls it. Ask through that one:
  it shares a checkout's reads among everyone asking (`HalC2.Vcs.Refreshes`).
  """
  def read_refreshed(cwd),
    do: bounded(cwd, "vcs.refreshStatus", fn -> do_refresh_status(cwd) end)

  defp do_refresh_status(cwd) do
    # Fetched before anything is read; a git that hangs is reported by the status read.
    fetch_upstream(cwd)

    # Stamped after the fetch, before the local read: a watcher's read that began while
    # the fetch ran is older, and cannot put back the totals from before it.
    read_at = HalC2.Vcs.Watch.stamp()

    # Git status is read once: the remote half takes its branch lines from the local read.
    with {:ok, local, status} <- read_local_status(cwd, true) do
      remote = remote_status(cwd, pr: :hand, status: status)
      HalC2.Vcs.Watch.publish(cwd, local, remote, read_at)
      {:ok, Map.merge(local, remote || empty_remote())}
    else
      {:error, reason} -> {:error, git_error(cwd, "vcs.refreshStatus", reason)}
    end
  end

  # The branch's latest change request on its host: GitHub's through `gh`, the other
  # hosts' through `HalC2.SourceControl.ChangeRequests`. On the default branch only an
  # open one counts: merged or closed matches there are reverse merges.
  @doc """
  The newest pull request whose head is `branch`, in any state, or nil. Unlike branch
  status it asks for a branch no remote holds by its own name: a merged pull
  request's branch the host deleted is one.
  """
  def branch_pull_request(cwd, branch), do: pull_request(cwd, branch, false, false, false)

  defp pull_request(cwd, branch, default?, fresh, status?) do
    with remote when is_binary(remote) <- Git.primary_remote(cwd),
         {:ok, url} <- Git.ok(cwd, ["remote", "get-url", "--", remote]),
         # A branch never pushed, or still on the default branch it was cut from, has
         # no pull request to ask the host for.
         %{} = head <- head_context(cwd, branch, status?),
         %{"state" => state} = pr <-
           host_pull_request(cwd, String.trim(url), branch, head, fresh),
         true <- state == "open" or not default? do
      pr
    else
      _ -> nil
    end
  end

  defp head_context(cwd, branch, status?) do
    case HalC2.PullRequests.Head.context(cwd, branch) do
      %{} = head -> head
      _ when status? -> nil
      _ -> %{head: branch, cross?: false, repository: nil, identity: nil}
    end
  end

  @host_wait 10_000

  defp host_pull_request(cwd, url, branch, head, fresh) do
    case HalC2.SourceControl.RemoteHost.remote(url) do
      %{kind: "github"} ->
        github_pull_request(cwd, url, branch, head, fresh)

      %{} = remote ->
        other_host_change_request(cwd, Map.put(remote, :url, url), branch, head, fresh)

      nil ->
        nil
    end
  end

  # Asked once for every reader of the branch (`HalC2.PullRequests.Branches`).
  # Unauthenticated, offline or rate limited `gh` means no pull request, quietly.
  # A read of the host that finds a pull request in another state than a thread link
  # to it shows syncs that link now (`HalC2.PullRequests.Sync.seen/1`): one merged
  # since, or one open again that had left the sweep, which a long-closed snapshot has
  # (upstream #30071). The repository's open list is read once for every checkout
  # polling it, so the call that reads it tells of every open pull request in it, not
  # just its own branch's. A link already showing what was read is left to the sweep:
  # branch status is polled, and each request is another host read.
  # The repository's open list holds its own branches' pull requests, so a branch whose
  # head is a fork's or another name is asked alone (`HalC2.PullRequests.Head`).
  defp github_pull_request(cwd, url, branch, head, fresh) do
    own? = not head.cross? and head.head == branch

    lookup =
      case HalC2.PullRequests.parse_remote(url) do
        %{kind: "github", host: host, repository: repository} when own? ->
          HalC2.PullRequests.Branches.lookup_pooled(cwd, host, repository, branch,
            fresh: fresh,
            on_read: &reread/1,
            identity: head.identity
          )

        _ ->
          HalC2.PullRequests.Branches.lookup(cwd, branch, fresh: fresh)
      end

    case lookup do
      {{:ok, %{} = pr}, read?} ->
        if read?, do: reread([pr])
        Map.take(pr, ~w(number title url baseRef headRef headSha state isDraft updatedAt))

      # The host cannot be reached: what was found for this head before still stands.
      {{:error, _}, _} ->
        with %{} = pr <- HalC2.PullRequests.Branches.last_known(cwd, branch, head.identity),
             do:
               Map.take(pr, ~w(number title url baseRef headRef headSha state isDraft updatedAt))

      _ ->
        nil
    end
  end

  # The pull requests the host named, by their own URLs: `gh` chooses the
  # repository from the checkout's remotes, which need not be `origin`. The open list's
  # entries are open.
  defp reread(pulls) do
    pulls
    |> Enum.flat_map(fn pull ->
      with %{"number" => number, "url" => url} when is_integer(number) <- pull,
           %{} = remote <- HalC2.Projection.PullRequests.parse_change_request_url(url) do
        [
          %{
            "host" => Map.get(remote, :authority, remote.host),
            "repository" => remote.repository,
            "number" => number,
            "state" => pull["state"] || "open"
          }
        ]
      else
        _ -> []
      end
    end)
    |> HalC2.PullRequests.Sync.seen()
  end

  # A host is waited on ten seconds. One that does not answer in them, or cannot say
  # (`:unknown`: a Forgejo list that failed, is held after a failure or was cut short, or
  # a GitLab host limiting requests), leaves the change request last found for this head
  # standing, as an unreachable GitHub does; an answer replaces it. A Forgejo list read
  # stops half a second short with what it has, so that answer is in before the wait
  # ends. A hand refresh asks Forgejo past a failure's wait.
  defp other_host_change_request(cwd, remote, branch, head, fresh) do
    deadline = System.monotonic_time(:millisecond) + @host_wait - 500
    opts = [fresh: fresh, deadline: deadline, head: head]

    task =
      Task.async(fn ->
        # Asked for by the branch's name on the host, which need not be the local one.
        HalC2.SourceControl.ChangeRequests.for_branch(cwd, remote, head.head, opts)
      end)

    answer =
      case Task.yield(task, @host_wait) || Task.shutdown(task, :brutal_kill) do
        {:ok, answer} -> answer
        nil -> :unknown
      end

    with %{} = change_request <-
           HalC2.PullRequests.Branches.settle(cwd, branch, answer, head.identity),
         do: Map.delete(change_request, "headIdentity")
  end

  @doc "The `VcsStatusRemoteResult` of a branch nothing was read of: no upstream, no counts."
  def empty_remote do
    %{
      "hasUpstream" => false,
      "aheadCount" => 0,
      "behindCount" => 0,
      "aheadOfDefaultCount" => 0,
      "pr" => nil
    }
  end

  # With a tag of the same name git prints the branch as "heads/<name>" here.
  defp parse_branch(status, cwd) do
    case parse_branch(status) do
      %{head: "heads/" <> _} = branch -> %{branch | head: Git.current_branch(cwd)}
      branch -> branch
    end
  end

  # Git counts against an upstream (`branch.ab`) only while its ref exists: `counted?`.
  defp parse_branch(status) do
    status
    |> String.split(<<0>>)
    |> Enum.reduce(%{head: nil, oid: nil, upstream: nil, ahead: 0, behind: 0, counted?: false}, fn
      "# branch.oid " <> oid, acc ->
        %{acc | oid: oid}

      # Git writes exactly "(detached)" for a detached HEAD; "(fix)login" is a branch.
      "# branch.head " <> head, acc ->
        %{acc | head: if(head == "(detached)", do: nil, else: head)}

      "# branch.upstream " <> upstream, acc ->
        %{acc | upstream: upstream}

      "# branch.ab " <> ab, acc ->
        case Regex.run(~r/^\+(\d+) -(\d+)$/, ab) do
          [_, ahead, behind] ->
            %{
              acc
              | ahead: String.to_integer(ahead),
                behind: String.to_integer(behind),
                counted?: true
            }

          _ ->
            acc
        end

      _, acc ->
        acc
    end)
  end

  # Paths of changed entries in `git status --porcelain=2 -z`. A rename (`2`) is
  # followed by a record holding its original path, which is skipped.
  defp changed_paths(status) do
    status
    |> String.split(<<0>>, trim: true)
    |> parse_changed([])
    |> Enum.reverse()
    |> Enum.uniq()
  end

  defp untracked_paths(status) do
    for "? " <> path <- String.split(status, <<0>>, trim: true), do: path
  end

  defp parse_changed([], acc), do: acc
  defp parse_changed(["#" <> _ | rest], acc), do: parse_changed(rest, acc)

  defp parse_changed(["1 " <> fields | rest], acc),
    do: parse_changed(rest, [fields |> String.split(" ", parts: 8) |> List.last() | acc])

  defp parse_changed(["2 " <> fields | rest], acc) do
    path = fields |> String.split(" ", parts: 9) |> List.last()
    parse_changed(Enum.drop(rest, 1), [path | acc])
  end

  defp parse_changed(["u " <> fields | rest], acc),
    do: parse_changed(rest, [fields |> String.split(" ", parts: 10) |> List.last() | acc])

  defp parse_changed(["? " <> path | rest], acc), do: parse_changed(rest, [path | acc])
  defp parse_changed([_ | rest], acc), do: parse_changed(rest, acc)

  @top_relative ~w(-c diff.relative=false)

  # Line counts of the working tree against HEAD; before the first commit, against the
  # empty tree, so a file staged and then edited again counts what it holds now.
  defp numstat(cwd, scope) do
    case Git.ok(cwd, @top_relative ++ ~w(diff HEAD --numstat -z --) ++ scope) do
      {:ok, out} ->
        parse_numstat(out)

      _ ->
        with {:error, _} <- Git.ok(cwd, ~w(rev-parse --verify --quiet HEAD)),
             {:ok, tree} <- Git.ok(cwd, ~w(hash-object -t tree /dev/null)) do
          numstat_of(cwd, ["diff", String.trim(tree), "--numstat", "-z", "--" | scope])
        else
          _ -> %{}
        end
    end
  end

  # Counts are keyed by status's paths, which are from the repository's top; a user's
  # `diff.relative` would make diff's paths the project folder's instead.
  defp numstat_of(cwd, args) do
    case Git.ok(cwd, @top_relative ++ args) do
      {:ok, out} -> parse_numstat(out)
      _ -> %{}
    end
  end

  defp parse_numstat(out) do
    for %{"path" => path, "additions" => ins, "deletions" => del} = stat <-
          HalC2.Review.numstat(out),
        into: %{},
        do: {path, {ins, del, stat["previousPath"]}}
  end

  # What the remote's recorded HEAD names; with none recorded, an Azure DevOps remote is
  # asked for its repository's default branch (`HalC2.SourceControl.AzureDefaultBranch`),
  # waiting `wait` ms on the host at most.
  defp default_branch(cwd, wait) do
    with remote when is_binary(remote) <- Git.primary_remote(cwd),
         prefix = "refs/remotes/#{remote}/",
         {:ok, ^prefix <> branch} <- Git.ok(cwd, ["symbolic-ref", prefix <> "HEAD"]) do
      String.trim(branch)
    else
      _ -> host_default_branch(cwd, wait)
    end
  end

  defp host_default_branch(cwd, wait) do
    with remote when is_binary(remote) <- Git.primary_remote(cwd),
         url when is_binary(url) <- Git.remote_url(cwd, remote) do
      HalC2.SourceControl.AzureDefaultBranch.lookup(cwd, url, wait)
    end
  end

  defp count(cwd, range) do
    case Git.ok(cwd, ["rev-list", "--count", "--end-of-options", range]) do
      {:ok, n} -> String.to_integer(String.trim(n))
      _ -> 0
    end
  end

  # --- refs -----------------------------------------------------------------------

  @doc """
  `vcs.listRefs`: the current and default refs first, then by last commit; remote
  refs that mirror a local branch are left out unless asked for. A git past git status's
  time limit is an error naming it, and one that fails in a repository an error with
  what it said.
  """
  def list_refs(%{"cwd" => cwd} = input) do
    case bounded(fn -> read_refs(cwd, input) end) do
      {:ok, refs} -> refs
      {:error, reason} -> {:error, git_error(cwd, "vcs.listRefs", reason)}
    end
  end

  defp read_refs(cwd, input) do
    with true <- File.dir?(cwd),
         {:ok, root} <- Git.ok(cwd, ~w(rev-parse --show-toplevel)),
         {:ok, out} <-
           Git.ok(
             cwd,
             ~w(for-each-ref --format=%\(refname\)%09%\(committerdate:unix\)%09%\(symref\) refs/heads refs/remotes)
           ) do
      root = Git.path(root)
      remotes = remotes(cwd)
      primary = Git.primary_remote(cwd)
      default = default_branch(cwd, @host_default_wait)
      worktrees = worktree_branches(cwd)
      current = Git.current_branch(cwd)
      in_worktree = Enum.any?(worktrees, fn {_, path} -> path == root end)

      {locals, remote_refs} =
        out
        |> String.split("\n", trim: true)
        |> Enum.map(&String.split(&1, "\t"))
        |> Enum.filter(&match?([_, _, ""], &1))
        |> Enum.map(fn [ref, time, _] -> {ref, unix(time)} end)
        |> Enum.sort_by(fn {ref, time} -> {-time, ref} end)
        |> Enum.split_with(fn {ref, _} -> String.starts_with?(ref, "refs/heads/") end)

      locals =
        for {"refs/heads/" <> name, _} <- locals do
          path = worktrees[name] || if(name == current, do: root)

          %{
            "name" => name,
            "current" => if(in_worktree, do: path == root, else: name == current),
            "isRemote" => false,
            "isDefault" => name == default,
            "worktreePath" => path
          }
        end

      remote_refs =
        for {"refs/remotes/" <> name, _} <- remote_refs do
          remote = Enum.find(remotes, &String.starts_with?(name, &1 <> "/"))
          branch = remote && String.replace_prefix(name, remote <> "/", "")

          %{
            "name" => name,
            "current" => false,
            "isRemote" => true,
            "isDefault" => remote == primary and branch == default,
            "worktreePath" => nil
          }
          |> then(&if(remote, do: Map.put(&1, "remoteName", remote), else: &1))
        end

      local_names = MapSet.new(locals, & &1["name"])

      remote_refs =
        if input["includeMatchingRemoteRefs"],
          do: remote_refs,
          else:
            Enum.reject(remote_refs, fn ref ->
              primary != nil and ref["remoteName"] == primary and
                MapSet.member?(
                  local_names,
                  String.replace_prefix(ref["name"], primary <> "/", "")
                )
            end)

      query = input["query"] && String.downcase(input["query"])

      refs =
        (locals ++ remote_refs)
        |> Enum.sort_by(fn ref ->
          cond do
            ref["current"] -> 0
            ref["isDefault"] -> 1
            true -> 2
          end
        end)
        |> Enum.filter(fn ref ->
          case input["refKind"] do
            "local" -> not ref["isRemote"]
            "remote" -> ref["isRemote"]
            _ -> true
          end
        end)
        |> Enum.filter(&(query == nil or String.contains?(String.downcase(&1["name"]), query)))

      cursor = input["cursor"] || 0
      limit = input["limit"] || @refs_limit
      page = refs |> Enum.drop(cursor) |> Enum.take(limit)
      total = length(refs)

      {:ok,
       %{
         "refs" => page,
         "isRepo" => true,
         "hasPrimaryRemote" => primary != nil,
         "nextCursor" => if(cursor + length(page) < total, do: cursor + length(page)),
         "totalCount" => total
       }}
    else
      failure ->
        if no_checkout?(cwd, failure) do
          {:ok,
           %{
             "refs" => [],
             "isRepo" => false,
             "hasPrimaryRemote" => false,
             "nextCursor" => nil,
             "totalCount" => 0
           }}
        else
          {:error, git_error(cwd, "vcs.listRefs", failure_detail(failure))}
        end
    end
  end

  # A ref to something other than a commit (a tag fetched under `refs/remotes`) has no date.
  defp unix(""), do: 0
  defp unix(time), do: String.to_integer(time)

  # Git's words for a folder in a repository that is no checkout: a `.git` folder, and a
  # bare repository, which `HalC2.Git` tells git not to use (`safe.bareRepository`).
  @no_work_tree ~r/must be run in a work tree|cannot use bare repository/i

  # Whether a failed read of `cwd` means there is no checkout there, not that git could not
  # read the one there is: a broken `.git/config` or ref is no missing repository.
  defp no_checkout?(_cwd, false), do: true

  defp no_checkout?(_cwd, {:error, {_status, err}}),
    do: failure_reason([err]) == "not_a_repository" or err =~ @no_work_tree

  defp no_checkout?(cwd, {:error, "git could not be started" <> _}), do: not git_marker?(cwd)
  defp no_checkout?(_cwd, _), do: false

  defp failure_detail({:error, {status, ""}}), do: "git exited with status #{status}"
  defp failure_detail({:error, {_status, err}}), do: err
  defp failure_detail({:error, reason}), do: reason

  defp remotes(cwd) do
    case Git.ok(cwd, ["remote"]) do
      {:ok, out} -> out |> String.split("\n", trim: true) |> Enum.sort_by(&(-String.length(&1)))
      _ -> []
    end
  end

  # Branch name to the worktree it is checked out in, for worktrees still on disk.
  # `-z` keeps paths with newlines whole, but git before 2.36 lacks it; there the
  # newline-separated list is read instead. A repository whose git folder lives
  # elsewhere (`--separate-git-dir`) lists that folder as its main worktree: it is
  # no checkout, so it is left out.
  defp worktree_branches(cwd) do
    git_dir = common_dir(cwd)

    listed =
      case Git.ok(cwd, ~w(worktree list --porcelain -z)) do
        {:ok, out} ->
          {:ok, out |> String.split(<<0, 0>>, trim: true) |> Enum.map(&String.split(&1, <<0>>))}

        _ ->
          with {:ok, out} <- Git.ok(cwd, ~w(worktree list --porcelain)),
               do:
                 {:ok,
                  out |> String.split("\n\n", trim: true) |> Enum.map(&String.split(&1, "\n"))}
      end

    case listed do
      {:ok, entries} ->
        entries
        |> Enum.flat_map(fn fields ->
          path =
            Enum.find_value(
              fields,
              &(match?("worktree " <> _, &1) && String.replace_prefix(&1, "worktree ", ""))
            )

          branch =
            Enum.find_value(
              fields,
              &(match?("branch refs/heads/" <> _, &1) &&
                  String.replace_prefix(&1, "branch refs/heads/", ""))
            )

          prunable = Enum.any?(fields, &String.starts_with?(&1, "prunable"))

          if path && branch && path != git_dir && not prunable && File.dir?(path),
            do: [{branch, path}],
            else: []
        end)
        |> Map.new()

      _ ->
        %{}
    end
  end

  @doc """
  `vcs.switchRef`. A remote ref checks out the local branch tracking it, creating
  one when there is none. A local branch of its name that tracks something else refuses
  the switch: checking the remote ref out would detach HEAD.
  """
  def switch_ref(%{"cwd" => cwd, "refName" => ref}) do
    with :ok <- check_ref(cwd, ref, "vcs.switchRef") do
      switched =
        bounded(cwd, "vcs.switchRef", fn ->
          CheckoutLock.run(cwd, "vcs.switchRef", fn -> do_switch_ref(cwd, ref) end)
        end)

      # Published before the reply, outside the lock a watcher's pull may wait on.
      HalC2.Vcs.Watch.switched(cwd)
      switched
    end
  end

  defp do_switch_ref(cwd, ref) do
    local? = ref?(cwd, "refs/heads/#{ref}")
    remote? = ref?(cwd, "refs/remotes/#{ref}")
    tracking = if remote?, do: tracking_branch(cwd, ref)

    # `--track` fails when the local branch it would create exists (upstream 7bf2a43).
    args =
      cond do
        local? -> ["checkout", ref]
        remote? and tracking -> ["checkout", tracking]
        remote? -> ["checkout", "--track", ref]
        true -> ["checkout", ref]
      end

    created = if remote? and not local? and tracking == nil, do: new_branch(cwd, ref)

    # A stale ref must not turn into a path checkout that discards local edits. The
    # checkout writes the work tree (and its LFS smudge filters), so it gets a
    # checkout's minutes (`worktree_timeout/0`) as a pull does, the reads around it
    # git status's seconds; one stopped takes its filters and hooks with it.
    case run(cwd, args ++ ["--"], "vcs.switchRef", "git checkout failed",
           timeout: worktree_timeout(),
           stop_children: {__MODULE__, :switch_ref, cwd}
         ) do
      :ok ->
        {:ok, %{"refName" => Git.current_branch(cwd)}}

      error ->
        if created, do: drop_untracked(cwd, created)
        error
    end
  end

  # The local branch `checkout --track <remote>/<name>` would create, when none of that
  # name exists yet: `{name, the remote ref's commit}`.
  defp new_branch(cwd, remote_ref) do
    remote = Enum.find(remotes(cwd), &String.starts_with?(remote_ref, &1 <> "/"))
    name = remote && String.replace_prefix(remote_ref, remote <> "/", "")

    with name when is_binary(name) <- name,
         false <- ref?(cwd, "refs/heads/#{name}"),
         {:ok, sha} <- Git.ok(cwd, ["rev-parse", "--verify", "refs/remotes/#{remote_ref}"]) do
      {name, String.trim(sha)}
    else
      _ -> nil
    end
  end

  # `checkout --track` creates the branch before it writes its upstream; a failed
  # write (a held config lock) leaves an untracked branch that would block the next
  # try. Only that branch goes: still where it was made, and not checked out.
  defp drop_untracked(cwd, {name, sha}) do
    if Git.current_branch(cwd) != name,
      do: Git.ok(cwd, ["update-ref", "-d", "refs/heads/#{name}", sha])
  end

  # The local branch whose upstream is `remote_ref`. Full ref names: `refname:short`
  # turns a branch sharing a tag's name into `heads/<name>`, which checks out detached.
  defp tracking_branch(cwd, remote_ref) do
    upstream = "refs/remotes/" <> remote_ref

    case Git.ok(cwd, ~w(for-each-ref --format=%\(refname:lstrip=2\)%09%\(upstream\) refs/heads)) do
      {:ok, out} ->
        Enum.find_value(String.split(out, "\n", trim: true), fn line ->
          case String.split(line, "\t") do
            [branch, ^upstream] -> branch
            _ -> nil
          end
        end)

      _ ->
        nil
    end
  end

  @doc "`vcs.createRef`: a branch at HEAD, switched to when asked."
  def create_ref(%{"cwd" => cwd, "refName" => ref} = input) do
    with :ok <- check_ref(cwd, ref, "vcs.createRef"),
         :ok <- bounded(cwd, "vcs.createRef", fn -> do_create_ref(cwd, ref) end),
         {:ok, _} <- if(input["switchRef"], do: switch_ref(input), else: {:ok, nil}) do
      changed(cwd)
      {:ok, %{"refName" => ref}}
    end
  end

  defp do_create_ref(cwd, ref) do
    with :ok <-
           if(match?({:ok, _}, Git.ok(cwd, ["check-ref-format", "--branch", ref])),
             do: :ok,
             else:
               {:error, git_error(cwd, "vcs.createRef", "'#{ref}' is not a valid branch name")}
           ),
         do: run(cwd, ["branch", "--", ref], "vcs.createRef", "git branch create failed")
  end

  @doc "`vcs.init`, with git status's time limit."
  def init(%{"cwd" => cwd}) do
    initialized = Git.run(cwd, ["init"], timeout: status_timeout())
    changed(cwd)

    case initialized do
      {:ok, %{status: 0}} ->
        {:ok, nil}

      result ->
        detail =
          case result do
            {:error, reason} -> reason
            _ -> "git init failed"
          end

        {:error,
         %{
           "_tag" => "VcsProcessExitError",
           "operation" => "vcs.init",
           "command" => "git init",
           "cwd" => cwd,
           "exitCode" => exit_code(result),
           "detail" => detail,
           "message" => "#{detail} in #{cwd}"
         }}
    end
  end

  @doc """
  `vcs.pull`: a fast-forward pull of the current branch from its upstream. The pull gets
  a checkout's time limit (`worktree_timeout/0`) and the reads around it git status's;
  one that runs past its limit is stopped, with what it started, and is an error naming it.
  `opts` are the pull's `HalC2.Git.run/3`'s: an automatic pull is `unattended: true`.
  The checkout's watcher reads it again either way: a pull that fails part-way has
  changed files too (upstream #19686).
  """
  def pull(%{"cwd" => cwd}, opts \\ []) do
    pulled =
      case bounded(fn -> CheckoutLock.run(cwd, "vcs.pull", fn -> do_pull(cwd, opts) end) end) do
        {:ok, pulled} -> pulled
        {:error, reason} -> {:error, git_error(cwd, "vcs.pull", reason)}
      end

    changed(cwd)
    pulled
  end

  defp do_pull(cwd, opts) do
    status = remote_status(cwd)
    branch = Git.current_branch(cwd)

    cond do
      branch == nil ->
        {:error, git_error(cwd, "vcs.pull", "Cannot pull from detached HEAD.")}

      status == nil or not status["hasUpstream"] ->
        {:error,
         git_error(
           cwd,
           "vcs.pull",
           "Current branch has no upstream configured. Push with upstream first."
         )}

      true ->
        before = head(cwd)

        with :ok <- pull_upstream(cwd, branch, before, opts) do
          upstream =
            case Git.ok(cwd, ~w(rev-parse --abbrev-ref --symbolic-full-name @{upstream})) do
              {:ok, ref} -> String.trim(ref)
              _ -> nil
            end

          {:ok,
           %{
             "status" =>
               if(before != nil and before == head(cwd), do: "skipped_up_to_date", else: "pulled"),
             "refName" => branch,
             "upstreamRef" => upstream
           }}
        end
    end
  end

  # The pull stands in for a background fetch of its remote queued meanwhile, and waits
  # for one already running, which holds the remote-tracking refs' locks
  # (`HalC2.Vcs.Fetches`). It gets a checkout's minutes (`worktree_timeout/0`), not git
  # status's seconds: a slow LFS smudge filter takes longer than that (upstream #35014),
  # while a pull that hangs (a stuck credential helper) is stopped, with what it started,
  # rather than held forever (hal-c2#3394). Output past `run`'s bound is dropped, not a
  # failure, so a large fast-forward's diffstat still pulls (upstream #17376).
  @ref_lock_failure ~r/cannot lock ref|Unable to create '[^']*\.lock'/
  defp pull_upstream(cwd, branch, before, opts) do
    remote =
      case Git.upstream(cwd, branch) do
        %{remote: remote} when is_binary(remote) -> remote
        _ -> nil
      end

    claim = if remote, do: HalC2.Vcs.Fetches.claim(cwd, remote), else: :none

    {result, fetched?} =
      try do
        pull_or_retry(cwd, branch, remote, before, opts)
      catch
        # A read past its limit ends the pull (`bounded/1`); the claimed fetch is queued again.
        :throw, timed_out ->
          if claim == :claimed, do: HalC2.Vcs.Fetches.release(cwd, remote, false)
          throw(timed_out)
      end

    cond do
      claim == :claimed -> HalC2.Vcs.Fetches.release(cwd, remote, fetched?)
      remote && fetched? -> HalC2.Vcs.Fetches.fetched(cwd, remote)
      true -> :ok
    end

    result
  end

  defp pull_or_retry(cwd, branch, remote, before, opts) do
    opts = Keyword.put(opts, :timeout, worktree_timeout())

    case run(cwd, ~w(pull --ff-only), "vcs.pull", "git pull failed", opts) do
      :ok ->
        {:ok, true}

      {:error, %{"detail" => detail}} = failed when is_binary(detail) ->
        if detail =~ @ref_lock_failure,
          do: {pull_upstream_only(cwd, branch, remote, before, failed, opts), false},
          else: {failed, false}

      failed ->
        {failed, false}
    end
  end

  # A full fetch fails on any remote-tracking ref another git left locked, though the
  # branch's own upstream could be fetched (upstream #22107): that one alone is pulled
  # then, while the checkout is still where it was.
  defp pull_upstream_only(cwd, branch, remote, before, failed, opts) do
    merges =
      case Git.ok(cwd, ["config", "--get-all", "branch.#{branch}.merge"]) do
        {:ok, out} -> String.split(out, "\n", trim: true)
        _ -> []
      end

    with true <- is_binary(remote),
         [merge] <- merges,
         ^branch <- Git.current_branch(cwd),
         ^before <- head(cwd) do
      run(cwd, ["pull", "--ff-only", "--", remote, merge], "vcs.pull", "git pull failed", opts)
    else
      _ -> failed
    end
  end

  defp head(cwd) do
    case Git.ok(cwd, ~w(rev-parse HEAD)) do
      {:ok, sha} -> String.trim(sha)
      _ -> nil
    end
  end

  # --- worktrees ------------------------------------------------------------------

  # Git for Windows refuses paths past 260 characters unless `core.longpaths` is on;
  # worktrees get it for themselves, leaving the user's configuration as it was.
  # Other gits ignore the setting.
  @long_paths ~w(-c core.longpaths=true)

  @doc """
  `vcs.createWorktree`: checks out `refName` (or a new branch from it) in a new
  worktree, by default `<location>/<repo>/<branch>` (`worktree_path/2`), with its submodules. A new
  branch remembers the branch it started from, for its pull request. `:on_progress` is
  called with the share of files checked out as git reports it; `:timeout` replaces the
  checkout's deadline (`worktree_timeout/0`), `:infinity` for none.

  Git registers the worktree locked with a reason of its own (`worktree_lock/0`), so what
  it made is told apart from what another process registered at the same path in the
  meantime. It is unlocked when the add ends, unless the caller passed `:lock`: then the
  worktree stays locked with that reason until the caller has it (`release_worktree/2`).
  `checkout: false` leaves it without files.
  """
  def create_worktree(%{"cwd" => cwd, "refName" => ref} = input, opts \\ []) do
    branch = input["newRefName"] || ref

    case if(input["path"], do: {:ok, input["path"]}, else: worktree_path(cwd, branch)) do
      {:ok, path} -> add_worktree_at(cwd, ref, branch, Path.expand(path, cwd), input, opts)
      {:error, detail} -> {:error, git_error(cwd, "vcs.createWorktree", detail)}
    end
  end

  defp add_worktree_at(cwd, ref, branch, path, input, opts) do
    lock = opts[:lock] || worktree_lock()
    add = @long_paths ++ ["worktree", "add", "--lock", "--reason", lock]
    add = if opts[:checkout] == false, do: add ++ ["--no-checkout"], else: add

    args =
      if input["newRefName"],
        # No upstream yet: a new branch started from `origin/dev` must not push to `dev`.
        do: add ++ ["--no-track", "-b", input["newRefName"], path, ref],
        else: add ++ [path, ref]

    fresh = not File.exists?(path)
    start = input["newRefName"] && not branch?(cwd, input["newRefName"]) && commit(cwd, ref)

    with :ok <- check_ref(cwd, ref, "vcs.createWorktree"),
         :ok <-
           if(input["newRefName"],
             do: check_ref(cwd, input["newRefName"], "vcs.createWorktree"),
             else: :ok
           ),
         :ok <-
           add_worktree(
             cwd,
             args,
             [timeout: Keyword.get(opts, :timeout, worktree_timeout()), stop_children: path] ++
               checkout_progress(opts[:on_progress]),
             &clear_cut_short(&1, cwd, opts[:lock], lock, fresh, {branch, start || nil})
           ) do
      unless opts[:lock], do: release_worktree(cwd, lock)
      if input["newRefName"], do: remember_base(cwd, input["newRefName"], ref)

      # `git worktree add` leaves submodules empty; filling them is best effort.
      # `HalC2.WorktreeSetup` passes `"submodules" => false` and fills them as its own stage.
      if input["submodules"] != false and opts[:checkout] != false,
        do: init_submodules(cwd, path)

      changed(cwd)
      # A watch on a worktree that was at this path before starts afresh.
      changed(path)
      {:ok, %{"worktree" => %{"path" => path, "refName" => branch}}}
    else
      error ->
        # A checkout hook that fails leaves the worktree git made.
        changed(path)
        error
    end
  end

  # `git worktree add` makes its entry under `.git/worktrees` and locks it a moment later.
  # A `git worktree prune` in between takes the entry away, and the add fails with
  # "could not open '.git/worktrees/<id>/locked'". The auto maintenance git runs after a
  # fetch prunes, so a dozen threads launched at once, each fetching while the others
  # add, hit it. An add also reads every other worktree's entry, and one another add has
  # made but not yet written fails it with "failed to read .git/worktrees/<id>/commondir".
  # `cleanup` puts back what the failed add left before it is tried again.
  @add_tries 3
  @add_races ~r{could not open '[^']*worktrees/[^']*/locked'|failed to read '?[^' ]*worktrees/[^/ ]+/(commondir|gitdir)}
  defp add_worktree(cwd, args, opts, cleanup, tries \\ @add_tries) do
    result = run(cwd, args, "vcs.createWorktree", "git worktree add failed", opts)
    cleanup.(result)

    case result do
      {:error, %{"detail" => detail}} when tries > 1 ->
        if detail =~ @add_races,
          do: add_worktree(cwd, args, opts, cleanup, tries - 1),
          else: result

      result ->
        result
    end
  end

  # Git stopped before it could say anything, by the time limit, has not cleaned up after
  # itself as a git that fails does: what it left is the worktree locked with `lock` and
  # the branch it was to make, taken away whole when the path was free (`fresh`). Only a
  # worktree with that lock is this add's: one another process registered at the path in
  # the meantime stays, and so does its branch. A git that fails cleans up its worktree,
  # or keeps one whose hook failed (locked still when the caller gave the lock, `own`, to
  # find it by), and keeps the branch, which goes whether the path was free or not: an add
  # tried again makes it again. `start` is the commit the branch was to be made at, nil
  # when it was there before; see `delete_new_branch/3`.
  defp clear_cut_short({:error, error}, cwd, _own, lock, true, {branch, start})
       when not is_map_key(error, "exitCode") do
    for path <- locked_worktrees(cwd, lock) do
      clear_worktree(cwd, path)
      delete_new_branch(cwd, branch, start)
    end

    :ok
  end

  defp clear_cut_short({:error, error}, cwd, own, lock, _fresh, {branch, start}) do
    unless own, do: release_worktree(cwd, lock)

    # Made by another process after the look for it.
    unless branch_taken?(error, branch), do: delete_new_branch(cwd, branch, start)

    changed(cwd)
  end

  defp clear_cut_short(_result, _cwd, _own, _lock, _fresh, _branch), do: :ok

  @doc "Whether `create_worktree/2` failed as the branch it was to make was there by then."
  def branch_taken?(%{"detail" => detail}, branch),
    do: detail =~ "a branch named '#{branch}' already exists"

  @doc """
  Deletes `branch`, which this MC made at the commit `start`, while it still points there:
  one with commits since stays, as does one a checkout is on, which git refuses. A nil
  `start` is a branch that was there before, or one whose start is unknown: it stays.
  """
  def delete_new_branch(_cwd, _branch, nil), do: :ok

  def delete_new_branch(cwd, branch, start) do
    if commit(cwd, "refs/heads/#{branch}") == start,
      do: Git.run(cwd, ["branch", "-D", "--", branch])

    changed(cwd)
  end

  defp commit(cwd, ref) do
    args = ~w(rev-parse --verify --quiet --end-of-options)

    case Git.ok(cwd, args ++ ["#{ref}^{commit}"]) do
      {:ok, sha} -> String.trim(sha)
      _ -> nil
    end
  end

  @doc """
  A lock reason no other `git worktree add` uses: an add marks its worktree with it
  (`create_worktree/2`'s `:lock`) so that only what it made is taken away after it.
  """
  def worktree_lock, do: "hal-c2-" <> Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)

  @doc "The paths of `cwd`'s worktrees that are locked with the reason `lock`."
  def locked_worktrees(cwd, lock) do
    case Git.ok(cwd, ["worktree", "list", "--porcelain"]) do
      {:ok, out} ->
        for "worktree " <> entry <- String.split(out, "\n\n", trim: true),
            [path | lines] <- [String.split(entry, "\n")],
            ("locked " <> lock) in lines,
            do: path

      {:error, _} ->
        []
    end
  end

  @doc "Unlocks the worktrees locked with `lock` and returns their paths."
  def release_worktree(cwd, lock) do
    for path <- locked_worktrees(cwd, lock) do
      Git.run(cwd, ["worktree", "unlock", path])
      path
    end
  end

  @doc """
  Takes away a worktree this MC made in a folder that was free, whole or cut short: the
  folder and git's record of it. Its branch stays (`delete_new_branch/3`).
  What git started for it must have stopped (`Git.stop_children/1`).
  """
  def clear_worktree(cwd, path) do
    Git.run(cwd, ["worktree", "unlock", path])

    Git.run(cwd, @long_paths ++ ["worktree", "remove", "--force", path],
      timeout: worktree_timeout()
    )

    File.rm_rf(path)
    Git.run(cwd, ["worktree", "prune"])
    changed(cwd)
    changed(path)
  end

  @doc "Whether `name` is a local branch of the checkout `cwd`."
  def branch?(cwd, name), do: ref?(cwd, "refs/heads/#{name}")

  @doc "How long a checkout's git may run, in ms: `git worktree add`, `git worktree remove` and `git pull`."
  def worktree_timeout, do: Application.get_env(:hal_c2, :worktree_timeout, @worktree_timeout)

  # Git holds its progress back for a moment; this asks for it at once. Its words are
  # English already (`Git.run/3`), and the locale is left to the user's: the checkout's
  # hooks and filters run in it (upstream #27778). Each write is one percent more, so at
  # most a hundred calls.
  defp checkout_progress(nil), do: []

  defp checkout_progress(on_progress) do
    [
      env: [{"GIT_PROGRESS_DELAY", "0"}],
      on_stderr: fn data ->
        case Regex.scan(~r/Updating files:\s+(\d+)%/, data) |> List.last() do
          [_, percent] -> on_progress.(String.to_integer(percent))
          nil -> :ok
        end
      end
    ]
  end

  # `branch.<name>.gh-merge-base`, which `Git.base_branch/2` reads: `ref` without its
  # remote, when it is a branch at all and not a tag or a commit.
  defp remember_base(cwd, branch, ref) do
    base =
      cond do
        ref?(cwd, "refs/heads/#{ref}") -> ref
        ref?(cwd, "refs/remotes/#{ref}") -> ref |> String.split("/", parts: 2) |> List.last()
        true -> nil
      end

    # A branch made again from its own fetched copy is not its own base. The record is
    # optional: without it the base is the default branch (`Git.base_branch/2`).
    if base && base != branch,
      do: write_config(cwd, ["config", "branch.#{branch}.gh-merge-base", base])
  end

  # Every worktree of a repository shares its one config file, which git locks while it
  # writes it and refuses to write while another holds it. Writes from this MC take
  # turns per repository; one that finds another program holding the lock tries again
  # a few times.
  @folder_max 40
  @config_tries 5
  @doc "Runs `git config` with `args` (`[\"config\", key, value]`) to write, in this repository's turn."
  def write_config(cwd, args) do
    in_turn(cwd, fn -> retry_locked(fn -> Git.ok(cwd, args, stop_children: cwd) end) end)
  end

  defp retry_locked(fun, tries \\ @config_tries) do
    case fun.() do
      {:error, {_status, err}} = error when tries > 1 ->
        if err =~ "could not lock config file" do
          Process.sleep(50 * (@config_tries - tries + 1))
          retry_locked(fun, tries - 1)
        else
          error
        end

      result ->
        result
    end
  end

  # Runs `fun` while no other caller of this MC changes the repository `cwd` belongs to.
  # Callers go in the order they asked (`HalC2.WorkspaceLease`): `:global`'s lock tries
  # again after random sleeps of up to 8 s, so a dozen threads launched in one
  # repository left a turn of a few ms waiting many seconds. Without the lease server
  # (a test that starts only part of an MC) `:global` still takes the turns. A turn is
  # not re-entrant: `fun` calling `in_turn` for the same repository waits on itself for
  # good, where `:global.trans` let it through. No caller does today.
  defp in_turn(cwd, fun) do
    repo = common_dir(cwd) || Path.expand(cwd)

    if GenServer.whereis(HalC2.WorkspaceLease),
      do: HalC2.WorkspaceLease.with_lease({:repository, repo}, fun),
      else: :global.trans({{__MODULE__, repo}, self()}, fun, [node()])
  end

  @doc """
  Makes the worktree of `branch` at `path` again after its folder was deleted: on
  `branch` when it is still there, else on a new `branch` started from its fetched copy
  on the primary remote (`Git.primary_remote/1`; it then tracks that), the checkout's
  current branch, the remote's default branch, or the checkout's commit, the first there is.
  A branch `delete_merged_branch/3` deleted comes back first, at the commit it was on.
  """
  def restore_worktree(cwd, branch, path), do: restore_worktree(cwd, branch, path, [])

  defp restore_worktree(cwd, branch, path, opts) do
    Git.run(cwd, ~w(worktree prune))

    if branch?(cwd, branch) or bring_back(cwd, branch) do
      create_worktree(%{"cwd" => cwd, "refName" => branch, "path" => path}, opts)
    else
      pushed = pushed_copy(cwd, branch)
      start = pushed || restore_start(cwd)
      input = %{"cwd" => cwd, "refName" => start, "newRefName" => branch, "path" => path}

      with {:ok, _} = created <- create_worktree(input, opts) do
        if pushed, do: Git.run(cwd, ["branch", "--set-upstream-to=#{pushed}", branch])
        created
      end
    end
  end

  @doc """
  Whether the folder `path`, a thread's worktree on `branch`, is still there without its
  checkout: it has no `.git`, and is in no checkout, or in one that has another branch and
  none of the folder's files (the project's own, or a home folder under git). Git would
  take that one for the thread's. A folder that is part of a checkout is no leftover.
  """
  def leftover?(path, branch) do
    File.dir?(path) and not File.exists?(Path.join(path, ".git")) and
      (HalC2.Checkpoint.no_checkout?(path) or in_another_checkout?(path, branch))
  end

  @doc """
  Whether `path`, a thread's worktree of the checkout `cwd` on `branch`, is one that lost
  its checkout (`leftover?/2`), and not just a folder a thread works in: git still lists
  it as a worktree of `cwd`, or it is in a folder of the MC's worktrees.
  """
  def lost_checkout?(cwd, path, branch) do
    leftover?(path, branch) and
      (Enum.any?(HalC2.WorktreeLocation.roots(), &(path != &1 and Workspace.within?(&1, path))) or
         match?({:ok, _}, linked_worktree(cwd, path)))
  end

  defp in_another_checkout?(path, branch) do
    with {:ok, current} <- Git.ok(path, ~w(branch --show-current)),
         {:ok, tracked} <- Git.ok(path, ~w(ls-files -- .)),
         do: String.trim(current) != branch and tracked == "",
         else: (_ -> false)
  end

  @doc """
  `restore_worktree/3` for a folder that is still there without its checkout
  (`leftover?/2`): the files in it stay as they are, and show as changes to the branch.
  Git only adds a worktree in a folder that is empty, so it is added without files beside
  this one, and its `.git` moved in here. Whatever fails leaves the folder as it was.

  With `fill: true` the branch's files that are not in the folder are checked out into it,
  for a turn that is to work there: one that fails part-way leaves those it made.
  """
  def reattach_worktree(cwd, branch, path, opts \\ []) do
    beside = path <> ".hal-c2-checkout"
    [made, link] = for dir <- [beside, path], do: Path.join(dir, ".git")
    lock = worktree_lock()

    # What an MC stopped here left. It holds the branch, and no file of anyone's.
    if File.exists?(made), do: clear_worktree(cwd, beside)
    # A branch brought back is not one made here: its commits may be nowhere else.
    branch_made = not (branch?(cwd, branch) or bring_back(cwd, branch))

    # Locked, so that no prune takes its record while `.git` is between the folders.
    with {:ok, _} <- restore_worktree(cwd, branch, beside, lock: lock, checkout: false) do
      attached =
        with {:ok, _} <- Git.ok(beside, ~w(reset -q)),
             :ok <- File.rename(made, link) do
          with {:ok, _} <- Git.ok(cwd, ["worktree", "repair", path]),
               {:ok, _} = filled <- if(opts[:fill], do: fill(path), else: {:ok, ""}) do
            filled
          else
            error ->
              # Git's record goes back with it, for what is cleared below to be this one.
              File.rename(link, made)
              Git.run(cwd, ["worktree", "repair", beside])
              error
          end
        end

      case attached do
        {:ok, _} ->
          release_worktree(cwd, lock)
          File.rmdir(beside)
          changed(cwd)
          changed(path)
          {:ok, %{"worktree" => %{"path" => path, "refName" => branch}}}

        error ->
          start = if branch_made, do: commit(beside, "HEAD")
          clear_worktree(cwd, beside)
          delete_new_branch(cwd, branch, start)
          error
      end
    end
  end

  # Checks out the files the worktree `path` lacks. Git leaves one that is there alone,
  # and refuses to go through a link to make one.
  defp fill(path) do
    with {:ok, missing} when missing != "" <- Git.ok(path, ~w(ls-files --deleted -z)) do
      Git.ok(path, @long_paths ++ ~w(checkout-index -q -z --stdin),
        input: missing,
        timeout: worktree_timeout()
      )
    end
  end

  # Where the commit of a branch the storage sweep deleted is kept.
  @merged_refs "refs/hal-c2/merged-branches"

  @doc """
  Deletes the local `branch` of the checkout `cwd`, whose pull request merged with it at
  `head`, when it still points there and nothing has it checked out (nor is rebasing or
  bisecting it). The host's copy may be gone and a squash merge leaves the commits
  nowhere else, so a ref under `#{@merged_refs}` keeps them for `restore_worktree/3`; the
  branch's configuration stays too. `:ok`, or `{:error, reason}` leaving it as it was.
  """
  def delete_merged_branch(cwd, branch, head) do
    in_turn(cwd, fn ->
      with :ok <- checked_out_nowhere(cwd, branch),
           {:ok, before} <- superseded(cwd, kept_ref(branch), head),
           :ok <- move_ref(cwd, "refs/heads/#{branch}", kept_ref(branch), head, before) do
        # Another program can check it out between the look and the deletion.
        result =
          if checked_out?(cwd, branch) do
            move_ref(cwd, kept_ref(branch), "refs/heads/#{branch}", head)
            {:error, "It is checked out"}
          else
            :ok
          end

        changed(cwd)
        result
      end
    end)
  end

  # Git refuses a fetch into a branch any checkout is on, one mid-rebase or bisect
  # included, which `git worktree list` shows as detached. Nothing is fetched.
  defp checked_out_nowhere(cwd, branch) do
    ref = "refs/heads/#{branch}"
    flags = ~w(--dry-run --no-auto-maintenance --no-tags --no-recurse-submodules)

    case Git.ok(cwd, ["fetch"] ++ flags ++ [".", "#{ref}:#{ref}"]) do
      {:ok, _} ->
        :ok

      {:error, {_status, err}} ->
        if err =~ "refusing to fetch",
          do: {:error, "It is checked out"},
          else: {:error, "Its checkouts could not be read"}

      {:error, _} ->
        {:error, "Its checkouts could not be read"}
    end
  end

  # What cannot be read counts as checked out.
  defp checked_out?(cwd, branch) do
    case Git.ok(cwd, ~w(worktree list --porcelain -z)) do
      {:ok, out} -> "branch refs/heads/#{branch}" in String.split(out, <<0>>)
      _ -> true
    end
  end

  # One folder deep, so that `a` and `a/b`, which were branches at different times, both fit.
  defp kept_ref(branch) do
    name = branch |> String.replace("%", "%25") |> String.replace("/", "%2F")
    "#{@merged_refs}/#{name}"
  end

  # The commit kept for an earlier branch of the same name, when `head` holds it as well:
  # `{:ok, commit | nil}`. One it does not hold may be nowhere else, and stays.
  defp superseded(cwd, kept, head) do
    with {:ok, out} <- Git.ok(cwd, ["rev-parse", "--verify", "--quiet", kept]),
         before = String.trim(out),
         {:ok, %{status: 0}} <- Git.run(cwd, ["merge-base", "--is-ancestor", before, head]) do
      {:ok, before}
    else
      {:error, _} -> {:ok, nil}
      _ -> {:error, "An earlier branch of its name had other commits, which are kept"}
    end
  end

  # Renames a ref in one step, only while it is at `head` and the new name is free or
  # still at `before`.
  defp move_ref(cwd, from, to, head, before \\ nil) do
    commands = [
      "start",
      "option no-deref",
      if(before, do: "update #{to} #{head} #{before}", else: "create #{to} #{head}"),
      "option no-deref",
      "delete #{from} #{head}",
      "commit"
    ]

    case Git.ok(cwd, ~w(update-ref --stdin), input: Enum.join(commands, "\n") <> "\n") do
      {:ok, _} -> :ok
      _ -> {:error, "Commit changed since check"}
    end
  end

  # Whether a branch deleted by `delete_merged_branch/3` is back.
  defp bring_back(cwd, branch) do
    kept = kept_ref(branch)

    in_turn(cwd, fn ->
      with {:ok, head} <- Git.ok(cwd, ["rev-parse", "--verify", "--quiet", kept]),
           :ok <- move_ref(cwd, kept, "refs/heads/#{branch}", String.trim(head)),
           do: true,
           else: (_ -> false)
    end)
  end

  # `<remote>/<branch>` when the primary remote's copy of `branch` was fetched or pushed.
  defp pushed_copy(cwd, branch) do
    remote = Git.primary_remote(cwd)
    if remote && ref?(cwd, "refs/remotes/#{remote}/#{branch}"), do: "#{remote}/#{branch}"
  end

  defp restore_start(cwd) do
    cond do
      current = Git.current_branch(cwd) -> current
      default = remote_default(cwd) -> default
      true -> "HEAD"
    end
  end

  # The default branch as the primary remote's ref, when the checkout has that ref: a
  # name the host gave need not have been fetched.
  defp remote_default(cwd) do
    with remote when is_binary(remote) <- Git.primary_remote(cwd),
         default when is_binary(default) <- default_branch(cwd, @host_default_wait),
         true <- ref?(cwd, "refs/remotes/#{remote}/#{default}") do
      "#{remote}/#{default}"
    else
      _ -> nil
    end
  end

  @doc """
  Renames the branch `old` of the checkout `cwd` to `new`, or to `new-1` through
  `new-100` when that is taken: `{:ok, name}`, or `{:error, message}` leaving it as it was.
  A `new` under a branch's path (`hal-c2/fix` with a branch `hal-c2`), which git cannot
  make, is flattened first (`hal-c2-fix`).
  `on_name` hears the name before git takes it; `Git.stop_children(cwd)` stops the rename.
  """
  def rename_branch(cwd, old, new, on_name \\ fn _name -> :ok end) do
    # Picking the free name and taking it is one turn, so two renames at once in one
    # repository do not pick the same name.
    in_turn(cwd, fn ->
      new = if under_branch?(cwd, new), do: String.replace(new, "/", "-"), else: new
      candidates = [new | Enum.map(1..100, &"#{new}-#{&1}")]

      case Enum.find(candidates, &branch_free?(cwd, &1)) do
        nil ->
          {:error, "Could not find an available branch name for '#{new}'."}

        name ->
          on_name.(name)

          case Git.ok(cwd, ["branch", "-m", "--", old, name], stop_children: cwd) do
            {:ok, _} ->
              {:ok, name}

            # Git moves the branch before its config section; a config another program
            # holds locked leaves the branch renamed all the same, without its records.
            {:error, {_status, err}} ->
              if branch?(cwd, name) and not branch?(cwd, old),
                do: {:ok, name},
                else: {:error, err}

            {:error, reason} ->
              {:error, reason}
          end
      end
    end)
  end

  # Whether a branch sits at one of the folders `name` would be made in.
  defp under_branch?(cwd, name) do
    parents = name |> String.split("/") |> Enum.drop(-1) |> Enum.scan(&"#{&2}/#{&1}")
    Enum.any?(parents, &ref?(cwd, "refs/heads/#{&1}"))
  end

  defp branch_free?(cwd, name),
    do:
      not ref?(cwd, "refs/heads/#{name}") and not ref?(cwd, kept_ref(name)) and
        not Git.branch_path_taken?(cwd, name)

  @doc """
  Where a new worktree of `cwd` on `branch` goes when no path is given:
  `{:ok, "<location>/<repo>/<folder>"}` (`HalC2.WorktreeLocation.root/0`), the folder
  named for the branch, slashes and all in one name, or `{:error, detail}` when the
  worktree location setting is unusable. A name past #{@folder_max} characters
  keeps its start and ends in a hash of the whole branch, so it stays short of the
  filesystem's limit and two long branches alike at the start still differ. So does a
  name another checkout already has there: another branch's (`feat/a` and `feat-a`, or
  `Fix` and `fix`, one folder on macOS and Windows), or that of another repository in a
  folder of the same name. That hash is of the checkout and the branch.
  """
  def worktree_path(cwd, branch) do
    with {:ok, root} <- HalC2.WorktreeLocation.root() do
      parent = Path.join(root, Path.basename(cwd))
      name = folder_name(branch)

      if folder_taken?(parent, name, cwd, branch),
        do: {:ok, Path.join(parent, hashed(name, "#{cwd}\n#{branch}"))},
        else: {:ok, Path.join(parent, name)}
    end
  end

  defp folder_name(branch) do
    name = String.replace(branch, "/", "-")
    if String.length(name) > @folder_max, do: hashed(name, branch), else: name
  end

  defp hashed(name, whole) do
    hash = :crypto.hash(:sha256, whole) |> Base.encode16(case: :lower) |> binary_part(0, 8)
    String.slice(name, 0, @folder_max - 9) <> "-" <> hash
  end

  # Whether a checkout other than `cwd`'s own worktree on `branch` is at `name` in
  # `parent`, in any case. Anything else there is left for git to refuse.
  defp folder_taken?(parent, name, cwd, branch) do
    folded = String.downcase(name)

    entries =
      case File.ls(parent) do
        {:ok, entries} -> entries
        {:error, _} -> []
      end

    Enum.any?(entries, fn entry ->
      path = Path.join(parent, entry)

      String.downcase(entry) == folded and File.exists?(Path.join(path, ".git")) and
        (Git.current_branch(path) != branch or not same_repository?(path, cwd))
    end)
  end

  defp same_repository?(one, other) do
    dir = common_dir(one)
    dir != nil and dir == common_dir(other)
  end

  # The git directory every worktree of a repository shares.
  defp common_dir(cwd) do
    case Git.ok(cwd, ~w(rev-parse --path-format=absolute --git-common-dir)) do
      {:ok, dir} -> Git.path(dir)
      _ -> nil
    end
  end

  @doc """
  Fills the submodules of the new worktree at `path` (of the checkout `cwd`) as
  deep as the settings say. Returns `:none` when it has no submodules or they stay
  empty, `:ok` when they were filled, or `{:error, detail}`, with those that could be
  cloned filled all the same. One whose place something else has already, or that the
  worktree's `.gitmodules` does not have, is left out. `mode` is what `submodules_mode/2`
  said, when the worktree's files have changed since. No time limit: a clone takes as long
  as its remote does.
  """
  def init_submodules(cwd, path, mode \\ nil) do
    args =
      if File.exists?(Path.join(path, ".gitmodules")) do
        case mode || submodules_mode(cwd, path) do
          "none" -> nil
          "top-level" -> ~w(submodule update --init)
          _recursive -> ~w(submodule update --init --recursive)
        end
      end

    case args && Git.run(path, args ++ fillable(path)) do
      nil ->
        :none

      {:ok, %{status: 0}} ->
        :ok

      {:ok, %{err: err}} ->
        check_out_cloned(path, args)
        {:error, String.trim(err)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # One submodule that cannot be cloned ends git's whole run before it checks any out, which
  # leaves those that were cloned without their files, reading as if all had been deleted.
  # They are checked out one at a time, so another failure stops no more than its own.
  # `--force`, as git takes such a clone for one already at its commit; it holds nothing but
  # git's own `.git`, so there is no work to lose.
  defp check_out_cloned(path, args) do
    for name <- submodule_paths(path), submodule = Path.join(path, name) do
      case File.ls(submodule) do
        {:ok, [".git"]} ->
          one = args ++ ["--force", "--", ":(literal)" <> name]

          unless match?({:ok, %{status: 0}}, Git.run(path, one)),
            do: check_out_nested(submodule, args)

        {:ok, names} ->
          if ".git" in names, do: check_out_nested(submodule, args)

        {:error, _} ->
          :ok
      end
    end

    :ok
  end

  defp check_out_nested(submodule, args),
    do: if("--recursive" in args, do: check_out_cloned(submodule, args))

  # From the index, which names nothing outside the worktree, as `.gitmodules` could.
  defp submodule_paths(path) do
    case Git.ok(path, ~w(ls-files --stage -z)) do
      {:ok, out} ->
        for "160000 " <> entry <- String.split(out, <<0>>),
            [_, name] <- [String.split(entry, "\t", parts: 2)],
            do: name

      _ ->
        []
    end
  end

  # The pathspecs leaving out the submodules git cannot fill: one of them ends its whole run,
  # the others cloned with no files, or none cloned.
  defp fillable(path) do
    without =
      with {:ok, named} <- submodules_named(path) do
        for name <- submodule_paths(path),
            name not in named or taken?(Path.join(path, name)),
            do: ":(exclude,literal)" <> name
      else
        _ -> []
      end

    if without == [], do: [], else: ["--", "." | without]
  end

  # The paths of the submodules in the `.gitmodules` of the worktree at `path`; git exits
  # with 1 where it has none.
  defp submodules_named(path) do
    list = ~w(config -z -f .gitmodules --get-regexp ^submodule[.].*[.]path$)

    with {:ok, %{status: status, out: out}} when status in [0, 1] <- Git.run(path, list) do
      # Each a key and its value, a line apart.
      {:ok,
       for(
         entry <- String.split(out, <<0>>, trim: true),
         [_key, name] <- [String.split(entry, "\n", parts: 2)],
         do: name
       )}
    end
  end

  defp taken?(folder) do
    case File.ls(folder) do
      {:ok, names} -> names != [] and ".git" not in names
      {:error, reason} -> reason != :enoent
    end
  end

  @doc """
  How deep the submodules of a new `worktree` of the checkout `cwd` go: the project's
  settings, else the worktree's hal-c2.json, else every level.
  """
  def submodules_mode(cwd, worktree) do
    HalC2.Settings.for_project(HalC2.Projects.at(cwd))["worktreeSubmodules"] ||
      with {:ok, %{"worktreeSubmodules" => mode}} <- HalC2.ProjectFile.load(worktree) do
        mode
      else
        _ -> "recursive"
      end
  end

  @doc """
  `vcs.removeWorktree`; a worktree that is already gone is pruned instead.

  On Windows git deletes nothing (`remove_on_windows/3`): Git for Windows before 2.54
  follows the junctions in a worktree it removes and deletes what they point to (pnpm
  fills `node_modules` with them; upstream #21099), and later ones skip them but leave
  them behind, so the worktree cannot be made there again (upstream #15833).
  """
  def remove_worktree(%{"cwd" => cwd, "path" => path} = input) do
    path = Path.expand(path, cwd)

    removal =
      cond do
        kept = kept_for(path) ->
          {:error, git_error(cwd, "vcs.removeWorktree", "'#{path}' holds #{kept}")}

        match?({:win32, _}, Application.get_env(:hal_c2, :os_type, :os.type())) ->
          remove_on_windows(cwd, path, input["force"] == true)

        true ->
          git_remove_worktree(cwd, path, input["force"] == true)
      end

    # A removal that fails part-way has deleted some of the files.
    with {:error, _} <- removal, do: Enum.each([cwd, path], &changed/1)
    removal
  end

  # Whose files keep the worktree at `path` from being removed, nil for nobody's.
  defp kept_for(path) do
    with true <- File.exists?(Path.join(path, ".git")),
         [] <- Workspace.own_scope(path).held,
         [home | _] <- Workspace.other_homes(path) do
      "the files of another MC in '#{Workspace.OtherHomes.named(home)}' and is kept. Stop that MC and remove the folder first"
    else
      [_ | _] -> "the MC's own files and is kept"
      _ -> nil
    end
  end

  # The checks `git worktree remove` makes before it deletes anything, in its words, then
  # the folder deleted with no link followed, then git told to forget the missing
  # worktree. Not a worktree of `cwd`'s, or already missing: git's to refuse or prune.
  defp remove_on_windows(cwd, path, force) do
    with {:ok, entry} <- linked_worktree(cwd, path),
         :ok <- unlocked(entry),
         :ok <- if(force, do: :ok, else: clean_worktree(path)),
         :ok <- delete_worktree_folder(path) do
      git_remove_worktree(cwd, path, false)
    else
      :git -> git_remove_worktree(cwd, path, force)
      {:refused, detail} -> {:error, git_error(cwd, "vcs.removeWorktree", detail)}
    end
  end

  # The lines git lists for the linked worktree at `path`. A folder that is none of
  # `cwd`'s linked worktrees (the main one included) is refused, never handed to git.
  defp linked_worktree(cwd, path) do
    with true <- File.exists?(path),
         {:ok, out} <- Git.ok(cwd, ~w(worktree list --porcelain)) do
      [_main | linked] = String.split(out, "\n\n", trim: true)

      Enum.find_value(linked, {:refused, "'#{path}' is not a working tree"}, fn entry ->
        ["worktree " <> listed | lines] = String.split(entry, "\n")
        if same_folder?(listed, path), do: {:ok, lines}
      end)
    else
      false -> :git
      {:error, reason} -> {:refused, "git worktree list failed: #{inspect(reason)}"}
    end
  end

  # Windows names a folder whatever the case of its path; git lists it with its links resolved.
  defp same_folder?(listed, path) do
    real = HalC2.Paths.canonical(listed)

    String.downcase(Path.expand(listed)) == String.downcase(path) or
      (real != nil and real == HalC2.Paths.canonical(path))
  end

  defp unlocked(entry) do
    case Enum.find(entry, &String.starts_with?(&1, "locked")) do
      nil ->
        :ok

      "locked " <> reason ->
        {:refused,
         "cannot remove a locked working tree, lock reason: #{reason}\nuse 'remove -f -f' to override or unlock first"}

      _ ->
        {:refused,
         "cannot remove a locked working tree;\nuse 'remove -f -f' to override or unlock first"}
    end
  end

  # As git's `check_clean_worktree`: no populated submodule, and nothing `status` shows
  # (submodules included), with the work tree named so `core.worktree` cannot move it.
  defp clean_worktree(path) do
    with {:ok, staged} <- Git.ok(path, ["--work-tree", path, "ls-files", "--stage", "-z"]),
         false <-
           staged
           |> String.split(<<0>>, trim: true)
           |> Enum.any?(fn line ->
             [info, name] = String.split(line, "\t", parts: 2)

             String.starts_with?(info, "160000 ") and
               File.exists?(Path.join([path, name, ".git"]))
           end),
         {:ok, ""} <-
           Git.ok(path, ["--work-tree", path, "status", "--porcelain", "--ignore-submodules=none"]) do
      :ok
    else
      true ->
        {:refused, "working trees containing submodules cannot be moved or removed"}

      {:ok, _} ->
        {:refused, "'#{path}' contains modified or untracked files, use --force to delete it"}

      {:error, reason} ->
        {:refused, "the worktree's changes could not be read: #{inspect(reason)}"}
    end
  end

  # Everything in the worktree, a link (a junction is a directory link) as the link alone,
  # never what it points to. `.git` goes last, so git can still remove a worktree whose
  # delete stopped partway (a file another program holds open).
  defp delete_worktree_folder(path) do
    with :ok <- delete_children(path, [".git"]),
         :ok <- delete_entry(Path.join(path, ".git")),
         :ok <- remove_dir(path) do
      :ok
    else
      {:error, file, reason} ->
        {:refused, "could not delete #{file}: #{:file.format_error(reason)}"}
    end
  end

  defp delete_children(dir, last \\ []) do
    case File.ls(dir) do
      {:ok, names} ->
        Enum.reduce_while(names -- last, :ok, fn name, :ok ->
          case delete_entry(Path.join(dir, name)) do
            :ok -> {:cont, :ok}
            error -> {:halt, error}
          end
        end)

      {:error, reason} ->
        {:error, dir, reason}
    end
  end

  # Paths inside a folder git listed as one of the checkout's linked worktrees.
  # sobelow_skip ["Traversal.FileModule"]
  defp delete_entry(path) do
    case {File.lstat(path), :file.read_link_all(path)} do
      {{:error, :enoent}, _} -> :ok
      {_, {:ok, _target}} -> unlink(path)
      {{:ok, %{type: :symlink}}, _} -> unlink(path)
      {{:ok, %{type: :directory}}, _} -> with :ok <- delete_children(path), do: remove_dir(path)
      {_, _} -> with {:error, reason} <- File.rm(path), do: {:error, path, reason}
    end
  end

  # A Windows directory link is removed as a folder; neither call follows a link.
  # Only links inside a linked worktree reach it (`delete_entry/1`).
  # sobelow_skip ["Traversal.FileModule"]
  defp unlink(path) do
    with {:error, _} <- File.rm(path), do: remove_dir(path)
  end

  defp remove_dir(path),
    do: with({:error, reason} <- File.rmdir(path), do: {:error, path, reason})

  defp git_remove_worktree(cwd, path, force) do
    args = @long_paths ++ ["worktree", "remove"] ++ if(force, do: ["--force"], else: []) ++ [path]

    case Git.run(cwd, args, timeout: worktree_timeout()) do
      {:ok, %{status: 0}} ->
        removed(cwd, path)
        {:ok, nil}

      {:ok, _} ->
        if File.exists?(path) do
          {:error, git_error(cwd, "vcs.removeWorktree", "git worktree remove failed")}
        else
          Git.run(cwd, ~w(worktree prune))
          removed(cwd, path)
          {:ok, nil}
        end

      {:error, reason} ->
        {:error, git_error(cwd, "vcs.removeWorktree", reason)}
    end
  end

  # --- helpers --------------------------------------------------------------------

  defp changed(cwd), do: HalC2.Vcs.Watch.refresh(cwd)

  # A removed worktree's branches are polled no more: what is known of them goes too.
  defp removed(cwd, path) do
    HalC2.PullRequests.Branches.drop_checkout(path)
    changed(cwd)
    changed(path)
  end

  defp ref?(cwd, ref), do: match?({:ok, _}, Git.ok(cwd, ["show-ref", "--verify", "--quiet", ref]))

  # A client-supplied ref reaches git as a positional argument: never a shape
  # git could read as its own option, and only characters a ref may hold.
  defp safe_ref?(ref) when is_binary(ref) do
    ref != "" and String.printable?(ref) and not String.starts_with?(ref, "-") and
      not String.contains?(ref, ["..", " ", "~", "^", ":", "?", "*", "[", "\\"]) and
      not String.ends_with?(ref, ["/", ".lock"])
  end

  defp safe_ref?(_ref), do: false

  defp check_ref(cwd, ref, operation) do
    if safe_ref?(ref),
      do: :ok,
      else: {:error, git_error(cwd, operation, "'#{inspect(ref)}' is not a valid ref name")}
  end

  defp run(cwd, args, operation, detail, opts \\ []) do
    case Git.run(cwd, args, [max_bytes: 1024 * 1024] ++ opts) do
      {:ok, %{status: 0}} ->
        :ok

      {:ok, %{status: status, err: err}} ->
        # Git's own message says what went wrong ("would be overwritten", ...): its
        # error lines when it marks them, else the end of what it printed.
        lines = err |> String.trim() |> String.split("\n", trim: true)
        said = Enum.filter(lines, &String.starts_with?(&1, ["error: ", "fatal: "]))
        message = if(said == [], do: Enum.take(lines, -3), else: said) |> Enum.join(" ")

        {:error,
         git_error(cwd, operation, if(message == "", do: detail, else: message), said)
         |> Map.merge(%{
           "command" => "git #{hd(args)}",
           "exitCode" => exit_code({:ok, %{status: status}})
         })}

      {:error, reason} ->
        {:error, git_error(cwd, operation, reason)}
    end
  end

  defp exit_code({:ok, %{status: status}}) when is_integer(status), do: status
  defp exit_code(_), do: nil

  # `said` is git's own `error:`/`fatal:` lines. Only those are read for a cause: a hook's
  # or the remote's output (`remote:` lines, unprefixed text) can say anything. The cause
  # is a tag from a closed set, appended to the message; no matched text is carried.
  defp git_error(cwd, operation, detail, said \\ []) do
    base = %{
      "_tag" => "GitCommandError",
      "operation" => operation,
      "command" => "git",
      "cwd" => cwd,
      "detail" => to_string(detail),
      "message" => "Git command failed in #{operation} (#{cwd}): #{detail}"
    }

    case failure_reason(said) do
      nil ->
        base

      # Said in full here: git's own words are "invalid reference" (upstream #17794).
      "ref_not_found" = reason ->
        sentence = "The ref could not be found. It may have been deleted or renamed."
        Map.merge(base, %{"detail" => sentence, "message" => sentence, "reason" => reason})

      reason ->
        %{base | "message" => base["message"] <> " (#{reason})"} |> Map.put("reason", reason)
    end
  end

  # SSH's refusal (`git@host: Permission denied (publickey).`) is unprefixed, so it is
  # not read: an SSH key failure goes untagged, with only git's generic `fatal:` line.
  @failure_reasons [
    # Git 2.56 words a `.git` file pointing at a folder that is gone this way (upstream #33423).
    {~r/not a git repository|gitfile does not point to a valid repository/i, "not_a_repository"},
    {~r/is already (checked out|used by worktree)/i, "branch_checked_out_in_worktree"},
    {~r/authentication failed|could not read (username|password)/i, "authentication_failed"},
    {~r/could not resolve host|connection (refused|timed out)/i, "remote_unreachable"}
  ]

  @ref_not_found ~r/^fatal: (?:invalid reference: |not a valid object name|needed a single revision|bad revision |'.+' is not a commit and a branch '.+' cannot be created from it)/i
  # The ref is there, and names something that cannot be checked out.
  @not_a_commit ~r/^error: .*(?:not a commit|expected commit type)/i

  defp failure_reason(said) do
    known =
      Enum.find_value(@failure_reasons, fn {pattern, tag} ->
        Enum.any?(said, &(&1 =~ pattern)) && tag
      end)

    missing? =
      Enum.any?(said, &(&1 =~ @ref_not_found)) and not Enum.any?(said, &(&1 =~ @not_a_commit))

    known || if missing?, do: "ref_not_found"
  end
end
