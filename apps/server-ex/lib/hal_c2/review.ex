defmodule HalC2.Review do
  @moduledoc """
  The diff panel's review sources (`review.getDiffPreview`): the dirty working tree
  against HEAD, untracked files included, and the branch against its base branch;
  plus whole-file contents for expanding a diff (`review.getDiffFileContents`).

  Untracked files are shown by adding them intent-to-add to a copy of the index, so the
  user's own index is never touched. Listing them can be slow in a large checkout, so a
  client may first ask with `trackedOnly` for the tracked changes alone, then again for
  all of them: that first read never lists them, in a submodule either, nor looks among
  them for another MC's directory. A listing that fails or passes its cap leaves them
  out, and files that come to too much to read are left out one by one, the largest
  first; either marks the working tree incomplete, without file statistics, as those
  would not cover every change. One past its cap also says so (`tooManyUntracked`), for
  the client to show in place of the totals. Only directories inside this MC's projects may be
  reviewed, links resolved. A folder under no version control has nothing to review; one
  under Jujutsu without Git is refused, as it cannot be read.
  """

  alias HalC2.{Git, HomeMarker, Workspace}

  @patch_max 120_000
  @file_max 1024 * 1024
  @metadata_max 16 * 1024 * 1024
  # Both listings of `typed_stats/1`, some four times the counts alone.
  @stats_max 4 * @metadata_max
  # Git reads every untracked file it diffs whole (upstream #36302).
  @untracked_max 256 * 1024 * 1024
  @truncated_marker "\n\n[truncated]"
  @diff_args ~w(diff --find-renames --no-color --no-ext-diff --no-textconv --minimal --src-prefix=a/ --dst-prefix=b/)

  @doc "`review.getDiffPreview` (`ReviewDiffPreviewInput` to `ReviewDiffPreviewResult`)."
  def diff_preview(%{"cwd" => cwd} = input) do
    with :ok <- within_projects(cwd, "getDiffPreview"),
         do: bounded(input, "getDiffPreview", fn -> do_diff_preview(cwd, input) end)
  end

  # Runs `fun` with every git in it that names no limit of its own given a checkout's
  # (`HalC2.Vcs.worktree_timeout/0`: a review diffs the whole work tree); one that
  # hangs fails the request with a `GitCommandError` naming it.
  defp bounded(input, operation, fun) do
    case Git.bounded(HalC2.Vcs.worktree_timeout(), fun) do
      {:ok, reply} -> reply
      {:error, reason} -> {:error, git_error(input, reason, operation)}
    end
  end

  defp do_diff_preview(cwd, input) do
    case vcs(cwd) do
      {:git, root} ->
        {:ok, preview(root, input)}

      nil ->
        {:ok, %{"cwd" => cwd, "generatedAt" => now(), "sources" => []}}

      kind ->
        {:error,
         unsupported(
           "getDiffPreview",
           kind,
           "The #{kind} VCS driver does not support review diff previews."
         )}
    end
  end

  # The version control a folder is under: Git with its root, another kind by name,
  # or nil for none.
  defp vcs(cwd) do
    case Git.ok(cwd, ~w(rev-parse --show-toplevel)) do
      {:ok, root} -> {:git, Git.path(root)}
      {:error, _} -> if jj?(Path.expand(cwd)), do: "jj"
    end
  end

  defp jj?(dir) do
    File.dir?(Path.join(dir, ".jj")) or
      (Path.dirname(dir) != dir and jj?(Path.dirname(dir)))
  end

  defp unsupported(operation, kind, detail),
    do: %{
      "_tag" => "VcsUnsupportedOperationError",
      "operation" => "review.#{operation}",
      "kind" => kind,
      "detail" => detail,
      "message" => detail
    }

  defp preview(root, input) do
    file = input["file"]
    branch = Git.current_branch(root)
    base = input["baseRef"] || (branch && Git.base_branch(root, branch))

    paths = fn scope ->
      if file,
        do:
          for(p <- [file["path"], file["previousPath"]], p, do: ":(top,literal)#{p}") ++
            scope.exclude,
        else: scope.all
    end

    limit = if file, do: @file_max, else: @patch_max
    ignore_ws = if input["ignoreWhitespace"], do: ["--ignore-all-space"], else: []
    diff = fn ref, paths, env -> tracked_diff(root, ref, paths, limit, ignore_ws, env) end

    # Git tracks nothing in another MC's directory, so only the untracked files can be in
    # one: `untracked/3` leaves those out of what it lists.
    scope = Workspace.own_scope(input["cwd"])

    counts = if input["trackedOnly"] == true, do: :tracked, else: :all

    working_tree = fn paths ->
      if counts == :tracked,
        do: diff.("HEAD", paths, []),
        else: dirty_diff(root, paths, input, &diff.(&1, paths, &2))
    end

    dirty =
      if file && file["sourceKind"] == "branch-range",
        do: empty_diff(),
        else: without_mc_submodules(root, paths.(scope), counts, working_tree)

    against_base =
      if base && branch && (file == nil or file["sourceKind"] != "working-tree"),
        do: diff.("#{base}...HEAD", paths.(scope), []),
        else: empty_diff()

    %{
      "cwd" => input["cwd"],
      "generatedAt" => now(),
      "sources" => [
        source("working-tree", "Dirty worktree", "HEAD", nil, dirty),
        source(
          "branch-range",
          if(base, do: "Against #{base}", else: "Against base branch"),
          base,
          branch || "HEAD",
          against_base
        )
      ]
    }
  end

  # The `diff` of `paths` without the submodules that are changed for an MC's own files
  # alone, taken again only when it has one. A diff too large for its files to be listed
  # keeps them. `counts` as `HalC2.Vcs.Submodules.among/4` takes it.
  defp without_mc_submodules(root, paths, counts, diff) do
    shown = diff.(paths)
    changed = for %{"path" => path} <- shown.files || [], do: path

    case HalC2.Vcs.Submodules.among(root, changed, counts) do
      [] -> shown
      subs -> diff.(with([] <- paths, do: [":(top)"]) ++ Workspace.excluding(subs))
    end
  end

  # `files` is nil when the statistics would not cover every change.
  defp source(kind, title, base, head, %{diff: diff, files: files, truncated: truncated} = shown) do
    %{
      "id" => kind,
      "kind" => kind,
      "title" => title,
      "baseRef" => base,
      "headRef" => head,
      "diff" => diff,
      "diffHash" =>
        :crypto.hash(:sha256, JSON.encode_to_iodata!([diff, files || []]))
        |> Base.encode16(case: :lower),
      "truncated" => truncated
    }
    |> then(&if(files, do: Map.put(&1, "files", files), else: &1))
    |> then(&if(shown[:too_many], do: Map.put(&1, "tooManyUntracked", true), else: &1))
  end

  defp empty_diff, do: %{diff: "", files: [], truncated: false}

  # Untracked files join the diff as intent-to-add entries in a scratch index. Without
  # a complete listing (too many to list, or git failed) only tracked changes show.
  defp dirty_diff(root, paths, input, diff) do
    case untracked(root, paths, input) do
      [] -> diff.("HEAD", [])
      :unlisted -> incomplete(diff.("HEAD", []))
      :too_many -> diff.("HEAD", []) |> incomplete() |> Map.put(:too_many, true)
      untracked -> with_intent_index(root, untracked, &diff.("HEAD", &1))
    end
  end

  defp incomplete(diff), do: %{diff | files: nil, truncated: true}

  # The untracked files in `paths`, without another MC's.
  defp untracked(root, paths, %{"cwd" => cwd} = input) do
    file = input["file"]
    max = Application.get_env(:hal_c2, :review_untracked_listing_max, @metadata_max)

    # A listing past git status's limit is one that failed: tracked changes still show.
    case Git.run(root, ~w(ls-files --others --exclude-standard -z --) ++ paths ++ markers(file),
           max_bytes: max,
           timeout: HalC2.Vcs.status_timeout()
         ) do
      {:ok, %{status: 0, truncated: false, out: out}} ->
        listed = String.split(out, <<0>>, trim: true)
        homes = Workspace.other_homes(cwd, listed)

        # A nested repository is listed as a folder, `vendor/lib/`, and diffed without
        # the slash (upstream #29693).
        for path <- listed,
            file == nil or path in [file["path"], "#{file["path"]}/"],
            not Enum.any?(homes, &Workspace.within?(&1, path)),
            do: path

      {:ok, %{truncated: true}} ->
        :too_many

      _ ->
        :unlisted
    end
  end

  # Where another MC marks a folder that `file` is in: listed with it, as one file does not
  # tell. All the untracked files do.
  defp markers(nil), do: []

  defp markers(%{"path" => path}) do
    folders = path |> Path.split() |> Enum.drop(-1) |> Enum.scan(&Path.join(&2, &1))
    for folder <- folders, do: ":(top,literal)#{folder}/#{HomeMarker.name()}"
  end

  defp with_intent_index(root, untracked, fun) do
    # A staged deletion stays deleted; re-adding it would hide it. Paired with a staged
    # copy as a rename it is one still (upstream #29571).
    deleted =
      case Git.ok(root, ~w(diff --cached --no-renames --name-only --diff-filter=D -z HEAD --),
             max_bytes: @metadata_max
           ) do
        {:ok, out} -> MapSet.new(String.split(out, <<0>>, trim: true))
        _ -> MapSet.new()
      end

    {to_add, omitted?} =
      untracked
      |> Enum.reject(&(MapSet.member?(deleted, &1) or commitless?(root, &1)))
      |> within_budget(root)

    case to_add do
      [] ->
        if omitted?, do: incomplete(fun.([])), else: fun.([])

      to_add ->
        {:ok, index} = Git.ok(root, ~w(rev-parse --git-path index))
        index = Path.expand(Git.path(index), root)

        HalC2.Scratch.with_dir("hal-c2-review-index", fn dir ->
          scratch = Path.join(dir, "index")
          env = [{"GIT_INDEX_FILE", scratch}]
          config = ~w(-c core.splitIndex=false -c splitIndex.sharedIndexExpire=never)

          if File.exists?(index) do
            # Dated before the copy: an index Git rewrites in between only makes
            # the copy older, so more of its entries stay racy, never fewer.
            {:ok, %{mtime: mtime}} = File.stat(index, time: :posix)
            File.cp!(index, scratch)
            backdate(scratch, mtime)
          else
            Git.ok(root, ~w(read-tree --empty), env: env)
          end

          Git.ok(root, config ++ ~w(update-index --no-split-index), env: env)

          # Outside a sparse checkout's folders git refuses to add a path to the index,
          # and the scratch index takes untracked files from anywhere (upstream #29880).
          added =
            Git.ok(
              root,
              config ++
                ~w(-c core.sparseCheckout=false --literal-pathspecs add --intent-to-add --pathspec-from-file=- --pathspec-file-nul),
              env: env,
              input: Enum.map_join(to_add, &(&1 <> <<0>>))
            )

          # One path git cannot add, such as a file gone since it was listed, adds none.
          if omitted? or not match?({:ok, _}, added),
            do: incomplete(fun.(env)),
            else: fun.(env)
        end)
    end
  end

  # A nested repository without a commit has nothing a diff can name: git refuses to add
  # it, or from 2.53 adds it and then fails the whole diff (upstream #28632).
  defp commitless?(root, path) do
    String.ends_with?(path, "/") and
      match?(
        {:ok, %{status: 1}},
        Git.run(Path.join(root, path), ~w(rev-parse --verify --quiet HEAD))
      )
  end

  # The untracked paths that come to `@untracked_max` bytes at most, smallest first, so
  # which ones fit does not depend on their names, and whether any was left out.
  # sobelow_skip ["Traversal.FileModule"]
  defp within_budget(paths, root) do
    sized =
      paths
      |> Enum.flat_map(fn path ->
        case File.lstat(Path.join(root, path)) do
          {:ok, %{type: :regular, size: size}} -> [{size, path}]
          # Gone since it was listed.
          {:error, :enoent} -> []
          _ -> [{0, path}]
        end
      end)
      |> Enum.sort()

    {_bytes, fitting} =
      Enum.reduce_while(sized, {0, []}, fn {size, path}, {bytes, fitting} ->
        if bytes + size > @untracked_max,
          do: {:halt, {bytes, fitting}},
          else: {:cont, {bytes + size, [path | fitting]}}
      end)

    {fitting, length(fitting) < length(sized)}
  end

  # A copy is newer than the index it copies, and Git trusts the stat of any entry
  # older than its index: a file rewritten at the same size within the second the
  # index was written would read as unchanged. Dating the copy a second before the
  # index keeps those entries racy, so Git compares their contents.
  defp backdate(scratch, mtime), do: File.touch!(scratch, max(mtime - 1, 0))

  # Numstat first, for complete file statistics, with each file's change type; then the
  # patch, capped at `limit`.
  defp tracked_diff(root, ref, paths, limit, ignore_ws, env) do
    args = @diff_args ++ ignore_ws

    stat =
      case Git.run(
             root,
             args ++ ["--raw", "--numstat", "-z", "--end-of-options", ref, "--"] ++ paths,
             env: env,
             max_bytes: @stats_max
           ) do
        {:ok, %{status: 0, out: out}} ->
          {:ok, ref, typed_stats(out)}

        {:ok, %{err: err}} when ref == "HEAD" ->
          if unborn?(err), do: unborn_stat(root, args, paths, env), else: :error

        _ ->
          :error
      end

    case stat do
      {:ok, _, []} ->
        empty_diff()

      {:ok, ref, files} ->
        {:ok, %{out: out, truncated: truncated}} =
          Git.run(root, args ++ ["--patch", "--end-of-options", ref, "--"] ++ paths,
            env: env,
            max_bytes: limit
          )

        %{
          diff: if(truncated, do: out <> @truncated_marker, else: out),
          files: files,
          truncated: truncated
        }

      :error ->
        empty_diff()
    end
  end

  # A repository without commits diffs against the empty tree.
  defp unborn_stat(root, args, paths, env) do
    with {:ok, tree} <- Git.ok(root, ~w(hash-object -t tree /dev/null)),
         tree = String.trim(tree),
         {:ok, out} <-
           Git.ok(root, args ++ ["--raw", "--numstat", "-z", tree, "--"] ++ paths,
             env: env,
             max_bytes: @stats_max
           ) do
      {:ok, tree, typed_stats(out)}
    else
      _ -> :error
    end
  end

  defp unborn?(err) do
    err = String.downcase(err)

    String.contains?(err, "bad revision 'head'") or
      (String.contains?(err, "unknown revision") and
         String.contains?(err, "path not in the working tree"))
  end

  # `--raw --numstat -z`: every file's raw entry comes before the first count.
  defp typed_stats(out) do
    {types, counts} = out |> String.split(<<0>>) |> change_types(%{})

    for stat <- counts |> parse_numstat([]) |> Enum.reverse(),
        do: Map.put(stat, "changeType", Map.get(types, stat["path"], "change"))
  end

  # A raw entry is `:<modes and hashes> <status>` and its path, two for a rename. Only
  # its place tells a path from an entry, as a name may look like one.
  defp change_types([":" <> entry | rest], types) do
    status = entry |> String.split(" ") |> List.last()

    case {status, rest} do
      {"R" <> score, [_from, to | rest]} ->
        type = if score == "100", do: "rename-pure", else: "rename-changed"
        change_types(rest, Map.put(types, to, type))

      {"A", [path | rest]} ->
        change_types(rest, Map.put(types, path, "new"))

      {"D", [path | rest]} ->
        change_types(rest, Map.put(types, path, "deleted"))

      {_, [path | rest]} ->
        change_types(rest, Map.put(types, path, "change"))

      # Cut short.
      {_, []} ->
        {types, []}
    end
  end

  defp change_types(counts, types), do: {types, counts}

  @doc "Parses `git diff --numstat -z` into `ReviewDiffFileStat`s, renames included."
  def numstat(out), do: out |> String.split(<<0>>) |> parse_numstat([]) |> Enum.reverse()

  defp parse_numstat([], acc), do: acc

  defp parse_numstat([field | rest], acc) do
    case Regex.run(~r/^(\d+|-)\t(\d+|-)\t(.*)$/s, field) do
      [_, added, deleted, ""] ->
        case rest do
          [previous, path | rest] ->
            parse_numstat(rest, [stat(path, previous, added, deleted) | acc])

          _ ->
            acc
        end

      [_, added, deleted, path] ->
        parse_numstat(rest, [stat(path, nil, added, deleted) | acc])

      nil ->
        parse_numstat(rest, acc)
    end
  end

  defp stat(path, previous, added, deleted),
    do: %{
      "path" => path,
      "previousPath" => previous,
      "additions" => count(added),
      "deletions" => count(deleted)
    }

  defp count("-"), do: 0
  defp count(n), do: String.to_integer(n)

  @doc "`review.getDiffFileContents`: both sides of one file, for expanding its diff."
  def file_contents(%{"cwd" => cwd, "sourceKind" => kind} = input) do
    with :ok <- within_projects(cwd, "getDiffFileContents"),
         do: bounded(input, "getDiffFileContents", fn -> do_file_contents(cwd, kind, input) end)
  end

  defp do_file_contents(cwd, kind, input) do
    case vcs(cwd) do
      {:git, _root} when kind == "working-tree" ->
        working_tree_contents(input)

      {:git, root} ->
        branch_contents(input, root)

      other ->
        {:error,
         unsupported(
           "getDiffFileContents",
           other || "unknown",
           "Unchanged diff expansion currently requires a Git repository."
         )}
    end
  end

  defp working_tree_contents(%{"cwd" => cwd} = input) do
    with {:ok, root} <-
           Git.ok(cwd, ~w(rev-parse --show-toplevel))
           |> or_error(input, "Could not resolve the Git repository root."),
         {:ok, old} <-
           side(input, input["changeType"] == "new", fn ->
             at_revision(input, Git.path(root), input["baseRef"] || "HEAD", input["oldPath"])
           end),
         {:ok, new} <-
           side(input, input["changeType"] == "deleted", fn ->
             working_file(input, Git.path(root))
           end) do
      {:ok, %{"oldContents" => old, "newContents" => new}}
    end
  end

  defp branch_contents(%{"baseRef" => base, "headRef" => head} = input, root)
       when is_binary(base) and is_binary(head) do
    with {:ok, merge_base} <-
           Git.ok(input["cwd"], ["merge-base", "--end-of-options", base, head])
           |> or_error(input, "Could not resolve the branch comparison base."),
         {:ok, old} <-
           side(input, input["changeType"] == "new", fn ->
             at_revision(input, root, String.trim(merge_base), input["oldPath"])
           end),
         {:ok, new} <-
           side(input, input["changeType"] == "deleted", fn ->
             at_revision(input, root, head, input["newPath"])
           end) do
      {:ok, %{"oldContents" => old, "newContents" => new}}
    end
  end

  defp branch_contents(input, _root),
    do: {:error, git_error(input, "Branch diff file expansion requires both base and head refs.")}

  defp side(_input, true, _read), do: {:ok, ""}
  defp side(_input, false, read), do: read.()

  # Git takes `path` from the repository's top, and one starting with `./` or `../`
  # from the folder it runs in.
  defp at_revision(input, root, revision, path) do
    if Enum.any?([root, input["cwd"]], &Workspace.mc_protected?(Path.join(&1, path || ""))) do
      {:error, outside(input, path)}
    else
      case Git.run(input["cwd"], ["show", "--end-of-options", "#{revision}:#{path}"],
             max_bytes: @file_max
           ) do
        {:ok, %{status: 0, out: out}} ->
          if String.contains?(out, <<0>>),
            do: {:error, git_error(input, "Cannot expand binary file '#{path}'.")},
            else: {:ok, out}

        _ ->
          {:error, git_error(input, "Could not read '#{path}' at #{revision}.")}
      end
    end
  end

  # The MC's own files are no part of a review, even in a repository around them.
  defp outside(input, path),
    do: git_error(input, "Diff file '#{path}' resolves outside the review workspace.")

  # Only a regular file inside the repository, up to 1 MB of text.
  defp working_file(input, root) do
    path = Path.expand(input["newPath"], root)

    cond do
      not inside?(path, root) or Workspace.mc_protected?(path) ->
        {:error, outside(input, input["newPath"])}

      true ->
        case File.lstat(path) do
          {:ok, %{type: :regular, size: size}} when size <= @file_max ->
            data = File.read!(path)

            if String.contains?(data, <<0>>),
              do: {:error, git_error(input, "Cannot expand binary file '#{input["newPath"]}'.")},
              else: {:ok, without_ident(data, input["newPath"], root)}

          {:ok, %{type: :regular}} ->
            {:error,
             git_error(input, "Diff file '#{input["newPath"]}' exceeds the 1 MB expansion limit.")}

          _ ->
            {:error, git_error(input, "Diff path '#{input["newPath"]}' is not a file.")}
        end
    end
  end

  # Where a file has the `ident` attribute, git writes `$Id$` as `$Id: <hash> $` on
  # checkout and diffs it as `$Id$`, which is what the lines beside the diff must hold
  # (upstream #36774). A file with a filter of its own is left as it is: what git diffs
  # is then that program's answer, and the MC runs none.
  defp without_ident(data, path, root) do
    case Regex.replace(~r/\$Id:[^$\n]*\$/, data, "$Id$") do
      ^data -> data
      collapsed -> if ident?(root, path), do: collapsed, else: data
    end
  end

  # Asked as a pathspec: `check-attr` answers `ident` and `ident=set` alike, and
  # only the first is git's keyword.
  defp ident?(root, path) do
    spec = ":(top,literal,attr:ident !filter)#{path}"

    match?(
      {:ok, <<_, _::binary>>},
      Git.ok(root, ["ls-files", "--cached", "--others", "-z", "--", spec])
    )
  end

  defp or_error({:ok, _} = ok, _input, _detail), do: ok
  defp or_error(_, input, detail), do: {:error, git_error(input, detail)}

  defp git_error(input, detail, operation \\ "getDiffFileContents"),
    do: %{
      "_tag" => "GitCommandError",
      "operation" => "review.#{operation}",
      "command" => "git",
      "cwd" => input["cwd"],
      "detail" => detail,
      "message" => "Git command failed (#{input["cwd"]}): #{detail}"
    }

  # A thread's worktree counts as its project, wherever it is; so does anything under
  # a folder that holds the MC's worktrees (`HalC2.WorktreeLocation.roots/0`). Links are resolved on both sides, so a link inside
  # a project cannot lead the review out of it.
  defp within_projects(cwd, operation) do
    cwd = real(cwd)
    roots = HalC2.WorktreeLocation.roots() ++ HalC2.Projects.roots()

    # A resolved cwd under a root as written is under that root; only a root
    # reached through a link needs resolving, and then only when none matched.
    if Enum.any?(roots, &inside?(cwd, Path.expand(&1))) or
         Enum.any?(roots, &inside?(cwd, real(&1))) do
      :ok
    else
      {:error,
       %{
         "_tag" => "VcsRepositoryDetectionError",
         "operation" => "review.#{operation}",
         "cwd" => cwd,
         "detail" => "Review cwd must be inside one of this MC's projects.",
         "message" =>
           "This folder is not part of a project on this machine, so its changes cannot be shown."
       }}
    end
  end

  # A folder that does not exist yet is checked as written.
  defp real(path) do
    case HalC2.Paths.real(path) do
      {:ok, real} -> real
      {:error, _} -> Path.expand(path)
    end
  end

  defp inside?(path, root), do: path == root or String.starts_with?(path, root <> "/")

  defp now, do: DateTime.utc_now() |> DateTime.to_iso8601()
end
