defmodule HalC2.Checkpoint.OldSecrets do
  @moduledoc """
  Takes the MC's own files out of the checkpoints an older version made (hal-c2#3833).

  Until hal-c2#3163 a checkpoint of a repository with one of the MC's directories in it
  held what was there: the access token, `secrets/`, the database. `run/0`, a task of
  the boot, looks once through each checkout of this MC's projects that has such a
  directory in it, and through its submodules. A home of another MC in there counts too
  (`HalC2.Workspace.OtherHomes`), and its files are neither read nor changed. To find those
  is all that any other project costs: a git listing of its untracked files.

  A checkpoint that holds such files is written again without them and its ref moved, so
  the thread keeps it. The ref moves only from the commit that was read
  (`git update-ref <ref> <new> <old>`): one captured again or deleted meanwhile, by this
  MC or another in the same repository, stays as that left it, and the refs are read
  again until none holds a file. The same checkpoint always gives the same new commit,
  so an MC stopped half way, or two at once, end up at the same refs. Nothing but
  checkpoint refs moves, and what git keeps of the old ones is the user's to clear.

  No checkpoint is deleted. One git cannot write again stays as it is, the others are
  cleaned all the same, and the next start tries it again.

  A ref is left alone when its thread only ever worked in another checkout, a linked
  worktree say: what lies at that path there is the user's.

  The user is told once, on the thread of the project used last, and how many still hold
  the files; the notice is brought up to date when a later start cleans those. What was
  done is in the store's meta under the checkout's path: what a checkout was `"done"` for,
  the folders files were `"found"` in, the `"thread"` being told and the number `"told"`.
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
  @arrived "checkpoint-refs-arrived"

  @doc "Cleans the checkpoints of every checkout that needs it and is not done yet."
  @spec run() :: :ok
  def run, do: HalC2.CommandTurns.background(fn -> Enum.each(checkouts(), &checkout/1) end)

  @doc """
  For what brings checkpoint refs in from elsewhere, once they are there: they may be from
  before, so the next start looks at the checkouts again.
  """
  @spec look_again() :: :ok
  def look_again, do: :ok = Store.put_meta(@arrived, HalC2.Environment.uuid4())

  defp checkouts do
    for dir <- Projects.roots(), top = top(dir), uniq: true, do: top
  end

  # One that fails is left for the next start, and holds up no other.
  defp checkout(top) do
    held = held(top)
    # Read before the refs are: what arrives from here on is for the next start.
    looked_at = [held, Store.meta(Store.path(), @arrived)]

    if held != [] and mark(top)["done"] != looked_at do
      ctx = context([top], held, owners())
      left = bounded(fn -> clean(ctx, %{}) ++ empty_logs(ctx) end)
      tell(ctx, length(for {ref, true, _reason} <- left, uniq: true, do: ref))

      case left do
        [] -> put_mark(top, %{"done" => looked_at})
        [{_, _, reason} | _] -> later(top, "#{length(left)} not cleaned: #{reason_text(reason)}")
      end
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
  # inside those, both from its top; `tops` are its own and those of the repositories it is
  # a submodule of, up to `root`; and `subs` are the contexts of its own submodules with
  # such a directory, by their folder. `owners` are this MC's threads by the folder of
  # their refs.
  defp context([top | _] = tops, held, owners) do
    kept =
      for dir <- Projects.roots(),
          path = below(top, real(dir)),
          Enum.any?(held, &(&1 != path and within?(&1, path))),
          uniq: true,
          do: path

    ctx = %{
      top: top,
      tops: tops,
      root: List.last(tops),
      held: held,
      kept: kept,
      owners: owners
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
        do: {name, context([sub | ctx.tops], held, ctx.owners)}
  end

  # The directories of an MC in the repository at `top`, and those in its submodules, which
  # git lists nothing of there.
  defp held(top) do
    own = own(top)
    others = Enum.filter(paths(Workspace.git_scope(top)) -- own, &token(top, &1))
    subs = for sub <- submodules(top), dir <- held(Path.join(top, sub)), do: Path.join(sub, dir)
    Enum.uniq(own ++ others ++ subs)
  end

  defp own(top), do: paths(Workspace.own_scope(top))
  defp paths(scope), do: for(":(top,literal)" <> path <- scope.held, do: path)

  # The access token of the MC whose directory `dir` is, there or in the data directory
  # beside it. Anyone can write the marker other MCs are known by, so a folder without one
  # is taken for the user's work, which no checkpoint is to lose.
  defp token(top, dir) do
    [[top, dir], [top, Path.dirname(dir), "data"]]
    |> Enum.map(&Path.join(&1 ++ ["access-token"]))
    |> Enum.find(&File.regular?/1)
  end

  defp submodules(top) do
    if File.exists?(Path.join(top, ".gitmodules")) do
      for "160000 " <> entry <- String.split(git!(%{top: top}, ~w(ls-files --stage -z)), <<0>>),
          [_, name] = :binary.split(entry, "\t"),
          File.exists?(Path.join([top, name, ".git"])),
          do: name
    else
      []
    end
  end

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

  # The checkpoints left as they were, as `{ref, holds?, reason}`: whether it is known to
  # hold the MC's files, and why it was not cleaned. `kept` are the reasons of those around
  # it, by ref: one of a submodule stays while the one that names its commit does.
  defp clean(ctx, kept) do
    left = clean(ctx, kept, @passes)
    kept = for {ref, _holds?, reason} <- left, into: kept, do: {ref, reason}
    left ++ Enum.flat_map(ctx.subs, fn {_name, sub} -> clean(sub, kept) end)
  end

  defp clean(ctx, kept, passes) do
    results = for {ref, commit} <- suspects(ctx), do: clean_ref(ctx, ref, commit, kept[ref])

    if passes > 1 and List.keymember?(results, :again, 0),
      do: clean(ctx, kept, passes - 1),
      else: for({_, left} <- results, do: left)
  end

  # The checkpoint refs that may need a new commit, as `{ref, commit}`. One git tells,
  # however many refs there are, unless a path is one it cannot be asked for that way (in
  # a submodule, or with a newline in it) or it stops at a broken one. Then all of them may.
  defp suspects(ctx) do
    refs = refs(ctx)
    ask? = ctx.subs == %{} and not Enum.any?(ctx.held, &String.contains?(&1, "\n"))
    there = if ask?, do: there(ctx, for({_ref, commit} <- refs, do: commit))
    refs = if there, do: Enum.filter(refs, &suspect?(ctx, there, elem(&1, 1))), else: refs

    for {owner, refs} <- Enum.group_by(refs, fn {ref, _} -> ctx.owners[scope(ref)] end),
        owner == nil or not elsewhere?(ctx, owner),
        ref <- refs,
        do: ref
  end

  # A symbolic one is another ref's, a branch's maybe. No object is read here: git gives
  # up on all refs at the first whose commit is gone.
  defp refs(ctx) do
    format = "--format=%(if)%(symref)%(then)%(else)%(objectname) %(refname)%(end)"

    for line <- lines(git!(ctx, ["for-each-ref", format | @refs])) do
      [commit, ref] = String.split(line, " ")
      {ref, commit}
    end
  end

  # Whether it holds a directory of the MC's, or has a parent `HalC2.Checkpoint` made not,
  # or cannot be read, which looks the same as holding none.
  defp suspect?(ctx, there, commit) do
    [tree, parent, state, second | held] = names(ctx, commit)

    tree not in there or Enum.any?([second | held], &(&1 in there)) or
      (parent in there and state not in there)
  end

  defp names(ctx, commit) do
    held = for dir <- [":", "^1:#{@turn_start}/"], path <- ctx.held, do: commit <> dir <> path
    ["#{commit}^{tree}", commit <> "^1", "#{commit}^1:#{@state}", commit <> "^2" | held]
  end

  # Those of the commits' `names/2` that git finds an object at.
  defp there(ctx, commits) do
    names = Enum.flat_map(commits, &names(ctx, &1))
    input = Enum.map_join(names, &(&1 <> "\n"))

    case ok(ctx, ["cat-file", "--batch-check=%(objecttype)"], input: input) do
      {:ok, out} ->
        for {name, type} <- Enum.zip(names, lines(out)),
            type in ~w(blob tree commit),
            into: MapSet.new(),
            do: name

      {:error, {_status, _err}} ->
        nil

      {:error, reason} ->
        throw({:git, reason})
    end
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
    worktrees = [thread["worktreePath"] | HalC2.WorktreeLocation.roots()]

    cwds != [] and
      Enum.all?(cwds, fn cwd ->
        if File.dir?(cwd),
          do: top(cwd) not in [nil | ctx.tops],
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

  # `:clean` when it needs nothing, else what is left of it (`clean/1`) if this was the
  # last time: `:again` for one to read once more, `:left` for one git can do nothing with.
  defp clean_ref(ctx, ref, commit, kept) do
    if kept, do: throw({:git, kept})

    case without(ctx, commit) do
      ^commit ->
        :clean

      new ->
        found(ctx)
        {:again, {ref, true, move(ctx, ref, new, commit)}}
    end
  catch
    {:git, {_status, _err} = reason} ->
      holds? = holds?(ctx, commit) or holds?(ctx, "#{commit}^1:#{@turn_start}")
      if holds?, do: found(ctx)
      {:left, {ref, holds?, reason}}
  end

  # Why it may not be there yet. A ref that turned symbolic meanwhile is itself replaced,
  # and not the branch it names.
  defp move(ctx, ref, new, commit) do
    write!(ctx, ~w(-c core.logAllRefUpdates=true update-ref --no-deref) ++ [ref, new, commit])
    {0, "it kept changing"}
  catch
    {:git, {_status, err} = reason} ->
      if Checkpoint.transient?(err),
        do: Process.sleep(Application.get_env(:hal_c2, :checkpoint_retry_ms, 100))

      reason
  end

  # Whether a directory of the MC's is in `tree`.
  defp holds?(ctx, tree) do
    listed = ok(ctx, ["ls-tree", "--full-tree", tree, "--" | ctx.held])
    match?({:ok, out} when out != "", listed)
  end

  # The commit to have in the place of `commit`, itself when it holds none of the files.
  defp without(ctx, commit), do: without(ctx, commit, git!(ctx, ["cat-file", "commit", commit]))

  defp without(ctx, commit, raw) do
    {[tree], parents, _rest} = headers(raw)
    new = {tree(ctx, tree, ""), Enum.flat_map(parents, &parent(ctx, &1))}
    if new == {tree, parents}, do: commit, else: commit(ctx, raw, new)
  end

  defp headers(raw) do
    [headers, message] = :binary.split(raw, "\n\n")
    headers = String.split(headers, "\n")
    named = fn name -> for(line <- headers, [^name, id] <- [String.split(line, " ")], do: id) end
    # A signature is not carried over: it would not be this commit's.
    rest = Enum.filter(headers, &String.starts_with?(&1, ~w(author\s committer\s encoding\s)))
    {named.("tree"), named.("parent"), {rest, message}}
  end

  defp commit(ctx, raw, {tree, parents}) do
    {_tree, _parents, {rest, message}} = headers(raw)
    lines = ["tree #{tree}"] ++ Enum.map(parents, &"parent #{&1}") ++ rest
    input = Enum.join(lines, "\n") <> "\n\n" <> message
    String.trim(write!(ctx, ~w(hash-object -t commit -w --stdin), input: input))
  end

  # The parents to have in the place of `parent`: what it keeps for the turn after the
  # checkpoint, without the files. One that keeps nothing is the user's, which an imported
  # checkpoint may have, and is left out when they are anywhere in its history: nothing
  # reads it.
  defp parent(ctx, parent) do
    entries = entries(git!(ctx, ["ls-tree", "-z", "--full-tree", parent]))

    new =
      for {mode, type, id, name} <- entries,
          do: {mode, type, if(name == @turn_start, do: tree(ctx, id, ""), else: id), name}

    cond do
      not List.keymember?(entries, @state, 3) ->
        if(ever_held?(ctx, parent), do: [], else: [parent])

      new == entries ->
        [parent]

      true ->
        [commit(ctx, git!(ctx, ["cat-file", "commit", parent]), {mktree(ctx, new), []})]
    end
  end

  defp ever_held?(ctx, commit) do
    paths =
      Enum.map(ctx.held, &":(top,literal)#{&1}") ++
        Enum.map(ctx.kept, &":(top,literal,exclude)#{&1}")

    git!(ctx, ["rev-list", "-1", "--full-history", commit, "--" | paths]) != ""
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
          do: without(sub, commit, raw),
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

  # A log git kept of a ref (`core.logAllRefUpdates=always`) names the commits it moved
  # from, which keeps them.
  defp empty_logs(ctx) do
    logged? =
      case ok(ctx, ~w(reflog list)) do
        {:ok, out} -> &(&1 in lines(out))
        # Git before 2.45 cannot list them.
        {:error, _reason} -> &match?({:ok, _}, ok(ctx, ["reflog", "exists", &1]))
      end

    expire = ~w(reflog expire --expire=all --expire-unreachable=all)

    left =
      for {ref, _commit} <- refs(ctx),
          logged?.(ref),
          {:error, reason} <- [ok(ctx, expire ++ [ref])],
          do: {ref, true, reason}

    left ++ Enum.flat_map(ctx.subs, fn {_name, sub} -> empty_logs(sub) end)
  end

  ## Telling the user

  # `left` is how many checkpoints still hold the files.
  defp tell(ctx, left) do
    mark = mark(ctx.root)

    if mark["found"] && mark["told"] != left do
      # Only what asks git is under its time limit, which then never ends the write below.
      {thread_id, message} =
        bounded(fn ->
          {thread_id, title} = told(ctx, mark["thread"])
          {thread_id, message(ctx, title, mark["found"], left)}
        end)

      # On record first, so a start after a crash here tells it on the same one.
      put_mark(ctx.root, %{"thread" => thread_id})
      id = "turn-item:checkpoint-secrets:" <> digest(ctx.root)
      first? = mark["told"] == nil

      told? =
        Streams.transact(thread_id, :thread, fn state ->
          change = notice(state, id, message, first?)
          there? = change != nil or StreamState.fetch(state, "turn-item", id) != nil
          {List.wrap(change), there? or not first?}
        end)

      if told? != true, do: throw({:git, "the thread to say it on was rolled back"})
      put_mark(ctx.root, %{"told" => left})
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

  defp message(ctx, title, found, left) do
    own = own(ctx.top)
    others = for dir <- ctx.held -- own, token = token(ctx.top, dir), uniq: true, do: token
    tokens = if own == [], do: others, else: [HalC2.Web.token_path() | others]
    tokens = tokens |> Enum.join(" and ") |> Workspace.OtherHomes.named()
    project = if title, do: "#{title} (#{ctx.top})", else: ctx.top
    clear = Enum.map_join(found, "\n", &"    git -C #{quoted(&1)} gc --prune=now")

    commits =
      if holds?(ctx, "HEAD"),
        do:
          "\n\nThe repository's own commits hold some of these files too. HAL-C2 did not " <>
            "change those.",
        else: ""

    cleaned =
      case left do
        0 ->
          "HAL-C2 has removed those files from the checkpoints."

        1 ->
          "HAL-C2 could not clean 1 checkpoint, which still holds them. It tries again each time it starts."

        _ ->
          "HAL-C2 could not clean #{left} checkpoints, which still hold them. It tries again each time it starts."
      end

    "Checkpoints that older versions of HAL-C2 made in #{project} held HAL-C2's own files, " <>
      "its access token and secrets with them. #{cleaned}\n\n" <>
      "If this repository was ever copied or shared, replace the token: stop " <>
      "HAL-C2, delete #{tokens} and start HAL-C2 again. Replace any keys you " <>
      "saved in HAL-C2 too.#{commits}\n\nGit keeps the old copies for a while. To clear them at " <>
      "once, run this while no agent works there:\n\n#{clear}"
  end

  # For a shell, on one line.
  defp quoted(path) do
    path = path |> String.replace("'", "'\\''") |> String.replace("\n", "'$'\\n''")
    "'#{path}'"
  end

  # On the thread's latest run the first time; from then on only its words change.
  defp notice(state, id, message, first?) do
    run = run(state)

    Orchestration.upsert(state, "turn-item", id, fn
      nil when first? and run != nil ->
        ids = %{
          thread: run["threadId"],
          run: run["id"],
          root_node: run["rootNodeId"],
          provider_thread: run["providerThreadId"]
        }

        # An error stays in view when the turn folds.
        title = "Access token found in old checkpoints"
        fields = %{"title" => title, "message" => message, "level" => "error"}
        ordinal = Orchestration.next_ordinal(state)
        Entities.turn_item(ids, id, "system_notice", ordinal, "completed", Entities.now(), fields)

      nil ->
        nil

      item ->
        %{item | "message" => message}
    end)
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

  # The top of the checkout around `dir`, nil outside one.
  defp top(dir), do: if(File.dir?(dir), do: Workspace.repository_top(real(dir)))

  defp ok(ctx, args, opts \\ []) do
    case Git.run(ctx.top, args, [env: @env, max_bytes: @listing_max_bytes] ++ opts) do
      {:ok, %{status: 0, truncated: false, out: out}} -> {:ok, out}
      {:ok, %{status: 0}} -> {:error, {0, "git #{hd(args)} listed more than fits"}}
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
