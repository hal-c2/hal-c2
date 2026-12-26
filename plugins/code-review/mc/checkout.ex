defmodule HalC2Plugins.CodeReview.Checkout do
  @moduledoc """
  The checkout a review's agent works in: a detached worktree, at the pull request's
  head, of the plugin's own bare clone of the repository. Both live under the plugin's
  data directory, so the user's repository is never fetched into or given a worktree.
  The clone is fetched over HTTP(S), which a service can where it may have no SSH
  agent: from GitHub with gh's credentials, from Forgejo with the token the MC reads
  it with.

  Every review of the repository shares that clone, with the commits of every pull
  request and the submodules this machine could fetch. A review in a sandbox that shows
  its agent the repository gets a worktree of a repository of its own instead, holding
  its own pull request's history alone (`prepare/8`'s `own`).
  """

  # The attempts whose refs a process holds: `{clone, attempt}` to its pid.
  @held HalC2Plugins.CodeReview.Checkout.Held

  # How long git has: a first fetch of a large repository takes minutes, as does its
  # worktree; the rest reads or writes a ref or two. What git writes back is capped.
  @fetch_ms 30 * 60_000
  @checkout_ms 15 * 60_000
  @submodules_ms 15 * 60_000
  @git_ms 2 * 60_000
  @git_bytes 8 * 1024 * 1024
  # The list of every file of a checkout (`keep_out/1`), which is not held.
  @listing_bytes 1024 * 1024 * 1024
  # What one review's host-side git may write on disk, on top of what is there: a
  # fetch into the shared clone, the worktree it checks out and its submodules.
  # Generous, as the deadlines are, so a large repository still gets through; a
  # pull request that would fill the disk fails instead. Tests name their own
  # through the `:code_review_fetch_bytes` and `:code_review_checkout_bytes`
  # application settings.
  @fetch_bytes 20 * 1024 * 1024 * 1024
  @checkout_bytes 20 * 1024 * 1024 * 1024
  # A clone past this is made anew once nothing uses it (`renew/2`), as nothing in it is
  # ever removed. A clone just made never is: one review writes no more. Tests name
  # their own as `:code_review_clone_bytes`.
  @clone_bytes @fetch_bytes + @checkout_bytes
  # A `.gitmodules` past this is not read to decide what may be fetched, so
  # nothing of it is.
  @gitmodules_bytes 1024 * 1024
  # How deep nested submodules are followed from a checkout.
  @submodule_depth 8
  # A report's comments are placed on a diff of their files alone, which a review
  # waits on; one past these is not parsed (`diff_lines/4`).
  @diff_ms 60_000
  @diff_bytes 8 * 1024 * 1024
  # The git commands that start programs of their own, which a deadline kills with them.
  @starting ~w(fetch submodule worktree)
  # How much of a refused head's history is told (`bound_head/4`), within `@git_bytes`.
  @refused_commits 100_000
  # `same_patch?/4` reads the whole change as one diff, bigger than `@git_bytes` covers.
  @patch_bytes 50_000_000

  # A commit's id, whole: all a fetch may ask a forge for besides a pull request's ref.
  @sha ~r/\A[0-9a-f]{40}\z/

  @doc """
  Fetches pull request `number` and its base branch `base` from `remote` into the bare
  clone at `clone`, made on first use, and puts the worktree at `path` on its head.
  `remote` is `%{"url"}` with how to sign in: `"gh" => true` for gh's credentials, or
  a `"username"` and `"token"`. Answers `{:ok, %{"path", "headSha", "baseSha",
  "mergeBase", "headRef", "baseRef"}}`: `baseSha` is the base branch as fetched,
  `mergeBase` nil when it shares no history with the head, and the two refs hold the
  head and base in the clone until `release/0`.

  `only` is the head the checkout must be at, or `:any`: a head fetched at another
  commit answers `{:error, {:head, sha, history}}` before the worktree is made, with
  nothing of it in the clone, no ref published and nothing checked out (`only` nil
  refuses every head). `history` is the ids of its commits the base branch does not
  have, `sha` included. It may instead
  bind the merge-base too, as `%{"headSha", "mergeBase"}`: a base fetched whose
  merge-base with that head is another commit, or none, answers
  `{:error, {:merge_base, sha}}` the same way, and a binding with no merge-base in
  it refuses every base. A bare sha binds the head alone, as does a function of
  the head fetched that answers whether it may be checked out.

  `head` is the head commit the forge last reported, or nil. GitHub can open a pull
  request without ever writing its `refs/pull/<number>/head`; when that ref is
  missing, the fetch asks for `head` itself, which `only` still binds. The ref can
  also stay behind the pull request's branch: `{:commit, sha}` as `head` asks for that
  commit alone and leaves the ref out of it.

  Every git it runs has a deadline (`@fetch_ms` for the fetch, `@checkout_ms` for the
  worktree, `@git_ms` for the rest), a cap on what it may write back and one on
  what it may write on disk, and is killed past any of them with the programs it
  started; the review then fails saying which bound it ran past.

  With `own`, a list of commits, the worktree is of a bare repository beside `path` that
  has the history of the head and base alone, and of those of `own` the clone has: the
  answer's `"repository"`. It goes with the checkout (`remove/2`).
  """
  def prepare(clone, path, %{"url" => url} = remote, number, base, only, head \\ nil, own \\ nil) do
    # Each attempt fetches into refs of its own: a stopped review's fetch may still
    # finish, and must not move the head or base this one reads.
    attempt = "refs/hal-c2/code-review/#{number}/attempt-#{System.unique_integer([:positive])}"

    # Held before it is let go of `alone/2`, so no other run renews the clone under it.
    opened =
      alone(clone, fn ->
        with :ok <- hold(clone, attempt) do
          renew(clone, attempt)
          init(clone, url)
        end
      end)

    pull = {number, head}

    with :ok <- opened,
         {:ok, checkout} <-
           prepare_attempt(clone, {path, own}, remote, url, pull, base, attempt, only) do
      {:ok,
       Map.merge(checkout, %{"headRef" => "#{attempt}/head", "baseRef" => "#{attempt}/base"})}
    else
      error ->
        release()
        error
    end
  end

  # Removes a clone grown past its bound, the store of submodules in it too, while no
  # run but `attempt`'s holds it and no checkout is a worktree of it: it is a cache, which
  # the next fetch fills again.
  # Removes only the plugin's own clone.
  # sobelow_skip ["Traversal.FileModule"]
  defp renew(clone, attempt) do
    max = Application.get_env(:hal_c2, :code_review_clone_bytes, @clone_bytes)

    held =
      for [other] <- :ets.match(@held, {{clone, :"$1"}, :_}),
          other != attempt and held?(clone, other),
          do: other

    if held == [] and File.dir?(clone) and HalC2.Git.tree_bytes(clone) > max do
      git(clone, ["worktree", "prune"])

      if File.ls(Path.join(clone, "worktrees")) in [{:ok, []}, {:error, :enoent}],
        do: File.rm_rf(clone)
    end
  end

  @doc """
  Makes the table of the attempts being held, owned by the calling process: the
  plugin's server, which the runs holding them are linked to. It is this machine's
  alone, as the clones are: a lookup in it asks no other node.
  """
  def start do
    if :ets.whereis(@held) == :undefined,
      do: :ets.new(@held, [:named_table, :public, :set, read_concurrency: true])

    :ok
  end

  # Records this process as the holder of `attempt`'s refs, until `release/0` or its end.
  defp hold(clone, attempt) do
    if :ets.insert_new(@held, {{clone, attempt}, self()}) do
      Process.put(__MODULE__, [{clone, attempt} | Process.get(__MODULE__, [])])
      :ok
    else
      {:error, "Another checkout holds #{attempt}."}
    end
  rescue
    ArgumentError -> {:error, "The code review plugin is not running."}
  end

  # Whether a process still holds `attempt`, forgetting a holder that ended.
  defp held?(clone, attempt) do
    case :ets.lookup(@held, {clone, attempt}) do
      [{_key, pid}] ->
        if Process.alive?(pid) do
          true
        else
          :ets.delete(@held, {clone, attempt})
          false
        end

      [] ->
        false
    end
  end

  @doc """
  Drops the refs of the checkouts this process prepared, which hold the head and base
  they fetched until a sandbox is made from them. Those of a process that ends first
  are dropped by the next checkout of the pull request.
  """
  def release do
    for {clone, attempt} <- Process.delete(__MODULE__) || [] do
      drop(clone, attempt)
      if :ets.whereis(@held) != :undefined, do: :ets.delete(@held, {clone, attempt})
    end

    :ok
  end

  # Removes only the review's own repository (`own_repository/1`).
  # sobelow_skip ["Traversal.FileModule"]
  defp prepare_attempt(clone, {path, own}, remote, url, {number, _} = pull, base, attempt, only) do
    head_ref = "refs/hal-c2/code-review/#{number}/head"
    base_ref = "refs/hal-c2/code-review/#{number}/base"

    with {:ok, {credentials, env}} <- credentials(clone, remote, url),
         {:ok, {head, base_sha, merge_base}} <-
           fetch_attempt(clone, credentials, env, url, pull, base, attempt, only),
         refs = [{head_ref, head}, {base_ref, base_sha}],
         :ok <- publish(clone, refs),
         {:ok, repository} <- repository(clone, path, refs, own),
         :ok <- alone(repository, fn -> place(repository, path, head) end),
         :ok <- if(own, do: keep_out(path), else: :ok) do
      checkout = %{
        "path" => path,
        "headSha" => head,
        "baseSha" => base_sha,
        "mergeBase" => merge_base
      }

      {:ok, if(own, do: Map.put(checkout, "repository", repository), else: checkout)}
    else
      error ->
        if own, do: for(made <- [path, own_repository(path)], do: File.rm_rf(made))
        error
    end
  end

  # The repository the worktree at `path` is made of: the shared clone, or with `own` one
  # of the review's own, with the clone's `refs` and what of `own` it has. Fetched from the
  # clone as from any other repository, so git sends what those commits reach and nothing
  # else of it; asked for by id, which git's protocol 2 allows for any commit.
  defp repository(clone, _path, _refs, nil), do: {:ok, clone}

  # Named for the review's checkout (`own_repository/1`).
  # sobelow_skip ["Traversal.FileModule"]
  defp repository(clone, path, refs, own) do
    repository = own_repository(path)
    File.rm_rf(repository)
    File.mkdir_p!(Path.dirname(repository))

    known =
      for sha <- Enum.uniq(own),
          is_binary(sha) and Regex.match?(@sha, sha),
          match?({:ok, _}, git(clone, ["cat-file", "-e", sha <> "^{commit}"])),
          do: {"refs/hal-c2/code-review/reviewed/#{sha}", sha}

    with {:ok, _} <-
           git(Path.dirname(repository), ["init", "-q", "--bare", "--template=", repository]),
         {:ok, _} <-
           git(
             repository,
             [
               "-c",
               "protocol.version=2",
               "-c",
               "gc.auto=0",
               "-c",
               "maintenance.auto=false",
               "-c",
               "fetch.unpackLimit=1",
               "fetch",
               "-q",
               "--no-tags",
               "--no-write-fetch-head",
               clone
             ] ++ for({ref, sha} <- refs ++ known, do: "+#{sha}:#{ref}"),
             [{"GIT_ALLOW_PROTOCOL", "file"}],
             timeout: @checkout_ms,
             watch: repository,
             max_write_bytes: Application.get_env(:hal_c2, :code_review_fetch_bytes, @fetch_bytes)
           ),
         do: {:ok, repository}
  end

  # Beside the checkout and named for it, as a hidden file: what lists the checkouts
  # passes over it, and `remove/2` and the sweep know whose it is.
  defp own_repository(path),
    do: Path.join(Path.dirname(path), ".#{Path.basename(path)}.git")

  @doc """
  The repositories of their own (`prepare/8`) in the pull request's folder `dir`, each as
  the path of the checkout it was made for.
  """
  def own_checkouts(dir) do
    for repository <- Path.wildcard(Path.join(dir, ".*.git"), match_dot: true),
        do: Path.join(dir, repository |> Path.basename(".git") |> String.trim_leading("."))
  end

  # Serialises fetches into one clone's object store, so concurrent reviews do not
  # inflate each other's write-bound measurements. The fetch goes into a repository of
  # its own (`incoming/2`) that borrows the clone's objects, so it downloads only what
  # is new and nothing in the clone names what it wrote until it has finished: then its
  # packs are moved into the clone and the attempt refs set. A failed fetch, and one of
  # a head or base `only` refuses, is removed by removing that repository, leaving the
  # clone, and whatever an agent's own git wrote into it meanwhile, as it was. Answers
  # `{:ok, {head, base, merge_base}}`.
  # Removes only folders of the plugin's own clone.
  # sobelow_skip ["Traversal.FileModule"]
  defp fetch_attempt(clone, credentials, env, url, {number, known}, base, attempt, only) do
    fetching(clone, fn ->
      sweep(clone, number)
      # Fetches are serialised, so any incoming repository left now is one whose fetch
      # was stopped.
      File.rm_rf(Path.join(clone, "hal-c2-incoming"))
      max_write = Application.get_env(:hal_c2, :code_review_fetch_bytes, @fetch_bytes)

      with {:ok, incoming} <- incoming(clone, attempt) do
        # Removed in `after`, under the fetch lock, so a fetch whose run Stop ended in
        # the middle leaves none of what it wrote (#1855). It is this attempt's own, so
        # no other run's fetch is touched.
        try do
          fetch = &fetch(incoming, credentials, env, url, &1, base, max_write)

          with {:ok, _} <- fetch_head(fetch, number, known),
               {:ok, head} <- git(incoming, ["rev-parse", "refs/head"]),
               {:ok, base_sha} <- git(incoming, ["rev-parse", "refs/base"]),
               :ok <- bound_head(incoming, only, head, base_sha),
               merge_base <- common(incoming, base_sha, head),
               :ok <- bound(only, :merge_base, merge_base),
               :ok <- absorb(incoming, clone),
               :ok <- publish(clone, [{"#{attempt}/head", head}, {"#{attempt}/base", base_sha}]) do
            {:ok, {head, base_sha, merge_base}}
          else
            error ->
              drop(clone, attempt)
              error
          end
        after
          File.rm_rf(incoming)
        end
      end
    end)
  end

  # The pull request's head ref, or `known` when the forge never wrote that ref: a
  # pull request GitHub opened without `refs/pull/<number>/head` is otherwise never
  # reviewable, though its head commit is on the forge.
  defp fetch_head(fetch, _number, {:commit, sha}) do
    if Regex.match?(@sha, sha),
      do: fetch.(sha),
      else: {:error, "#{inspect(sha)} is not the id of a commit."}
  end

  defp fetch_head(fetch, number, known) do
    pull = "refs/pull/#{number}/head"

    case fetch.(pull) do
      {:error, "git fetch failed: " <> said} = error ->
        if known && Regex.match?(@sha, known) &&
             String.contains?(said, "couldn't find remote ref #{pull}"),
           do: fetch.(known),
           else: error

      other ->
        other
    end
  end

  defp fetch(incoming, credentials, env, url, head, base, max_write) do
    git(
      incoming,
      credentials ++
        [
          # A transfer under 1 KB/s for a minute is dropped long before the deadline.
          "-c",
          "http.lowSpeedLimit=1000",
          "-c",
          "http.lowSpeedTime=60",
          # No repack behind the fetch: it would write past the bound.
          "-c",
          "gc.auto=0",
          "-c",
          "maintenance.auto=false",
          # What it receives stays one pack, never loose objects, so moving
          # its packs moves all it wrote.
          "-c",
          "fetch.unpackLimit=1",
          "fetch",
          "-q",
          "--no-tags",
          "--no-write-fetch-head",
          "--",
          url,
          "+#{head}:refs/head",
          "+refs/heads/#{base}:refs/base"
        ],
      env,
      timeout: @fetch_ms,
      watch: incoming,
      max_write_bytes: max_write
    )
  end

  # A bare repository under `clone` for `attempt`'s fetch, with the clone's objects as
  # its alternate: git sends what the clone has (its refs included) as what it need not
  # download. Made with no template, so it starts with no hooks.
  # The attempt's name is the MC's, never the pull request's.
  # sobelow_skip ["Traversal.FileModule"]
  defp incoming(clone, attempt) do
    incoming = Path.join([clone, "hal-c2-incoming", Path.basename(attempt)])
    File.mkdir_p!(Path.dirname(incoming))

    with {:ok, _} <-
           git(Path.dirname(incoming), ["init", "-q", "--bare", "--template=", incoming]),
         :ok <-
           File.write(
             Path.join([incoming, "objects", "info", "alternates"]),
             Path.join(clone, "objects") <> "\n"
           ) do
      {:ok, incoming}
    else
      {:error, reason} when is_atom(reason) ->
        {:error, "Could not make the fetch's repository: #{:file.format_error(reason)}."}

      error ->
        error
    end
  end

  # Moves the packs `incoming` received into `clone`, each pack's index last: git finds
  # a pack by its index, so another git in the clone never sees an index without its
  # pack. The two are on one filesystem, so each move is a rename. A `.keep` left by a
  # fetch cut short stays behind, to be removed with `incoming`.
  # Both are folders of the plugin's own clone.
  # sobelow_skip ["Traversal.FileModule"]
  defp absorb(incoming, clone) do
    from = Path.join([incoming, "objects", "pack"])
    to = Path.join([clone, "objects", "pack"])
    File.mkdir_p!(to)

    files =
      case File.ls(from) do
        {:ok, files} -> Enum.reject(files, &String.ends_with?(&1, ".keep"))
        {:error, _} -> []
      end

    {indexes, rest} = Enum.split_with(files, &String.ends_with?(&1, ".idx"))

    Enum.reduce_while(rest ++ indexes, :ok, fn file, :ok ->
      case File.rename(Path.join(from, file), Path.join(to, file)) do
        :ok ->
          {:cont, :ok}

        {:error, reason} ->
          {:halt,
           {:error, "Could not move #{file} into the clone: #{:file.format_error(reason)}."}}
      end
    end)
  end

  # The merge-base of `base` and `head` in `clone`, read before anything is
  # published or placed, so a base that is not the bound one is refused with
  # nothing checked out. Nil when the two have no common ancestor, as after the
  # base branch was rewritten: a merge-base git did not find is not one the
  # sandbox can check its checkout for.
  defp common(clone, base, head) do
    case git(clone, ["merge-base", base, head], [], timeout: @checkout_ms) do
      {:ok, sha} when sha != "" -> sha
      _ -> nil
    end
  end

  # `bound/3` of the head, with what it adds to the base (`prepare/8`): nothing of a
  # refused head is kept to ask later.
  defp bound_head(incoming, only, head, base) do
    with {:error, {:head, sha}} <- bound(only, :head, head),
         {:ok, commits} <-
           git(incoming, ["rev-list", "--max-count=#{@refused_commits}", sha, "^" <> base], [],
             timeout: @checkout_ms
           ),
         do: {:error, {:head, sha, Enum.uniq([sha | String.split(commits, "\n", trim: true)])}}
  end

  # Whether what was fetched is what `only` binds (`prepare/8`): its head, and its
  # merge-base where one is bound.
  defp bound(:any, _what, _sha), do: :ok

  defp bound(%{} = only, :head, sha),
    do: if(only["headSha"] == sha, do: :ok, else: {:error, {:head, sha}})

  # A binding with no merge-base in it binds a base no one saw: it refuses every one,
  # as a base sharing no history with the head does.
  defp bound(%{} = only, :merge_base, sha) do
    if is_binary(sha) and only["mergeBase"] == sha,
      do: :ok,
      else: {:error, {:merge_base, sha}}
  end

  defp bound(only, :head, sha) when is_function(only, 1),
    do: if(only.(sha), do: :ok, else: {:error, {:head, sha}})

  defp bound(only, :head, sha), do: if(only == sha, do: :ok, else: {:error, {:head, sha}})
  defp bound(_only, :merge_base, _sha), do: :ok

  # The pull request's refs, which keep what the last checkout of it fetched, are set
  # to what this attempt fetched. A sandbox is made from the attempt's own refs, which
  # an attempt stopped meanwhile cannot move.
  defp publish(clone, refs) do
    Enum.reduce_while(refs, :ok, fn {ref, sha}, :ok ->
      case git(clone, ["update-ref", ref, sha]) do
        {:ok, _} -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp drop(clone, attempt) do
    for side <- ~w(head base), do: git(clone, ["update-ref", "-d", "#{attempt}/#{side}"])
    :ok
  end

  # The refs of attempts no process holds any more: a stopped review's fetch that
  # finished after it was stopped leaves its refs, as nothing is left to drop them. A
  # live attempt is held in `@held` until it is released.
  defp sweep(clone, number) do
    with {:ok, refs} <-
           git(clone, [
             "for-each-ref",
             "--format=%(refname)",
             "refs/hal-c2/code-review/#{number}/"
           ]) do
      refs
      |> String.split("\n", trim: true)
      |> Enum.flat_map(fn ref ->
        case Regex.run(~r{^(.+/attempt-\d+)/(?:head|base)$}, ref) do
          [_, attempt] -> [attempt]
          _ -> []
        end
      end)
      |> Enum.uniq()
      |> Enum.reject(&held?(clone, &1))
      |> Enum.each(&drop(clone, &1))
    end

    :ok
  end

  @doc """
  Checks out the submodules of the worktree at `path`, of the bare clone at `clone`,
  at the commits its head pins, nested ones included; `remote` signs in as for
  `prepare/8`, and `base` is the base branch's commit as fetched, or nil. Answers
  `:ok` at once when the head has no `.gitmodules`, else `:ok` or
  `{:error, reason}`: a checkout missing some submodules is still reviewed.

  Only a submodule this machine may fetch is fetched: one whose address is the
  base branch's for its path, or on a host the repository itself is fetched from
  or its base branch's `.gitmodules` already uses (a nested one's, the host of
  the submodule that pins it besides). The pull request writes the head's
  `.gitmodules`, so an address it moved to a host nothing here uses is never
  contacted, with this machine's SSH setup or credentials: that submodule is
  skipped, as a sandboxed review skips them all, and the reason names it. The
  credential helpers answer only for the repository's own origin (`credentials/3`).

  Git keeps a worktree's submodule repositories under its own admin directory in the
  clone, which `remove/2` takes with it. Each is cloned with the clone's shared store
  of submodule objects as an alternate, and what it fetched goes into the store after,
  so the next review downloads only what is new. Nothing is written to the clone's
  config, which every review of the repository shares: the submodules are made active
  and cloned from the head's `.gitmodules` for this command alone, each at its pinned
  commit whatever update strategy it names and in full whatever `shallow` says, over a
  checked certificate whatever the MC's environment configures. Only HTTP(S) and SSH
  are used, so a `.gitmodules` cannot point git at a local path, run a command through
  `ext::` or reach a `git://` server, which nothing times out. A transfer that stalls is
  dropped (HTTP under 1 KB/s for a minute, SSH that stops answering), and the whole
  update has `@submodules_ms` and a bound on what it writes on disk before it and
  what it started are killed.
  """
  def submodules(clone, path, remote, base \\ nil)

  def submodules(clone, path, %{"url" => url} = remote, base) do
    if regular?(path, "HEAD", ".gitmodules") do
      store = Path.join(clone, "hal-c2-submodules")

      with {:ok, _} <- alone(clone, fn -> git(clone, ["init", "-q", "--bare", store]) end),
           {:ok, {credentials, env}} <- credentials(clone, remote, url),
           {:ok, checked} <- checked_config(path),
           {:ok, head} <- gitmodules(path, "HEAD"),
           {:ok, base_entries} <- if(base, do: gitmodules(path, base), else: {:ok, []}) do
        fetch = %{
          args: credentials,
          env: [{"GIT_ALLOW_PROTOCOL", "https:http:ssh"} | ssh_env() ++ checked ++ env],
          store: store,
          # Watch only this review's own worktree admin dir (where git stores every
          # nested submodule's repository) and its worktree path, measured from zero
          # so `place/3` and every nested submodule level share one checkout budget.
          watch: [worktree_dir(clone, path), path],
          max_write_bytes:
            Application.get_env(:hal_c2, :code_review_checkout_bytes, @checkout_bytes)
        }

        approved = approved_hosts(url, base_entries)
        base_by_path = Map.new(base_entries, &{&1.path, &1.url})

        updated =
          fetch_level(path, head, base_by_path, approved, host_of(url), fetch, @submodule_depth)

        # What the update fetched before it failed or ran out of time still reaches the
        # store, as removing the checkout takes it; the error still tells the agent.
        # Skip storing on a write-bound breach so oversized objects stay out of the store.
        unless match?({:error, reason} when is_binary(reason), updated) and
                 write_bound_error?(elem(updated, 1)) do
          store(store, path)
        end

        case updated do
          {:ok, []} ->
            :ok

          {:ok, skipped} ->
            {:error,
             "these submodules were not fetched, as their addresses are neither " <>
               "the base branch's for them nor on a host the repository or its base " <>
               "branch already uses: #{Enum.join(skipped, ", ")}"}

          error ->
            error
        end
      end
    else
      :ok
    end
  end

  # Fetches the trusted submodules of the repository at `dir` (`entries`, its
  # `.gitmodules` at HEAD) at their pinned commits, then theirs in turn, to
  # `depth`: `{:ok, skipped}` with the paths, relative to `dir`, that were not
  # fetched, or git's error. One level at a time rather than git's `--recursive`,
  # so every address is decided on before anything is fetched from it.
  #
  # Only an entry whose path HEAD pins a commit at is a submodule. `.gitmodules` can
  # name any folder, and one the pull request committed as files can hold a bare
  # repository, whose config would run programs of its choosing once git read it.
  defp fetch_level(dir, entries, base_by_path, approved, parent_host, fetch, depth) do
    with {:ok, pinned} <- pinned(dir, entries) do
      entries = Enum.filter(entries, &MapSet.member?(pinned, &1.path))
      fetch_pinned(dir, entries, base_by_path, approved, parent_host, fetch, depth)
    end
  end

  defp fetch_pinned(dir, entries, base_by_path, approved, parent_host, fetch, depth) do
    {trusted, skipped} =
      Enum.split_with(entries, &trusted?(&1, base_by_path, approved, parent_host))

    updated =
      if trusted == [] do
        {:ok, ""}
      else
        git(
          dir,
          fetch.args ++
            [
              "-c",
              "submodule.active=.",
              "-c",
              "http.lowSpeedLimit=1000",
              "-c",
              "http.lowSpeedTime=60",
              "submodule",
              "update",
              # A `.gitmodules` entry's `update = none` (or another strategy) is
              # not followed: every submodule gets the commit the head pins.
              "--checkout",
              # A `shallow = true` entry is not followed either: the store a shallow
              # clone feeds turns shallow, and git refuses a shallow `--reference`.
              "--no-recommend-shallow",
              "--reference",
              fetch.store,
              "--"
              # Literal pathspecs, so a path spelled like a pattern cannot pick
              # a submodule that was decided against.
              | Enum.map(trusted, &":(literal)#{&1.path}")
            ],
          fetch.env,
          timeout: @submodules_ms,
          watch: fetch.watch,
          write_baseline: 0,
          max_write_bytes: fetch.max_write_bytes
        )
      end

    with {:ok, _} <- updated do
      initial = Enum.map(skipped, & &1.path)

      if depth > 0 do
        Enum.reduce_while(trusted, {:ok, initial}, fn entry, {:ok, acc} ->
          case fetch_nested(dir, entry, approved, fetch, depth - 1) do
            {:ok, paths} -> {:cont, {:ok, acc ++ paths}}
            error -> {:halt, error}
          end
        end)
      else
        {:ok, initial}
      end
    end
  end

  # The paths of `entries` that HEAD of the repository at `dir` pins a commit at.
  defp pinned(_dir, []), do: {:ok, MapSet.new()}

  defp pinned(dir, entries) do
    args = ["ls-tree", "-z", "HEAD", "--" | Enum.map(entries, & &1.path)]

    with {:ok, listed} <- raw_git(dir, args, [{"GIT_LITERAL_PATHSPECS", "1"}]) do
      {:ok,
       for(
         "160000 commit " <> rest <- String.split(listed, <<0>>),
         into: MapSet.new(),
         do: rest |> String.split("\t", parts: 2) |> List.last()
       )}
    end
  end

  # The trusted submodules the submodule `entry` of `dir` pins, fetched as its own
  # level: `{:ok, skipped}` (paths relative to `dir`) or an error. A level whose
  # `.gitmodules` cannot be read fetches none of it.
  defp fetch_nested(dir, entry, approved, fetch, depth) do
    sub = Path.join(dir, entry.path)

    if regular?(sub, "HEAD", ".gitmodules") do
      host =
        case git(sub, ["config", "remote.origin.url"]) do
          {:ok, from} when from != "" -> host_of(from)
          _ -> nil
        end

      approved = if is_binary(host), do: MapSet.put(approved, host), else: approved

      case gitmodules(sub, "HEAD") do
        {:ok, entries} ->
          case fetch_level(sub, entries, %{}, approved, host, fetch, depth) do
            {:ok, skipped} -> {:ok, Enum.map(skipped, &Path.join(entry.path, &1))}
            error -> error
          end

        {:error, _} ->
          {:ok, [entry.path]}
      end
    else
      {:ok, []}
    end
  end

  # Whether the submodule `entry` may be fetched on this machine: its address is
  # the base branch's for its path, or its host (a relative address takes the host
  # of the repository that pins it) is one already in use here.
  defp trusted?(entry, base_by_path, approved, parent_host) do
    host = effective_host(entry.url, parent_host)

    base_by_path[entry.path] == entry.url or
      (is_binary(host) and MapSet.member?(approved, host))
  end

  # The hosts a checkout's submodules may be fetched from: the repository's own,
  # and every host its base branch's `.gitmodules` uses.
  defp approved_hosts(url, base_entries) do
    own = host_of(url)

    [own | Enum.map(base_entries, &effective_host(&1.url, own))]
    |> Enum.filter(&is_binary/1)
    |> MapSet.new()
  end

  defp effective_host(url, parent_host) do
    case host_of(url) do
      :relative -> parent_host
      host -> host
    end
  end

  @doc """
  The host the address `url` fetches from, lowercased, read as git reads it: a URL's
  (`scheme://`), or an SCP-like SSH address's (`host:path`, `user@host:path`: a colon
  before any slash, and not a one-letter drive such as `C:`). `:relative` for one git
  resolves against the address of the repository that pins it (`./`, `../`), nil for
  a local path or anything with no host.
  """
  def host_of(url) when is_binary(url) do
    cond do
      String.starts_with?(url, ["./", "../"]) ->
        :relative

      url =~ ~r{^[A-Za-z][A-Za-z0-9+.-]*://} ->
        case URI.parse(url) do
          %URI{host: host} when is_binary(host) and host != "" -> String.downcase(host)
          _ -> nil
        end

      true ->
        case Regex.run(~r"^(?:[^@/:]+@)?([^@/:]{2,}):", url) do
          [_, host] -> String.downcase(host)
          _ -> nil
        end
    end
  end

  def host_of(_url), do: nil

  # The submodules `.gitmodules` names at `sha` of the repository at `dir`, as
  # `{:ok, [%{name, path, url}]}`, read from git's tree and parsed by git as the
  # fetch would: `{:ok, []}` when the commit has none, an error when it is past
  # `@gitmodules_bytes` or git cannot read it, in which case none of it is fetched.
  defp gitmodules(dir, sha) do
    case blob(dir, sha, ".gitmodules") do
      nil ->
        {:ok, []}

      {_object, size} when size > @gitmodules_bytes ->
        {:error,
         "the .gitmodules at #{sha} is larger than #{@gitmodules_bytes} bytes, " <>
           "so none of its submodules were fetched"}

      {object, _size} ->
        with {:ok, listed} <- raw_git(dir, ["config", "--blob", object, "--list", "-z"]) do
          {:ok, parse_gitmodules(listed)}
        end
    end
  end

  # `gitmodules/2`'s entries from `git config --list -z`: one `key\nvalue` per
  # NUL, keys `submodule.<name>.path` and `.url`, in the order they are named.
  # An entry with no path or no address is no submodule to fetch.
  defp parse_gitmodules(listed) do
    listed
    |> String.split(<<0>>)
    |> Enum.reduce({[], %{}}, fn entry, {names, by_name} ->
      with [key, value] <- String.split(entry, "\n", parts: 2),
           [_, name, field] <- Regex.run(~r/^submodule\.(.+)\.(path|url)$/, key) do
        names = if Map.has_key?(by_name, name), do: names, else: [name | names]
        {names, Map.update(by_name, name, %{field => value}, &Map.put(&1, field, value))}
      else
        _ -> {names, by_name}
      end
    end)
    |> then(fn {names, by_name} ->
      names
      |> Enum.reverse()
      |> Enum.flat_map(fn name ->
        case by_name[name] do
          %{"path" => path, "url" => url} when path != "" and url != "" ->
            [%{name: name, path: path, url: url}]

          _ ->
            []
        end
      end)
    end)
  end

  # The command-scope configuration the MC's environment hands git (`GIT_CONFIG_COUNT`,
  # `GIT_CONFIG_PARAMETERS` and the files they include), as git itself reads it, minus
  # every `sslVerify`, given back as `GIT_CONFIG_COUNT` entries that replace it. The
  # token's helper answers for every submodule on its server, nested ones too, whose
  # URLs are not known before the update fetches them: with no `http.<url>.sslVerify`
  # left for any of them, and the file-based configuration already left out, a token
  # only goes over a checked certificate.
  defp checked_config(path) do
    with {:ok, listed} <- git(path, ["config", "--list", "--show-scope", "-z"]) do
      entries =
        listed
        |> String.split(<<0>>)
        |> Enum.chunk_every(2, 2, :discard)
        |> Enum.flat_map(fn
          ["command", entry] ->
            case String.split(entry, "\n", parts: 2) do
              [key, value] -> [{key, value}]
              # A key with no value is true; an empty one would be false.
              [key] -> [{key, "true"}]
            end

          _ ->
            []
        end)
        # Includes are already expanded into what they hold. An `includeIf` that would
        # match only a submodule's gitdir is lost on purpose: re-exported, its file could
        # turn `sslVerify` off again.
        |> Enum.reject(fn {key, _} ->
          String.ends_with?(key, ".sslverify") or String.starts_with?(key, "include.") or
            String.starts_with?(key, "includeif.")
        end)

      count = String.to_integer(System.get_env("GIT_CONFIG_COUNT") || "0")

      stale =
        for n <- length(entries)..(count - 1)//1,
            name <- ["GIT_CONFIG_KEY_#{n}", "GIT_CONFIG_VALUE_#{n}"],
            do: {name, nil}

      set =
        entries
        |> Enum.with_index()
        |> Enum.flat_map(fn {{key, value}, n} ->
          [{"GIT_CONFIG_KEY_#{n}", key}, {"GIT_CONFIG_VALUE_#{n}", value}]
        end)

      {:ok,
       [
         {"GIT_CONFIG_PARAMETERS", nil},
         {"GIT_CONFIG_COUNT", Integer.to_string(length(entries))} | set ++ stale
       ]}
    end
  rescue
    ArgumentError -> {:error, "GIT_CONFIG_COUNT in the MC's environment is not a number."}
  end

  # SSH that gives up on a server that does not connect or stops answering, unless the
  # MC's environment names its own SSH command or program (`GIT_SSH_COMMAND` or
  # `GIT_SSH`, a wrapper ours would override), which the overall timeout still bounds.
  defp ssh_env do
    if System.get_env("GIT_SSH_COMMAND") in [nil, ""] and System.get_env("GIT_SSH") in [nil, ""],
      do: [
        {"GIT_SSH_COMMAND",
         "ssh -o BatchMode=yes -o ConnectTimeout=30 -o ServerAliveInterval=15 -o ServerAliveCountMax=4"}
      ],
      else: []
  end

  # Puts the objects of the checkout's submodules into the store, under refs named for
  # each one's remote so a later clone of it finds them, as far as it can: the checkout
  # is whole without them. Git never collects garbage in the store (`gc.auto=0`), as the
  # checkouts borrowing its objects do not hold its refs. Paths come NUL-separated, as a
  # submodule's path can hold any character but NUL, leading and trailing spaces included,
  # so that output is read untrimmed.
  defp store(store, path) do
    with {:ok, paths} <-
           raw_git(path, [
             "submodule",
             "foreach",
             "--recursive",
             "--quiet",
             ~S(printf '%s\0' "$displaypath")
           ]) do
      for sub <- paths |> String.split(<<0>>) |> Enum.drop(-1),
          sub = Path.join(path, sub),
          {:ok, from} <- [git(sub, ["config", "remote.origin.url"])] do
        key = :crypto.hash(:sha256, from) |> Base.encode16(case: :lower) |> binary_part(0, 16)

        git(
          store,
          [
            "-c",
            "gc.auto=0",
            "fetch",
            "-q",
            "--no-tags",
            "--no-write-fetch-head",
            sub,
            "+HEAD:refs/hal-c2/submodules/#{key}/head",
            "+refs/remotes/origin/*:refs/hal-c2/submodules/#{key}/remotes/*"
          ],
          [{"GIT_ALLOW_PROTOCOL", "file"}]
        )
      end
    end

    :ok
  end

  @doc """
  Removes the worktree at `path` from the repository at `root`, if it is there, and the
  repository of its own it may have (`prepare/8`). With `root` nil, the clone went with
  its project and the checkout is files alone.
  """
  # As in `place/3`, and the repository beside it.
  # sobelow_skip ["Traversal.FileModule"]
  def remove(root, path) do
    if root do
      alone(root, fn ->
        git(root, ["worktree", "remove", "--force", path])
        HalC2.Paths.remove_tree(path)
        git(root, ["worktree", "prune"])
      end)
    end

    HalC2.Paths.remove_tree(path)
    File.rm_rf(own_repository(path))
    :ok
  end

  @doc """
  Whether the change `old_base`..`old_head` in the repository at `clone` is the change
  between a checkout's (`prepare/8`'s answer) `"mergeBase"` and `"headSha"`: the same
  `git patch-id --stable` of the diff from the merge base, as after a rebase that only
  moved the change. False when either range is empty, a commit is missing (a force-push
  took the old head away and it was never fetched) or git fails.

  Each diff has `@git_ms` and `@patch_bytes` before it is given up, the same bound as
  the plugin's other quick reads, only with room for a whole change's diff, and is
  streamed through a scratch file into `git patch-id`, never held whole.
  """
  def same_patch?(clone, old_base, old_head, %{"mergeBase" => new_base, "headSha" => new_head}) do
    ranges = [{old_base, old_head}, {new_base, new_head}]

    if Enum.all?(ranges, fn {base, head} -> is_binary(base) and is_binary(head) end) do
      case Enum.map(ranges, &patch_id(clone, &1)) do
        [{:ok, id}, {:ok, id}] -> true
        _ -> false
      end
    else
      false
    end
  end

  # The patch id of the diff `base`..`head`, `:none` when it is empty, git fails, or it
  # ran past `@patch_bytes` or `@git_ms`. The diff is written to a scratch file as
  # git produces it (no more of it than `@patch_bytes`, past which the run is
  # truncated and given up) and streamed from there into `git patch-id`, so a
  # whole change's diff is never in the MC's memory. The scratch file goes on
  # every exit.
  # sobelow_skip ["Traversal.FileModule"]
  defp patch_id(clone, {base, head}) do
    diff = ["diff", "--no-color", "--no-ext-diff", "--full-index", "--binary", base, head]
    file = Path.join(System.tmp_dir!(), "hal-c2-patch-#{System.unique_integer([:positive])}")

    try do
      {:ok, out} = File.open(file, [:write, :binary])
      written = :atomics.new(1, [])

      feed = fn chunk ->
        size = :atomics.add_get(written, 1, byte_size(chunk))
        if size - byte_size(chunk) < @patch_bytes, do: IO.binwrite(out, chunk)
      end

      diffed = raw_git(clone, diff, [], max_bytes: @patch_bytes, on_stdout: feed)
      File.close(out)

      with {:ok, _} <- diffed,
           true <- :atomics.get(written, 1) > 0,
           {:ok, id} <-
             raw_git(clone, ["patch-id", "--stable"], [], input: File.stream!(file, 65_536, [])),
           [id | _] <- String.split(id) do
        {:ok, id}
      else
        _ -> :none
      end
    after
      File.rm(file)
    end
  end

  @doc """
  The text of `file` at commit `sha` in the checkout at `path`, or nil when the commit
  has no such regular file, it is over `limit` bytes or it is not UTF-8 text. It is read
  from git rather than the worktree: the pull request decides what the worktree holds,
  links included.
  """
  def read(path, sha, file, limit) do
    with {object, size} <- blob(path, sha, file),
         true <- size <= limit,
         {:ok, text} <- git(path, ["cat-file", "blob", object], [], max_bytes: limit),
         true <- String.valid?(text) do
      text
    else
      _ -> nil
    end
  end

  @doc """
  Whether commit `sha` of the checkout at `path` has a regular file at `file`, read
  from git's tree rather than the worktree, whose links the pull request decides.
  """
  def regular?(path, sha, file), do: blob(path, sha, file) != nil

  # `{object, size}` of the regular file `file` at `sha`, or nil.
  defp blob(path, sha, file) do
    with {:ok, entry} <-
           git(path, ["ls-tree", "-l", sha, "--", file], [{"GIT_LITERAL_PATHSPECS", "1"}]),
         [mode, "blob", object, size | _] when mode in ~w(100644 100755) <- String.split(entry),
         {size, ""} <- Integer.parse(size) do
      {object, size}
    else
      _ -> nil
    end
  end

  @doc """
  The lines of the change `from`..`to` in the checkout at `path`, of the files in
  `files`, a review comment can sit on, as `{:ok, %{path => %{{side, line} => kind}}}`:
  `side` is `"new"` or `"old"` and `kind` is `"added"`, `"deleted"` or `"context"`.
  No file asks git nothing. `:error` when git failed, or its diff ran past `@diff_ms`
  or `@diff_bytes`: a diff cut short would place a comment on the wrong line.

  The diff is of `files` and the paths they were renamed or copied from or to, so a
  renamed file still reads as a rename rather than as a file added whole. It is
  parsed as git writes it, a line at a time, so the MC holds the lines a comment
  can sit on and never the diff itself.
  """
  def diff_lines(_path, _from, _to, []), do: {:ok, %{}}

  def diff_lines(path, from, to, files) do
    opts = [
      timeout: @diff_ms,
      max_bytes: Application.get_env(:hal_c2, :code_review_diff_bytes, @diff_bytes)
    ]

    diff = ["diff", "--no-color", "--no-ext-diff", "--no-textconv"]

    with {:ok, changed} <- raw_git(path, diff ++ ["--name-status", "-z", from, to], [], opts),
         [_ | _] = paths <- touching(changed, files),
         {:ok, parsed} <- streamed_diff(path, diff ++ ["-U3", from, to, "--" | paths], opts) do
      {:ok, parsed}
    else
      [] -> {:ok, %{}}
      _ -> :error
    end
  end

  # The comment lines of one `git diff`, parsed from its output as it arrives:
  # chunks are fed a line at a time (`parse_line/2`), the last partial line kept
  # for the next chunk. The feed runs in git's streaming process, so the parse
  # is kept in an agent of its own. Git is stopped with the chunk that takes it
  # past `:max_bytes` (`HalC2.Git.run/3`), so no more than that is ever parsed.
  defp streamed_diff(path, args, opts) do
    {:ok, agent} = Agent.start_link(fn -> {%{}, nil, 0, 0, false, ""} end)

    feed = fn chunk ->
      Agent.update(agent, fn {files, file, old, new, header?, partial} ->
        parts = String.split(partial <> chunk, "\n")
        {lines, [partial]} = Enum.split(parts, -1)

        {files, file, old, new, header?} =
          Enum.reduce(lines, {files, file, old, new, header?}, &parse_line/2)

        {files, file, old, new, header?, partial}
      end)
    end

    result =
      raw_git(path, args, [{"GIT_LITERAL_PATHSPECS", "1"}], opts ++ [on_stdout: feed])

    parsed =
      Agent.get(agent, fn {files, file, old, new, header?, partial} ->
        if partial == "",
          do: files,
          else: elem(parse_line(partial, {files, file, old, new, header?}), 0)
      end)

    Agent.stop(agent)

    with {:ok, _} <- result, do: {:ok, parsed}
  end

  # The changed paths of `--name-status -z` output in an entry that names one of
  # `files`: a rename or copy (`R<score>`, `C<score>`) names its old and new path.
  defp touching(changed, files) do
    changed
    |> String.split(<<0>>)
    |> entries([])
    |> Enum.filter(fn paths -> Enum.any?(paths, &(&1 in files)) end)
    |> Enum.concat()
    |> Enum.uniq()
  end

  defp entries([<<kind, _::binary>>, from, to | rest], acc) when kind in [?R, ?C],
    do: entries(rest, [[from, to] | acc])

  defp entries([status, file | rest], acc) when status != "", do: entries(rest, [[file] | acc])
  defp entries(_rest, acc), do: acc

  @doc """
  The position `pullRequests.submitReview` takes for a comment on `line` of `file`
  (`side` `"new"` or `"old"`), or nil when the change does not show that line.
  """
  def position(lines, file, line, side) do
    case {side, get_in(lines, [file, {side, line}])} do
      {"new", "added"} -> %{"kind" => "added", "newLine" => line}
      {"new", "context"} -> %{"kind" => "context", "newLine" => line}
      {"old", "deleted"} -> %{"kind" => "deleted", "oldLine" => line}
      {"old", "context"} -> %{"kind" => "context", "side" => "left", "oldLine" => line}
      _ -> nil
    end
  end

  # One line of a diff into the parse `{files, file, old, new, header?}`. File
  # names are read from each file's header only, as a changed line can look
  # like one. A deleted file is named by its old path alone.
  defp parse_line(text, {files, file, old, new, header?} = acc) do
    cond do
      String.starts_with?(text, "diff --git ") ->
        {files, nil, 0, 0, true}

      header? and String.starts_with?(text, "--- ") ->
        {files, header_path(text, "a/") || file, 0, 0, true}

      header? and String.starts_with?(text, "+++ ") ->
        {files, header_path(text, "b/") || file, 0, 0, true}

      match = Regex.run(~r/^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@/, text) ->
        [_, old, new] = match
        {files, file, String.to_integer(old), String.to_integer(new), false}

      header? or file == nil ->
        acc

      String.starts_with?(text, "+") ->
        {mark(files, file, {"new", new}, "added"), file, old, new + 1, false}

      String.starts_with?(text, "-") ->
        {mark(files, file, {"old", old}, "deleted"), file, old + 1, new, false}

      String.starts_with?(text, " ") ->
        files =
          files |> mark(file, {"new", new}, "context") |> mark(file, {"old", old}, "context")

        {files, file, old + 1, new + 1, false}

      true ->
        acc
    end
  end

  # The path of a `---`/`+++` line, nil for /dev/null. Git quotes a path with
  # unusual characters as a C string ("a/\303\251.ts") and ends one with a space
  # in a tab.
  defp header_path(<<_marker::binary-size(4), path::binary>>, prefix) do
    path = String.trim_trailing(path, "\t")

    path =
      if String.starts_with?(path, "\"") and String.ends_with?(path, "\""),
        do: path |> binary_part(1, byte_size(path) - 2) |> unquote_c(<<>>),
        else: path

    if String.starts_with?(path, prefix), do: String.replace_prefix(path, prefix, "")
  end

  defp unquote_c(<<?\\, a, b, c, rest::binary>>, acc)
       when a in ?0..?3 and b in ?0..?7 and c in ?0..?7,
       do: unquote_c(rest, <<acc::binary, (a - ?0) * 64 + (b - ?0) * 8 + (c - ?0)>>)

  defp unquote_c(<<?\\, char, rest::binary>>, acc),
    do: unquote_c(rest, <<acc::binary, escaped(char)>>)

  defp unquote_c(<<char, rest::binary>>, acc), do: unquote_c(rest, <<acc::binary, char>>)
  defp unquote_c(<<>>, acc), do: acc

  defp escaped(?n), do: ?\n
  defp escaped(?t), do: ?\t
  defp escaped(?r), do: ?\r
  defp escaped(?a), do: 7
  defp escaped(?b), do: ?\b
  defp escaped(?f), do: ?\f
  defp escaped(?v), do: ?\v
  defp escaped(char), do: char

  defp mark(files, file, key, kind),
    do: Map.update(files, file, %{key => kind}, &Map.put(&1, key, kind))

  # Each review gets a worktree of its own, so whatever is left at `path` goes, and so
  # does what an add that failed or ran out of time wrote: the next attempt is at a
  # path of its own and would never clear it.
  # `path` is the review's checkout in the plugin's store, named by the MC.
  # sobelow_skip ["Traversal.FileModule"]
  defp place(root, path, sha) do
    File.rm_rf(path)
    git(root, ["worktree", "prune"])
    File.mkdir_p!(Path.dirname(path))
    admin = next_worktree_dir(root, path)

    case git(root, ["worktree", "add", "-q", "--detach", "--force", path, sha], [],
           timeout: @checkout_ms,
           watch: [admin, path],
           write_baseline: 0,
           max_write_bytes:
             Application.get_env(:hal_c2, :code_review_checkout_bytes, @checkout_bytes)
         ) do
      {:ok, _} ->
        :ok

      # An add cut off keeps its entry locked as initializing, which prune skips.
      error ->
        git(root, ["worktree", "unlock", path])
        File.rm_rf(path)
        git(root, ["worktree", "prune"])
        error
    end
  end

  # Marks the submodules of the checkout at `path` as not checked out (`skip-worktree`),
  # so no git run in it, the MC's or the user's, looks into their folders. They are empty
  # and the sandboxed agent can write in them: a repository it makes there names programs in
  # its own config (`filter.<name>.clean`), which a `git status` of the checkout runs
  # outside the sandbox. The mark is in the index, which the agent can only read, and holds
  # whatever its `.gitmodules` says. The listing is read as it arrives, as it names every file.
  defp keep_out(path) do
    {:ok, agent} = Agent.start_link(fn -> {[], ""} end)

    feed = fn chunk ->
      Agent.update(agent, fn {links, partial} ->
        {entries, [partial]} = Enum.split(String.split(partial <> chunk, <<0>>), -1)
        {for("160000 " <> entry <- entries, do: entry) ++ links, partial}
      end)
    end

    listed =
      raw_git(path, ~w(ls-files --stage -z), [], on_stdout: feed, max_bytes: @listing_bytes)

    {links, _} = Agent.get(agent, & &1)
    Agent.stop(agent)

    with {:ok, _} <- listed,
         [_ | _] <- links,
         names = for(link <- links, do: [link |> String.split("\t", parts: 2) |> List.last(), 0]),
         {:ok, _} <-
           git(path, ~w(update-index -z --skip-worktree --stdin), [],
             input: IO.iodata_to_binary(names)
           ) do
      :ok
    else
      [] -> :ok
      error -> error
    end
  end

  # The admin directory `git worktree add` will create under `root/worktrees` for `path`,
  # called under `alone/2` after `git worktree prune`.
  defp next_worktree_dir(root, path) do
    worktrees = Path.join(root, "worktrees")
    base = Path.basename(path)

    Stream.iterate(0, &(&1 + 1))
    |> Enum.find_value(fn
      0 ->
        dir = Path.join(worktrees, base)
        if not File.exists?(dir), do: dir

      n ->
        dir = Path.join(worktrees, "#{base}#{n}")
        if not File.exists?(dir), do: dir
    end)
  end

  # The existing worktree's own admin directory inside the clone.
  defp worktree_dir(clone, path) do
    case git(path, ["rev-parse", "--git-dir"]) do
      {:ok, dir} when dir != "" -> Path.expand(dir, path)
      _ -> Path.join([clone, "worktrees", Path.basename(path)])
    end
  end

  defp write_bound_error?(reason) when is_binary(reason),
    do: reason =~ ~r/ to .+ wrote more than \d+ bytes$/

  # Reviews of one repository share its clone and the store of submodules in it; one
  # at a time makes either or changes the clone's worktrees, as two `git init` of one
  # directory fail each other and one's prune takes another's worktree while it is
  # being added.
  defp alone(repository, fun),
    do: :global.trans({{__MODULE__, repository}, self()}, fun, [node()])

  # One fetch at a time into a shared clone's object store. Separate from `alone/2` so
  # a slow fetch does not block worktree cleanup; when pruning also takes `alone/2`,
  # the lock order is always `fetching/2` then `alone/2`.
  defp fetching(repository, fun),
    do: :global.trans({{__MODULE__, :fetch, repository}, self()}, fun, [node()])

  # Run each time, as `git init` leaves a clone alone and finishes one it was cut short making.
  # `origin` is for the agent's git in a checkout; the plugin fetches `url` itself.
  # The clone's own folder in the plugin's store.
  # sobelow_skip ["Traversal.FileModule"]
  defp init(clone, url) do
    File.mkdir_p!(Path.dirname(clone))

    with {:ok, _} <- git(Path.dirname(clone), ["init", "-q", "--bare", clone]),
         {:ok, _} <- git(clone, ["config", "remote.origin.url", url]),
         {:ok, _} <-
           git(clone, ["config", "remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*"]),
         do: :ok
  end

  # The address git fetches `url` from, after the `insteadOf` rewrites in the config it
  # is given: the server a token's helper is for.
  defp fetched_url(clone, url) do
    case git(clone, ["ls-remote", "--get-url", "--", url]) do
      {:ok, fetched} when fetched != "" -> fetched
      _ -> url
    end
  end

  # Git's only credential helper for the fetch, with what it reads from the environment,
  # `{:ok, {args, env}}`. gh's is as `gh auth setup-git` would make it. A token goes in
  # the environment, never in the command line, where any process could read it. Git
  # runs a helper through a shell.
  # gh's helper is configured for the repository's origin alone, as a token's is,
  # so a submodule fetch (or a redirect) to another origin is never answered with
  # the user's GitHub sign-in. An address with no HTTP(S) origin keeps the helper
  # unscoped, as `gh auth setup-git` would leave it.
  #
  # A token saved in Settings for the server is used instead of gh's, and none of gh's
  # when it cannot be read.
  defp credentials(clone, %{"gh" => true}, url) do
    origin = origin(url)

    case origin && HalC2.SourceControl.HostTokens.fetch("github", origin) do
      {:ok, %{token: token}} ->
        if String.starts_with?(origin, "https://"),
          do: credentials(clone, %{"token" => token, "username" => "x-access-token"}, url),
          else: {:error, "The token saved for #{origin} is not sent over plain http."}

      {:error, message} ->
        {:error, message}

      _none ->
        gh_credentials(url)
    end
  end

  # A token goes only to the server it was issued for (`server`, else `url`'s), and over
  # a checked certificate: the configuration the MC's environment hands git
  # (`GIT_CONFIG_COUNT`, `GIT_CONFIG_PARAMETERS`) can rewrite `url` to another server
  # or turn the check off, and is refused when it does; a submodule update drops every
  # such `sslVerify` (`checked_config/1`). The helper is configured for
  # that origin alone (`credential.<url>.helper`), so git asks it about no other: a
  # fetch redirected elsewhere gets nothing.
  defp credentials(clone, %{"token" => token} = remote, url)
       when is_binary(token) and token != "" do
    helper =
      ~S|!f() { test "$1" = get && printf 'username=%s\npassword=%s\n' "$HAL_C2_GIT_USERNAME" "$HAL_C2_GIT_TOKEN"; }; f|

    fetched = fetched_url(clone, url)
    issuer = origin(remote["server"] || url)

    cond do
      is_nil(issuer) or origin(fetched) != issuer ->
        {:error,
         "git would fetch #{url} from #{origin(fetched) || fetched}, not from the server " <>
           "its token is for; check the git configuration the MC is started with."}

      git(clone, ["config", "--type=bool", "--get-urlmatch", "http.sslVerify", fetched]) ==
          {:ok, "false"} ->
        {:error,
         "git is configured not to check #{issuer}'s certificate, so its token is not " <>
           "sent; check the git configuration the MC is started with."}

      true ->
        {:ok,
         {["-c", "credential.helper=", "-c", "credential.#{issuer}.helper=" <> helper],
          [{"HAL_C2_GIT_USERNAME", remote["username"] || "hal-c2"}, {"HAL_C2_GIT_TOKEN", token}]}}
    end
  end

  defp credentials(_clone, _remote, _url), do: {:ok, {["-c", "credential.helper="], []}}

  defp gh_credentials(url) do
    case System.find_executable(Application.get_env(:hal_c2, :gh_command, "gh")) do
      nil ->
        {:ok, {[], []}}

      gh ->
        gh = String.replace(gh, "'", "'\\''")
        helper = "!'#{gh}' auth git-credential"

        origin = origin(url)
        server = origin && String.replace(origin, ~r{\Ahttps?://}, "")
        scope = if origin, do: "credential.#{origin}.helper=", else: "credential.helper="

        # Git runs gh with this environment: a token in it for one server is not given to
        # another, nor to whichever server an unscoped helper is asked about.
        {:ok,
         {["-c", "credential.helper=", "-c", scope <> helper],
          HalC2.SourceControl.EnvTokens.env("gh", ~w(auth git-credential), host: server || :any)}}
    end
  end

  # `scheme://host[:port]` of an HTTP(S) URL, or nil.
  defp origin(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host, port: port}
      when scheme in ~w(http https) and is_binary(host) and host != "" ->
        if port && port != URI.default_port(scheme),
          do: "#{scheme}://#{host}:#{port}",
          else: "#{scheme}://#{host}"

      _ ->
        nil
    end
  end

  # The clone is the plugin's, so git runs in it as in any repository the MC keeps for
  # itself (`HalC2.Git.isolated/1`), with the token taken out of a failed one's error.
  # Each git has a deadline, a cap on its output and, where its caller names one
  # (`:watch` and `:max_write_bytes`), a cap on what it writes on disk; past any of
  # them it is killed, and a git that starts programs (a fetch's transport and
  # credential helper, a submodule update's clones, a worktree's checkout) with what
  # it started. A quick read starts nothing, so it runs without the shell that
  # records its group, and a write cap counts only for one that does.
  defp git(cwd, args, env \\ [], opts \\ []) do
    with {:ok, out} <- raw_git(cwd, args, env, opts), do: {:ok, String.trim(out)}
  end

  # `git/4` answering its output as git wrote it.
  defp raw_git(cwd, args, env \\ [], opts \\ []) do
    isolated = HalC2.Git.isolated(if command(args) != "init", do: cwd)
    {unset, set} = Enum.split_with(env, &match?({_, nil}, &1))
    max = Keyword.get(opts, :max_bytes, @git_bytes)

    case HalC2.Git.run(cwd, args,
           env: isolated[:env] ++ set,
           unset: isolated[:unset] ++ Enum.map(unset, &elem(&1, 0)),
           timeout: Keyword.get(opts, :timeout, @git_ms),
           max_bytes: max,
           input: opts[:input],
           on_stdout: opts[:on_stdout],
           watch: opts[:watch],
           write_baseline: opts[:write_baseline],
           max_write_bytes: opts[:max_write_bytes],
           stop_children: if(command(args) in @starting, do: {__MODULE__, make_ref()})
         ) do
      # A git whose output is taken as it arrives is stopped past `max` (`:stopped`).
      {:ok, %{status: status, truncated: true}} when status in [0, :stopped] ->
        {:error, "git #{command(args)} wrote more than #{max} bytes."}

      {:ok, %{status: 0, out: out}} ->
        {:ok, out}

      {:ok, %{out: out, err: err}} ->
        {:error, failed(args, out <> err, env)}

      {:error, reason} ->
        {:error, redact(reason, env)}
    end
  end

  defp failed(args, out, env) do
    said =
      out
      |> redact(env)
      |> String.split("\n", trim: true)
      |> Enum.map_join(" ", &String.trim/1)

    "git #{command(args)} failed: #{said}"
  end

  defp redact(out, env) do
    case List.keyfind(env, "HAL_C2_GIT_TOKEN", 0) do
      {_, token} when is_binary(token) and token != "" -> String.replace(out, token, "[token]")
      _ -> out
    end
  end

  defp command(["-c", _ | args]), do: command(args)
  defp command([command | _]), do: command
end
