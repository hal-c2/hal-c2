defmodule HalC2.Checkpoint do
  @moduledoc """
  Workspace checkpoints: a hidden git commit per finished run, under
  `refs/hal-c2/orchestration-v2/checkpoints/…`, so a client can diff what each turn changed.

  A thread has one root checkpoint scope. Ordinal 0 of the scope is the workspace
  before the first run; ordinal `n` is the workspace after run `n`. Scope ids,
  checkpoint ids, and refs are the ones earlier installs derived, so threads imported
  from them keep their diffs.

  Captures stage the whole worktree into a private index next to the repository's
  own, so the user's staging area is never touched. `HalC2.Checkpoint.IndexFiles`
  names those indexes, and the folders captures write objects to, and removes the ones
  a killed MC left.

  A turn's diff leaves out what git brought into the checkout during it
  (`HalC2.Checkpoint.TurnStart`); the checkpoint itself is the whole workspace but
  untracked build caches and very large files (`HalC2.Checkpoint.LeftOut`).
  """

  alias HalC2.Checkpoint.IndexFiles
  alias HalC2.Checkpoint.LeftOut
  alias HalC2.Checkpoint.TurnStart
  alias HalC2.Orchestration.Entities
  alias HalC2.Workspace

  @refs_prefix "refs/hal-c2/orchestration-v2/checkpoints"
  # Checkpoints written under the earlier `t3` ref prefix; recorded refs name them directly.
  @legacy_refs_prefix "refs/t3/orchestration-v2/checkpoints"
  @diff_max_bytes 10_000_000
  # Staging a workspace that holds a repository with no commit yet fails; naming
  # those repositories and staging again recovers it, within limits: past them the
  # capture fails instead of spending unbounded work on probing.
  @recovery_max_candidates 64
  @recovery_timeout_ms 5_000
  # The names of a workspace's untracked or tracked files; cut short they would read
  # as files that are not there.
  @listing_max_bytes 512 * 1024 * 1024
  # Upstream #34849: a slow baseline held every prompt up for 30 seconds.
  @baseline_timeout_ms 5_000
  @identity [
    {"GIT_AUTHOR_NAME", "HAL-C2"},
    {"GIT_AUTHOR_EMAIL", "hal-c2@users.noreply.github.com"},
    {"GIT_COMMITTER_NAME", "HAL-C2"},
    {"GIT_COMMITTER_EMAIL", "hal-c2@users.noreply.github.com"}
  ]
  # Flush objects and refs before publishing them; an unclean restart must not leave
  # empty ref files that break every later fetch.
  @durable ~w(-c core.fsync=objects,reference -c core.fsyncMethod=fsync)
  # The private index is the capture's own: a split index stays the repository's
  # (writing ours must not expire its shared index files), a `core.safecrlf`
  # refusal must not cost the turn its checkpoint, and long paths work on
  # Windows whatever the user's setting.
  @index_config ~w(-c core.fsmonitor=false -c sparse.expectFilesOutsideOfPatterns=false
                   -c core.splitIndex=false -c core.safecrlf=false -c core.longpaths=true)
  # A restore's private index: like the capture's, a split index stays the
  # repository's, and long paths work on Windows whatever the user's setting.
  @private_index ~w(-c core.fsmonitor=false -c core.splitIndex=false -c core.longpaths=true)

  # A turn's list of files and its patch are the same diff, whatever the user's git
  # config says. `diff.suppressBlankEmpty` would write blank context lines empty, which
  # readers of the patch drop, misnumbering what follows; `diff.relative` leaves out what
  # is outside the project's folder; `core.quotePath` writes `é` as two octal numbers.
  @diff ~w(-c diff.suppressBlankEmpty=false -c diff.relative=false -c diff.renames=true
           -c core.quotePath=false diff --no-color --no-ext-diff --no-textconv --submodule=short
           --ignore-submodules=none)

  @doc "The id of a thread's root checkpoint scope."
  def scope_id(thread_id), do: "checkpoint-scope:thread:#{uri(thread_id)}:name:root"

  @doc "The id of the checkpoint at `ordinal` in a scope."
  def checkpoint_id(scope_id, ordinal), do: "checkpoint:scope:#{uri(scope_id)}:name:#{ordinal}"

  @doc "The git ref holding the checkpoint at `ordinal` in a scope."
  def ref(scope_id, ordinal), do: "#{@refs_prefix}/#{scope_key(scope_id)}/ordinal/#{ordinal}"

  defp uri(part), do: URI.encode(part, &URI.char_unreserved?/1)

  @doc "A new root scope entity (`OrchestrationV2CheckpointScope`) for a thread."
  def scope(thread_id, run_id, node_id, provider_thread_id, cwd, at) do
    %{
      "id" => scope_id(thread_id),
      "threadId" => thread_id,
      "runId" => run_id,
      "nodeId" => node_id,
      "parentScopeId" => nil,
      "providerThreadId" => provider_thread_id,
      "kind" => "root_run",
      "ordinalWithinParent" => 0,
      "advancesAppRunCount" => true,
      "cwd" => cwd,
      "createdAt" => at
    }
  end

  @doc """
  Captures the workspace before run `ordinal + 1` unless that checkpoint exists, so
  the run's diff has a starting point. Failures are logged; the run goes ahead. A
  baseline still capturing after 5 seconds (`:checkpoint_baseline_timeout_ms`) is
  stopped where it stands, its guard saying so (`guarded/4`), and the run goes ahead
  without it.
  """
  def baseline(cwd, scope_id, ordinal) do
    ref = ref(scope_id, ordinal)

    result =
      HalC2.Git.within(baseline_timeout_ms(), fn ->
        with :repo <- workspace(cwd),
             nil <- existing(cwd, ref),
             do: capture_turn(cwd, ref, nil) |> ok(),
             else: (_ -> :ok)
      end)

    unless result == {:ok, :ok} do
      require Logger
      Logger.warning("checkpoint baseline failed in #{cwd}: #{baseline_failure(result)}")
    end

    :ok
  end

  @doc "How long a baseline capture may take (`baseline/3`) before it is given up."
  def baseline_timeout_ms,
    do: Application.get_env(:hal_c2, :checkpoint_baseline_timeout_ms, @baseline_timeout_ms)

  defp baseline_failure(:timeout), do: "gave up after #{baseline_timeout_ms()} ms"
  defp baseline_failure({:ok, {:error, reason}}), do: inspect(reason)
  defp baseline_failure({:exit, reason}), do: inspect(reason)

  @doc """
  Captures the workspace after run `ordinal` and returns its checkpoint entity
  (`OrchestrationV2Checkpoint`), with the files changed since the previous one.
  """
  def capture_run(cwd, scope_id, ordinal, run_id, node_id, thread_id, at) do
    ref = ref(scope_id, ordinal)

    {status, files, left, failure} =
      case bounded(:worktree, fn -> captured_run(cwd, scope_id, ordinal, ref) end) do
        {:ok, captured} -> captured
        {:error, reason} -> capture_failed(cwd, ref, reason)
      end

    checkpoint = %{
      "id" => checkpoint_id(scope_id, ordinal),
      "threadId" => thread_id,
      "scopeId" => scope_id,
      "runId" => run_id,
      "nodeId" => node_id,
      "parentCheckpointId" => if(ordinal > 0, do: checkpoint_id(scope_id, ordinal - 1)),
      "ordinalWithinScope" => ordinal,
      "appRunOrdinal" => ordinal,
      "ref" => ref,
      "status" => status,
      "files" => files,
      "capturedAt" => at || Entities.now()
    }

    checkpoint = Map.merge(checkpoint, LeftOut.fields(left))

    # Why the capture failed, for the thread to say; no field of the entity.
    if failure, do: Map.put(checkpoint, "failure", failure), else: checkpoint
  end

  defp captured_run(cwd, scope_id, ordinal, ref) do
    case workspace(cwd) do
      :none ->
        {"missing", [], [], nil}

      {:error, reason} ->
        capture_failed(cwd, ref, reason)

      :repo ->
        previous = existing(cwd, ref(scope_id, max(ordinal - 1, 0)))

        case capture_turn(cwd, ref, previous) do
          {:ok, left} -> {"ready", changed_files(cwd, previous, ref), left, nil}
          # A workspace its repository ignores, holding nothing tracked, has
          # nothing to capture: missing, not an error.
          {:error, :ignored_workspace} -> {"missing", [], [], nil}
          {:error, reason} -> capture_failed(cwd, ref, reason)
        end
    end
  end

  # Runs `fun` with every git in it that names no limit of its own given a checkout's
  # (`HalC2.Vcs.worktree_timeout/0`: a capture stages, a restore writes and a turn's
  # diff reads the whole workspace, through its filters) or git status's
  # (`HalC2.Vcs.status_timeout/0`: reading and deleting refs), as `HalC2.Git.bounded/2`
  # does: one that hangs ends `fun`, `{:error, "git <command> timed out after <ms> ms"}`.
  defp bounded(:worktree, fun), do: HalC2.Git.bounded(HalC2.Vcs.worktree_timeout(), fun)
  defp bounded(:status, fun), do: HalC2.Git.bounded(HalC2.Vcs.status_timeout(), fun)

  # The files changed since the previous checkpoint. A summary that cannot be
  # worked out leaves the checkpoint ready with none listed: the capture itself
  # is what a rewind needs.
  defp changed_files(_cwd, nil, _ref), do: []

  defp changed_files(cwd, previous, ref) do
    start = turn_start(cwd, previous, ref)

    with {:ok, scope} <- diff_scope(cwd, start, ref),
         {:ok, numstat} <-
           git(cwd, @diff ++ ~w(--numstat -z) ++ [start, "#{ref}^{tree}", "--" | scope]) do
      numstat_files(numstat)
    else
      _ -> []
    end
  end

  # What the diff of the turn that ended at `ref` starts from, its list of files and its
  # patch alike: the checkpoint before it, less what git brought in.
  defp turn_start(cwd, previous, ref),
    do: TurnStart.tree(cwd, ref) || "#{previous}^{tree}"

  # The pathspecs of a diff from the tree `start` to the checkpoint at `ref`: the
  # workspace without this MC's own files, and without the files `ref` lacks only because
  # it left them out, which nobody deleted. (A tracked file deleted from inside a build
  # cache reads the same, and is not shown either.)
  defp diff_scope(cwd, start, ref) do
    all = Workspace.own_scope(cwd).all

    with [_ | _] = left <- left_out_of(cwd, ref),
         {:ok, out} <-
           whole(cwd, ~w(diff-tree -r --no-renames --name-status -z) ++ [start, "#{ref}^{tree}"]) do
      left_out? = LeftOut.matcher(left)

      {gone, changed} =
        out
        |> names_listed()
        |> Enum.chunk_every(2)
        |> Enum.split_with(fn [status, path] -> status == "D" and left_out?.(path) end)

      hidden = LeftOut.exclusions(paths(gone), paths(changed))
      {:ok, if(hidden != [] and all == [], do: [":(top)" | hidden], else: all ++ hidden)}
    else
      [] -> {:ok, all}
      error -> error
    end
  end

  defp paths(changes), do: for([_status, path] <- changes, do: path)

  # What the checkpoint at `ref` left out, as its commit records it.
  defp left_out_of(cwd, ref) do
    case git(cwd, ["cat-file", "commit", ref]) do
      {:ok, commit} -> LeftOut.parse(commit)
      _ -> []
    end
  end

  @doc "What the checkpoint at `ref` left out (`HalC2.Checkpoint.LeftOut`), none when it cannot be read."
  def left_out(cwd, ref) do
    case bounded(:status, fn -> left_out_of(cwd, resolved(cwd, ref)) end) do
      {:ok, entries} -> entries
      {:error, _reason} -> []
    end
  end

  @doc """
  The submodules that the checkpoint at `ref` has at another commit than `commit` does, or
  that `commit` does not have: those with edits, commits of their own, or added since. None
  when git cannot say.
  """
  def submodules_since(cwd, ref, commit) do
    changes = fn ->
      whole(cwd, ~w(diff-tree -r -z --no-renames) ++ [commit, resolved(cwd, ref)])
    end

    case bounded(:status, changes) do
      {:ok, {:ok, out}} ->
        for [change, name] <- out |> names_listed() |> Enum.chunk_every(2),
            change =~ ~r/^:\d+ 160000 /,
            do: name

      _ ->
        []
    end
  end

  # A listing of names git gives whole, or an error.
  defp whole(cwd, args, opts \\ []) do
    case HalC2.Git.run(cwd, args, [max_bytes: @listing_max_bytes] ++ opts) do
      {:ok, %{truncated: true}} -> {:error, "git listed too many files to take in"}
      {:ok, %{status: 0, out: out}} -> {:ok, out}
      {:ok, %{status: status, err: err}} -> {:error, {status, String.trim(err)}}
      error -> error
    end
  end

  defp names_listed(out), do: String.split(out, <<0>>, trim: true)

  defp capture_failed(cwd, ref, reason) do
    require Logger
    Logger.warning("checkpoint capture failed in #{cwd} for #{ref}: #{inspect(reason)}")
    {"error", [], [], failure_message(reason)}
  end

  @doc "Why a capture or restore failed (its `{:error, reason}`), in words."
  def failure_message({_status, err}) when is_binary(err) and err != "", do: err
  def failure_message(reason) when is_binary(reason), do: reason
  def failure_message(reason), do: inspect(reason)

  # What `cwd` is to git: `:repo`, `:none` (nil, not there, or in no repository), or
  # `{:error, err}` when git fails otherwise (a config it cannot read, a repository
  # it does not trust), which must not read as having no repository: the turn's
  # changes would go unrecorded without a word.
  defp workspace(cwd) do
    if cwd != nil and File.dir?(cwd) do
      case HalC2.Git.run(cwd, ~w(rev-parse --is-inside-work-tree)) do
        {:ok, %{status: 0, out: "true\n"}} -> :repo
        {:ok, %{status: 0}} -> :none
        {:ok, %{err: err}} -> if err =~ "not a git repository", do: :none, else: {:error, err}
        {:error, reason} -> {:error, reason}
      end
    else
      :none
    end
  end

  @doc """
  The checkpoints of the baselines before run `ordinal` (the workspace before the
  thread's first run and just before this one), recorded when
  the run completes: ready when `baseline/3` captured them, missing otherwise. They
  belong to no run; rewinding to before the first run names ordinal 0.
  """
  def baselines(cwd, scope_id, ordinal, node_id, thread_id, at) do
    ordinals = Enum.uniq([0, max(ordinal - 1, 0)])

    # Git past its limit cannot tell whether the baselines were taken, as git failing.
    {workspace, found} =
      case bounded(:status, fn ->
             workspace = workspace(cwd)

             {workspace,
              for n <- ordinals, into: %{} do
                found = workspace == :repo && existing(cwd, ref(scope_id, n))
                {n, found && {found, left_out_of(cwd, found)}}
              end}
           end) do
        {:ok, read} -> read
        {:error, reason} -> {{:error, reason}, %{}}
      end

    for n <- ordinals do
      {found, left} = found[n] || {nil, []}

      %{
        "id" => checkpoint_id(scope_id, n),
        "threadId" => thread_id,
        "scopeId" => scope_id,
        "runId" => nil,
        "nodeId" => node_id,
        "parentCheckpointId" => nil,
        "ordinalWithinScope" => n,
        "appRunOrdinal" => nil,
        "ref" => found || ref(scope_id, n),
        "status" =>
          cond do
            found -> "ready"
            # Git failed: whether the baseline was taken cannot be told.
            match?({:error, _}, workspace) -> "error"
            true -> "missing"
          end,
        "files" => [],
        "capturedAt" => at
      }
      |> Map.merge(LeftOut.fields(left))
    end
  end

  @doc """
  The patch between two turn counts of a thread (`orchestration.getTurnDiff`): turn 0
  is the workspace before the first run. `state` is the thread's `HalC2.StreamState`.
  """
  def turn_diff(state, thread_id, from, to, ignore_whitespace \\ true)

  def turn_diff(_state, thread_id, same, same, _ignore_whitespace),
    do: {:ok, diff_result(thread_id, same, same, "")}

  def turn_diff(state, thread_id, from, to, ignore_whitespace) do
    # A git that hangs names itself ("git rev-parse timed out after …"): it may not be the diff.
    case bounded(:worktree, fn -> diff_turns(state, thread_id, from, to, ignore_whitespace) end) do
      {:ok, diffed} -> diffed
      {:error, reason} -> {:error, reason}
    end
  end

  defp diff_turns(state, thread_id, from, to, ignore_whitespace) do
    completed =
      for run <- HalC2.StreamState.list(state, "run"),
          run["status"] == "completed",
          into: MapSet.new(),
          do: run["id"]

    # Turn counts name the completed runs still standing, in order: a run that
    # was rewound no longer counts, so the run after a rewind takes the number
    # the rewound run held.
    ready =
      state
      |> HalC2.StreamState.list("checkpoint")
      |> Enum.filter(
        &(&1["status"] == "ready" and is_integer(&1["appRunOrdinal"]) and
            MapSet.member?(completed, &1["runId"]))
      )
      |> Enum.sort_by(& &1["appRunOrdinal"])
      |> Enum.with_index(1)
      |> Map.new(fn {checkpoint, turn} -> {turn, checkpoint} end)

    scopes = HalC2.StreamState.get(state, "checkpoint-scope")

    with {:to, %{} = to_checkpoint} <- {:to, ready[to]},
         {:scope, %{"cwd" => cwd}} <- {:scope, scopes[to_checkpoint["scopeId"]]},
         to_ref = resolved(cwd, to_checkpoint["ref"]),
         previous = if(to - from == 1, do: previous_ref(state, cwd, to_checkpoint)),
         {:from, from_ref} when is_binary(from_ref) <-
           {:from,
            previous ||
              if(from == 0,
                do: start_ref(state, cwd),
                else: ready[from] && resolved(cwd, ready[from]["ref"])
              )},
         # A diff over several turns is everything between them, as a restore sees it.
         start = if(previous, do: turn_start(cwd, previous, to_ref), else: "#{from_ref}^{tree}"),
         {:ok, scope} <- diff_scope(cwd, start, to_ref),
         {:ok, diff} <-
           diff_git(
             cwd,
             # A checkpoint from before they were left out may hold the MC's files.
             @diff ++
               ~w(--patch --src-prefix=a/ --dst-prefix=b/) ++
               if(ignore_whitespace, do: ["--ignore-all-space"], else: []) ++
               [start, "#{to_ref}^{tree}", "--" | scope],
             max_bytes: @diff_max_bytes
           ) do
      {:ok, diff_result(thread_id, from, to, diff)}
    else
      {:to, nil} -> {:error, "turn #{to} has no checkpoint"}
      {:scope, _} -> {:error, "the checkpoint's workspace is unknown"}
      {:from, _} -> {:error, "turn #{from} has no checkpoint"}
      {:error, :too_large} -> {:error, "the diff is larger than #{@diff_max_bytes} bytes"}
      {:error, reason} -> {:error, "git diff failed: #{inspect(reason)}"}
    end
  end

  # One turn's own diff starts where its run did: the ready checkpoint just before it
  # in its scope. That is the previous turn's, unless a run the user stopped (or a
  # baseline taken after it) came between, whose changes are not this turn's.
  defp previous_ref(state, cwd, %{"scopeId" => scope, "ordinalWithinScope" => n})
       when is_integer(n) and n > 0 do
    case HalC2.StreamState.get(state, "checkpoint")[checkpoint_id(scope, n - 1)] do
      %{"status" => "ready", "ref" => ref} -> existing(cwd, ref)
      _ -> nil
    end
  end

  defp previous_ref(_state, _cwd, _checkpoint), do: nil

  # A patch past the cap fails the request rather than sending a cut-off patch.
  defp diff_git(cwd, args, opts) do
    case HalC2.Git.run(cwd, args, opts) do
      {:ok, %{truncated: true}} -> {:error, :too_large}
      {:ok, %{status: 0, out: out}} -> {:ok, out}
      {:ok, %{status: status, err: err}} -> {:error, {status, String.trim(err)}}
      error -> error
    end
  end

  # The workspace before the thread's first run: ordinal 0 of its first root scope.
  # A fork holds its source's scope before its own, whose ordinal 0 was never taken.
  defp start_ref(state, cwd) do
    state
    |> HalC2.StreamState.list("checkpoint-scope")
    |> Enum.filter(&(&1["kind"] == "root_run"))
    |> Enum.find_value(&existing(cwd, ref(&1["id"], 0)))
  end

  # A derived checkpoint ref as it exists in `cwd`, taken before the rename or since.
  # Checkpoints written before the rename live under `refs/t3/…`; reads of a
  # `refs/hal-c2/…` ref fall back to that namespace, writes only use the new one.
  defp existing(cwd, ref) do
    Enum.find([ref, legacy_ref(ref)], &ref_commit?(cwd, &1))
  end

  # The ref as it can be read in `cwd`: the old namespace's when only it exists.
  defp resolved(cwd, ref), do: existing(cwd, ref) || ref

  defp legacy_ref(ref),
    do: String.replace_prefix(ref, @refs_prefix <> "/", @legacy_refs_prefix <> "/")

  defp ref_commit?(cwd, ref),
    do: match?({:ok, _}, git(cwd, ["rev-parse", "--verify", "--quiet", "#{ref}^{commit}"]))

  defp diff_result(thread_id, from, to, diff),
    do: %{"threadId" => thread_id, "fromTurnCount" => from, "toTurnCount" => to, "diff" => diff}

  @doc """
  Puts the worktree back to the checkpoint at `ref`: tracked files as captured,
  files the checkpoint lacks removed (ignored ones kept). The user's index and
  HEAD are never written: git stages the checkpoint in a private copy of the
  index, so a restore stopped at any point leaves nothing of it staged, as one whose
  git runs past a checkout's limit is (an error naming the git).

  What the checkpoint left out, and what one taken now would leave out, stays as it is
  (`HalC2.Checkpoint.LeftOut`); `restore_keeping/2` says what that was. So does a git
  repository the checkpoint does not have; one in the way of its files refuses the restore.
  """
  def restore(cwd, ref), do: with({:ok, _kept} <- restore_keeping(cwd, ref), do: :ok)

  @doc """
  `restore/2` in a checkout whose files were just written from the commit `over` (a rewind
  undone, a new worktree): a git folder with no file but those of `over` is one that write
  made, and gives way as other files do.
  """
  def restore_over(cwd, ref, over),
    do: with({:ok, _kept} <- restore_keeping(cwd, ref, [], over), do: :ok)

  @doc "`restore/2`, answering `{:ok, entries}`: what it left as it was (`HalC2.Checkpoint.LeftOut`)."
  def restore_keeping(cwd, ref), do: restore_keeping(cwd, ref, [], nil)

  # `left` is what the checkpoint of the repository around this one says was left out here.
  defp restore_keeping(cwd, ref, left, over) do
    with {:ok, restored} <- bounded(:worktree, fn -> restore_ref(cwd, ref, left, over) end),
         do: restored
  end

  @doc """
  Whether `restore/2` would start on the checkpoint at `ref`, or the error it would give
  before touching a file: no repository, no such checkpoint, another git process
  holding the index, or a git repository or the MC's own files in its way.
  """
  def restorable(cwd, ref) do
    checked = fn ->
      ref = resolved(cwd, ref)
      with {:ok, commit, _, _} <- start(cwd, ref), do: nothing_lost(cwd, commit, ref, nil, cwd)
    end

    with {:ok, found} <- bounded(:worktree, checked), do: found
  end

  # The commit of a checkpoint about to be restored, the user's index, and the
  # repository's object directory.
  defp start(cwd, ref) do
    with {:ok, commit} <- git(cwd, ["rev-parse", "--verify", "--quiet", "#{ref}^{commit}"]),
         {:ok, [objects, real]} <- git_paths(cwd, ~w(--git-path objects), ~w(--git-path index)),
         :ok <- index_unlocked(real),
         do: {:ok, String.trim(commit), real, Path.expand(objects, cwd)}
  end

  # Two paths of the repository at `cwd` from one git, which repeats an argument it does not
  # know as it is: a path can hold a newline, so a line of its own tells them apart.
  defp git_paths(cwd, first, second) do
    between = "--hal-c2-next"

    with {:ok, out} <-
           git(cwd, ~w(rev-parse --path-format=absolute) ++ first ++ [between | second]),
         do: {:ok, out |> String.trim_trailing("\n") |> String.split("\n#{between}\n")}
  end

  defp restore_ref(cwd, ref, left, over) do
    ref = resolved(cwd, ref)

    with {:ok, commit, real, objects} <- start(cwd, ref) do
      dir = Path.dirname(real)
      index = Path.join(dir, "hal-c2-restore-index-#{IndexFiles.id()}")
      IndexFiles.sweep(dir, objects)

      # A turn starting in this checkout waits while the files change, and while the
      # guard stops the git a killed caller left writing them.
      guarded(:restore, index, nil, fn guard ->
        HalC2.Checkpoint.Restores.hold(
          cwd,
          fn ->
            with :ok <- copy_index(real, index) do
              opts = [env: [{"GIT_INDEX_FILE", index}], stop_children: {__MODULE__, index}]
              restore_through(cwd, commit, ref, left ++ left_out_of(cwd, commit), over, opts)
            end
          end,
          guard
        )
      end)
    end
  end

  # The steps of `restore/2` against the private index `env` names. The copy keeps
  # the user's sparse and skip-worktree flags, so a sparse checkout's exclusions
  # stay out of the worktree; a repository with no commit or index yet starts
  # from an empty one. Each populated submodule the capture took (its own `ref`)
  # is put back the same way. `left` is what the checkpoint left out, `over` what
  # `restore_over/3` says.
  defp restore_through(cwd, commit, ref, left, over, opts) do
    with :ok <- nothing_lost(cwd, commit, ref, over, cwd),
         {:ok, top, prefix} <- place(cwd),
         head = with_head(cwd),
         {:ok, untracked} <- untracked(cwd, opts, head),
         {:ok, now, then} <- tracked(cwd, commit, head, opts),
         left_now = LeftOut.present(left, top),
         found = LeftOut.find(top, prefix, untracked),
         written = written(cwd, [over], :data),
         # Found before the restore too, which may take away the files that tell one: those
         # git tracks now among them, in a folder whose others it may ignore.
         going = MapSet.difference(now, then),
         goes? = &(written.(&1) or tracked_whole?(top, prefix <> &1, now)),
         stay =
           left_now ++
             git_folders(top, prefix, untracked, written) ++
             git_folders(top, prefix, going, goes?),
         kept = kept(now, then, stay, found),
         made = repositories_made(top, prefix, then),
         {:ok, tracked} <-
           git(
             cwd,
             @private_index ++
               ["ls-files", "--cached", "--with-tree=#{commit}", "-z", "--" | here(cwd) ++ kept],
             opts
           ),
         # An empty index and checkpoint have nothing for the pathspec to match.
         {:ok, _} <-
           if(tracked == "", do: {:ok, ""}, else: restore_tracked(cwd, commit, kept, opts)),
         {:ok, below} <- restore_submodules(cwd, commit, ref, left, over),
         # Restoring away the last tracked file can remove a nested workspace directory.
         :ok <- File.mkdir_p(cwd),
         # The checkpoint's own files are there by now, whole repositories of it too.
         written = written(cwd, [over, commit], :data),
         :ok <- clean(cwd, top, prefix, stay, &(&1 in made or written.(&1)), opts),
         # Cleaning an emptied workspace can take the folder itself with it.
         :ok <- File.mkdir_p(cwd) do
      {:ok, Enum.uniq_by(left_now ++ found ++ below, &elem(&1, 1)) |> Enum.sort_by(&elem(&1, 1))}
    end
  end

  # The pathspecs keeping git from the files a restore must not touch (`LeftOut`). Of
  # those the checkpoint or the user's repository tracks: the ones in the way of an
  # untracked file or cache no checkpoint would hold (`found`), the untracked ones in such
  # a cache, and the ones tracked since in what the checkpoint left out or lacks (`left`).
  defp kept(_now, _then, [], []), do: []

  defp kept(now, then, left, found) do
    {caches, large} = Enum.split_with(found, &match?({:cache, _}, &1))
    large? = LeftOut.matcher(large)
    cached? = LeftOut.matcher(caches)
    left? = LeftOut.matcher(left)

    above =
      for {_, path} <- found, folder <- LeftOut.above(path), into: MapSet.new(), do: folder

    {kept, restored} =
      now
      |> MapSet.union(then)
      |> Enum.split_with(fn path ->
        path in above or large?.(path) or (path not in now and cached?.(path)) or
          (path not in then and left?.(path))
      end)

    LeftOut.exclusions(kept, restored)
  end

  # The files of the workspace the user's index or HEAD tracks (`head`, what `with_head/1`
  # says), and those of the checkpoint.
  defp tracked(cwd, commit, head, opts) do
    list = ~w(ls-files --cached --full-name -z)

    with {:ok, now} <- whole(cwd, @private_index ++ list ++ head ++ ["--", "."], opts),
         {:ok, then} <-
           whole(cwd, ["ls-tree", "-r", "-z", "--name-only", "--full-name", commit, "--", "."]),
         do: {:ok, MapSet.new(names_listed(now)), MapSet.new(names_listed(then))}
  end

  # The files under the workspace git neither tracks, in the index `opts` names, nor ignores.
  defp untracked(cwd, opts, also \\ []) do
    args = ~w(ls-files --others --exclude-standard --full-name -z) ++ also ++ ["--" | here(cwd)]
    with {:ok, out} <- whole(cwd, @private_index ++ args, opts), do: {:ok, names_listed(out)}
  end

  # An option for `ls-files` to count HEAD's files as tracked, those unstaged too; none
  # before the first commit.
  defp with_head(cwd), do: if(named(cwd, "HEAD^{commit}"), do: ["--with-tree=HEAD"], else: [])

  # The top of the repository `cwd` is in, and `cwd` from there: `""`, or ending in `/`.
  defp place(cwd) do
    if File.exists?(Path.join(cwd, ".git")) do
      {:ok, cwd, ""}
    else
      with {:ok, [top, prefix]} <- git_paths(cwd, ~w(--show-toplevel), ~w(--show-prefix)),
           do: {:ok, top, prefix}
    end
  end

  # Everything in the workspace but the MC's own files (`HalC2.Workspace.git_scope/1`):
  # a capture stores none of them, and a restore leaves the live ones as they are.
  defp here(cwd), do: ["." | Workspace.git_scope(cwd).exclude]

  # Refuses a restore that would delete what it cannot bring back, in the checkout or in a
  # submodule restored with it (`restore_submodules/3`): all of it is asked before the first
  # file is written, as a submodule refused later would leave half a restore. The error
  # names a repository from `workspace`.
  defp nothing_lost(cwd, commit, ref, over, workspace) do
    with :ok <- mc_kept(cwd, commit),
         :ok <- repositories_kept(cwd, commit, over, workspace),
         {:ok, subs} <- recorded_submodules(cwd, [commit]) do
      Enum.find_value(subs, :ok, fn {_name, sub} ->
        found = existing(sub, ref)
        kept = if found, do: nothing_lost(sub, found, ref, over, workspace), else: :ok
        if kept != :ok, do: kept
      end)
    end
  end

  # A checkpoint with a file or link where a folder with a git repository in it now is: git
  # would remove the folder, ignored or not, to write that. `git ls-files --killed` misses a
  # repository the index links to and one deeper in the folder, so each file is looked at.
  # One where a bare repository above it keeps its own data is as bad: git would write over
  # that, a folder of it too, and what is left is no repository.
  defp repositories_kept(cwd, commit, over, workspace) do
    with {:ok, out} <- whole(cwd, ["ls-tree", "-r", "-z", commit, "--", "."]) do
      entries = entries_listed(out)
      written = written(cwd, [over], :whole)

      look = %{
        cwd: cwd,
        over: over,
        entries: Map.new(entries, fn {name, mode, id} -> {name, {mode, id}} end),
        written?: &written.(String.replace_prefix(&1, cwd <> "/", "")),
        until: late_at()
      }

      entries
      |> Enum.reduce_while(%{"." => {:folder, []}}, fn {name, mode, id}, seen ->
        {above, seen} = above(Path.dirname(name), seen, look)

        case in_place_of(name, {mode, id}, above, look) do
          :none -> {:cont, seen}
          found -> {:halt, {:found, found, name}}
        end
      end)
      |> case do
        {:found, found, name} ->
          in_the_way(found, Path.relative_to(cwd <> "/" <> name, workspace), workspace, over)

        _seen ->
          if late?(look.until), do: in_the_way({:error, :late}, nil, workspace, over), else: :ok
      end
    end
  end

  # What restoring the checkpoint's entry at `name` would delete or write over: the
  # repository in the folder that is there now (`{:ok, repository}`), or the one a folder
  # above keeps its data in there (`{:part, repository}`); `:none`, or why that cannot be
  # told. `above` is what `above/3` says of its folder.
  defp in_place_of(name, entry, above, look) do
    path = look.cwd <> "/" <> name
    now = if above == :gone, do: :none, else: kind(path)

    cond do
      late?(look.until) and now == :folder -> {:error, :timeout}
      late?(look.until) -> {:error, :late}
      match?({:part, _}, above) -> above
      repository = part_of(name, entry, now, above, look) -> {:part, repository}
      # A submodule's folder stays as it is.
      now in [:other, :none] or (now == :folder and submodule?(entry)) -> :none
      true -> repository_at(path, look.written?, look.until)
    end
  end

  # The repository above the checkpoint's entry at `name` that would no longer be what it is
  # with the entry in place of what is there `now`.
  defp part_of(_name, _entry, _now, :gone, _look), do: nil

  defp part_of(name, entry, now, {:folder, repositories}, look) do
    path = look.cwd <> "/" <> name

    lost? = fn {repository, recorded} ->
      cond do
        not data?(name, repository) -> false
        submodule?(entry) -> now not in [:folder, :none]
        # Its older state, less nothing it has now. Git leaves folders without a file behind.
        recorded -> now == :folder and not only?(look.cwd, name, MapSet.new(), look.until)
        true -> not same?(path, entry, now, look.cwd)
      end
    end

    # What the restore before this one wrote, or took away, is not the repository's.
    with {repository, _recorded} <- Enum.find(repositories, lost?),
         false <- look.over != nil and (now == :none or look.written?.(path)),
         do: look.cwd <> "/" <> repository,
         else: (_ -> nil)
  end

  # What the `folder` a checkpoint's entries are in is now, asked once for each: a folder (or
  # nothing yet) with the bare repositories it is in, itself included, and whether the
  # checkpoint has each; `:gone`, a file or link git takes away, and nothing behind it; or
  # `{:part, repository}`, where that is data of a repository.
  defp above(folder, seen, look) do
    case seen do
      %{^folder => now} ->
        {now, seen}

      _ ->
        {above, seen} = above(Path.dirname(folder), seen, look)
        now = below(above, folder, look)
        {now, Map.put(seen, folder, now)}
    end
  end

  defp below({:folder, repositories}, folder, look) do
    path = look.cwd <> "/" <> folder

    cond do
      kind(path) == :other and look.written?.(path) ->
        :gone

      kind(path) == :other ->
        case Enum.find(repositories, fn {repository, _} -> data?(folder, repository) end) do
          {repository, _recorded} -> {:part, look.cwd <> "/" <> repository}
          nil -> :gone
        end

      git_folder?(path) ->
        {:folder, [{folder, recorded?(folder, look)} | repositories]}

      true ->
        {:folder, repositories}
    end
  end

  defp below(gone, _folder, _look), do: gone

  # The start of a repository's HEAD: a branch, or a commit.
  @head ~r/\A(ref:|[0-9a-f]{40})/i

  # Whether the checkpoint has the bare `repository` that is there now: one git would take for
  # a repository, whose branches and tags name a commit this one has. It has no `objects` or
  # `refs` for one that had none in them yet.
  defp recorded?(repository, %{entries: entries} = look) do
    at = &entries[repository <> "/" <> &1]

    with {mode, id} when mode != "160000" <- at.("HEAD"),
         true <- (at.("config") || at.("packed-refs")) != nil,
         true <- Enum.all?(~w(objects refs), &(match?({"120000", _}, at.(&1)) or !at.(&1))),
         {:ok, head} <- git(look.cwd, ["cat-file", "blob", id]),
         true <- if(mode == "120000", do: head =~ ~r/\Arefs\//, else: head =~ @head),
         {:ok, named} <- commits_named(repository, look) do
      if named == [],
        do: not Enum.any?(entries, fn {name, _} -> within?(name, repository <> "/objects") end),
        else: any_there?(repository, named, look)
    else
      _ -> false
    end
  end

  # The ids in the checkpoint's HEAD, refs and packed refs of the bare `repository`.
  defp commits_named(repository, look) do
    blobs =
      for {name, {mode, id}} when mode != "160000" <- look.entries,
          name in [repository <> "/HEAD", repository <> "/packed-refs"] or
            within?(name, repository <> "/refs"),
          do: [id, ?\n]

    # The text of each, with a line before it that is no id.
    with {:ok, text} <- git(look.cwd, ~w(cat-file --batch=-), input: IO.iodata_to_binary(blobs)) do
      ids = Regex.scan(~r/\b(?:[0-9a-f]{64}|[0-9a-f]{40})\b/, text)
      {:ok, ids |> List.flatten() |> Enum.uniq()}
    end
  end

  # Whether the bare `repository` has any of the objects `ids`. Only its objects are read: its
  # HEAD may be broken, and no remote is asked.
  defp any_there?(repository, ids, look) do
    objects = Path.join([look.cwd, repository, "objects"])
    env = [{"GIT_OBJECT_DIRECTORY", objects}, {"GIT_NO_LAZY_FETCH", "1"}]
    input = Enum.map_join(ids, &(&1 <> "\n"))

    case git(look.cwd, ["cat-file", "--batch-check=%(objecttype)"], input: input, env: env) do
      {:ok, out} -> out |> String.split("\n") |> Enum.any?(&(&1 in ~w(commit tag)))
      _ -> false
    end
  end

  defp within?(name, folder), do: String.starts_with?(name, folder <> "/")

  # Whether the file or link `now` at `path` is what the checkpoint of `cwd` has there, git's
  # filters and all.
  defp same?(path, {mode, id}, :other, cwd) do
    hashed =
      case :file.read_link_all(path) do
        {:ok, to} when mode == "120000" ->
          git(cwd, ~w(hash-object --stdin --no-filters), input: on_disk(to))

        {:error, _} when mode != "120000" ->
          git(cwd, ["hash-object", "--", path])

        _another_kind ->
          :another
      end

    hashed == {:ok, id <> "\n"}
  end

  defp same?(_path, _entry, _now, _cwd), do: false

  # Whether `name`, below the bare `repository`, is where git keeps that one's data.
  defp data?(name, repository) do
    case name do
      <<^repository::binary, "/", rest::binary>> -> rest |> String.split("/") |> hd() |> data?()
      _ -> false
    end
  end

  # Of the names in a git folder; on a Mac any case of them is the same file.
  @data ~w(head objects refs packed-refs config config.worktree index logs reftable shallow) ++
          ~w(worktrees modules hooks info description branches remotes commondir gitdir) ++
          ~w(lfs annex)
  defp data?(name) do
    name = String.downcase(name, :ascii)
    name in @data or String.ends_with?(name, "_head")
  end

  defp submodule?({mode, _id}), do: mode == "160000"

  defp late_at, do: System.monotonic_time(:millisecond) + look_timeout_ms()
  defp late?(until), do: System.monotonic_time(:millisecond) >= until

  # How long a look through the folders in a restore's way may take: a git's limit, which
  # does not end it.
  defp look_timeout_ms,
    do: Application.get_env(:hal_c2, :checkpoint_look_timeout_ms, HalC2.Vcs.worktree_timeout())

  defp in_the_way({:ok, repository}, name, workspace, over) do
    repository = repository |> Path.relative_to(workspace) |> String.replace_invalid()

    {:error,
     {1,
      "restoring would delete the git repository in #{repository}, as the checkpoint has a " <>
        "file or link at #{String.replace_invalid(name)}. #{move_out(repository, over)}"}}
  end

  defp in_the_way({:part, repository}, name, workspace, over) do
    repository = repository |> Path.relative_to(workspace) |> String.replace_invalid()

    {:error,
     {1,
      "restoring would replace part of the git repository in #{repository}, as the checkpoint " <>
        "has a file or link at #{String.replace_invalid(name)}. #{move_out(repository, over)}"}}
  end

  defp in_the_way({:error, :timeout}, name, _workspace, over) do
    name = String.replace_invalid(name)
    {:error, late(name) <> move_out(name, over)}
  end

  # With no one folder to move out.
  defp in_the_way({:error, :late}, _name, _workspace, nil),
    do:
      {:error,
       late("the workspace") <>
         "Try again, or rewind the conversation without restoring files."}

  defp in_the_way({:error, :late}, _name, _workspace, _over),
    do: {:error, String.trim(late("the workspace"))}

  defp in_the_way({:error, reason}, name, _workspace, _over),
    do:
      {:error,
       "could not look for git repositories in #{String.replace_invalid(name)}: " <>
         to_string(:file.format_error(reason))}

  defp late(name),
    do: "looking for git repositories in #{name} took longer than #{look_timeout_ms()} ms. "

  # A restore over files just written (`restore_over/3`) is not the user's to try again.
  defp move_out(name, nil),
    do:
      "Move #{name} out of the workspace and try again, or rewind the conversation without " <>
        "restoring files."

  defp move_out(name, _over), do: "Move #{name} out of the workspace first."

  # The first repository in the folder at `path`, itself included: one with a `.git`, or a
  # git folder that is not just `written?`. `:none` too for a file, a link or nothing, and
  # an error for a folder that cannot be read, or once it is `until`: each file is asked, as
  # one folder may hold millions.
  defp repository_at(path, written?, until) do
    with true <- not late?(until) || {:error, :timeout},
         :folder <- kind(path),
         false <- there?(path <> "/.git") or (git_folder?(path) and not written?.(path)),
         {:ok, names} <- :file.list_dir_all(path) do
      Enum.find_value(names, :none, fn name ->
        found = repository_at(path <> "/" <> on_disk(name), written?, until)
        if found != :none, do: found
      end)
    else
      true -> {:ok, path}
      {:error, _} = error -> error
      _no_folder -> :none
    end
  end

  # A name `:file.list_dir_all/1` gives, as the bytes it is on disk: characters, or the bytes
  # themselves where the MC runs without a UTF-8 locale (a service's, say).
  defp on_disk(name) when is_binary(name), do: name

  defp on_disk(name),
    do: :unicode.characters_to_binary(name, :unicode, :file.native_name_encoding())

  # Whether the folder at `path` is a git folder by another name than `.git`: a bare
  # repository, a `--separate-git-dir`. To git around it those are files like any other. An
  # ordinary folder may have all three names in it; one that only may be a repository is one,
  # as it could be deleted otherwise.
  defp git_folder?(path) do
    there?(path <> "/HEAD") and Enum.all?(~w(objects refs), &folder?(path <> "/" <> &1)) and
      git_head?(path <> "/HEAD")
  end

  # Whether a folder is at `path`, or a link to one or to nothing: git follows it, and what it
  # leads to may be back.
  defp folder?(path) do
    case kind(path) do
      :folder -> true
      :other -> leads_to(path) in [:directory, nil]
      _ -> false
    end
  end

  # What the file or link at `path` is, itself or behind the link; nil when that cannot be told.
  defp leads_to(path) do
    case :file.read_file_info(path, [:raw, time: :posix]) do
      {:ok, info} -> elem(info, 2)
      _ -> nil
    end
  end

  # Whether the file at `path` names a branch or a commit, as a repository's HEAD does; so
  # does a link to a branch, of which there may be none yet. One that cannot be read may, and
  # so may one a crash left empty.
  defp git_head?(path) do
    case leads_to(path) do
      nil -> true
      :regular -> path |> start_of() |> head?()
      _ -> false
    end
  end

  defp head?(start), do: start in [nil, ""] or String.starts_with?(start, <<0>>) or start =~ @head

  # Enough of a file to tell a HEAD by, however large it is; nil when it cannot be read.
  defp start_of(path) do
    with {:ok, file} <- :file.open(path, [:read, :raw, :binary]) do
      read = :file.read(file, 64)
      :file.close(file)

      case read do
        {:ok, text} -> text
        :eof -> ""
        _ -> nil
      end
    else
      _ -> nil
    end
  end

  defp there?(path), do: kind(path) in [:folder, :other]

  # What is at `path`: `:folder`, `:other`, `:none`, or why that cannot be told. `:raw`
  # spares the MC's one file server a question a file.
  defp kind(path) do
    case :file.read_link_info(path, [:raw, time: :posix]) do
      {:ok, info} when elem(info, 2) == :directory -> :folder
      {:ok, _info} -> :other
      {:error, gone} when gone in [:enoent, :enotdir] -> :none
      error -> error
    end
  end

  # The git folders inside the workspace that hold one of `files`, which a restore or a
  # clean would remove, and with them commits nothing else may have; not those that `goes?`,
  # asked with the folder's name from the workspace, says may go.
  defp git_folders(top, prefix, files, goes?) do
    for folder <- files |> Enum.flat_map(&LeftOut.above/1) |> Enum.uniq(),
        String.starts_with?(folder, prefix),
        git_folder?(top <> "/" <> folder),
        not goes?.(String.replace_prefix(folder, prefix, "")),
        do: {:repository, folder}
  end

  # The folders in which a restore of the checkpoint's files (`then`) makes a repository, as
  # none has any objects now: what else is in them is no repository's.
  defp repositories_made(top, prefix, then) do
    for name <- then,
        Path.basename(name) == "HEAD",
        folder = Path.dirname(name),
        String.starts_with?(folder, prefix),
        not folder?(Path.join([top, folder, "objects"])),
        into: MapSet.new(),
        do: String.replace_prefix(folder, prefix, "")
  end

  # Whether git tracks every file in the `folder` of the repository at `top` (`now`): the
  # user's index or HEAD has all of them then, whatever a restore removes.
  defp tracked_whole?(top, folder, now),
    do: only?(top, folder, now, late_at())

  # A function telling whether the folder of a name in `cwd` has nothing but files and links
  # of `commits`, the first the one just restored (`restore_over/3`'s `over`). By name is
  # enough: a commit made there since is a new file. A submodule of them is none of them,
  # whatever is in its folder now. `:data` asks that of what a bare repository there keeps
  # (`data?/1`) alone. Not when there is no `over`, git cannot say, or the folder cannot be
  # read, or not in time.
  defp written(_cwd, [nil | _], _which), do: fn _name -> false end

  defp written(cwd, commits, which) do
    fn name ->
      with {:ok, files} <- files_of(cwd, commits, name),
           {:ok, names} <- names_of(cwd, name, which) do
        until = late_at()
        Enum.all?(names, &only?(cwd, &1, files, until))
      else
        _ -> false
      end
    end
  end

  defp names_of(_cwd, name, :whole), do: {:ok, [name]}

  defp names_of(cwd, name, :data) do
    with {:ok, names} <- :file.list_dir_all(cwd <> "/" <> name),
         do: {:ok, for(at <- Enum.map(names, &on_disk/1), data?(at), do: name <> "/" <> at)}
  end

  # The files and links the `commits` have in the folder `name` of `cwd`.
  defp files_of(cwd, commits, name) do
    Enum.reduce_while(commits, {:ok, MapSet.new()}, fn commit, {:ok, files} ->
      with commit when commit != nil <- existing(cwd, commit),
           {:ok, out} <- whole(cwd, ["ls-tree", "-r", "-z", commit, "--", ":(literal)" <> name]) do
        {:cont, {:ok, MapSet.union(files, MapSet.new(files_listed(out)))}}
      else
        _ -> {:halt, :error}
      end
    end)
  end

  # Whether what is at `name` in `cwd` is one of `files`, or a folder of nothing else.
  defp only?(cwd, name, files, until) do
    path = cwd <> "/" <> name

    case not late?(until) and kind(path) do
      :other ->
        name in files

      :folder ->
        case :file.list_dir_all(path) do
          {:ok, names} -> Enum.all?(names, &only?(cwd, name <> "/" <> on_disk(&1), files, until))
          _unreadable -> false
        end

      _gone_or_late ->
        false
    end
  end

  # A checkpoint with a file where a folder holding the MC's own now is: git would
  # remove that folder, the MC's files with it, to write the file.
  defp mc_kept(cwd, commit) do
    held = Workspace.git_scope(cwd).held
    above = held |> Enum.flat_map(&folders_above/1) |> Enum.uniq()
    specs = Enum.map(above, &(":(top,literal)" <> &1))

    with :ok <- unmarked(cwd, commit, held -- Workspace.own_scope(cwd).held),
         do: not_above(cwd, commit, above, specs)
  end

  # A checkpoint with files in a folder that is another MC's now, taken before the folder
  # was marked as one. They may be that MC's live state, or the user's under a marker put
  # there since: neither is written over, nor left out of the restore unsaid.
  defp unmarked(_cwd, _commit, []), do: :ok

  defp unmarked(cwd, commit, others) do
    list = ["ls-tree", "-r", "-z", "--name-only", "--full-tree", commit, "--"]

    Enum.reduce_while(others, :ok, fn ":(top,literal)" <> home = spec, :ok ->
      case git(cwd, list ++ [spec]) do
        {:ok, ""} ->
          {:cont, :ok}

        {:ok, _files} ->
          home = Workspace.OtherHomes.named(home)

          {:halt,
           {:error,
            {1,
             "the checkpoint has files in #{home}, which is marked as another MC's folder. " <>
               "To restore them, stop that MC and remove #{home}/#{HalC2.HomeMarker.name()}"}}}

        error ->
          {:halt, error}
      end
    end)
  end

  defp not_above(cwd, commit, above, specs) do
    with [_ | _] <- above,
         {:ok, out} <- git(cwd, ["ls-tree", "-z", "--full-tree", commit, "--" | specs]),
         name when name != nil <- Enum.find(above, &(&1 in files_listed(out))) do
      {:error, {1, "the checkpoint has a file at #{name}, where the MC keeps its own files"}}
    else
      {:error, _} = error -> error
      _ -> :ok
    end
  end

  defp folders_above(":(top,literal)" <> path),
    do: path |> Path.split() |> Enum.drop(-1) |> Enum.scan(&Path.join(&2, &1))

  # What an `ls-tree` lists besides folders and submodules, whose folder a restore leaves
  # as it is. Asked for a folder and one inside it, it lists what else the outer one
  # holds too.
  defp files_listed(out),
    do: for({name, mode, _id} <- entries_listed(out), mode not in ~w(040000 160000), do: name)

  # What an `ls-tree` lists, each with its mode and id.
  defp entries_listed(out) do
    for entry <- String.split(out, <<0>>, trim: true) do
      [about, name] = String.split(entry, "\t", parts: 2)
      [mode, _type, id] = String.split(about, " ")
      {name, mode, id}
    end
  end

  # Each populated submodule the checkpoint `commit` records restores to its own
  # checkpoint at `ref`; one the capture did not take (populated since, or captured
  # before submodules were) is left alone. Each holds its own checkout for its own
  # guard (`restore/2`), so a turn in the workspace around it waits until that guard
  # has stopped the git a killed caller left writing the submodule's files.
  # Answers what was left as it was in them.
  defp restore_submodules(cwd, commit, ref, left, over) do
    with {:ok, subs} <- recorded_submodules(cwd, [commit]) do
      Enum.reduce_while(subs, {:ok, []}, fn {name, sub}, {:ok, kept} ->
        with found when found != nil <- existing(sub, ref),
             {:ok, below} <- restore_keeping(sub, found, LeftOut.under(left, name), over) do
          {:cont, {:ok, kept ++ LeftOut.inside(below, name)}}
        else
          nil -> {:cont, {:ok, kept}}
          error -> {:halt, error}
        end
      end)
    end
  end

  # `git restore` leaves skip-worktree entries alone, but a capture records the
  # file behind a flag the user set by hand (`git update-index --skip-worktree`),
  # so putting the checkpoint back writes those too. Outside a sparse checkout
  # every such flag is manual. In one, the flags on files its rules leave out are
  # its exclusions and stay out of the worktree; only the flags on files the rules
  # select are cleared in the private index, as a capture tells them apart
  # (`reuse_index/4`), so one restore writes those with everything else. (Left
  # flagged, a workspace whose every file is flagged gives git nothing to match.)
  # `kept` are the pathspecs of files to leave alone.
  defp restore_tracked(cwd, commit, kept, opts) do
    # `submodule.recurse` would check each submodule out at the commit the checkpoint
    # names, moving its HEAD; `restore_submodules/3` puts back their files instead.
    restore =
      @private_index ++
        ~w(restore --no-recurse-submodules --source #{commit} --worktree --staged)

    if git(cwd, ~w(config --bool core.sparseCheckout)) == {:ok, "true\n"} do
      with {:ok, names} <- manually_skipped(cwd, opts),
           {:ok, _} <- clear_flag(cwd, opts, @private_index, "--no-skip-worktree", names) do
        git(cwd, restore ++ ["--" | here(cwd) ++ kept], opts)
      end
    else
      git(cwd, restore ++ ["--ignore-skip-worktree-bits", "--" | here(cwd) ++ kept], opts)
    end
  end

  # The skip-worktree files under the workspace that a sparse checkout's rules
  # select. A git without `check-rules` (before 2.42) keeps the plain restore.
  defp manually_skipped(cwd, opts) do
    with {:ok, listing} <-
           git(
             cwd,
             @private_index ++ ~w(ls-files --full-name --sparse -v -z --) ++ here(cwd),
             opts
           ) do
      skipped =
        for <<tag, _space, name::binary>> <- String.split(listing, <<0>>, trim: true),
            tag in [?S, ?s],
            # A sparse index's folder entry is an exclusion.
            not String.ends_with?(name, "/"),
            do: name

      {:ok, sparse_selected(cwd, opts, skipped) || []}
    end
  end

  # A restore never writes the user's index, so git's lock on it no longer stops
  # one; another git writing that index (a commit, a rebase) still means the files
  # are changing under it, and the restore is refused the way git would.
  defp index_unlocked(index) do
    lock = index <> ".lock"

    if File.exists?(lock),
      do:
        {:error,
         {128,
          "fatal: Unable to create '#{lock}': File exists.\n\nAnother git process seems to be running in this repository."}},
      else: :ok
  end

  # The private index is a name of `restore/2`'s own beside the repository's index.
  # sobelow_skip ["Traversal.FileModule"]
  defp remove_index(index) do
    File.rm(index)
    File.rm(index <> ".lock")
  end

  # A capture's private object directory, a name of `capture_once/3`'s own inside the
  # repository's object directory.
  # sobelow_skip ["Traversal.FileModule"]
  defp make_objects(objects), do: File.mkdir_p(objects)

  # sobelow_skip ["Traversal.FileModule"]
  defp remove_objects(objects), do: objects && File.rm_rf(objects)

  # Runs `fun`, a capture or restore (`operation`) staging into the private `index`
  # (and, for a capture, writing into the private object directory `objects`), and
  # removes both when it ends. Its git runs with `stop_children: {__MODULE__, index}`,
  # and none of it outlives `fun`: one given up on part way (`TurnStart`, out of time)
  # is still stopping then, and would write the index again once it was removed.
  # A caller killed where it stands (a turn or effect stopped, the MC stopping) runs
  # no `after`: the guard watching it stops the git it left running, removes the index
  # and the objects (a pack git was part way through writing among them) and says so
  # with a receipt naming the operation, `[:hal_c2, :checkpoint, :capture_stopped |
  # :restore_stopped]`, metadata `%{index: index, objects: objects, operation:
  # operation}`. One that ends kills its guard. `fun` is handed the guard, which a
  # restore holds its checkout for (`HalC2.Checkpoint.Restores.hold/3`).
  defp guarded(operation, index, objects, fun) do
    guard =
      HalC2.Pump.spawn(__MODULE__, %{
        index: index,
        objects: objects,
        operation: operation,
        caller: self(),
        ref: nil
      })

    try do
      fun.(guard)
    after
      HalC2.Git.stop_children({__MODULE__, index})
      remove_index(index)
      remove_objects(objects)
      Process.exit(guard, :kill)
    end
  end

  @stopped %{capture: :capture_stopped, restore: :restore_stopped}

  @doc false
  # `HalC2.Pump`'s step for the guard `guarded/3` starts.
  def step(%{index: _, caller: caller} = guard, :start),
    do: {:receive, %{DOWN: true}, :infinity, %{guard | ref: Process.monitor(caller)}}

  def step(
        %{index: index, operation: operation, ref: ref} = guard,
        {:message, {:DOWN, ref, :process, _, _}}
      ) do
    # A guard from before captures had their own objects has none.
    objects = guard[:objects]
    HalC2.Git.stop_children({__MODULE__, index})
    remove_index(index)
    remove_objects(objects)

    :telemetry.execute([:hal_c2, :checkpoint, @stopped[operation]], %{}, %{
      index: index,
      objects: objects,
      operation: operation
    })

    {:done, :ok}
  end

  # A restore's guard from before the guard was shared carries on as one.
  def step(%{restore_index: index} = guard, event),
    do:
      guard
      |> Map.delete(:restore_index)
      |> Map.merge(%{index: index, operation: :restore})
      |> step(event)

  # The copy keeps the index's timestamp, so git's check for entries changed in
  # the same instant the index was written still applies to it. Both paths are git's
  # own answer for the repository's index and `restore/2`'s name beside it.
  # sobelow_skip ["Traversal.FileModule"]
  defp copy_index(real, index) do
    case File.stat(real, time: :posix) do
      {:ok, %{mtime: mtime}} ->
        with :ok <- File.cp(real, index), do: File.touch(index, mtime)

      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        {:error, "could not read the index #{real}: #{:file.format_error(reason)}"}
    end
  end

  # A `.gitignore` the undone runs created hides files from the clean that
  # removes the `.gitignore` itself, so one pass can leave them behind to
  # creep into the next checkpoint. Clean again while something a further
  # clean could remove is still there; past four passes (a chain of nested
  # `.gitignore` files each hiding the next) the restore fails instead of
  # reporting success with files left behind.
  #
  # Each pass looks again for what no checkpoint would hold (`LeftOut`) and for git folders:
  # what a `.gitignore` hid from the restore until now is as lost once deleted. What an
  # earlier look found stays found, whatever is gone from it since.
  @clean_passes 4

  defp clean(cwd, top, prefix, left, written, opts) do
    look = &left_behind(cwd, top, prefix, &1, written, opts)
    with {:ok, kept, _behind} <- look.(left), do: clean_passes(cwd, kept, look, opts, 1)
  end

  defp clean_passes(cwd, kept, look, opts, pass) do
    with :ok <- clean_once(cwd, kept, opts),
         :ok <- File.mkdir_p(cwd),
         {:ok, kept, behind} <- look.(kept) do
      cond do
        behind == [] -> :ok
        pass < @clean_passes -> clean_passes(cwd, kept, look, opts, pass + 1)
        true -> {:error, {1, "git clean could not remove: #{Enum.join(behind, "\n")}"}}
      end
    end
  end

  # What a clean must keep (`left`, what a checkpoint taken now would leave out, and the
  # git folders), and what is there besides that it could still remove, asked
  # of the index rather than clean's own words: its dry run also reports the
  # nested repositories it deliberately skips and, for an emptied workspace
  # folder inside a repository, the folder itself, in prose no locale
  # guarantees. A nested repository is listed as the folder holding its
  # `.git`; clean without a second `-f` never touches one, so it is not
  # left behind.
  defp left_behind(cwd, top, prefix, left, written, opts) do
    with {:ok, files} <- untracked(cwd, opts) do
      folders = git_folders(top, prefix, files, written)
      kept = Enum.uniq(left ++ LeftOut.find(top, prefix, files) ++ folders)
      kept? = LeftOut.matcher(kept)
      {:ok, kept, Enum.reject(files, &(kept?.(&1) or nested_repo?(top, &1)))}
    end
  end

  defp nested_repo?(top, entry) do
    path = Path.join(top, entry)
    File.dir?(path) and File.exists?(Path.join(path, ".git"))
  end

  defp clean_once(cwd, kept, opts) do
    kept =
      Workspace.git_scope(cwd).clean ++
        Enum.flat_map(kept, fn {_, path} -> ["-e", Workspace.clean_pattern(path)] end)

    case git(cwd, @private_index ++ ~w(clean -fd) ++ kept ++ ~w(-- .), opts) do
      {:ok, _} ->
        :ok

      # Git can remove every child, then fail to remove `./` itself.
      {:error, {1, "warning: failed to remove ./" <> _}} = error ->
        if File.ls(cwd) == {:ok, []}, do: :ok, else: error

      error ->
        error
    end
  end

  @doc "Deletes a checkpoint ref in both the current and the old namespace; a missing one is fine."
  def delete_ref(cwd, ref) do
    # A git past its limit leaves the refs to storage cleanup, as one that fails does.
    with {:error, reason} <- bounded(:status, fn -> delete_refs(cwd, ref) end) do
      require Logger
      Logger.warning("checkpoint ref #{ref} in #{cwd} was not deleted: #{reason}")
    end

    :ok
  end

  defp delete_refs(cwd, ref) do
    # The submodules the checkpoint recorded, read before it goes; for a capture that
    # failed after its submodules' own (`capture_submodules/2`), those it would have
    # recorded. One that cannot be read keeps its refs until storage cleanup prunes them
    # (`prune/2`).
    found = existing(cwd, ref)

    subs =
      with {:ok, subs} <-
             if(found, do: recorded_submodules(cwd, [found]), else: captured_submodules(cwd)),
           do: subs,
           else: (_ -> [])

    for target <- Enum.uniq([ref, legacy_ref(ref)]),
        do: git(cwd, ["update-ref", "-d", target])

    for {_name, sub} <- subs, do: delete_refs(sub, ref)
    :ok
  end

  @doc """
  The root scopes (`scope_id/1`) whose checkpoints only deleted threads need, of
  `threads` (thread rows: `"id"`, `"deletedAt"`, `"lineage"`): each deleted thread's,
  unless a thread still standing (active or archived) descends from it, as a fork or
  a fork's fork does, reading its source's checkpoints. A subagent keeps none of its
  parent's.
  """
  def prunable_scopes(threads) do
    by_id = Map.new(threads, &{&1["id"], &1})

    needed =
      for thread <- threads,
          thread["deletedAt"] == nil,
          source <- sources(thread, by_id, []),
          into: MapSet.new(),
          do: source

    for %{"id" => id, "deletedAt" => deleted} <- threads,
        deleted != nil,
        not MapSet.member?(needed, id),
        do: scope_id(id)
  end

  defp sources(thread, by_id, seen) do
    case thread["lineage"] do
      %{"parentThreadId" => parent, "relationshipToParent" => relationship}
      when is_binary(parent) and relationship != "subagent" ->
        if parent in seen,
          do: seen,
          else: sources(by_id[parent] || %{}, by_id, [parent | seen])

      _ ->
        seen
    end
  end

  @doc """
  Deletes the checkpoint refs of `scope_ids` (under either namespace) in the
  repository at `cwd` and its populated submodules, in one git transaction each.
  The number of refs deleted; none when `cwd` is in no repository.
  """
  def prune(cwd, scope_ids) do
    # Refs a git past its limit left stay until a later sweep, as when one fails.
    case bounded(:status, fn -> prune_refs(cwd, scope_ids) end) do
      {:ok, deleted} -> deleted
      {:error, _reason} -> 0
    end
  end

  defp prune_refs(cwd, scope_ids) do
    keys = MapSet.new(scope_ids, &scope_key/1)

    with :repo <- workspace(cwd),
         {:ok, listing} <-
           git(cwd, ["for-each-ref", "--format=%(refname)", @refs_prefix, @legacy_refs_prefix]) do
      refs =
        for ref <- String.split(listing, "\n", trim: true),
            MapSet.member?(keys, ref_key(ref)),
            do: ref

      # The submodules the refs recorded, read before they go; refs in one that
      # cannot be read stay until a later sweep reads it.
      subs =
        case recorded_submodules(cwd, refs) do
          {:ok, subs} -> subs
          {:error, _} -> []
        end

      deleted =
        case refs do
          [] ->
            0

          refs ->
            input = Enum.map_join(refs, &"delete #{&1}\n")

            if match?({:ok, _}, git(cwd, ~w(update-ref --stdin), input: input)),
              do: length(refs),
              else: 0
        end

      deleted + Enum.sum(for {_name, sub} <- subs, do: prune_refs(sub, scope_ids))
    else
      _ -> 0
    end
  end

  # The folder of a scope's refs under the checkpoints prefix.
  defp scope_key(scope_id) do
    key = :crypto.hash(:sha256, scope_id) |> Base.encode16(case: :lower) |> binary_part(0, 32)
    Base.url_encode64(key, padding: false)
  end

  defp ref_key(ref) do
    Enum.find_value([@refs_prefix, @legacy_refs_prefix], fn prefix ->
      case String.split(ref, prefix <> "/", parts: 2) do
        ["", rest] -> rest |> String.split("/", parts: 2) |> hd()
        _ -> nil
      end
    end)
  end

  @doc "The namespaces checkpoint refs live under, the current one first."
  def ref_prefixes, do: [@refs_prefix, @legacy_refs_prefix]

  @doc "Whether `cwd` is inside a git worktree; not when git runs past its limit."
  def repo?(cwd),
    do:
      File.dir?(cwd) and
        bounded(:status, fn -> git(cwd, ~w(rev-parse --is-inside-work-tree)) end) ==
          {:ok, {:ok, "true\n"}}

  @doc """
  Whether a checkpoint ref resolves to a commit, under either namespace; not when git
  runs past its limit.
  """
  def exists?(cwd, ref),
    do: match?({:ok, found} when found != nil, bounded(:status, fn -> existing(cwd, ref) end))

  # Git refuses for a moment while another git holds a lock, or while a file it is
  # indexing is replaced under it; the capture is tried up to three times.
  @capture_attempts 3
  @transient ~r/\.lock['"]?:? File exists|Another git process|open\("[^"]*"\): No such file or directory|unable to index file '|unable to stat '[^']*': No such file or directory|failed to insert into database/i

  @doc false
  # The git messages a capture is tried again for (exposed for the test).
  # A folder that is a repository with no commit also ends in `unable to index file`, but
  # no retry changes that (recovery from it has its own time budget, paid per attempt).
  def transient?(message),
    do:
      Regex.match?(@transient, message) and not (message =~ "does not have a commit checked out")

  # A filesystem that refuses git's full flush (a macOS network mount) still
  # takes a plain one: a capture refused for its flush is tried again without
  # the durable settings, once.
  @flush_refused ~r/fsync|flush/i

  @doc false
  def flush_refused?(message), do: Regex.match?(@flush_refused, message)

  @doc """
  Commits the whole worktree (tracked and untracked, minus ignored) to `ref`, trying
  again when git reports a lock or a file that vanished meanwhile. A git past a
  checkout's limit fails it, naming the git. Untracked build caches and very large files
  stay out, and the commit says which (`left_out/2`).
  """
  def capture(cwd, ref) do
    with {:ok, _left} <- capture_with(cwd, ref, &commit(cwd, ref, nil, &1, &2, &3, &4)), do: :ok
  end

  # A capture that also keeps what the diff of the turn it ends (since the checkpoint
  # `previous`) and of the next one start from. Answers what it left out.
  defp capture_turn(cwd, ref, previous) do
    # Read before the files are: a move of HEAD meanwhile is then the next turn's.
    now = TurnStart.read(cwd)

    capture_with(cwd, ref, fn tree, left, opts, durable ->
      parent = TurnStart.parent(cwd, now, previous, tree, opts, durable)
      commit(cwd, ref, parent, tree, left, opts, durable)
    end)
  end

  defp commit(cwd, ref, parent, tree, left, opts, durable) do
    args = ["commit-tree", tree, "-F", "-"] ++ if(parent, do: ["-p", parent], else: [])
    # A message without a second paragraph is the one checkpoints always had.
    record = if left == [], do: "", else: "\n" <> LeftOut.lines(left)
    message = "hal-c2 checkpoint ref=#{ref}\n" <> record
    git(cwd, durable ++ args, [input: message] ++ opts)
  end

  # A submodule's files are the same commit in every checkpoint they are the same in, so
  # a turn that left them alone lists no change of it: the commit it has checked out, or
  # with edits in it one that names that commit and not when or for what it was made.
  # What was left out of it is on record in the checkpoint around it.
  defp commit_submodule(cwd, tree, _left, opts, durable) do
    head = named(cwd, "HEAD^{commit}")

    if head && named(cwd, "#{head}^{tree}") == tree do
      {:ok, head}
    else
      dates = for name <- ~w(GIT_AUTHOR_DATE GIT_COMMITTER_DATE), do: {name, "@0 +0000"}
      opts = Keyword.update!(opts, :env, &(dates ++ &1))
      message = "hal-c2 checkpoint of #{head || "no commit"}"
      git(cwd, durable ++ ["commit-tree", tree, "-m", message], opts)
    end
  end

  # The object a revision names, nil when it names none.
  defp named(cwd, revision) do
    case git(cwd, ["rev-parse", "--verify", "--quiet", revision]) do
      {:ok, object} -> String.trim(object)
      _ -> nil
    end
  end

  # `commit` makes the checkpoint's commit from its tree and what was left out of it, which
  # is the answer.
  defp capture_with(cwd, ref, commit) do
    with {:ok, captured} <-
           bounded(:worktree, fn ->
             with {:ok, links, below} <- capture_submodules(cwd, ref),
                  do: capture(cwd, ref, 1, @durable, links, below, commit)
           end),
         do: captured
  end

  defp capture(cwd, ref, attempt, durable, links, below, commit) do
    case capture_once(cwd, ref, durable, links, below, commit) do
      {:error, {_status, err}} = error when is_binary(err) ->
        cond do
          durable != [] and flush_refused?(err) ->
            capture(cwd, ref, attempt, [], links, below, commit)

          attempt < @capture_attempts and transient?(err) ->
            Process.sleep(Application.get_env(:hal_c2, :checkpoint_retry_ms, 100))
            capture(cwd, ref, attempt + 1, durable, links, below, commit)

          true ->
            error
        end

      result ->
        result
    end
  end

  # The capture writes its objects into a private object directory that reads the
  # repository's as an alternate, and moves them into the repository's once the
  # commit is whole, before the ref names it. A capture stopped part way (a large
  # file streaming into a temporary pack, say) leaves nothing in the repository's; one
  # stopped between the move and the ref leaves at most unreachable objects, which
  # git's gc removes. Those are not taken back: another capture may have found the
  # same object there and kept it.
  # Upstream #30829: each populated submodule under the workspace is captured first,
  # to the same ref in its own repository (which keeps the commit there), and the
  # workspace's checkpoint names that commit as the submodule's, so the turn's diff
  # shows it and a restore puts the submodule's files back too. Answers the commits, and
  # what was left out of the submodules.
  defp capture_submodules(cwd, ref) do
    with {:ok, subs} <- captured_submodules(cwd), do: capture_each(subs, ref)
  end

  defp capture_each(subs, ref) do
    Enum.reduce_while(subs, {:ok, [], []}, fn {name, sub}, {:ok, links, left} ->
      with {:ok, below} <- capture_with(sub, ref, &commit_submodule(sub, &1, &2, &3, &4)),
           {:ok, commit} <- git(sub, ["rev-parse", "--verify", "--quiet", "#{ref}^{commit}"]) do
        links = [{name, String.trim(commit)} | links]
        {:cont, {:ok, links, left ++ LeftOut.inside(below, name)}}
      else
        {:error, {status, err}} when is_binary(err) ->
          {:halt, {:error, {status, "submodule #{name}: #{err}"}}}

        {:error, reason} ->
          {:halt, {:error, "submodule #{name}: #{failure_message(reason)}"}}
      end
    end)
  end

  # The populated submodules under `cwd` a capture records: the gitlinks of HEAD
  # (one the user unstaged with `git rm --cached` is still there, the private index
  # starting from HEAD) and of the user's index (one staged since), as `{name from
  # the top of the repository, folder}`. A repository without `.gitmodules` has
  # none; one whose listing fails is an error, not a capture without them.
  defp captured_submodules(cwd) do
    with {:ok, top} <- top(cwd) do
      if File.exists?(Path.join(top, ".gitmodules")) do
        with {:ok, head} <- recorded_submodules(cwd, ["HEAD"]),
             {:ok, listing} <- listing(cwd, ~w(ls-files --stage --full-name -z -- .)),
             do: {:ok, Enum.uniq(head ++ populated(top, listing))}
      else
        {:ok, []}
      end
    end
  end

  # The populated submodules under `cwd` the commits (checkpoints, or HEAD) record,
  # read from their trees; a commit without `.gitmodules` (or no commit: a HEAD not
  # born yet) records none.
  defp recorded_submodules(_cwd, []), do: {:ok, []}

  defp recorded_submodules(cwd, commits) do
    input = Enum.map_join(commits, &"#{&1}:.gitmodules\n")

    with {:ok, top} <- top(cwd),
         {:ok, found} <- listing(cwd, ~w(cat-file --batch-check), input: input) do
      found = String.split(found, "\n", trim: true)

      Enum.zip(commits, found)
      |> Enum.filter(fn {_commit, line} -> line =~ ~r/^[0-9a-f]+ blob / end)
      |> Enum.reduce_while({:ok, []}, fn {commit, _}, {:ok, acc} ->
        case listing(cwd, ["ls-tree", "-r", "-z", "--full-name", commit, "--", "."]) do
          {:ok, tree} -> {:cont, {:ok, Enum.uniq(acc ++ populated(top, tree))}}
          error -> {:halt, error}
        end
      end)
    end
  end

  @doc """
  Whether the folder `cwd` is in no checkout: in no repository, or in a bare one. Not when
  git cannot say (it fails, or runs past its limit), which `repo?/1` does not tell apart.
  """
  @spec no_checkout?(Path.t()) :: boolean
  def no_checkout?(cwd) do
    case bounded(:status, fn -> workspace(cwd) end) do
      {:ok, :none} -> true
      # `HalC2.Git` has git refuse a bare repository.
      {:ok, {:error, err}} when is_binary(err) -> err =~ "cannot use bare repository"
      _ -> false
    end
  end

  @doc """
  Whether git keeps the folder `inner` apart from the checkout at `outer`, a folder around
  it: a repository or linked worktree of its own starts between them. Restoring one then
  leaves the other's files alone, as git skips a repository inside the one it works on.
  Not so a populated submodule, which a checkpoint of the checkout takes along, a
  repository started where the checkout has files of its own (in its index, or at
  `commit`), one in place of a file or link `commit` has, which putting that back
  removes, or one git cleans away as plain files, its git folder being gone or lying in
  the checkout under another name than `.git`. A plain folder around a repository is
  apart from it too. When git cannot say, they are not. Both are real paths
  (`HalC2.Checkpoint.Restores.real/1`).
  """
  @spec separate?(Path.t(), Path.t(), String.t()) :: boolean
  def separate?(outer, inner, commit \\ "HEAD"),
    do: bounded(:status, fn -> apart?(outer, inner, commit) end) == {:ok, true}

  defp apart?(outer, inner, commit) do
    case repository_between(outer, inner) do
      nil ->
        false

      found ->
        cond do
          no_checkout?(outer) -> true
          not holds?(outer, found, commit) -> true
          # A submodule of `outer` that is `inner` itself: nothing is left to look at.
          found == inner -> false
          true -> apart?(found, inner, commit)
        end
    end
  end

  # The outermost folder below `outer`, down to `inner`, that starts a repository.
  defp repository_between(outer, inner) do
    inner
    |> Path.relative_to(outer)
    |> Path.split()
    |> Enum.scan(outer, &Path.join(&2, &1))
    |> Enum.find(&File.exists?(Path.join(&1, ".git")))
  end

  # Whether restoring the checkout at `cwd` to `commit` changes the repository `found`
  # inside it: it has files of its own there, takes it as a submodule, or would remove it.
  defp holds?(cwd, found, commit) do
    name = Path.relative_to(found, cwd)
    commit = resolved(cwd, commit)
    list = ["ls-files", "--cached", "--with-tree=#{commit}", "-z", "--", ":(literal)" <> name]

    # A linked worktree goes with its repository, which may be in the checkout too.
    with {:ok, [^found, repository]} <-
           git_paths(found, ~w(--show-toplevel), ~w(--git-common-dir)),
         false <- cleaned?(folders_to(repository, cwd)),
         {:ok, false} <-
           replaced?(cwd, folders_to(found, cwd) ++ folders_to(repository, cwd), commit),
         {:ok, listed} <- git(cwd, list),
         true <- listed |> String.split(<<0>>, trim: true) |> Enum.all?(&(&1 == name)),
         {:ok, recorded} <- recorded_submodules(cwd, [commit]),
         {:ok, captured} <- captured_submodules(cwd) do
      Enum.any?(recorded ++ captured, fn {_name, sub} -> sub == found end)
    else
      _ -> true
    end
  end

  # `git clean` keeps what is in a `.git`, and takes any other git folder (a bare
  # repository, a `--separate-git-dir`) for plain files.
  defp cleaned?([]), do: false
  defp cleaned?(folders), do: not Enum.any?(folders, &(Path.basename(&1) == ".git"))

  # Whether `commit` has a file or link where one of these folders is.
  defp replaced?(cwd, folders, commit) do
    specs = folders |> Enum.uniq() |> Enum.map(&(":(literal)" <> &1))

    with {:ok, out} <- git(cwd, ["ls-tree", "-z", commit, "--" | specs]),
         do: {:ok, Enum.any?(files_listed(out), &(&1 in folders))}
  end

  # The names in `cwd` of the folders on the way to `path`, itself the last; none for a
  # path elsewhere.
  defp folders_to(path, cwd) do
    case Path.relative_to(path, cwd) do
      "/" <> _ -> []
      name -> name |> Path.split() |> Enum.scan(&Path.join(&2, &1))
    end
  end

  # A directory holding `.git` is its own top, which spares every capture a git run.
  defp top(cwd) do
    if File.exists?(Path.join(cwd, ".git")) do
      {:ok, cwd}
    else
      with {:ok, top} <- listing(cwd, ~w(rev-parse --show-toplevel)),
           do: {:ok, String.trim_trailing(top, "\n")}
    end
  end

  # A listing git gave, or why not, as a capture or restore says it.
  defp listing(cwd, args, opts \\ []) do
    case git(cwd, args, opts) do
      {:ok, out} -> {:ok, out}
      {:error, reason} -> {:error, "could not list submodules: #{failure_message(reason)}"}
    end
  end

  # The gitlinks of a `ls-files --stage` or `ls-tree` listing whose folder holds a
  # checkout. Both start an entry with its mode and end it with a tab and its name. A
  # linked worktree of this same repository is staged as a gitlink too and is no
  # submodule: sharing the repository's refs, it would be captured over the workspace's
  # own ref and restored to the workspace's files.
  defp populated(top, listing) do
    for "160000 " <> entry <- String.split(listing, <<0>>, trim: true),
        [_, name] = String.split(entry, "\t", parts: 2),
        sub = Path.join(top, name),
        File.exists?(Path.join(sub, ".git")),
        not linked_worktree?(top, sub),
        do: {name, sub}
  end

  # Only a linked worktree's git folder has a `commondir`, which spares every other
  # submodule the git runs that say whose worktree it is.
  # sobelow_skip ["Traversal.FileModule"]
  defp linked_worktree?(top, sub) do
    common = ~w(rev-parse --path-format=absolute --git-common-dir)

    with {:ok, "gitdir: " <> dir} <- File.read(Path.join(sub, ".git")),
         dir = dir |> String.trim_trailing("\n") |> Path.expand(sub),
         true <- File.exists?(Path.join(dir, "commondir")),
         {:ok, repository} <- git(top, common) do
      git(sub, common) == {:ok, repository}
    else
      _ -> false
    end
  end

  # Names each captured submodule's commit as its gitlink in the private index.
  defp link_submodules(_cwd, [], _opts), do: :ok

  defp link_submodules(cwd, links, opts) do
    input = for {name, commit} <- links, into: "", do: "160000 #{commit}\t#{name}\0"
    git(cwd, @index_config ++ ~w(update-index -z --index-info), [input: input] ++ opts) |> ok()
  end

  defp capture_once(cwd, ref, durable, links, below, commit) do
    with {:ok, [common, shared]} <-
           git_paths(cwd, ~w(--git-common-dir), ~w(--git-path objects)) do
      id = IndexFiles.id()
      index = Path.join(common, "hal-c2-checkpoint-index-#{id}")
      shared = Path.expand(shared, cwd)
      IndexFiles.sweep(common, shared)
      objects = Path.join(shared, "hal-c2-checkpoint-objects-#{id}")

      env = [
        {"GIT_INDEX_FILE", index},
        {"GIT_OBJECT_DIRECTORY", objects},
        {"GIT_ALTERNATE_OBJECT_DIRECTORIES", alternate(shared)} | @identity
      ]

      # The git writing the private index stops with the capture; the ref's update
      # is left to finish, so a stop never leaves its lock behind.
      opts = [env: env, stop_children: {__MODULE__, index}]
      sparse = sparse_checkout?(cwd)

      guarded(:capture, index, objects, fn _guard ->
        with :ok <- make_objects(objects),
             :ok <- seed_index(cwd, index, opts, sparse),
             {:ok, left} <- stage(cwd, opts, sparse, durable),
             left = Enum.sort_by(below ++ left, &elem(&1, 1)),
             :ok <- link_submodules(cwd, links, opts),
             {:ok, tree} <- git(cwd, @index_config ++ durable ++ ["write-tree"], opts),
             {:ok, commit} <- commit.(String.trim(tree), left, opts, durable),
             :ok <- publish(objects, shared),
             # No reflog even where the user logs every ref (`always`): a log
             # would keep the commit listed as theirs (`git rev-list --reflog`).
             {:ok, _} <-
               git(
                 cwd,
                 durable ++
                   ~w(-c core.logAllRefUpdates=true update-ref) ++ [ref, String.trim(commit)]
               ) do
          {:ok, left}
        end
      end)
    else
      {:error, _} = error -> error
      _ -> {:error, "git did not name the repository's object directory"}
    end
  end

  # `GIT_ALTERNATE_OBJECT_DIRECTORIES` for one directory, quoted the way git reads it,
  # so a path holding the list separator stays whole.
  defp alternate(dir), do: ~s("#{String.replace(dir, ["\\", "\""], &("\\" <> &1))}")

  # Moves what a capture wrote in `objects` into the repository's `shared` objects:
  # loose objects under their fan-out folders, then each finished pack, its index
  # last, since git takes a pack for there once its index is. An object already
  # there is the same object, and stays. git flushed each file as it wrote it.
  # Both are the capture's own paths under the repository's object directory.
  # sobelow_skip ["Traversal.FileModule"]
  defp publish(objects, shared) do
    # Listed, not globbed: the checkout's own path may hold `[`, `*`, `?` or `{`.
    loose =
      for dir <- names(objects),
          String.match?(dir, ~r/^[0-9a-f]{2}$/),
          file <- names(Path.join(objects, dir)),
          not String.starts_with?(file, "tmp_"),
          do: Path.join(dir, file)

    packs =
      for idx <- names(Path.join(objects, "pack")),
          String.starts_with?(idx, "pack-") and Path.extname(idx) == ".idx",
          base = Path.rootname(idx),
          ext <- ~w(.pack .rev .idx),
          File.exists?(Path.join([objects, "pack", base <> ext])),
          do: Path.join("pack", base <> ext)

    Enum.reduce_while(loose ++ packs, :ok, fn name, :ok ->
      to = Path.join(shared, name)

      with false <- File.exists?(to),
           :ok <- File.mkdir_p(Path.dirname(to)),
           :ok <- File.rename(Path.join(objects, name), to) do
        {:cont, :ok}
      else
        true ->
          {:cont, :ok}

        {:error, reason} ->
          {:halt,
           {:error, "could not publish checkpoint object #{name}: #{:file.format_error(reason)}"}}
      end
    end)
  end

  # The entries of one of the capture's own folders, none when it is not one.
  # sobelow_skip ["Traversal.FileModule"]
  defp names(dir) do
    case File.ls(dir) do
      {:ok, names} -> Enum.sort(names)
      {:error, _} -> []
    end
  end

  # Whether the worktree is a sparse checkout this git can stage sparsely
  # (`git add --sparse`); a git without it stages the checkout as it stands.
  defp sparse_checkout?(cwd) do
    with {:ok, "true\n"} <- git(cwd, ~w(config --bool core.sparseCheckout)),
         {:ok, %{out: out, err: err}} <- HalC2.Git.run(cwd, ~w(add -h)) do
      Regex.match?(~r/--(\[no-\])?sparse\b/, out <> err)
    else
      _ -> false
    end
  end

  # Stages the whole worktree into the private index, tracked files first, then the
  # untracked ones but what a checkpoint leaves out, which is the answer (`LeftOut`): one
  # look at the untracked files finds both. Preserve absent skipped entries in a sparse
  # checkout, but capture present nonignored files outside the cone.
  defp stage(cwd, opts, sparse, durable) do
    with {:ok, top, prefix} <- place(cwd),
         :ok <- add_tracked(cwd, opts, sparse, durable),
         {:ok, untracked} <- untracked(cwd, opts),
         {:ok, left, rest} <- leave_out(cwd, top, prefix, untracked),
         # An untracked folder git will not descend into is listed as one entry
         # ending in `/`: a repository of its own inside the workspace.
         {nested, files} = Enum.split_with(rest, &String.ends_with?(&1, "/")),
         :ok <- add_files(top, files, opts, durable),
         :ok <- add_nested(cwd, top, nested, opts, sparse, durable),
         do: {:ok, left}
  end

  defp add_tracked(cwd, opts, sparse, durable) do
    case git(
           cwd,
           @index_config ++ durable ++ add(sparse) ++ ["-u", "--"] ++ here(cwd),
           opts
         ) do
      {:ok, _} ->
        :ok

      {:error, {_status, err}} = error when is_binary(err) ->
        # Nothing tracked here. A workspace folder its repository ignores then has no
        # checkpoint to take; with tracked files in it those are captured, and new ones
        # the repository ignores stay out.
        cond do
          not (err =~ "did not match any file") -> error
          match?({:ok, _}, git(cwd, ~w(check-ignore -q -- .))) -> {:error, :ignored_workspace}
          true -> :ok
        end

      error ->
        error
    end
  end

  defp add(sparse), do: if(sparse, do: ["add", "--sparse"], else: ["add"])

  # What of the `untracked` files a checkpoint leaves out, and the rest of them. The
  # private index starts from HEAD: a file the user staged since is tracked too, which is
  # only asked when there is something to leave out.
  defp leave_out(cwd, top, prefix, untracked) do
    with [_ | _] <- LeftOut.find(top, prefix, untracked),
         {:ok, staged} <- whole(cwd, ~w(ls-files --cached --full-name -z -- .)) do
      staged = MapSet.new(names_listed(staged))
      left = LeftOut.find(top, prefix, Enum.reject(untracked, &(&1 in staged)))
      left_out? = LeftOut.matcher(left)
      {:ok, left, Enum.reject(untracked, &(left_out?.(&1) and &1 not in staged))}
    else
      [] -> {:ok, [], untracked}
      error -> error
    end
  end

  defp add_files(_top, [], _opts, _durable), do: :ok

  # One gone since it was listed is not there to add (`--remove`).
  defp add_files(top, files, opts, durable) do
    git(
      top,
      @index_config ++ durable ++ ~w(update-index --add --remove --replace -z --stdin),
      [input: Enum.map(files, &[&1, 0]) |> IO.iodata_to_binary()] ++ opts
    )
    |> ok()
  end

  defp add_nested(_cwd, _top, [], _opts, _sparse, _durable), do: :ok

  # A repository inside the workspace with no commit yet cannot be staged; when staging
  # fails for one, name and leave out each such repository and stage the others (within
  # the recovery limits above: one budget covers the probes of each and the retry).
  defp add_nested(cwd, top, nested, opts, sparse, durable) do
    with {:error, _} = error <- add_repositories(cwd, nested, opts, sparse, durable) do
      case HalC2.Git.within(@recovery_timeout_ms, fn ->
             case length(nested) <= @recovery_max_candidates &&
                    Enum.filter(nested, &born?(top, &1)) do
               born when is_list(born) and length(born) < length(nested) ->
                 add_repositories(cwd, born, opts, sparse, durable)

               _ ->
                 error
             end
           end) do
        {:ok, result} -> result
        _ -> error
      end
    end
  end

  defp add_repositories(_cwd, [], _opts, _sparse, _durable), do: :ok

  defp add_repositories(cwd, nested, opts, sparse, durable) do
    named = Enum.map(nested, &(":(top,literal)" <> &1))
    git(cwd, @index_config ++ durable ++ add(sparse) ++ ["--" | named], opts) |> ok()
  end

  # Whether the repository in the folder `entry` has a commit; one that is no repository
  # is not left out for it.
  defp born?(top, entry) do
    path = Path.join(top, entry)

    not File.exists?(Path.join(path, ".git")) or
      match?({:ok, _}, git(path, ~w(rev-parse --verify --quiet HEAD^{commit})))
  end

  # Starts the private index at HEAD. Copying the repository's own index keeps its
  # stat data, so `git add` rehashes only changed files instead of the whole tree.
  defp seed_index(cwd, index, opts, sparse) do
    cond do
      not match?({:ok, _}, git(cwd, ~w(rev-parse --verify --quiet HEAD^{commit}))) ->
        :ok

      reuse_index(cwd, index, opts, sparse) ->
        :ok

      # Rebuilding a non-cone sparse index loses its exclusions and would
      # publish them as deletions; fail instead.
      sparse and git(cwd, ~w(config --bool core.sparseCheckoutCone)) != {:ok, "true\n"} ->
        {:error, "Cannot rebuild a checkpoint index for non-cone sparse checkout."}

      true ->
        File.rm(index)

        # A fresh sparse index represents excluded directories without
        # marking them deleted.
        if sparse,
          do:
            ok(git(cwd, @index_config ++ ~w(-c index.sparse=true read-tree --reset HEAD), opts)),
          else: ok(git(cwd, ~w(read-tree HEAD), opts))
    end
  end

  defp reuse_index(cwd, index, opts, sparse) do
    with {:ok, path} <- git(cwd, ~w(rev-parse --path-format=absolute --git-path index)),
         path = HalC2.Git.path(path),
         {:ok, %{mtime: mtime}} <- File.stat(path, time: :posix),
         # Stay below the source timestamp to keep git's racy-entry check.
         time when time > 0 <- mtime - 1,
         :ok <- File.cp(path, index),
         {:ok, _} <- git(cwd, @index_config ++ ~w(read-tree --reset HEAD), opts),
         :ok <- File.touch(index, time),
         {:ok, listing} <-
           git(cwd, @index_config ++ ~w(ls-files --full-name --sparse -v -z), opts) do
      records =
        for <<tag, _space, name::binary>> <-
              String.split(listing, <<0>>, trim: true),
            do: {tag, name}

      # Assume-unchanged (lowercase tag) entries would hide real changes from
      # `git add`, as would a manually set skip-worktree (S) flag. Clearing
      # those flags in the private copy keeps the copied stat data usable, so
      # one flagged file does not make the capture rehash the whole tree; the
      # user's own index keeps its flags. Skip-worktree entries a sparse
      # checkout's rules leave out are its exclusions, not manual flags, and
      # keep theirs. A non-cone sparse checkout's exclusions cannot be told
      # from manual flags this way, so it keeps the old answer (no reuse,
      # which `seed_index/4` turns into the capture's error).
      assumed = for {tag, name} <- records, tag in ?a..?z, do: name

      skipped =
        for {?S, name} <- records,
            not String.ends_with?(name, "/"),
            do: name

      cond do
        assumed == [] and skipped == [] ->
          true

        sparse and not cone?(cwd) ->
          assumed == [] and
            (Enum.all?(skipped, &String.valid?/1) and sparse_selected(cwd, opts, skipped) == [])

        true ->
          manual = if sparse, do: sparse_selected(cwd, opts, skipped), else: skipped

          is_list(manual) and
            unflag(cwd, opts, "--no-assume-unchanged", assumed) and
            unflag(cwd, opts, "--no-skip-worktree", manual)
      end
    else
      _ -> false
    end
  end

  defp cone?(cwd), do: git(cwd, ~w(config --bool core.sparseCheckoutCone)) == {:ok, "true\n"}

  # The skipped files the sparse-checkout rules select: each carries a manual
  # skip-worktree flag, not an exclusion. nil when git cannot say.
  defp sparse_selected(_cwd, _opts, []), do: []

  defp sparse_selected(cwd, opts, skipped) do
    case git(
           cwd,
           @index_config ++ ~w(sparse-checkout check-rules -z),
           [input: Enum.join(skipped, <<0>>) <> <<0>>] ++ opts
         ) do
      {:ok, out} -> String.split(out, <<0>>, trim: true)
      _ -> nil
    end
  end

  # Clears one index flag on `names` in the private index.
  defp unflag(cwd, opts, flag, names),
    do: match?({:ok, _}, clear_flag(cwd, opts, @index_config, flag, names))

  defp clear_flag(_cwd, _opts, _config, _flag, []), do: {:ok, ""}

  # `names` are relative to the repository's top (`ls-files --full-name`), and
  # `update-index --stdin` reads paths relative to where it runs.
  defp clear_flag(cwd, opts, config, flag, names) do
    with {:ok, top} <- git(cwd, ~w(rev-parse --show-toplevel)) do
      git(
        String.trim_trailing(top, "\n"),
        config ++ ["update-index", flag, "-z", "--stdin"],
        [input: Enum.join(names, <<0>>) <> <<0>>] ++ opts
      )
    end
  end

  defp ok({:ok, _}), do: :ok
  defp ok(error), do: error

  @doc "Parses `git diff --numstat -z` into file summaries (`OrchestrationV2CheckpointFileSummary`)."
  def numstat_files(numstat) do
    numstat
    |> String.split(<<0>>)
    |> parse_numstat([])
    |> Enum.sort_by(& &1["path"])
  end

  defp parse_numstat([], acc), do: acc

  defp parse_numstat([record | rest], acc) do
    case Regex.run(~r/^(\d+|-)\t(\d+|-)\t(.*)$/s, record) do
      # Renames and copies put the source and destination in the next two records.
      [_, added, deleted, ""] ->
        case rest do
          [_source, dest | rest] -> parse_numstat(rest, add_file(acc, dest, added, deleted))
          _ -> acc
        end

      [_, added, deleted, path] ->
        parse_numstat(rest, add_file(acc, path, added, deleted))

      nil ->
        parse_numstat(rest, acc)
    end
  end

  defp add_file(acc, "", _, _), do: acc

  defp add_file(acc, path, added, deleted),
    do: [
      %{
        "path" => path,
        "kind" => "modified",
        "additions" => count(added),
        "deletions" => count(deleted)
      }
      | acc
    ]

  defp count("-"), do: 0
  defp count(n), do: String.to_integer(n)

  defp git(cwd, args, opts \\ []), do: HalC2.Git.ok(cwd, args, opts)
end
