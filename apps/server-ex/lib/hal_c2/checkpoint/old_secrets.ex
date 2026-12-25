defmodule HalC2.Checkpoint.OldSecrets do
  @moduledoc """
  Takes the MC's own files out of the checkpoints an older version made (hal-c2#3833).

  Until hal-c2#3163 a checkpoint of a repository with one of the MC's directories in it
  held what was there: the access token, `secrets/`, the database. `run/0`, a task of
  the boot, looks once through each checkout of this MC's projects that has such a
  directory in it, and through its submodules. Every other project costs it a look at
  the disk and no git.

  A checkpoint that holds such files is written again without them and its ref moved, so
  the thread keeps it. The ref moves only from the commit that was read
  (`git update-ref <ref> <new> <old>`): one captured again or deleted meanwhile, by this
  MC or another in the same repository, stays as that left it, and the refs are read
  again until none holds a file. The same checkpoint always gives the same new commit,
  so an MC stopped half way, or two at once, end up at the same refs. Nothing but
  checkpoint refs moves, and what git keeps of the old ones is the user's to clear.

  A ref is left alone when its thread only ever worked in another checkout, a linked
  worktree say: what lies at that path there is the user's.

  The user is told once, on the thread of the project used last. What was done is in the
  store's meta under the checkout's path: a checkout is `"done"` for the directories it
  `"held"`; until then the next start goes on from there, with the folders files were
  `"found"` in and the `"thread"` being told.
  """

  alias HalC2.{Checkpoint, Git, Orchestration, Projects, Store, StreamState, Streams, Workspace}
  alias HalC2.Orchestration.Entities

  require Logger

  @refs ~w(refs/hal-c2/orchestration-v2 refs/t3/orchestration-v2)
  # What `HalC2.Checkpoint.TurnStart` keeps in a checkpoint's parent.
  @state "hal-c2-state"
  @turn_start "hal-c2-turn-start"
  @durable ~w(-c core.fsync=objects,reference -c core.fsyncMethod=fsync)
  # No object is fetched for this, and none is read as another a replace ref names.
  @env [{"GIT_NO_LAZY_FETCH", "1"}, {"GIT_NO_REPLACE_OBJECTS", "1"}]
  @listing_max_bytes 256 * 1024 * 1024
  # How often the refs are read again after some moved, before the next start goes on.
  @passes 5

  @doc "Cleans the checkpoints of every checkout that needs it and is not done yet."
  @spec run() :: :ok
  def run, do: HalC2.CommandTurns.background(fn -> Enum.each(checkouts(), &checkout/1) end)

  defp checkouts do
    for dir <- Enum.uniq(Projects.roots()),
        File.dir?(dir),
        Workspace.git_scope(dir).held != [],
        top = find_top(dir),
        uniq: true,
        do: top
  end

  defp find_top(dir) do
    top(dir)
  catch
    :throw, {:git, reason} ->
      later(dir, reason_text(reason))
      nil
  end

  # One that fails is left for the next start, and holds up no other.
  defp checkout(top) do
    held = held(top)
    mark = mark(top)

    if held != [] and not (mark["done"] == true and mark["held"] == held) do
      put_mark(top, %{"held" => held, "done" => false})
      ctx = context(top, held, nil)
      bounded(fn -> clean(ctx) end)
      tell(ctx)
      put_mark(top, %{"done" => true})
    end

    :ok
  rescue
    exception -> later(top, Exception.message(exception))
  catch
    :throw, {:git, reason} -> later(top, reason_text(reason))
    :exit, reason -> later(top, Exception.format_exit(reason))
  end

  defp later(top, reason) do
    Logger.warning(
      "old checkpoints of #{top} may still hold this MC's own files; " <>
        "they are looked at again at the next start: #{reason}"
    )

    :ok
  end

  defp reason_text({status, ""}), do: "git exited with status #{status}"
  defp reason_text({_status, err}), do: err
  defp reason_text(reason) when is_binary(reason), do: reason
  defp reason_text(reason), do: inspect(reason)

  ## What was done

  defp mark(top) do
    case Store.meta(Store.path(), mark_key(top)) do
      nil -> %{}
      json -> JSON.decode!(json)
    end
  end

  defp put_mark(top, changes) do
    mark = Map.merge(mark(top), changes)
    :ok = Store.put_meta(mark_key(top), JSON.encode!(mark))
  end

  defp mark_key(top), do: "checkpoint-secrets:" <> top

  # On record before the first ref moves: a start after that finds nothing there to tell of.
  defp found(ctx) do
    found = mark(ctx.root)["found"] || []
    if ctx.top not in found, do: put_mark(ctx.root, %{"found" => found ++ [ctx.top]})
  end

  ## A checkout

  # `held` are the MC's directories in the repository and `kept` the projects registered
  # inside those, both from its top; `outer` is the context of the repository it is a
  # submodule of, and `subs` are those of its own submodules with such a directory, by
  # their folder. `owners` are this MC's threads by the folder of their refs.
  defp context(top, held, outer) do
    kept =
      for dir <- Projects.roots(),
          path = below(top, real(dir)),
          Enum.any?(held, &(&1 != path and within?(&1, path))),
          uniq: true,
          do: path

    ctx = %{
      top: top,
      root: if(outer, do: outer.root, else: top),
      held: held,
      kept: kept,
      outer: outer,
      owners: if(outer, do: outer.owners, else: owners())
    }

    Map.put(ctx, :subs, subs(ctx))
  end

  defp subs(ctx) do
    names =
      for path <- ctx.held,
          name = Enum.find(folders(path), &File.exists?(Path.join([ctx.top, &1, ".git"]))),
          uniq: true,
          do: name

    for name <- names,
        sub = Path.join(ctx.top, name),
        held = held(sub),
        held != [],
        into: %{},
        do: {name, context(sub, held, ctx)}
  end

  defp held(top), do: for(":(top,literal)" <> path <- Workspace.git_scope(top).held, do: path)

  # The folders above `path`, the outermost first.
  defp folders(path),
    do: path |> Path.split() |> Enum.drop(-1) |> Enum.scan(&Path.join(&2, &1))

  defp real(path), do: HalC2.Paths.canonical(path) || Path.expand(path)

  # `path` from `top`, nil when it is not in it.
  defp below(top, path) do
    if within?(top, path),
      do: path |> String.replace_prefix(top, "") |> String.trim_leading("/")
  end

  defp within?("", _path), do: true
  defp within?(dir, path), do: path == dir or String.starts_with?(path, dir <> "/")

  ## The refs of a repository

  # A submodule's first: the checkpoints around it name its commits.
  defp clean(ctx) do
    for {_name, sub} <- ctx.subs, do: clean(sub)
    clean(ctx, @passes)
    empty_logs(ctx)
  end

  defp clean(ctx, passes) do
    again =
      for {ref, commit} <- suspects(ctx),
          {:again, reason} <- [clean_ref(ctx, ref, commit)],
          do: reason

    cond do
      again == [] -> :ok
      passes == 1 -> throw({:git, List.last(again) || "they kept changing meanwhile"})
      true -> clean(ctx, passes - 1)
    end
  end

  # The checkpoint refs that may need a new commit, as `{ref, commit}`. One git tells,
  # however many refs there are, unless a path is one it cannot be asked for that way: in
  # a submodule, or with a newline in it. Then all of them may.
  defp suspects(ctx) do
    refs = refs(ctx)

    refs =
      if ctx.subs == %{} and not Enum.any?(ctx.held, &String.contains?(&1, "\n")) do
        there = there(ctx, Enum.flat_map(refs, &(held_names(ctx, &1) ++ state_names(&1))))

        Enum.filter(refs, fn ref ->
          Enum.any?(held_names(ctx, ref), &(&1 in there)) or
            not Enum.all?(state_names(ref), &(&1 in there))
        end)
      else
        refs
      end

    for {owner, refs} <- Enum.group_by(refs, fn {ref, _, _} -> ctx.owners[scope(ref)] end),
        owner == nil or not elsewhere?(ctx, owner),
        {ref, commit, _parents} <- refs,
        do: {ref, commit}
  end

  defp refs(ctx) do
    format = "--format=%(objectname) %(objecttype) %(refname) %(parent)"

    for line <- lines(git!(ctx, ["for-each-ref", format | @refs])),
        [commit, "commit", ref | parents] <- [String.split(line, " ", trim: true)],
        do: {ref, commit, parents}
  end

  defp held_names(ctx, {_ref, commit, parents}) do
    for path <- ctx.held,
        name <- ["#{commit}:#{path}" | Enum.map(parents, &"#{&1}:#{@turn_start}/#{path}")],
        do: name
  end

  defp state_names({_ref, _commit, parents}), do: for(p <- parents, do: "#{p}:#{@state}")

  # Those of `names` that git finds an object at.
  defp there(_ctx, []), do: MapSet.new()

  defp there(ctx, names) do
    input = Enum.map_join(names, &(&1 <> "\n"))
    found = lines(git!(ctx, ["cat-file", "--batch-check=%(objecttype)"], input: input))
    if length(found) != length(names), do: throw({:git, "git did not answer for every one"})

    for {name, type} <- Enum.zip(names, found),
        type in ~w(blob tree),
        into: MapSet.new(),
        do: name
  end

  ## Whose refs they are

  defp owners do
    for {_key, {"thread", row}} <- HalC2.Shell.query(mc: :local, kind: "thread"),
        into: %{},
        do: {scope(Checkpoint.ref(Checkpoint.scope_id(row["id"]), 0)), row}
  end

  # The folder of a thread's refs, the same in both namespaces; nil for a ref that is no
  # turn's (the files as they were before a rewind).
  defp scope(ref) do
    Enum.find_value(Checkpoint.ref_prefixes(), fn prefix ->
      with [_, rest] <- String.split(ref, prefix <> "/", parts: 2),
           do: rest |> String.split("/", parts: 2) |> hd(),
           else: (_ -> nil)
    end)
  end

  # Whether the thread only ever worked in other checkouts of the repository. A folder
  # that is gone counts as one only when it was a worktree: a project's may have moved.
  defp elsewhere?(ctx, thread) do
    cwds = cwds(thread["id"])
    tops = ctx |> Stream.iterate(& &1.outer) |> Enum.take_while(& &1) |> Enum.map(& &1.top)
    worktrees = [thread["worktreePath"] | HalC2.WorktreeLocation.roots()]

    cwds != [] and
      Enum.all?(cwds, fn cwd ->
        if File.dir?(cwd),
          do: top(cwd) not in [nil | tops],
          else: Enum.any?(worktrees, &(is_binary(&1) and within?(real(&1), real(cwd))))
      end)
  end

  # Every folder the thread's checkpoints were taken in. Its scope names only the last,
  # so the log is read.
  defp cwds(thread_id) do
    path = Store.path()

    fold = fn event, {scopes, cwds} ->
      event = Store.readable(event, scopes[event.entity], path, thread_id)

      case not StreamState.void?(event) && HalC2.Patch.apply(scopes[event.entity], event.patch) do
        false -> {scopes, cwds}
        nil -> {Map.delete(scopes, event.entity), cwds}
        scope -> {Map.put(scopes, event.entity, scope), [scope["cwd"] | cwds]}
      end
    end

    {_scopes, cwds} =
      Store.reduce_stream(path, thread_id, 0, {%{}, []}, fold, kinds: ["checkpoint-scope"])

    cwds |> Enum.uniq() |> Enum.filter(&is_binary/1)
  end

  ## One checkpoint

  # `:clean` when it needs nothing, else `{:again, reason}`: it is read once more.
  defp clean_ref(ctx, ref, commit) do
    case rewritten(ctx, commit) do
      {:ok, {^commit, _}} ->
        :clean

      {:ok, {new, held?}} ->
        if held?, do: found(ctx)
        move(ctx, [ref, new, commit])

      {:error, reason} ->
        found(ctx)
        give_up(ctx, ref, commit, reason)
    end
  end

  defp move(ctx, args) do
    write!(ctx, ~w(-c core.logAllRefUpdates=true update-ref) ++ args)
    {:again, nil}
  catch
    {:git, {_status, err} = reason} ->
      if Checkpoint.transient?(err),
        do: Process.sleep(Application.get_env(:hal_c2, :checkpoint_retry_ms, 100))

      {:again, reason}
  end

  # The error is for a commit git can do nothing with. One that fails while nothing can
  # be written (a full disk) is no fault of the commit's.
  defp rewritten(ctx, commit, tries \\ 2) do
    {:ok, without(ctx, commit)}
  catch
    {:git, {status, _err} = reason} when status in 1..128 ->
      if tries > 1 do
        rewritten(ctx, commit, tries - 1)
      else
        write!(ctx, ~w(hash-object -w --stdin), input: "hal-c2 #{HalC2.Environment.uuid4()}\n")
        {:error, reason}
      end
  end

  # The commit to have in the place of `commit`, itself when it needs none, and whether
  # files were taken out for it. A parent that is the user's, which an imported checkpoint
  # may have, is left out: nothing reads it, and all of its history hangs on it.
  defp without(ctx, commit), do: without(ctx, commit, git!(ctx, ["cat-file", "commit", commit]))

  defp without(ctx, commit, raw) do
    {[tree], parents, _rest} = headers(raw)
    new = tree(ctx, tree, "")
    kept = for parent <- parents, state = state(ctx, parent), do: {parent, state}
    now = Enum.map(kept, &elem(&1, 1))

    {if({new, now} == {tree, parents}, do: commit, else: commit(ctx, raw, new, now)),
     new != tree or Enum.any?(kept, fn {before, now} -> before != now end)}
  end

  defp headers(raw) do
    [headers, message] = :binary.split(raw, "\n\n")
    headers = String.split(headers, "\n")
    named = fn name -> for(line <- headers, [^name, id] <- [String.split(line, " ")], do: id) end
    # A signature is not carried over: it would not be this commit's.
    rest = Enum.filter(headers, &String.starts_with?(&1, ~w(author\s committer\s encoding\s)))
    {named.("tree"), named.("parent"), {rest, message}}
  end

  defp commit(ctx, raw, tree, parents) do
    {_tree, _parents, {rest, message}} = headers(raw)
    lines = ["tree #{tree}"] ++ Enum.map(parents, &"parent #{&1}") ++ rest
    input = Enum.join(lines, "\n") <> "\n\n" <> message
    String.trim(write!(ctx, ~w(hash-object -t commit -w --stdin), input: input))
  end

  # What a checkpoint's parent keeps for the turn after it, without the files; nil for a
  # commit that keeps nothing.
  defp state(ctx, parent) do
    case ok(ctx, ["ls-tree", "-z", "--full-tree", parent]) do
      {:ok, listing} ->
        entries = entries(listing)

        if List.keymember?(entries, @state, 3) do
          new =
            for {mode, type, id, name} <- entries,
                do: {mode, type, if(name == @turn_start, do: tree(ctx, id, ""), else: id), name}

          if new == entries,
            do: parent,
            else: commit(ctx, git!(ctx, ["cat-file", "commit", parent]), mktree(ctx, new), [])
        end

      {:error, {_status, _err}} ->
        nil

      {:error, reason} ->
        throw({:git, reason})
    end
  end

  # The tree `id`, which is at `at` in the repository, without the MC's files and the
  # folders that leaves empty.
  defp tree(ctx, id, at) do
    entries = entries(git!(ctx, ["ls-tree", "-z", "--full-tree", id]))

    new =
      for {mode, type, id, name} <- entries,
          new = entry(ctx, type, id, Path.join(at, name)),
          do: {mode, type, new, name}

    cond do
      new == entries -> id
      new == [] and at != "" -> nil
      true -> mktree(ctx, new)
    end
  end

  # What the entry at `path` is to name, nil for one to leave out.
  defp entry(ctx, type, id, path) do
    leads? = fn paths -> type == "tree" and Enum.any?(paths, &within?(path, &1)) end

    cond do
      Enum.any?(ctx.kept, &within?(&1, path)) -> id
      Enum.any?(ctx.held, &within?(&1, path)) -> if leads?.(ctx.kept), do: tree(ctx, id, path)
      leads?.(ctx.held) -> tree(ctx, id, path)
      type == "commit" and is_map_key(ctx.subs, path) -> link(ctx.subs[path], id)
      true -> id
    end
  end

  # A submodule's commit: a checkpoint's own, which its ref there no longer names, or one
  # of the user's.
  defp link(sub, commit) do
    case ok(sub, ["cat-file", "commit", commit]) do
      {:ok, raw} ->
        {_tree, _parents, {_rest, message}} = headers(raw)

        if String.starts_with?(message, "hal-c2 checkpoint"),
          do: elem(without(sub, commit, raw), 0),
          else: commit

      {:error, {_status, _err}} ->
        commit

      {:error, reason} ->
        throw({:git, reason})
    end
  end

  defp entries(listing) do
    for entry <- String.split(listing, <<0>>, trim: true) do
      [meta, name] = :binary.split(entry, "\t")
      [mode, type, id] = String.split(meta, " ", trim: true)
      {mode, type, id, name}
    end
  end

  # An object may be missing, as in a partial clone.
  defp mktree(ctx, entries) do
    input =
      for {mode, type, id, name} <- entries, into: "", do: "#{mode} #{type} #{id}\t#{name}\0"

    String.trim(write!(ctx, ~w(mktree -z --missing), input: input))
  end

  ## A checkpoint that cannot be cleaned

  # It goes, and its threads say why. They say it first: an MC stopped in between finds
  # the ref again. A checkpoint captured again meanwhile is neither marked nor deleted.
  defp give_up(ctx, ref, commit, reason) do
    held = checkpoints(ctx, ref)
    outer = ctx |> Stream.iterate(& &1.outer) |> Enum.take_while(& &1) |> tl()
    outer = for ctx <- outer, id = current(ctx, ref), do: {ctx, id}

    if current(ctx, ref) == commit do
      for {thread_id, checkpoint} <- held, do: lost(thread_id, checkpoint, reason_text(reason))
      again = move(ctx, ["-d", ref, commit])
      # The checkpoint around a submodule's is no longer whole.
      if again == {:again, nil}, do: for({ctx, id} <- outer, do: move(ctx, ["-d", ref, id]))
      again
    else
      {:again, nil}
    end
  end

  defp current(ctx, ref) do
    case ok(ctx, ["rev-parse", "--verify", "--quiet", ref]) do
      {:ok, id} -> String.trim(id)
      {:error, {_status, _err}} -> nil
      {:error, reason} -> throw({:git, reason})
    end
  end

  # The checkpoint at `ref` in its thread and in the forks that read it from there.
  defp checkpoints(ctx, ref) do
    scope = scope(ref)

    for id <- readers(ctx.owners, scope && ctx.owners[scope]["id"]),
        checkpoint <- StreamState.list(Streams.state(id), "checkpoint"),
        is_binary(checkpoint["ref"]) and scope(checkpoint["ref"]) == scope,
        Path.basename(checkpoint["ref"]) == Path.basename(ref),
        do: {id, checkpoint}
  end

  defp readers(_owners, nil), do: []

  defp readers(owners, thread_id) do
    forks =
      for {_scope, %{"lineage" => %{"parentThreadId" => ^thread_id} = lineage} = row} <- owners,
          lineage["relationshipToParent"] != "subagent" and row["id"] != thread_id,
          id <- readers(owners, row["id"]),
          do: id

    Enum.uniq([thread_id | forks])
  end

  defp lost(thread_id, checkpoint, reason) do
    message =
      "The files saved after #{turn(checkpoint)} also held HAL-C2's own files, and git could " <>
        "not take those out (#{reason}). HAL-C2 deleted that checkpoint, so its files can no " <>
        "longer be restored or compared."

    Streams.transact(thread_id, :thread, fn state ->
      if StreamState.fetch(state, "checkpoint", checkpoint["id"]) == checkpoint do
        lost = Map.merge(checkpoint, %{"status" => "missing", "files" => []})
        change = Orchestration.upsert(state, "checkpoint", checkpoint["id"], fn _ -> lost end)
        id = "turn-item:checkpoint-secrets:" <> checkpoint["id"]
        {List.wrap(change) ++ notice(state, id, "Checkpoint deleted", message), :ok}
      else
        {[], :ok}
      end
    end)
  end

  defp turn(%{"appRunOrdinal" => n}) when is_integer(n), do: "turn #{n}"
  defp turn(_baseline), do: "an earlier turn"

  # A log git kept of a ref (`core.logAllRefUpdates=always`) names the commits it moved
  # from, which keeps them.
  defp empty_logs(ctx) do
    common =
      Path.expand(String.trim_trailing(git!(ctx, ~w(rev-parse --git-common-dir)), "\n"), ctx.top)

    for {ref, _commit, _parents} <- refs(ctx),
        File.exists?(Path.join([common, "logs", ref])),
        do: git!(ctx, ~w(reflog expire --expire=all --expire-unreachable=all) ++ [ref])

    :ok
  end

  ## Telling the user

  defp tell(ctx) do
    case mark(ctx.root) do
      %{"found" => [_ | _] = found} = mark ->
        # Only what asks git is under its time limit, which then never ends the write below.
        {thread_id, message} =
          bounded(fn ->
            {thread_id, title} = told(ctx, mark["thread"])
            {thread_id, message(ctx, title, found)}
          end)

        # On record first, so a start after a crash here tells it on the same one.
        put_mark(ctx.root, %{"thread" => thread_id})
        id = "turn-item:checkpoint-secrets:" <> digest(ctx.root)

        Streams.transact(thread_id, :thread, fn state ->
          {notice(state, id, "Access token found in old checkpoints", message), :ok}
        end)

      _ ->
        :ok
    end
  end

  # The thread to tell it on, and the name of its project: the one used last of the
  # checkout's, or of any when none of those has a turn to show it with.
  defp told(ctx, before) do
    projects =
      for {_key, {"project", row}} <- HalC2.Shell.query(mc: :local, kind: "project"),
          into: %{},
          do: {row["id"], row}

    rows =
      for {_scope, row} <- ctx.owners,
          row["deletedAt"] == nil,
          row["lineage"]["relationshipToParent"] != "subagent",
          do: row

    cwd = fn row -> row["worktreePath"] || projects[row["projectId"]]["workspaceRoot"] end
    here = for dir <- Enum.uniq(Enum.map(rows, cwd)), dir && top(dir) == ctx.top, do: dir

    # `false` sorts before `true`.
    order = fn row ->
      {row["id"] == before, cwd.(row) in here, row["archivedAt"] == nil, row["updatedAt"] || ""}
    end

    case rows
         |> Enum.sort_by(order, :desc)
         |> Enum.find(&(run(Streams.state(&1["id"])) != nil)) do
      nil -> throw({:git, "no thread has a turn yet to say on that some held them"})
      row -> {row["id"], if(cwd.(row) in here, do: projects[row["projectId"]]["title"])}
    end
  end

  defp message(ctx, title, found) do
    project = if title, do: "#{title} (#{ctx.top})", else: ctx.top
    clear = Enum.map_join(found, "\n", &"    git -C #{quoted(&1)} gc --prune=now")

    own =
      if there(ctx, Enum.map(ctx.held, &"HEAD:#{&1}")) == MapSet.new(),
        do: "",
        else:
          "\n\nThe repository's own commits hold some of these files too. HAL-C2 did not " <>
            "change those."

    "Checkpoints that older versions of HAL-C2 made in #{project} held HAL-C2's own files, " <>
      "its access token and secrets with them. HAL-C2 has removed those files from the " <>
      "checkpoints.\n\nIf this repository was ever copied or shared, replace the token: stop " <>
      "HAL-C2, delete #{HalC2.Web.token_path()} and start HAL-C2 again. Replace any keys you " <>
      "saved in HAL-C2 too.#{own}\n\nGit keeps the old copies for a while. To clear them at " <>
      "once, run this while no agent works there:\n\n#{clear}"
  end

  defp quoted(path), do: "'" <> String.replace(path, "'", "'\\''") <> "'"

  # On the thread's latest run, once.
  defp notice(state, id, title, message) do
    run = run(state)

    if run == nil or StreamState.fetch(state, "turn-item", id) != nil do
      []
    else
      ids = %{
        thread: run["threadId"],
        run: run["id"],
        root_node: run["rootNodeId"],
        provider_thread: run["providerThreadId"]
      }

      # An error stays in view when the turn folds.
      fields = %{"title" => title, "message" => message, "level" => "error"}
      ordinal = Orchestration.next_ordinal(state)
      at = Entities.now()
      item = Entities.turn_item(ids, id, "system_notice", ordinal, "completed", at, fields)
      [Orchestration.create("turn-item", id, item)]
    end
  end

  defp run(state) do
    state
    |> StreamState.list("run")
    |> Enum.reject(&(&1["status"] == "rolled_back"))
    |> Enum.max_by(& &1["ordinal"], fn -> nil end)
  end

  defp digest(text), do: Base.encode16(:crypto.hash(:sha256, text), case: :lower)

  ## Git

  # `fun`'s result. A git in it that runs past the limit ends it, for the next start.
  defp bounded(fun) do
    case Git.bounded(HalC2.Vcs.worktree_timeout(), fun) do
      {:ok, result} -> result
      {:error, reason} -> throw({:git, reason})
    end
  end

  # The top of the checkout around `dir`, nil outside one. A git that does not answer
  # says neither, and is thrown: whose files are whose hangs on it.
  defp top(dir) do
    with true <- File.dir?(dir),
         {:ok, top} <-
           Git.ok(dir, ~w(rev-parse --show-toplevel), timeout: HalC2.Vcs.status_timeout()) do
      String.trim_trailing(top, "\n")
    else
      false -> nil
      {:error, {_status, _err}} -> nil
      {:error, reason} -> throw({:git, reason})
    end
  end

  defp ok(ctx, args, opts \\ []) do
    case Git.run(ctx.top, args, [env: @env, max_bytes: @listing_max_bytes] ++ opts) do
      {:ok, %{status: 0, truncated: false, out: out}} -> {:ok, out}
      {:ok, %{status: 0}} -> {:error, "git #{hd(args)} listed more than fits"}
      {:ok, %{status: status, err: err}} -> {:error, {status, String.trim(err)}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp git!(ctx, args, opts \\ []) do
    case ok(ctx, args, opts) do
      {:ok, out} -> out
      {:error, reason} -> throw({:git, reason})
    end
  end

  # Flushed to the disk before a ref names it, where the disk takes that.
  defp write!(ctx, args, opts \\ []) do
    git!(ctx, @durable ++ args, opts)
  catch
    {:git, {_status, err} = reason} ->
      if Checkpoint.flush_refused?(err), do: git!(ctx, args, opts), else: throw({:git, reason})
  end

  defp lines(out), do: String.split(out, "\n", trim: true)
end
