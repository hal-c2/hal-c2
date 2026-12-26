defmodule HalC2.Checkpoint.TurnStart do
  @moduledoc """
  What a turn's diff starts from once git moved the checkout during the turn, so the
  diff shows what the agent did and not what a pull, a merge, a rebase or a branch
  switch brought in (upstream #17161, #36332, #36343).

  The start is the turn's last checkpoint with only the turn's own files taken back to
  how they were, on the branch the agent changed them on. A file is the turn's own when
  it had uncommitted edits at the turn's start or end, or when a commit made in the
  turn, a conflict resolved in one, or a commit that left the branch touched it. HEAD's
  reflog says what each move was, and the branch tips recorded with the checkpoint
  before say which commits were there already; no author and no clock is asked.

  Leaving out an agent's change is worse than showing one it did not make, so anything
  that cannot be told (no reflog, a move git does not name, a git that fails or runs
  out of time) gives no start, and the diff starts at the checkpoint before. One case is
  missed: a commit made in another worktree, pushed and then moved onto here, when no
  local branch has it in its log any more (made on a detached HEAD, or the branch was
  deleted). It reads as one that came from the remote (hal-c2#3976).
  """

  # A checkpoint's one parent holds what this module keeps with it: where HEAD was and
  # the branch tips, for the turn after, and the turn's start when it is not the
  # checkpoint before. Imported checkpoints may have a commit of the user's as their
  # parent, so the names are ones no repository has.
  @state "hal-c2-state"
  @tips "hal-c2-tips"
  @start "hal-c2-turn-start"
  @version "v1"
  @read_ms 1_500
  @start_ms 10_000
  # Past these the turn's start is not worked out: the newest moves of HEAD, the switches
  # between branches (each asks git for a range), and the local branches moved during the
  # turn with the entries of their reflogs.
  @head_entries 2_000
  @max_switches 20
  @max_branches 200
  @branch_entries 20_000
  @max_bytes 64 * 1024 * 1024
  @index_config ~w(-c core.fsmonitor=false -c core.splitIndex=false -c core.longpaths=true)

  @switch ~r/^checkout: moving from (.+) to (.+)$/
  # Moves to a commit that was there already. Reading one of these as a commit the turn
  # made only shows more, so what does not match exactly counts as made.
  @moved ~r/^((merge|pull)\b[^()]*: Fast-forward$|Branch: renamed |reset: moving to |(pull|rebase)\b[^():]*\((start|finish|abort|reset|autostash)\))/
  @made ~r/^(commit|cherry-pick|revert|am|merge|pull|rebase)\b/
  # Commits on top of HEAD: they bring in nothing.
  @on_top ~r/^(commit( \((initial|amend|cherry-pick)\))?|cherry-pick|revert|am): /

  @doc """
  Where HEAD and the branches are now, for `parent/6`; nil when it cannot be told (no
  commit yet, no reflog).
  """
  def read(cwd) do
    sure(@read_ms, fn ->
      head = String.trim(git!(cwd, ~w(rev-parse --verify --quiet HEAD^{commit})))
      log = reflog!(cwd, @head_entries, ["--date=raw", "--format=%H%x09%gd%x09%gs", "HEAD"])

      # A reflog that does not end where HEAD is missed a move.
      if log == [] or not String.starts_with?(hd(log), head <> "\t"), do: throw(:unsure)

      refs =
        for line <- lines(git!(cwd, for_each_ref())),
            [sha, name] = String.split(line, " ", parts: 2),
            do: {sha, name}

      %{head: head, log: log, refs: refs}
    end)
  end

  defp for_each_ref,
    do: ["for-each-ref", "--format=%(objectname) %(refname)", "refs/heads", "refs/remotes"]

  @doc """
  The commit to make the parent of the checkpoint of `tree`, holding `now` (`read/1` from
  before `tree` was staged) and the turn's start; nil without one, when git cannot say.
  `previous` names the checkpoint before, nil for one that ends no turn. `opts` are the
  capture's own for git: its private index, which holds `tree` and is changed here, and
  its private objects, written with the config `durable`.
  """
  def parent(cwd, now, previous, tree, opts, durable)

  def parent(_cwd, nil, _previous, _tree, _opts, _durable), do: nil

  def parent(cwd, now, previous, tree, opts, durable) do
    start = previous && sure(@start_ms, fn -> start(cwd, previous, now, tree, opts) end)

    sure(@read_ms, fn ->
      write = fn args, input ->
        String.trim(git!(cwd, durable ++ args, [input: input] ++ opts))
      end

      blob = fn text -> write.(~w(hash-object -w --stdin), text) end
      tips = now.refs |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> Enum.sort()

      # The tips on their own: most turns find the ones the turn before did.
      entries =
        [
          "100644 blob #{blob.(state(now))}\t#{@state}\0",
          "100644 blob #{blob.(input(tips))}\t#{@tips}\0"
        ] ++ if(start, do: ["040000 tree #{start}\t#{@start}\0"], else: [])

      kept = write.(~w(mktree -z), Enum.join(entries))
      write.(["commit-tree", kept, "-m", "hal-c2 checkpoint state"], "")
    end)
  end

  @doc """
  The tree the diff of the turn `checkpoint` ended starts from, or nil when that is the
  checkpoint before it.
  """
  def tree(cwd, checkpoint) do
    case HalC2.Git.ok(cwd, ["rev-parse", "--verify", "--quiet", "#{checkpoint}^1:#{@start}"]) do
      {:ok, tree} -> String.trim(tree)
      _ -> nil
    end
  end

  defp state(%{head: head, log: [last | _] = log}) do
    # The entry the next turn starts after is named by its line. The same move made twice
    # in one second gives the same line, so how many there were is kept with it.
    same = Enum.count(log, &(&1 == last))
    "#{@version}\nhead #{head}\nmark #{same} #{digest(last)}\n"
  end

  # A line of the reflog has a commit's subject in it, and a checkpoint leaves the machine
  # with its thread (`HalC2.ThreadArchive`), so only the line's hash is kept.
  defp digest(line), do: Base.encode16(:crypto.hash(:sha256, line), case: :lower)

  # What the checkpoint `previous` kept.
  defp before!(cwd, previous) do
    with [@version, "head " <> head, "mark " <> mark] <-
           lines(git!(cwd, ["cat-file", "blob", "#{previous}^1:#{@state}"])),
         [same, digest] <- String.split(mark, " ", parts: 2),
         {same, ""} <- Integer.parse(same) do
      tips = lines(git!(cwd, ["cat-file", "blob", "#{previous}^1:#{@tips}"]))
      %{head: head, mark: {digest, same}, tips: tips}
    else
      _ -> throw(:unsure)
    end
  end

  defp start(cwd, previous, now, tree, opts) do
    before = before!(cwd, previous)

    case moves(before, now) do
      :none -> nil
      moves -> build(cwd, previous, before, now, moves, tree, opts)
    end
  end

  # `fun`'s result, nil when it threw `:unsure`, failed or ran out of time.
  defp sure(ms, fun) do
    ms = Application.get_env(:hal_c2, :checkpoint_turn_start_timeout_ms, ms)

    result =
      HalC2.Git.within(ms, fn ->
        try do
          fun.()
        catch
          :unsure -> nil
        end
      end)

    case result do
      {:ok, found} -> found
      _ -> nil
    end
  end

  # What HEAD did since the checkpoint before, oldest first: the commits `made`, the
  # `switches` between branches, and the `ranges` between them that a reset, a rebase or an
  # amend may have dropped commits from, each with its place in that order. `:none` when
  # git brought in nothing.
  defp moves(before, now) do
    entries =
      for line <- Enum.reverse(since(before.mark, now.log)) do
        [sha, _date, subject] = String.split(line, "\t", parts: 3)
        {sha, subject}
      end

    if Enum.all?(entries, fn {_, subject} -> subject =~ @on_top end) do
      :none
    else
      start = %{at: before.head, from: before.head, seen: [], made: [], switches: [], ranges: []}

      moves =
        entries
        |> Enum.with_index()
        |> Enum.reduce(start, fn {{sha, subject}, place}, moves ->
          %{move(kind(subject), sha, place, moves) | at: sha, seen: [sha | moves.seen]}
        end)
        |> close(length(entries))

      if length(moves.switches) > @max_switches, do: throw(:unsure)
      moves
    end
  end

  # The entries newer than the marked one.
  defp since({digest, same}, log) do
    marked = for {line, at} <- Enum.with_index(log), digest(line) == digest, do: at

    case Enum.at(Enum.reverse(marked), same - 1) do
      nil -> throw(:unsure)
      at -> Enum.take(log, at)
    end
  end

  defp kind(subject) do
    switch = Regex.run(@switch, subject)

    cond do
      # `git checkout -B main origin/main` on main is a reset by another name.
      match?([_, same, same], switch) -> :moved
      switch != nil -> :switch
      subject =~ @moved -> :moved
      subject =~ @made -> :made
      true -> throw(:unsure)
    end
  end

  defp move(:moved, _sha, _place, moves), do: moves
  defp move(:made, sha, place, moves), do: %{moves | made: [{sha, place} | moves.made]}

  defp move(:switch, sha, place, moves) do
    moves = close(moves, place)
    %{moves | from: sha, switches: [{moves.at, sha, place} | moves.switches]}
  end

  # Ends the stretch on one branch at `place`.
  defp close(%{from: same, at: same} = moves, _place), do: moves

  defp close(%{from: from, at: at} = moves, place),
    do: %{moves | ranges: [{from, at, place - 1} | moves.ranges]}

  defp build(cwd, previous, before, now, moves, tree, opts) do
    switches = Enum.reverse(moves.switches)

    commits =
      [previous, before.head, now.head] ++
        Enum.flat_map(switches, fn {from, to, _} -> [from, to] end)

    [previous, head_before, head_now | switched] =
      lines(git!(cwd, ["rev-parse" | Enum.map(commits, &"#{&1}^{tree}")]))

    pairs = [{head_before, previous}, {head_now, tree}, {previous, tree}]
    switched = switched |> Enum.chunk_every(2) |> Enum.map(&List.to_tuple/1)
    # Without the MC's own files: `previous` may be from before checkpoints left them out,
    # and a start that took them over would keep them.
    paths = HalC2.Workspace.own_scope(cwd).all
    [dirty_before, dirty_now, changed | switched] = diffs!(cwd, pairs ++ switched, opts, paths)

    # Each of the turn's own files, with the first place in the turn it was changed.
    own =
      Map.new(dirty_now, fn {path, _} -> {path, length(moves.seen)} end)
      |> earliest(committed(cwd, before, now, moves, opts))
      |> earliest(for {path, _} <- dirty_before, do: {path, -1})

    switched =
      Enum.zip_with(switches, switched, fn {_, _, place}, files -> {place, files} end)

    back =
      for {path, place} <- own,
          entry = entry(path, place, changed, switched),
          do: {path, entry}

    put_back(cwd, back, previous, tree, opts)
  end

  defp earliest(own, more),
    do: Enum.reduce(more, own, fn {path, at}, own -> Map.update(own, path, at, &min(&1, at)) end)

  # A turn's own file as its diff starts: as the last switch that changed it left it, when
  # the turn had not changed it before; as the checkpoint before had it otherwise. nil when
  # the turn left it as that was.
  defp entry(path, place, changed, switched) do
    changes = for {at, %{^path => {_, to}}} <- switched, do: {at, to}

    if changes != [] and Enum.all?(changes, fn {at, _} -> at < place end),
      do: elem(List.last(changes), 1),
      else: with({from, _to} <- changed[path], do: from)
  end

  # The files the turn's commits touched, `{path, place}`: the ones HEAD's log says were
  # made, the ones reached that no remote has or that a local branch's log says were made
  # here, and the ones a branch lost.
  defp committed(cwd, before, now, moves, opts) do
    made = Map.new(moves.made)
    known = Enum.map([before.head | before.tips], &"^#{&1}")
    reached = reached!(cwd, Enum.uniq(moves.seen) ++ known, [])
    others = Enum.reject(reached, &is_map_key(made, &1))

    others =
      if others == [] do
        []
      else
        unpublished = reached!(cwd, others ++ known, ~w(--not --remotes))
        unpublished ++ made_on_branches(cwd, before, now, MapSet.new(others -- unpublished))
      end

    lost =
      for {from, to, place} <- moves.ranges,
          sha <- lines(git!(cwd, ["rev-list", from, "^#{to}"])),
          do: {sha, place}

    commits = made |> earliest(lost) |> earliest(for sha <- others, do: {sha, -1})

    for {sha, paths} <- touched!(cwd, Map.keys(commits), opts),
        path <- paths,
        do: {path, commits[sha]}
  end

  # A tip whose commits are gone since is passed over.
  defp reached!(cwd, revisions, args) do
    git!(cwd, ~w(rev-list --ignore-missing --stdin) ++ args, input: input(revisions)) |> lines()
  end

  # Which of `shas` were made on a local branch that moved during the turn: in another
  # worktree, say, and pushed from there.
  defp made_on_branches(cwd, before, now, shas) do
    tips = MapSet.new(before.tips)
    branches = for {sha, "refs/heads/" <> _ = ref} <- now.refs, sha not in tips, do: ref

    cond do
      MapSet.size(shas) == 0 or branches == [] ->
        []

      length(branches) > @max_branches ->
        throw(:unsure)

      true ->
        log = reflog!(cwd, @branch_entries, ["--format=%H%x09%gs" | branches])
        if length(log) == @branch_entries, do: throw(:unsure)

        for line <- log,
            [sha, subject] = String.split(line, "\t", parts: 2),
            sha in shas,
            subject =~ @made and not (subject =~ @moved),
            uniq: true,
            do: sha
    end
  end

  # What each commit changed. A merge changed what resolving its conflicts did: git
  # merges again, in the capture's private objects, and compares.
  defp touched!(_cwd, [], _opts), do: []

  defp touched!(cwd, shas, opts) do
    out =
      git!(
        cwd,
        ~w(-c log.showSignature=false -c log.showRoot=true -c diff.relative=false log
           --no-walk=unsorted --stdin --raw -z --no-renames --ignore-submodules=none
           --diff-merges=remerge) ++ ["--format=commit %H %P"],
        [input: input(shas)] ++ opts
      )

    touched = out |> String.split(<<0>>) |> touched([])
    if length(touched) != length(shas), do: throw(:unsure)
    touched
  end

  defp touched([], acc), do: acc
  defp touched([""], acc), do: acc
  defp touched(["\n" <> rest | more], acc), do: touched([rest | more], acc)

  defp touched(["commit " <> shas | rest], acc) do
    case String.split(shas) do
      # git does not merge more than two parents again.
      [_, _, _, _ | _] -> throw(:unsure)
      [sha | _] -> touched(rest, [{sha, []} | acc])
    end
  end

  defp touched([":" <> _, path | rest], [{sha, paths} | acc]),
    do: touched(rest, [{sha, [path | paths]} | acc])

  defp touched(_other, _acc), do: throw(:unsure)

  # The files that differ between the two trees of each pair, `%{path => {from, to}}`,
  # each side as `{mode, object}` (a mode of zeros for no file); of all the files, or the
  # ones the pathspecs `paths` name.
  defp diffs!(cwd, pairs, opts, paths \\ []) do
    out =
      git!(
        cwd,
        ~w(-c diff.relative=false diff-tree --stdin -r -z --raw --no-abbrev --no-renames --ignore-submodules=none --) ++
          paths,
        [input: input(for {from, to} <- pairs, do: "#{from} #{to}")] ++ opts
      )

    found = sections(out, [])
    if length(found) != length(pairs), do: throw(:unsure)
    found
  end

  # Each pair's header ends with a newline, each name with a NUL.
  defp sections("", acc), do: Enum.reverse(acc)

  defp sections(":" <> record, [files | acc]) do
    [meta, path, rest] = :binary.split(record, <<0>>) |> then(&split_path/1)
    [from_mode, to_mode, from, to, _status] = String.split(meta, " ")
    sections(rest, [Map.put(files, path, {{from_mode, from}, {to_mode, to}}) | acc])
  end

  defp sections(out, acc) do
    [_header, rest] = :binary.split(out, "\n")
    sections(rest, [%{} | acc])
  end

  defp split_path([meta, rest]), do: [meta | :binary.split(rest, <<0>>)]

  # `tree` with the files of `back` as they were, or nil when that is `previous`.
  defp put_back(cwd, back, previous, tree, opts) do
    {gone, there} = Enum.split_with(back, fn {_, {mode, _}} -> mode == "000000" end)
    # The files to remove first: one may stand where a folder of another goes.
    entries = for {path, {mode, sha}} <- gone ++ there, do: "#{mode} #{sha}\t#{path}\0"
    args = @index_config ++ ~w(update-index -z --replace --index-info)
    if entries != [], do: git!(cwd, args, [input: Enum.join(entries)] ++ opts)
    built = String.trim(git!(cwd, @index_config ++ ["write-tree"], opts))

    if built != previous do
      # A file put where the folder of another is takes that one away: of the files put
      # back, or of the rest, which must be as `tree` has them.
      back = Map.new(back)
      files = MapSet.new(there, &elem(&1, 0))
      [found] = diffs!(cwd, [{built, tree}], opts)

      if Enum.any?(files, &(not MapSet.disjoint?(folders(&1), files))) or
           Enum.any?(found, fn {path, {from, _}} -> back[path] != from end),
         do: throw(:unsure)

      built
    end
  end

  defp folders(path) do
    for {at, _} <- :binary.matches(path, "/"), into: MapSet.new(), do: binary_part(path, 0, at)
  end

  defp reflog!(cwd, count, args),
    do: lines(git!(cwd, ~w(-c log.showSignature=false log -g -n #{count}) ++ args))

  # What git printed, all of it; anything else is not to be told from.
  defp git!(cwd, args, opts \\ []) do
    case HalC2.Git.run(cwd, args, [max_bytes: @max_bytes] ++ opts) do
      {:ok, %{status: 0, out: out, truncated: false}} -> out
      _ -> throw(:unsure)
    end
  end

  defp lines(out), do: String.split(out, "\n", trim: true)
  defp input(lines), do: Enum.map_join(lines, &"#{&1}\n")
end
