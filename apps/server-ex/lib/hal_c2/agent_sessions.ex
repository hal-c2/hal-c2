defmodule HalC2.AgentSessions do
  @moduledoc """
  Projects and history from the coding agents already used on this machine, for the
  setup wizard (`agentSessions.scan` and `agentSessions.import`).

  Claude Code and Codex keep one JSONL transcript per session
  (`~/.claude/projects/*/*.jsonl`, `~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl`, an
  old one of Codex's compressed as `.jsonl.zst`) in each account's home, as Pi does in
  its sessions folder once Pi is enabled, and each records the directory it ran in. A
  scan groups the
  newest transcripts by that directory into project candidates, a linked worktree's
  under its repository's main checkout. An import turns a project's transcripts from
  the last 30 days into settled threads holding their visible user and assistant
  messages, each tied to the native session and to the account whose home holds it,
  so a follow-up resumes it there, in the worktree it ran in.

  Everything is bounded: transcripts and header bytes per source, bytes read for a
  directory, line length (huge tool results such as screenshots are skipped unread),
  and messages per thread. An import reads one transcript at a time across clients,
  within an overall byte budget; a transcript past its own size, record, nesting or
  history budget, or one that changes while it is read, is skipped whole. Of a Claude
  session only the messages its thread keeps count against the history budget, so a
  long one is imported. A thread that leaves messages out starts with a notice of how
  many.
  """

  require Logger

  alias Exqlite.Sqlite3
  alias HalC2.{Patch, StreamState}
  alias HalC2.Orchestration.Entities

  @max_transcripts 5_000
  @cwd_scan_bytes 1024 * 1024
  # One transcript's header read; past it the transcript is dropped from the scan.
  @header_timeout 30_000
  # Header reads come in small chunks and share a budget per source, so a scan of a
  # huge history stops at it rather than reading a megabyte of every transcript.
  @header_chunk 8 * 1024
  @source_scan_bytes 64 * 1024 * 1024
  @max_line 4 * 1024 * 1024
  @window_ms 30 * 24 * 60 * 60 * 1000
  @max_imports 100
  # Screenshot-heavy transcripts reach GiBs; lines past @max_line are skipped unread.
  @max_import_bytes 4 * 1024 * 1024 * 1024
  # What a compressed transcript may unpack to: less than an import's whole budget, so
  # one made to unpack without end cannot take it from every other session.
  @max_unpacked_bytes 1024 * 1024 * 1024
  @max_messages 200
  # One import's reads, all transcripts together.
  @max_import_total_bytes 4 * 1024 * 1024 * 1024
  # Per transcript: records, nesting, and the message text kept after filtering.
  @max_records 100_000
  @max_depth 128
  @max_history_bytes 32 * 1024 * 1024
  # Claude's depends on its CLI (`default_model/2`). Pi's `default` is the model Pi itself
  # is set to.
  @default_models %{"codex" => "gpt-6-astra", "pi" => "default"}
  @claude_session ~r/^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i
  # A Pi session's id, which names its thread; Pi's own are UUIDs.
  @pi_session ~r/\A[A-Za-z0-9._-]{1,128}\z/
  # A Codex rollout's file name ends in its thread's id (and a fork's, after `_`).
  @codex_rollout ~r/-([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})(?:_[0-9a-f-]{36})?\.jsonl(?:\.zst)?$/i
  # The rollout's own id: its thread's, or for one a rewind wrote, the id after `_`.
  @codex_rollout_id ~r/[-_]([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\.jsonl(?:\.zst)?$/i
  # Setup Codex writes as user text ahead of the request: left out of a title only.
  @codex_preamble ~r/^(?:\s*(?:<(recommended_plugins|environment_context|user_instructions|INSTRUCTIONS|in-app-browser-context|external_codex_apps_open_page)(?:\s[^>]*)?>[\s\S]*?<\/\1>|# AGENTS\.md instructions\b[^\n]*|## My request for Codex:))+/
  # The project roots of Codex's chats, newest chat first, in Codex's state database.
  @codex_roots """
  SELECT threads.id, project_roots.path FROM threads
  JOIN project_roots ON project_roots.project_id = threads.project_id
  ORDER BY threads.rowid DESC, project_roots.position LIMIT 100000
  """
  # `meta` keys, by path, of the headers of transcripts imported as they are on disk.
  @imported_header "agent-sessions:imported-header:"

  # --- scan -----------------------------------------------------------------------

  @doc "`agentSessions.scan`: `AgentSessionScanResult`, newest first."
  def scan(_input \\ %{}) do
    {transcripts, capped} = transcripts()
    projects = projects_by_root()
    never = never_projects()
    {read, out_of_budget, _failed} = with_cwds(transcripts, imported_headers())
    placed = moved_chats(read, never)
    # A Codex chat whose move could not be looked up may belong to any project.
    truncated = capped or out_of_budget or Enum.any?(placed, & &1[:unplaced])

    candidates =
      placed
      |> Enum.group_by(&real_path(&1.cwd))
      |> Enum.reject(fn {real, _group} -> excluded?(real, never) end)
      |> Enum.group_by(fn {real, _group} -> elem(owner(real, projects), 0) end)
      |> Enum.reject(fn {root, _folders} -> excluded?(root, never) end)
      |> Enum.flat_map(fn {root, folders} -> candidate(root, folders, projects) end)
      |> Enum.sort_by(&{&1["lastActiveAt"], &1["path"]}, fn {a, pa}, {b, pb} ->
        if a == b, do: pa <= pb, else: a >= b
      end)

    {:ok,
     %{"candidates" => candidates, "scannedAt" => Entities.now()}
     |> then(&if(truncated, do: Map.put(&1, "truncated", true), else: &1))}
  end

  # `real` is the folder with its links followed, only the key to compare by, and
  # `folders` its transcripts and its linked worktrees', by folder. The candidate shows
  # the project's own root, else where its newest transcript ran.
  defp candidate(real, folders, projects) do
    group = Enum.flat_map(folders, &elem(&1, 1))
    own = for {^real, transcripts} <- folders, t <- transcripts, do: t

    # A project made at a linked worktree is the repository its main checkout is.
    with true <- File.dir?(real),
         {:ok, git} <- git_identity(elem(checkout(real), 0)) do
      {project_id, project_root} = projects[real] || {nil, nil}
      newest = Enum.max_by(group, & &1.mtime)

      path =
        project_root ||
          if(own == [], do: real, else: Path.expand(Enum.max_by(own, & &1.mtime).cwd))

      last = newest.mtime

      [
        %{
          "path" => path,
          "title" => Path.basename(path),
          "sources" => group |> Enum.map(& &1.source) |> Enum.uniq(),
          "threadCount" => group |> Enum.uniq_by(&import_thread/1) |> length(),
          "lastActiveAt" => iso(last),
          "alreadyImported" => project_id != nil,
          "git" => git
        }
        |> then(&if(project_id, do: Map.put(&1, "projectId", project_id), else: &1))
      ]
    else
      _ -> []
    end
  end

  # Transcripts of every account of every agent, newest first, capped per home, each
  # with the account (`instance`) and `home` it is from. Each home's header reads share
  # one byte budget (`budget`, an atomics counter).
  defp transcripts do
    for {source, instance, home} <- homes(), reduce: {[], false} do
      {acc, truncated} ->
        newest =
          source
          |> session_files(home)
          |> Enum.flat_map(&stat(source, &1))
          |> Enum.sort_by(& &1.mtime, :desc)

        max = max_transcripts()
        budget = :atomics.new(1, signed: true)
        :atomics.put(budget, 1, config(:agent_sessions_scan_source_bytes, @source_scan_bytes))
        from = %{budget: budget, instance: instance, home: home}
        kept = newest |> Enum.take(max) |> Enum.map(&Map.merge(&1, from))
        {acc ++ kept, truncated or length(newest) > max}
    end
  end

  # `{driver, instance, home}` of every enabled account of every agent, the default one
  # first: accounts that share a home, by whatever links, are that home's first enabled
  # account. A disabled account's home is never read. Pi's home is the folder it keeps
  # its sessions in.
  defp homes do
    for driver <- ["claudeAgent", "codex", "pi"],
        {instance, home} <-
          [driver | HalC2.Settings.instances_of(driver)]
          |> Enum.filter(&account_enabled?(driver, &1))
          |> Enum.map(&{&1, Path.expand(agent_home(driver, &1))})
          |> Enum.uniq_by(fn {_instance, home} -> real_path(home) end),
        do: {driver, instance, home}
  end

  # Pi is off until the user turns it on.
  defp account_enabled?("pi", instance), do: HalC2.Acp.enabled?(instance)
  defp account_enabled?(driver, instance), do: HalC2.Settings.instance_enabled?(instance, driver)

  defp agent_home("claudeAgent", instance), do: HalC2.PortableSessions.claude_home(instance)
  defp agent_home("codex", instance), do: HalC2.PortableSessions.codex_home(instance)
  defp agent_home("pi", instance), do: HalC2.PortableSessions.pi_sessions(instance)

  # Whose agent history this is; a test points it at a fixture home.
  defp user_home, do: Application.get_env(:hal_c2, :agent_sessions_home) || System.user_home!()

  # Configurable so a test can reach the limits without writing thousands of files.
  defp max_transcripts,
    do: Application.get_env(:hal_c2, :agent_sessions_max_transcripts, @max_transcripts)

  defp max_import_bytes,
    do: Application.get_env(:hal_c2, :agent_sessions_max_import_bytes, @max_import_bytes)

  defp config(key, default), do: Application.get_env(:hal_c2, key, default)

  defp session_files("claudeAgent", home),
    do: Path.wildcard(Path.join([home, "projects", "*", "*.jsonl"]))

  # Codex compresses an old rollout beside it and then removes it: while both are there,
  # the plain one is the session.
  defp session_files("codex", home) do
    rollouts = Path.join([home, "sessions", "*", "*", "*", "rollout-*.jsonl"])
    plain = Path.wildcard(rollouts)
    held = MapSet.new(plain)
    packed = Path.wildcard(rollouts <> ".zst")
    plain ++ Enum.reject(packed, &(String.trim_trailing(&1, ".zst") in held))
  end

  # Pi keeps a folder per project, or, told where to keep them, all in that one.
  defp session_files("pi", home),
    do: Path.wildcard(Path.join(home, "*.jsonl")) ++ Path.wildcard(Path.join(home, "*/*.jsonl"))

  @doc "Whether a transcript is one its agent compressed, by its name."
  def compressed?(path), do: String.ends_with?(path, ".zst")

  defp stat(source, path) do
    case File.stat(path, time: :posix) do
      {:ok, %{type: :regular, size: size, mtime: mtime} = info} ->
        [%{source: source, path: path, size: size, mtime: mtime * 1000, identity: identity(info)}]

      _ ->
        []
    end
  end

  # What a transcript is on disk; a different one at the same path, or the same one
  # written to, differs.
  defp identity(info), do: {info.size, info.mtime, info.inode, info.major_device}

  # Reads each transcript's working directory and session id, a few files at a time:
  # `{transcripts, truncated, dropped}`, truncated when a source's header budget ran
  # out or a header read crashed or took longer than its timeout (a stalled network
  # disk, say). Such a transcript is dropped, and the rest are still read; `dropped`
  # are the ones read again that gave no header, so any remembered one is stale. One
  # imported as it is now (`known`, by `imported_headers/0`) is not read again: so
  # many imported transcripts would leave no budget for the ones still to offer.
  defp with_cwds(transcripts, known) do
    {remembered, unknown} =
      Enum.split_with(transcripts, &(known[&1.path][:identity] == transcript_record(&1.identity)))

    remembered =
      for t <- remembered do
        %{cwd: cwd, session_id: id} = known[t.path]
        Map.merge(t, %{cwd: cwd, session_id: id, child: false, out_of_budget: false})
      end

    {read, truncated} = read_headers(unknown)
    kept = MapSet.new(read, & &1.path)
    {remembered ++ read, truncated, Enum.reject(unknown, &MapSet.member?(kept, &1.path))}
  end

  # The headers of transcripts imported as they are on disk now, by path: `identity`,
  # `cwd` and `session_id`. Empty without a store (a scan in a test without one).
  defp imported_headers do
    for {@imported_header <> path, json} <-
          HalC2.Store.metas(HalC2.Store.path(), @imported_header),
        {:ok, %{"identity" => identity, "cwd" => cwd, "sessionId" => id}} <- [Jason.decode(json)],
        is_binary(cwd),
        into: %{},
        do: {path, %{identity: identity, cwd: cwd, session_id: id}}
  catch
    :exit, _ -> %{}
  end

  # Remembers the headers of `imported` transcripts, as they are now, and forgets those
  # of `stale` ones (read again, so changed since or never imported whole).
  defp remember_headers(imported, stale) do
    known = imported_headers()

    changes =
      for(t <- imported, known[t.path][:identity] != transcript_record(t.identity)) do
        header = %{
          "identity" => transcript_record(t.identity),
          "cwd" => t[:scratch_cwd] || t.cwd,
          "sessionId" => t.session_id
        }

        {@imported_header <> t.path, Jason.encode!(header)}
      end ++ for(t <- stale, known[t.path] != nil, do: {@imported_header <> t.path, nil})

    if changes != [], do: HalC2.Store.change_metas(changes)
  catch
    :exit, _ -> :ok
  end

  defp read_headers(transcripts) do
    results = isolated(transcripts, &Map.merge(&1, read_header(&1)))
    read = for {:ok, transcript} <- results, do: transcript

    unreadable =
      for {:exit, {%{path: path}, reason}} <- results do
        Logger.warning("agent session header unreadable: #{path}: #{inspect(reason)}")
      end

    {for(%{cwd: cwd, child: false} = t <- read, is_binary(cwd), do: t),
     unreadable != [] or Enum.any?(read, & &1.out_of_budget)}
  end

  # `fun` over each of `items`, a few at a time and each in a task of its own: `{:ok,
  # result}`, or `{:exit, {item, reason}}` for one that crashed or took longer than a
  # header read may (a stalled network disk, say), so one transcript costs only itself.
  defp isolated(items, fun) do
    {:ok, tasks} = Task.Supervisor.start_link()

    try do
      tasks
      |> Task.Supervisor.async_stream_nolink(items, fun,
        max_concurrency: 16,
        ordered: false,
        timeout: config(:agent_sessions_header_timeout, @header_timeout),
        on_timeout: :kill_task,
        zip_input_on_exit: true
      )
      |> Enum.to_list()
    after
      # Not waited for: a killed read may still be stuck in the kernel.
      Process.unlink(tasks)
      Process.exit(tasks, :shutdown)
    end
  end

  # The working directory and, as far as the header tells, the session id (Claude
  # names the file after it).
  defp read_header(%{source: source, path: path} = transcript) do
    # A test stands in for a read that crashes or hangs.
    if before = config(:agent_sessions_before_header, nil), do: before.(path)
    fallback = if source == "claudeAgent", do: Path.basename(path, ".jsonl")

    read = %{
      max_bytes: config(:agent_sessions_cwd_scan_bytes, @cwd_scan_bytes),
      chunk: @header_chunk,
      budget: transcript[:budget]
    }

    initial = %{cwd: nil, session_id: nil, child: false, history_base: nil, parent: nil}

    case each_record(path, initial, read, fn record, acc ->
           acc = %{
             acc
             | session_id: acc.session_id || session_id(record),
               history_base: if(acc.session_id, do: acc.history_base, else: rollout_base(record)),
               child: acc.child or child?(record),
               parent: acc.parent || pi_parent(record)
           }

           if cwd = cwd(record), do: {:halt, %{acc | cwd: cwd}}, else: {:cont, acc}
         end) do
      {:ok, header} ->
        %{header | session_id: header.session_id || fallback} |> Map.put(:out_of_budget, false)

      {:out_of_budget, _} ->
        %{initial | session_id: fallback} |> Map.put(:out_of_budget, true)

      {:error, _} ->
        %{initial | session_id: fallback} |> Map.put(:out_of_budget, false)
    end
  end

  # A Codex subagent, review or other child session names the session that spawned it
  # in `source` (a map); a top-level one has a plain string.
  defp child?(%{"type" => "session_meta", "payload" => %{"source" => source}}),
    do: is_map(source)

  defp child?(_), do: false

  # The rollout a Codex rewind's own session metadata says it builds on.
  defp rollout_base(%{"type" => "session_meta", "payload" => %{} = p}),
    do: history_base(p["history_base"])

  defp rollout_base(_record), do: nil

  defp session_id(%{"type" => "session_meta", "payload" => %{} = p}),
    do: trimmed(p["id"]) || trimmed(p["session_id"])

  defp session_id(%{"type" => "session", "id" => id}), do: pi_session_id(id)
  defp session_id(%{"sessionId" => id}), do: trimmed(id)
  defp session_id(_), do: nil

  defp pi_session_id(id), do: if(is_binary(id) and Regex.match?(@pi_session, id), do: id)

  # The file of the session a Pi session was forked from.
  defp pi_parent(%{"type" => "session", "parentSession" => path})
       when is_binary(path) and path != "",
       do: path

  defp pi_parent(_record), do: nil

  defp cwd(%{"cwd" => cwd}) when is_binary(cwd) and cwd != "", do: absolute(cwd)
  defp cwd(%{"payload" => %{"cwd" => cwd}}) when is_binary(cwd) and cwd != "", do: absolute(cwd)
  defp cwd(_), do: nil

  # A relative folder says nothing here: it would be read against the MC's own.
  defp absolute(path), do: if(Path.type(path) == :absolute, do: path)

  # The user's home, temp folders, downloads, Codex scratch folders, and HAL-C2's own
  # data and scratch (its worktrees among it, under `.hal-c2` or `.t3` before XDG) are
  # never projects: `{folders, trees}`, the latter with all they hold. Each has
  # its links followed, like the paths they are compared with. A tree whose links
  # lead to home or above it is dropped, as it would hold every project.
  defp never_projects do
    home = user_home()
    folders = [home, System.tmp_dir!(), "/tmp", "/private/tmp"]

    trees = [
      Path.join(home, "Downloads"),
      Path.join([home, "Documents", "Codex"]),
      Path.join(home, ".hal-c2"),
      Path.join(home, ".t3"),
      HalC2.Paths.data_dir()
      | HalC2.Scratch.roots()
    ]

    real_home = real_path(home)
    trees = trees |> Enum.map(&real_path/1) |> Enum.reject(&within?(real_home, &1))
    {Enum.map(folders, &real_path/1), trees}
  end

  defp excluded?(path, {folders, trees}) do
    path in folders or
      Enum.any?(trees, &within?(path, &1)) or
      String.contains?(path <> "/", ["/.hal-c2/worktrees/", "/.t3/worktrees/"])
  end

  defp within?(path, tree), do: path == tree or String.starts_with?(path, tree <> "/")

  # `{:ok, git}` with the origin's normalized key, or `{:ok, nil}` outside a
  # repository. A linked worktree is skipped: its history belongs to the main one,
  # unless that is a bare repository, which has no checkout of its own.
  defp git_identity(dir) do
    dot_git = Path.join(dir, ".git")

    git_dir =
      case File.stat(dot_git) do
        {:ok, %{type: :directory}} ->
          {:ok, dot_git}

        {:ok, _} ->
          case gitdir(dot_git, dir) do
            nil -> :none
            target -> linked(target)
          end

        _ ->
          :none
      end

    case git_dir do
      {:worktree, _main, _git_dir} ->
        :worktree

      :none ->
        {:ok, nil}

      {:ok, git_dir} ->
        url =
          case read_regular(Path.join(git_dir, "config")) do
            {:ok, config} -> origin_url(config)
            _ -> nil
          end

        {:ok, %{"remoteKey" => url && remote_key(url), "repository" => github_repository(url)}}
    end
  end

  # The `gitdir:` target a `.git` file of `dir` names, or nil.
  defp gitdir(dot_git, dir) do
    with {:ok, text} <- read_regular(dot_git),
         [_, target] <- Regex.run(~r/^gitdir:\s*(.+)$/m, text) do
      target |> String.trim_trailing("\r") |> Path.expand(dir)
    else
      _ -> nil
    end
  end

  # The folder that holds the history of the linked worktree a `gitdir:` target is of
  # (`<common>/worktrees/<name>`), or nil for any other target.
  defp common(target) do
    if Regex.match?(~r{/worktrees/[^/]+/?$}, target) do
      case read_regular(Path.join(target, "commondir")) do
        {:ok, text} -> Path.expand(HalC2.Git.path_in_file(text), target)
        _ -> target |> Path.dirname() |> Path.dirname()
      end
    end
  end

  # A `gitdir:` target: a linked worktree's (`<common>/worktrees/<name>`), whose
  # identity is its bare repository's, else `{:worktree, main, target}` with the main
  # checkout (nil when unknown); or any other (a submodule's) as it is.
  defp linked(target) do
    if common = common(target) do
      main = if Path.basename(common) == ".git", do: Path.dirname(common)

      case read_regular(Path.join(common, "config")) do
        {:ok, config} -> if bare?(config), do: {:ok, common}, else: {:worktree, main, target}
        _ -> {:worktree, main, target}
      end
    else
      {:ok, target}
    end
  end

  @doc """
  The checkout `dir` is in, by its git files alone: `{root, repository, linked?}`, where
  `repository` is the folder that holds its history, which its linked worktrees share, and
  `linked?` whether it is one of those. Nil outside a checkout.
  """
  def checkout_of(dir) do
    dot_git = Path.join(dir, ".git")

    case File.stat(dot_git) do
      {:ok, %{type: :directory}} ->
        {dir, real_path(dot_git), false}

      {:ok, _} ->
        with target when target != nil <- gitdir(dot_git, dir) do
          common = common(target)
          {dir, real_path(common || target), common != nil}
        end

      _ ->
        if dir not in [Path.dirname(dir), "."], do: checkout_of(Path.dirname(dir))
    end
  end

  # `{root, worktree}`: the checkout whose history the folder `real` (links followed)
  # belongs to, and the linked worktree it is when it is one of that checkout's, else
  # nil. A linked worktree of a bare repository, or of one whose main checkout is
  # unknown, is a checkout of its own.
  defp checkout(real) do
    dot_git = Path.join(real, ".git")

    with {:ok, %{type: :regular}} <- File.stat(dot_git),
         target when target != nil <- gitdir(dot_git, real),
         {:worktree, main, _git_dir} when main != nil <- linked(target) do
      {real_path(main), real}
    else
      _ -> {real, nil}
    end
  end

  @doc """
  The folder that holds the checkout `dir`'s own HEAD and its reflog, by its git files
  alone: its `.git`, or the one that file names in a linked worktree. Nil when `dir` is
  not the top of a checkout.
  """
  def git_dir(dir) do
    dot_git = Path.join(dir, ".git")
    if File.dir?(dot_git), do: dot_git, else: gitdir(dot_git, dir)
  end

  # The branch checked out in the linked worktree `real`, or nil when its HEAD is
  # detached or unreadable.
  defp worktree_branch(real) do
    with target when target != nil <- git_dir(real),
         {:ok, head} <- read_regular(Path.join(target, "HEAD")),
         [_, branch] <- Regex.run(~r{^ref:\s*refs/heads/(.+?)\s*$}m, head) do
      branch
    else
      _ -> nil
    end
  end

  @doc """
  Reads the git file at `path`. Only a regular file is opened: a FIFO, a socket or a
  device at `.git/config` would block the reader on its open.
  """
  # `path` is a git file (`.git`, `commondir`, `config`) of a folder a session on this
  # machine ran in, only ever read.
  # sobelow_skip ["Traversal.FileModule"]
  def read_regular(path) do
    case File.stat(path) do
      {:ok, %{type: :regular}} -> File.read(path)
      {:ok, _} -> {:error, :not_regular}
      error -> error
    end
  end

  @doc "Whether a git config says `bare = true` in its `[core]` section."
  def bare?(config) do
    config
    |> config_lines()
    |> Enum.reduce({nil, false}, fn line, {section, bare} ->
      cond do
        header = Regex.run(~r/^\[\s*([^\]\s"]+)/, line) ->
          {String.downcase(Enum.at(header, 1)), bare}

        section == "core" and Regex.match?(~r/^bare\s*=\s*true\s*(?:[#;].*)?$/i, line) ->
          {section, true}

        section == "core" and Regex.match?(~r/^bare\s*=/i, line) ->
          {section, false}

        true ->
          {section, bare}
      end
    end)
    |> elem(1)
  end

  # A config's lines, trimmed, with continued values joined and a section header
  # split from a key written after it on the same line.
  defp config_lines(config) do
    config
    |> String.split(~r/\r?\n/)
    |> join_continued([], nil)
    |> Enum.flat_map(fn raw ->
      line = String.trim(raw)

      case Regex.run(~r/^(\[[^\]]*\])\s*([^\s#;].*)$/, line) do
        [_, header, rest] -> [header, rest]
        _ -> [line]
      end
    end)
  end

  # Joins a value ending in a backslash with the next line, as git does: `pending` is
  # the line so far and whether it ends inside quotes. A backslash in a comment or a
  # section header continues nothing.
  defp join_continued([], acc, nil), do: Enum.reverse(acc)
  defp join_continued([], acc, {line, _quoted}), do: Enum.reverse([line | acc])

  defp join_continued([line | rest], acc, pending) do
    {head, quoted, value} =
      case pending do
        nil -> {"", false, value_part(line)}
        {head, quoted} -> {head, quoted, line}
      end

    case continues(value, quoted) do
      {:continues, quoted} ->
        join_continued(rest, acc, {head <> binary_part(line, 0, byte_size(line) - 1), quoted})

      :ends ->
        join_continued(rest, [head <> line | acc], nil)
    end
  end

  # The part of a line a backslash could continue: none of a comment, and what follows
  # a section header.
  defp value_part(line) do
    trimmed = String.trim_leading(line)

    cond do
      String.starts_with?(trimmed, ["#", ";"]) -> ""
      header = Regex.run(~r/^\[[^\]]*\](.*)$/s, trimmed) -> Enum.at(header, 1)
      String.starts_with?(trimmed, "[") -> ""
      true -> line
    end
  end

  defp continues("\\", quoted), do: {:continues, quoted}
  defp continues(<<"\\", _, rest::binary>>, quoted), do: continues(rest, quoted)
  defp continues(<<"\"", rest::binary>>, quoted), do: continues(rest, not quoted)
  defp continues(<<c, _::binary>>, false) when c in [?#, ?;], do: :ends
  defp continues(<<_, rest::binary>>, quoted), do: continues(rest, quoted)
  defp continues(<<>>, _quoted), do: :ends

  @doc "The origin's URL in a `.git/config`, else the first remote's."
  def origin_url(config) do
    config
    |> config_lines()
    |> Enum.reduce({nil, nil, nil}, fn line, {section, origin, first} ->
      case {config_line(line), section} do
        {{:section, name}, _} -> {name, origin, first}
        {{:url, _}, nil} -> {section, origin, first}
        {{:url, ""}, _} -> {section, origin, first}
        {{:url, url}, "origin"} -> {section, origin || url, first}
        {{:url, url}, _} -> {section, origin, first || url}
        {:other, _} -> {section, origin, first}
      end
    end)
    |> then(fn {_, origin, first} -> origin || first end)
  end

  # A `.git/config` line: a remote section header (both `[remote "x"]` and the
  # legacy `[remote.x]`), another section (`nil` name), a url, or anything else.
  defp config_line(line) do
    cond do
      line == "" or String.starts_with?(line, ["#", ";"]) ->
        :other

      header = Regex.run(~r/^\[\s*remote(?:\s+"([^"]+)"|\.([^\]\s]+))\s*\](?:\s*[#;].*)?$/i, line) ->
        case header do
          [_, quoted] -> {:section, quoted}
          [_, "", dotted] -> {:section, String.downcase(dotted)}
        end

      String.starts_with?(line, "[") ->
        {:section, nil}

      url = Regex.run(~r/^url\s*=\s*(.*)$/i, line) ->
        {:url, config_value(Enum.at(url, 1))}

      true ->
        :other
    end
  end

  defp config_value(raw) do
    raw
    |> String.graphemes()
    |> Enum.reduce_while({"", false, false}, fn
      char, {out, quoted, true} -> {:cont, {out <> char, quoted, false}}
      "\\", {out, quoted, false} -> {:cont, {out, quoted, true}}
      "\"", {out, quoted, false} -> {:cont, {out, not quoted, false}}
      char, {out, false, false} when char in ["#", ";"] -> {:halt, {out, false, false}}
      char, {out, quoted, false} -> {:cont, {out <> char, quoted, false}}
    end)
    |> elem(0)
    |> String.trim()
  end

  @doc "A remote URL as `host/owner/repo`, shared by every clone of it (`HalC2.RepositoryKey`)."
  defdelegate remote_key(url), to: HalC2.RepositoryKey, as: :of

  defp github_repository(nil), do: nil

  defp github_repository(url) do
    case Regex.run(
           ~r{^(?:git@github\.com:|ssh://(?:git@)?github\.com/|https://github\.com/|git://github\.com/)([^/\s]+/[^/\s]+?)(?:\.git)?/?$}i,
           String.trim(url)
         ) do
      [_, name] -> name
      _ -> nil
    end
  end

  @doc """
  A folder with every link in its path followed, so different spellings of one
  folder are one. A path that cannot be followed stays as spelled.
  """
  def real_path(path), do: path |> Path.expand() |> Path.split() |> follow([], 0)

  defp follow(parts, acc, depth) when depth > 40, do: Path.join(Enum.reverse(acc) ++ parts)
  defp follow([], acc, _depth), do: acc |> Enum.reverse() |> Path.join()

  defp follow([part | rest], acc, depth) do
    here = Path.join(Enum.reverse([part | acc]))

    case :file.read_link_all(String.to_charlist(here)) do
      {:ok, target} ->
        target =
          Path.expand(
            to_string(target),
            Path.join(Enum.reverse(acc) |> then(&if(&1 == [], do: ["/"], else: &1)))
          )

        follow(Path.split(target) ++ rest, [], depth + 1)

      _ ->
        follow(rest, [part | acc], depth)
    end
  end

  # Active projects on this MC by root.
  defp projects_by_root do
    for {{_mc, id}, {"project", project}} <-
          HalC2.Shell.query(mc: :local, kind: "project", present: "workspaceRoot"),
        project["deletedAt"] == nil and is_binary(project["workspaceRoot"]),
        into: %{},
        do: {real_path(project["workspaceRoot"]), {project["id"] || id, project["workspaceRoot"]}}
  end

  # --- import ---------------------------------------------------------------------

  @doc """
  `agentSessions.import`: threads for a project from its transcripts of the last 30
  days. Every session the project holds an import of counts imported, those this run
  made also created; sessions it could not read, or could not place, count skipped,
  and empty ones neither way.
  One run reads at most #{@max_imports} transcripts, new sessions newest first and then
  import threads to check again; sessions already imported do not count, so running it
  again imports the rest.
  """
  def import_project(%{"projectId" => project_id} = input) do
    # Read from the project's own stream: the wizard imports right after creating
    # the project, before its sidebar row exists.
    project =
      project_id
      |> HalC2.Streams.state()
      |> StreamState.get("project")
      |> Map.get(project_id)

    active = if project && project["deletedAt"] == nil, do: project["workspaceRoot"]

    case active do
      root when is_binary(root) ->
        root = real_path(root)
        expected = input["expectedWorkspaceRoot"]

        if expected && real_path(expected) != root,
          do: {:error, project_error("AgentSessionImportProjectChangedError", project_id)},
          else: {:ok, import_root(project_id, root)}

      nil ->
        {:error, project_error("AgentSessionImportProjectNotFoundError", project_id)}
    end
  end

  defp project_error(tag, project_id),
    do: %{
      "_tag" => tag,
      "projectId" => project_id,
      "message" =>
        if(tag == "AgentSessionImportProjectNotFoundError",
          do: "Project '#{project_id}' does not exist.",
          else: "Project '#{project_id}' changed directories. Scan for projects again."
        )
    }

  # Imports from several clients read one at a time: each holds its transcripts'
  # history in memory while it reads them. One that has to wait says so first.
  defp import_root(project_id, root) do
    lock = {{__MODULE__, :import}, self()}

    unless :global.set_lock(lock, [node()], 0) do
      :telemetry.execute([:hal_c2, :agent_sessions, :import_queued], %{}, %{
        project_id: project_id
      })

      true = :global.set_lock(lock, [node()])
    end

    try do
      import_locked(project_id, root)
    after
      :global.del_lock(lock, [node()])
    end
  end

  defp import_locked(project_id, root) do
    now = System.os_time(:millisecond)
    cutoff = now - @window_ms
    {transcripts, _} = transcripts()

    {read, _, dropped} =
      transcripts
      |> Enum.filter(&(&1.mtime >= cutoff and &1.mtime <= now))
      |> with_cwds(imported_headers())

    # A Codex chat whose move could not be looked up (Codex holding its database, say)
    # may be this project's: it counts skipped, so the project is imported again.
    {unplaced, placed} =
      read |> moved_chats(never_projects()) |> Enum.split_with(& &1[:unplaced])

    recent =
      placed
      |> in_checkout(root, Map.put(projects_by_root(), root, nil))
      |> Enum.sort_by(& &1.mtime, :desc)
      |> heads_first()

    # Other threads' sessions only matter to a session without its import row.
    owned =
      if Enum.any?(recent, &(not import_row?(&1, project_id))),
        do: MapSet.union(moved_sessions(), owned_sessions(project_id)) |> with_rewound(recent),
        else: MapSet.new()

    by_state = Enum.group_by(recent, &session_state(&1, project_id, owned))
    done = Map.get(by_state, :imported, [])
    continued = length(Map.get(by_state, :continued, []))

    # New sessions take the run's slots first. Import threads not certified for their
    # transcript are checked again with the slots left, so however many of them there
    # are (every import made before the MC kept the record), none pushes a new session
    # out of the run; those left unchecked count skipped until a later run reads them.
    # A transcript with no conversation in it takes no slot.
    {too_big, pending} =
      Enum.split_with(
        Map.get(by_state, :new, []) ++ Map.get(by_state, :uncertified, []),
        &(&1.size > max_import_bytes())
      )

    names = codex_names()

    # A transcript that does not fit what is left of the import's budget is skipped
    # unread; one that fits takes its whole size, read well or not. New sessions come
    # first, so they spend the budget before any check does.
    run =
      Enum.reduce(
        pending,
        %{
          created: 0,
          skipped: continued + length(too_big) + length(unplaced),
          seen: done |> Enum.map(&thread_id/1) |> MapSet.new(),
          slots: config(:agent_sessions_max_imports, @max_imports),
          left: config(:agent_sessions_max_import_total_bytes, @max_import_total_bytes),
          whole: done,
          stale: [],
          rollouts: codex_rollouts(transcripts)
        },
        &import_one(Map.put(&1, :saved_name, names[&1.session_id]), &2, project_id, root)
      )

    remember_headers(run.whole, run.stale ++ dropped)

    %{
      "importedCount" => MapSet.size(run.seen),
      "createdCount" => run.created,
      "skippedCount" => run.skipped
    }
  end

  # One transcript of an import `run`: each import thread it holds certified is `seen`,
  # each it creates `created` too. Another transcript of a session already `seen` (a
  # copy, or a rollout a Codex rewind replaced) is passed over unread. One past the
  # run's slots or budget counts skipped unread.
  defp import_one(transcript, run, project_id, root) do
    if MapSet.member?(run.seen, import_thread(transcript)),
      do: run,
      else: import_unseen(transcript, run, project_id, root)
  end

  # `transcripts`, newest first, with each session's head ahead of its other
  # transcripts: the rollout a Codex rewind wrote last, which no other rollout of the
  # session builds on. A session where that is not exactly one (a link broken or
  # forked, or no rewind at all) keeps the newest first: rollouts written within one
  # second have the same time.
  defp heads_first(transcripts) do
    built_on =
      for %{history_base: %{id: id}} = t <- transcripts, into: MapSet.new(), do: {t.home, id}

    heads =
      for {thread, [_, _ | _] = rollouts} <- Enum.group_by(transcripts, &import_thread/1),
          [head] <- [Enum.reject(rollouts, &MapSet.member?(built_on, {&1.home, rollout_id(&1)}))],
          into: %{},
          do: {thread, head}

    {ordered, _placed} =
      Enum.flat_map_reduce(transcripts, MapSet.new(), fn t, placed ->
        thread = import_thread(t)

        case heads[thread] do
          nil -> {[t], placed}
          ^t -> {if(thread in placed, do: [], else: [t]), MapSet.put(placed, thread)}
          head -> {if(thread in placed, do: [t], else: [head, t]), MapSet.put(placed, thread)}
        end
      end)

    ordered
  end

  # The import thread a transcript becomes: its session's, shared by every rollout of a
  # rewound Codex session (whole chain or broken) and by a copy. One without a session
  # id is a thread of its own, if any.
  defp import_thread(%{session_id: id} = transcript) when is_binary(id), do: thread_id(transcript)
  defp import_thread(transcript), do: {:path, transcript.path}

  defp import_unseen(_transcript, %{slots: 0} = run, _project_id, _root),
    do: %{run | skipped: run.skipped + 1}

  defp import_unseen(transcript, %{left: left} = run, _project_id, _root)
       when transcript.size > left,
       do: %{run | skipped: run.skipped + 1}

  defp import_unseen(transcript, run, project_id, root) do
    links = %{rollouts: run.rollouts, left: run.left}
    {parsed, read} = read_transcript(transcript, root, links)
    run = %{run | left: run.left - read}

    case parsed do
      # Never used: no prompt or reply at all, so neither imported nor failed.
      :empty ->
        run

      thread when is_map(thread) ->
        run = %{run | slots: run.slots - 1}
        thread_id = thread_id(thread)

        if MapSet.member?(run.seen, thread_id),
          do: run,
          else: written(run, write_thread(thread_id, project_id, thread), transcript, thread_id)

      nil ->
        run = %{run | slots: run.slots - 1}

        # One imported a moment ago, its row still trailing, is imported, not new.
        case imported_here(transcript, project_id) do
          nil ->
            %{run | skipped: run.skipped + 1, stale: [transcript | run.stale]}

          thread_id ->
            %{run | seen: MapSet.put(run.seen, thread_id), whole: [transcript | run.whole]}
        end
    end
  end

  defp written(run, :created, transcript, thread_id),
    do: %{
      run
      | created: run.created + 1,
        seen: MapSet.put(run.seen, thread_id),
        whole: [transcript | run.whole]
    }

  defp written(run, :certified, transcript, thread_id),
    do: %{run | seen: MapSet.put(run.seen, thread_id), whole: [transcript | run.whole]}

  defp written(run, _failed, transcript, _thread_id),
    do: %{run | skipped: run.skipped + 1, stale: [transcript | run.stale]}

  # A session's import thread, by the account (`instance`) it ran under: two accounts'
  # sessions are two threads, each resumed by its own account. The default account's
  # id is its driver's, as before accounts were imported.
  defp thread_id(%{source: source, session_id: id} = session),
    do: "import:#{session[:instance] || source}:#{id}"

  # The transcripts that ran in the checkout `root` or in one of its linked worktrees,
  # the latter with `worktree` set to where they ran. A linked worktree that is a
  # project of its own (in `projects`, by root) keeps its sessions.
  defp in_checkout(transcripts, root, projects) do
    places =
      transcripts
      |> Enum.map(&real_path(&1.cwd))
      |> Enum.uniq()
      |> Map.new(&{&1, owner(&1, projects)})

    for t <- transcripts, {^root, worktree} <- [places[real_path(t.cwd)]] do
      if worktree, do: Map.put(t, :worktree, worktree), else: t
    end
  end

  # `{root, worktree}` as `checkout/1`, except that a folder that is a project's root
  # (a key of `projects`) is its own checkout.
  defp owner(real, projects),
    do: if(is_map_key(projects, real), do: {real, nil}, else: checkout(real))

  # Codex chats started with no project, in its scratch folder, and moved into a
  # project in Codex since: each placed at that project's first root (`cwd`), with
  # `scratch_cwd` where it ran. Codex keeps the move in its state database only; a chat
  # in the scratch folder of a home whose database cannot be read now is `unplaced`.
  defp moved_chats(transcripts, never) do
    scratch =
      for %{source: "codex", cwd: cwd, home: home} <- transcripts,
          excluded?(real_path(cwd), never),
          uniq: true,
          do: home

    roots = Map.new(scratch, &{&1, codex_project_roots(&1)})

    Enum.map(transcripts, fn
      %{source: "codex", home: home} = t when is_map_key(roots, home) ->
        if excluded?(real_path(t.cwd), never), do: place(t, roots[home]), else: t

      t ->
        t
    end)
  end

  # A scratch Codex chat `t` placed by its home's project roots (`codex_project_roots/1`).
  defp place(t, :unavailable), do: Map.put(t, :unplaced, true)

  defp place(t, roots) do
    case roots[codex_thread(t)] do
      root when is_binary(root) -> Map.merge(t, %{cwd: root, scratch_cwd: t.cwd})
      _ -> t
    end
  end

  defp codex_thread(%{path: path} = t) do
    case Regex.run(@codex_rollout, path) do
      [_, id] -> id
      _ -> t.session_id
    end
  end

  # Each Codex chat's project root, `thread id => path`, from `state_5.sqlite` in its
  # home: the first root of its project. Empty when there is none, or a Codex whose
  # database keeps no projects; `:unavailable` when it cannot be read now (Codex
  # holding it locked, say), so a later look may place its chats.
  # `home` is a Codex home of this machine's own accounts, only ever read.
  # sobelow_skip ["Traversal.FileModule"]
  defp codex_project_roots(home) do
    path = Path.join(home, "state_5.sqlite")

    with true <- File.regular?(path),
         {:ok, db} <- Sqlite3.open(path, mode: :readonly) do
      try do
        with :ok <- Sqlite3.execute(db, "PRAGMA busy_timeout = 100"),
             {:ok, stmt} <- Sqlite3.prepare(db, @codex_roots),
             {:ok, rows} <- Sqlite3.fetch_all(db, stmt) do
          rows
          |> Enum.filter(&match?([id, root] when is_binary(id) and is_binary(root), &1))
          |> Enum.filter(fn [_id, root] -> Path.type(root) == :absolute end)
          |> Enum.reduce(%{}, fn [id, root], acc -> Map.put_new(acc, id, root) end)
        else
          {:error, reason} -> if no_projects?(reason), do: %{}, else: :unavailable
          _ -> :unavailable
        end
      after
        Sqlite3.close(db)
      end
    else
      false -> %{}
      _ -> :unavailable
    end
  end

  # A Codex database without the tables or columns of its projects: an older or newer
  # Codex, which no later look will place chats with either.
  defp no_projects?(reason),
    do:
      is_binary(reason) and
        String.contains?(reason, ["no such table", "no such column", "not a database"])

  # Where a session stands for this import: `:imported` (its import thread is here,
  # certified for this very transcript), `:uncertified` (its import thread is here but
  # not certified for the transcript as it is now: written to since, or never
  # certified; it is read again to check), `:continued` (that thread has run since, so
  # it is left alone and counts skipped), `:owned` (another thread runs the session;
  # neither imported nor failed), or `:new`, which is also one whose import thread's
  # row trails its write by a moment.
  defp session_state(%{source: source, session_id: id} = transcript, project_id, owned)
       when is_binary(id) do
    thread_id = thread_id(transcript)

    case HalC2.Shell.row(node(), thread_id) do
      {"thread", %{"projectId" => ^project_id, "latestRunId" => nil}} ->
        if certified?(thread_id, project_id, transcript), do: :imported, else: :uncertified

      {"thread", %{"projectId" => ^project_id}} ->
        :continued

      _ ->
        if MapSet.member?(owned, session_key(source, transcript[:path], id)),
          do: :owned,
          else: :new
    end
  end

  defp session_state(_transcript, _project_id, _owned), do: :new

  # The id of this session's import thread when its stream holds it here, certified.
  defp imported_here(%{session_id: id} = transcript, project_id) when is_binary(id) do
    thread_id = thread_id(transcript)
    if certified?(thread_id, project_id, transcript), do: thread_id
  end

  defp imported_here(_transcript, _project_id), do: nil

  # The import thread is in this project and its provider thread records `transcript`
  # as it is on disk now: every message it holds was imported, once.
  defp certified?(thread_id, project_id, %{source: source, identity: identity} = transcript) do
    provider_thread_id = Entities.provider_thread_id(transcript[:instance] || source, thread_id)
    record = transcript_record(identity)

    HalC2.Streams.read(thread_id, fn state ->
      match?(%{"projectId" => ^project_id}, StreamState.get(state, "thread")[thread_id]) and
        match?(
          %{"importedTranscript" => ^record},
          StreamState.fetch(state, "provider-thread", provider_thread_id)
        )
    end)
  end

  # A transcript's identity as the import records it; a string, so no client rounds it.
  defp transcript_record({size, mtime, inode, device}), do: "#{size}:#{mtime}:#{inode}:#{device}"

  defp import_row?(%{session_id: id} = transcript, project_id) when is_binary(id),
    do:
      match?(
        {"thread", %{"projectId" => ^project_id}},
        HalC2.Shell.row(node(), thread_id(transcript))
      )

  defp import_row?(_transcript, _project_id), do: false

  # The sessions that other threads of the project run, archived and deleted ones
  # included, by `session_key/3`. Only those threads' streams are read, once per import.
  # An imported Pi thread that ran since may run another file than the one imported: a
  # rewind made it one.
  defp owned_sessions(project_id) do
    for {{_mc, id}, {"thread", %{"projectId" => ^project_id} = row}} <-
          HalC2.Shell.query(mc: :local, kind: "thread", where: %{"projectId" => project_id}),
        imported <- [String.starts_with?(id, "import:")],
        not imported or row["latestRunId"] != nil,
        pt <- HalC2.Streams.read(id, &StreamState.list(&1, "provider-thread")),
        %{"driver" => driver, "nativeId" => native} <- [pt["nativeThreadRef"]],
        is_binary(native) and (not imported or driver == "pi"),
        into: MapSet.new(),
        do: session_key(driver, native, native)
  end

  # What a thread names the session it runs by: Pi's by its file, any other by its id.
  defp session_key("pi", path, _id), do: "pi:#{real_path(path)}"
  defp session_key(source, _path, id), do: "#{source}:#{id}"

  # `owned` with the Pi sessions among `transcripts` that those were forked from: a
  # thread rewound here goes on in a fork, and the file it left is still its own.
  defp with_rewound(owned, transcripts) do
    forks =
      for %{source: "pi", parent: parent, path: path} when parent != nil <- transcripts,
          do: {session_key("pi", path, nil), session_key("pi", parent, nil)}

    with_parents(owned, forks)
  end

  defp with_parents(owned, forks) do
    parents = for {fork, parent} <- forks, fork in owned, into: owned, do: parent
    if parents == owned, do: owned, else: with_parents(parents, forks)
  end

  # The names the user saved for Codex conversations in every Codex account,
  # `session id => name`: the last non-blank one in each index, so renaming to a blank
  # keeps the one before.
  defp codex_names do
    for {"codex", _instance, home} <- homes(), reduce: %{} do
      names -> Map.merge(names, index_names(home))
    end
  end

  defp index_names(home) do
    path = Path.join(home, "session_index.jsonl")
    max_bytes = max_import_bytes()
    read = %{max_bytes: max_bytes, max_records: config(:agent_sessions_max_records, @max_records)}

    # A damaged or oversized index, past a transcript's bytes or records, names
    # nothing; it is read under the import lock.
    with {:ok, %{type: :regular, size: size}} when size <= max_bytes <- File.stat(path),
         {:ok, names} <- read_index(path, read) do
      names
    else
      _ -> %{}
    end
  end

  defp read_index(path, read) do
    each_record(path, %{}, read, fn
      %{"id" => id, "thread_name" => name}, acc when is_binary(id) ->
        {:cont, if(trimmed(name), do: Map.put(acc, id, trimmed(name)), else: acc)}

      _record, acc ->
        {:cont, acc}
    end)
  end

  # The sessions of threads that moved from this MC to another (`HalC2.ThreadMove`),
  # as "source:id": they belong to those threads, not to an import.
  defp moved_sessions do
    for {{_mc, _id}, {"thread", %{"movedTo" => %{"sessions" => sessions}}}} <-
          HalC2.Shell.query(mc: :local, kind: "thread", present: "movedTo"),
        session <- sessions,
        into: MapSet.new(),
        do: with("pi:" <> path <- session, do: session_key("pi", path, nil))
  end

  # What a session whose transcript names no model runs on, under `instance`.
  defp default_model("claudeAgent", instance), do: HalC2.Claude.Provider.default_model(instance)
  defp default_model(driver, _instance), do: @default_models[driver]

  # Creates the thread (`:created`), certified for the transcript it was read from,
  # under the account whose home holds it and in the linked worktree it ran in, unless
  # it exists. An existing import is certified (`:certified`) only when it holds
  # exactly the messages read, in order (`:changed` otherwise, and it is left as it
  # is), so a retry never records history the thread lacks.
  defp write_thread(thread_id, project_id, thread) do
    driver = thread.source
    instance = thread.instance
    at = iso(thread.updated_ms)
    created = hd(thread.messages).created_at
    provider_thread_id = Entities.provider_thread_id(instance, thread_id)
    model = thread.model || default_model(driver, instance)

    app_thread =
      %{
        "threadId" => thread_id,
        "projectId" => project_id,
        "title" => thread.title,
        "creationSource" => "server",
        "modelSelection" => %{"instanceId" => instance, "model" => model}
      }
      |> Entities.thread(created)
      |> Map.merge(%{
        "worktreePath" => thread.worktree,
        "branch" => thread.branch,
        "createdBy" => "system",
        # Left unset: clients read a provider thread with no run as idle background
        # work ("Waiting"). Runs find the provider thread by its derived id.
        "activeProviderThreadId" => nil,
        "historyOrigin" => "v1_import",
        "settledOverride" => "settled",
        "settledAt" => at,
        "updatedAt" => at
      })

    provider_thread =
      Entities.provider_thread(provider_thread_id, thread_id, nil, nil, created, driver, instance)
      |> Map.merge(%{
        "nativeThreadRef" => Entities.provider_ref(thread.native_id, driver),
        "status" => "idle",
        "firstRunOrdinal" => nil,
        "lastRunOrdinal" => nil,
        "updatedAt" => at,
        "importedTranscript" => transcript_record(thread.identity)
      })

    # Each change carries the session's own time, so the thread's row sorts by when
    # the session was active rather than when it was imported.
    changes =
      [{"thread", thread_id, Patch.diff(nil, app_thread), ms(created)}] ++
        omitted_notice(thread_id, thread.omitted, created) ++
        (thread.messages
         |> Enum.with_index()
         |> Enum.flat_map(fn {message, index} ->
           for {kind, id, patch} <-
                 message_changes(thread_id, message_id(thread_id, index), index + 1, message),
               do: {kind, id, patch, ms(message.created_at)}
         end)) ++
        [
          {"provider-thread", provider_thread_id, Patch.diff(nil, provider_thread),
           thread.updated_ms}
        ]

    # A session imported into another project stays there.
    HalC2.Streams.transact(thread_id, :thread, fn state ->
      case StreamState.get(state, "thread")[thread_id] do
        nil ->
          {changes, :created}

        %{"projectId" => ^project_id} = existing ->
          certify(state, existing, thread, provider_thread)

        _other_project ->
          {[], :conflict}
      end
    end)
  catch
    _, _ -> :error
  end

  # What an import left out, said ahead of its first message (whose ordinal is 1).
  defp omitted_notice(_thread_id, 0, _at), do: []

  defp omitted_notice(thread_id, omitted, at) do
    id = import_item_id("#{thread_id}:omitted")
    ids = %{thread: thread_id, run: nil, root_node: nil, provider_thread: nil}

    were =
      if omitted == 1, do: "1 older message was", else: "#{omitted} older messages were"

    message =
      were <> " left out of this import, which keeps the first prompt and the latest messages."

    item =
      Entities.turn_item(ids, id, "system_notice", 0, "completed", at, %{"message" => message})

    [{"turn-item", id, Patch.diff(nil, item), ms(at)}]
  end

  defp certify(_state, %{"latestRunId" => run}, _thread, _provider_thread) when run != nil,
    do: {[], :continued}

  defp certify(state, _existing, thread, %{"id" => id} = provider_thread) do
    held =
      state
      |> StreamState.list("message")
      |> Enum.filter(&imported?(state, &1))
      |> Enum.sort_by(& &1["id"])
      |> Enum.map(&{&1["role"], &1["text"]})

    if held == Enum.map(thread.messages, &{&1.role, &1.text}) do
      current = StreamState.fetch(state, "provider-thread", id)

      next =
        Map.put(
          current || provider_thread,
          "importedTranscript",
          provider_thread["importedTranscript"]
        )

      {[{"provider-thread", id, Patch.diff(current, next)}], :certified}
    else
      {[], :changed}
    end
  end

  @doc """
  Whether `message`, of the thread stream `state`, was imported from an agent's
  history: its timeline item is the import's, which only an import writes.
  """
  def imported?(state, %{"id" => id}) when is_binary(id),
    do: StreamState.get(state, "turn-item")[import_item_id(id)] != nil

  def imported?(_state, _message), do: false

  defp import_item_id(message_id), do: "agent-session-import:turn-item:#{message_id}"

  defp message_id(thread_id, index),
    do: "#{thread_id}:#{index |> Integer.to_string() |> String.pad_leading(6, "0")}"

  @doc """
  The changes of `thread.history.import`: `messages` (`messageId`, `role`, `text`,
  `createdAt`) become the history of `thread_id`, which must be active and empty, and
  the thread settles as of the newest. `{:ok, changes}` or `{:error, message}`.
  """
  def history_changes(state, thread_id, messages) do
    thread = StreamState.get(state, "thread")[thread_id]
    parsed = if is_list(messages), do: Enum.map(messages, &history_message/1), else: [nil]

    cond do
      not empty_thread?(state, thread) ->
        {:error, "Thread '#{thread_id}' must be active and empty before history can be imported."}

      parsed == [] ->
        {:error, "Thread history imports require at least one message."}

      nil in parsed or length(Enum.uniq_by(parsed, & &1.id)) != length(parsed) ->
        {:error,
         "Thread history imports need a distinct id, a role, text and a time for each message."}

      true ->
        at = parsed |> Enum.map(& &1.created_at) |> Enum.max_by(&ms/1)

        fields = %{
          "historyOrigin" => "v1_import",
          "settledOverride" => "settled",
          "settledAt" => at,
          "updatedAt" => at
        }

        changes =
          [{"thread", thread_id, Patch.diff(thread, Map.merge(thread, fields))}] ++
            (parsed
             |> Enum.with_index(1)
             |> Enum.flat_map(fn {message, ordinal} ->
               message_changes(thread_id, message.id, ordinal, message)
             end))

        {:ok, changes}
    end
  end

  # Active, with no history and nothing under way: no message, run, provider session
  # or pending request.
  defp empty_thread?(state, thread) do
    thread != nil and thread["deletedAt"] == nil and thread["archivedAt"] == nil and
      thread["latestRunId"] == nil and StreamState.list(state, "run") == [] and
      StreamState.list(state, "message") == [] and
      StreamState.list(state, "provider-session") == [] and
      not Enum.any?(StreamState.list(state, "runtime-request"), &(&1["status"] == "pending"))
  end

  defp history_message(%{"messageId" => id, "role" => role, "text" => text, "createdAt" => at})
       when is_binary(id) and id != "" and role in ["user", "assistant"] and is_binary(text) and
              is_binary(at) do
    if match?({:ok, _, _}, DateTime.from_iso8601(at)),
      do: %{id: id, role: role, text: text, created_at: at}
  end

  defp history_message(_message), do: nil

  defp message_changes(thread_id, message_id, ordinal, message) do
    item_id = import_item_id(message_id)
    at = message.created_at

    entity = %{
      "createdBy" => if(message.role == "user", do: "user", else: "agent"),
      "creationSource" => "server",
      "id" => message_id,
      "threadId" => thread_id,
      "runId" => nil,
      "nodeId" => nil,
      "role" => message.role,
      "text" => message.text,
      "attachments" => [],
      "streaming" => false,
      "createdAt" => at,
      "updatedAt" => at
    }

    base = %{
      "id" => item_id,
      "threadId" => thread_id,
      "runId" => nil,
      "nodeId" => nil,
      "providerThreadId" => nil,
      "providerTurnId" => nil,
      "nativeItemRef" => nil,
      "parentItemId" => nil,
      "ordinal" => ordinal,
      "status" => "completed",
      "title" => nil,
      "startedAt" => at,
      "completedAt" => at,
      "updatedAt" => at,
      "messageId" => message_id,
      "text" => message.text
    }

    item =
      if message.role == "user",
        do:
          Map.merge(base, %{
            "type" => "user_message",
            "createdBy" => "user",
            "creationSource" => "server",
            "inputIntent" => "turn_start",
            "attachments" => []
          }),
        else: Map.merge(base, %{"type" => "assistant_message", "streaming" => false})

    [
      {"message", message_id, Patch.diff(nil, entity)},
      {"turn-item", item_id, Patch.diff(nil, item)}
    ]
  end

  # --- transcripts ----------------------------------------------------------------

  @doc """
  A transcript's thread: session id, title, model, and its visible user and
  assistant messages (the last #{@max_messages}, keeping the first prompt);
  `:empty` when it holds no message at all (a session never used); or nil when it
  has no resumable session or no prompt, ran somewhere other than `root` (or the
  linked worktree of `root` it was listed in, `worktree`; both with links followed),
  is past one of its budgets, or changed since it was listed or while it was read.
  """
  def parse(transcript, root),
    do: transcript |> read_transcript(real_path(root), nil) |> elem(0)

  # `{parse/2's result, bytes read}`: the transcript's own size, or for a compressed one
  # what it unpacked to, and those of the rollouts it builds on. With `links` (`rollouts`
  # by `{home, id}`, and the bytes the import has `left`), a rollout a Codex rewind wrote
  # is read after the history it inherits.
  defp read_transcript(%{source: source, path: path, mtime: mtime} = transcript, root, links) do
    unpacked = :counters.new(1, [])
    left = if links, do: links.left, else: :infinity

    max =
      if compressed?(path),
        do: min(max_unpacked_bytes(), left),
        else: :infinity

    limits = %{max_unpacked: max, unpacked: unpacked}
    parsed = fold_transcript(source, transcript, parse_initial(source, path), limits)
    own = if compressed?(path), do: :counters.get(unpacked, 1), else: transcript[:size] || 0

    with {:ok, acc} <- parsed,
         true <- unchanged?(transcript),
         true <- ran_in?(transcript, acc.cwd, root) do
      links = links && %{links | left: left - own}
      {acc, inherited} = acc |> active_branch(iso(mtime)) |> inherit(transcript, root, links)
      {thread(source, mtime, transcript, acc), own + inherited}
    else
      _ -> {nil, own}
    end
  end

  # A transcript's records folded into `acc`, within `limits` of `each_record/4`'s.
  defp fold_transcript(source, %{path: path, mtime: mtime}, acc, limits) do
    read = %{
      max_records: config(:agent_sessions_max_records, @max_records),
      on_open: fn -> :telemetry.execute([:hal_c2, :agent_sessions, :read], %{}, %{path: path}) end
    }

    each_record(path, acc, Map.merge(read, limits), &parse_record(source, &1, &2, iso(mtime)))
  end

  # The rollouts of every Codex account by `{home, rollout id}`.
  defp codex_rollouts(transcripts) do
    for %{source: "codex"} = t <- transcripts,
        id = rollout_id(t),
        id != nil,
        into: %{},
        do: {{t[:home], id}, t}
  end

  # A Codex rollout's own id, from its file name.
  defp rollout_id(%{path: path}),
    do: with([_, id] <- Regex.run(@codex_rollout_id, path), do: String.downcase(id))

  # A rollout a Codex rewind wrote names the one it replaces in `history_base`, and
  # holds only what came after the first `end_byte_offset` bytes of that one, which
  # may itself build on another. `acc` gains those messages ahead of its own, oldest
  # first, within the transcript's history budget and the import's bytes `left`:
  # `{acc, bytes read}`. Each rollout it builds on must be of the same session and have
  # run where `transcript` did. A chain with a link missing, changed, looping back, past
  # a budget, of another session or folder, or whose read fails or stalls leaves `acc`
  # as it is, the newest rollout alone.
  defp inherit(%{history_base: base} = acc, transcript, root, %{rollouts: rollouts, left: left})
       when base != nil do
    own = rollout_id(transcript)

    chain = %{
      home: transcript[:home],
      rollouts: rollouts,
      left: left,
      visited: MapSet.new([own]),
      session_id: acc.session_id,
      transcript: transcript,
      root: root
    }

    case prefixes(base, acc.history, chain, [], 0) do
      {:ok, older, read} -> {Enum.reduce(older, typed_prompts(acc), &prepend/2), read}
      {:broken, read} -> {acc, read}
    end
  end

  defp inherit(acc, _transcript, _root, _links), do: {acc, 0}

  # The inherited prefixes, newest first, each read with what is left of the `history`
  # budget: `{:ok, prefixes, bytes read}` or `{:broken, bytes read}`. Each is read in a
  # task of its own, as a header is, so one stuck in the kernel holds up no import.
  defp prefixes(nil, _history, _chain, acc, read), do: {:ok, Enum.reverse(acc), read}

  defp prefixes(%{id: id, offset: offset}, history, chain, acc, read) do
    rollout = chain.rollouts[{chain.home, id}]

    cond do
      rollout == nil or MapSet.member?(chain.visited, id) ->
        {:broken, read}

      # The offset counts a compressed rollout's bytes as they were before.
      offset > if(compressed?(rollout.path), do: max_unpacked_bytes(), else: rollout.size) or
        offset > max_import_bytes() or offset > chain.left - read ->
        {:broken, read}

      true ->
        initial = %{parse_initial("codex", rollout.path) | history: history}
        read = read + offset
        chain = %{chain | visited: MapSet.put(chain.visited, id)}
        unpacked = :counters.new(1, [])
        limits = %{max_bytes: offset, unpacked: unpacked}
        fold = &fold_transcript("codex", &1, initial, limits)

        with [{:ok, {:ok, prefix}}] <- isolated([rollout], fold),
             true <- :counters.get(unpacked, 1) == offset,
             true <- unchanged?(rollout),
             true <- prefix.session_id == chain.session_id,
             true <- ran_in?(chain.transcript, prefix.cwd, chain.root) do
          prefixes(prefix.history_base, prefix.history, chain, [prefix | acc], read)
        else
          _ -> {:broken, read}
        end
    end
  end

  # `acc` after the messages of `older`, the history it inherits; both read each by
  # how it recorded its own prompts (`typed_prompts/1`).
  defp prepend(older, acc) do
    older = typed_prompts(older)

    %{
      acc
      | messages: Enum.take(acc.messages ++ older.messages, 2 * @max_messages + 1),
        first_user: older.first_user || acc.first_user,
        first_prompt: older.first_prompt || acc.first_prompt,
        visible: older.visible + acc.visible,
        model: acc.model || older.model
    }
  end

  # A rollout of a chain as `thread/4` reads one alone: when it records the prompts the
  # user typed as events, those are its prompts. Rollouts that Codex versions wrote
  # differently each keep their own prompts.
  defp typed_prompts(%{codex_events: false} = acc), do: acc

  defp typed_prompts(acc) do
    plain = &Map.put(&1, :codex_response_user, false)
    first = acc.first_prompt && plain.(acc.first_prompt)

    %{
      acc
      | messages: for(m <- acc.messages, not m.codex_response_user, do: plain.(m)),
        first_user: first,
        first_prompt: first,
        visible: acc.visible - acc.response_users,
        codex_events: false
    }
  end

  # Whether the session ran where the import expects it: in `root`, or in the linked
  # worktree it was listed in, or in the scratch folder of a Codex chat moved to `root`.
  defp ran_in?(_transcript, nil, _root), do: false

  defp ran_in?(%{scratch_cwd: scratch} = transcript, scratch, root),
    do: real_path(transcript.cwd) == (transcript[:worktree] || root)

  defp ran_in?(transcript, cwd, root), do: real_path(cwd) == (transcript[:worktree] || root)

  # The transcript at `path` is still the one listed, after the read.
  defp unchanged?(%{path: path, identity: identity}) do
    case File.stat(path, time: :posix) do
      {:ok, info} -> identity(info) == identity
      _ -> false
    end
  end

  defp parse_record(source, record, acc, fallback) do
    acc = %{acc | cwd: acc.cwd || cwd(record)}
    acc = record(source, record, acc, fallback)
    acc = if acc.history < 0 and source == "claudeAgent", do: window(acc), else: acc

    if acc.history >= 0,
      do: {:cont, acc},
      else: throw({:transcript_limit, :history})
  end

  # `acc` holding only what its thread would keep if the session ended here, with the
  # history budget charged for that alone.
  defp window(acc) do
    kept = acc.messages |> Enum.reverse() |> kept(acc.first_user)
    bytes = for %{text: text} <- kept, reduce: 0, do: (sum -> sum + byte_size(text))
    history = max_history_bytes() - bytes
    %{acc | messages: Enum.reverse(kept), count: length(kept), history: history}
  end

  # What a thread keeps of `messages`, oldest first: the latest ones, the `first` prompt
  # in the place of the oldest when it is not among them.
  defp kept(messages, first) do
    latest = Enum.take(messages, -@max_messages)

    if first == nil or first in latest,
      do: latest,
      else: [first | Enum.take(latest, 1 - @max_messages)]
  end

  defp max_unpacked_bytes, do: config(:agent_sessions_max_unpacked_bytes, @max_unpacked_bytes)
  defp max_history_bytes, do: config(:agent_sessions_max_history_bytes, @max_history_bytes)

  defp parse_initial(source, path) do
    %{
      session_id: if(source == "claudeAgent", do: Path.basename(path, ".jsonl"), else: nil),
      cwd: nil,
      history: max_history_bytes(),
      title: nil,
      custom_title: nil,
      model: nil,
      messages: [],
      count: 0,
      # All the messages the session shows, those not kept too, and how many of them
      # are Codex response items by the user.
      visible: 0,
      response_users: 0,
      first_user: nil,
      first_prompt: nil,
      codex_events: false,
      history_base: nil,
      entries: %{},
      leaf: nil
    }
  end

  # A Pi session is a tree of entries, and the conversation the user was in is the way
  # from its last entry back to the root: its messages and model, as another agent's
  # transcript gives them. An entry is taken off the tree as it is passed, so a file
  # whose entries loop ends too.
  defp active_branch(%{leaf: nil} = acc, _fallback), do: acc

  defp active_branch(acc, fallback) do
    acc.leaf
    |> branch(acc.entries, [])
    |> Enum.reduce(%{acc | entries: %{}}, fn entry, acc ->
      acc = put_if(acc, :model, entry.model)

      if entry.text == "",
        do: acc,
        else: add_message(acc, entry.role, entry.text, entry.at, fallback)
    end)
  end

  defp branch(id, entries, newer) do
    case Map.pop(entries, id) do
      {nil, _entries} -> newer
      {entry, entries} -> branch(entry.parent, entries, [entry | newer])
    end
  end

  defp thread(source, mtime, transcript, acc) do
    # Codex writes each prompt as an event and again, with setup text, as a
    # response item; the events are the prompts the user typed.
    typed_only = source == "codex" and acc.codex_events

    messages =
      acc.messages
      |> Enum.reverse()
      |> Enum.reject(&(typed_only and &1.codex_response_user))

    first_user = if typed_only, do: acc.first_prompt, else: acc.first_user

    cond do
      messages == [] ->
        :empty

      acc.session_id in [nil, ""] or first_user == nil ->
        nil

      source == "claudeAgent" and not Regex.match?(@claude_session, acc.session_id) ->
        nil

      true ->
        kept = kept(messages, first_user)
        visible = if typed_only, do: acc.visible - acc.response_users, else: acc.visible

        derived =
          [first_user | messages]
          |> Enum.filter(&(&1.role == "user"))
          |> Enum.find_value("", &title_line(source, &1.text))

        %{
          source: source,
          session_id: acc.session_id,
          # What the agent resumes the session by: Pi by its file.
          native_id: if(source == "pi", do: transcript.path, else: acc.session_id),
          title:
            transcript[:saved_name] || acc.custom_title || acc.title ||
              if(derived == "", do: "Imported thread", else: derived),
          model: acc.model,
          updated_ms: mtime,
          identity: transcript[:identity],
          instance: transcript[:instance] || source,
          # The folder as the session recorded it, links and all: the agent finds its
          # session by that path when the thread resumes it.
          worktree: transcript[:worktree] && Path.expand(transcript.cwd),
          branch: transcript[:worktree] && worktree_branch(transcript[:worktree]),
          messages: Enum.map(kept, &Map.take(&1, [:role, :text, :created_at])),
          omitted: visible - length(kept)
        }
    end
  end

  # A prompt's first line, up to 100 characters, past any setup Codex wrote ahead of
  # it; nil when that leaves nothing.
  defp title_line(source, text) do
    text = if source == "codex", do: String.replace(text, @codex_preamble, ""), else: text
    line = text |> String.trim() |> String.split("\n") |> hd() |> String.slice(0, 100)

    case String.trim(line) do
      "" -> nil
      line -> line
    end
  end

  defp record("claudeAgent", %{} = r, acc, fallback) do
    if r["isSidechain"] == true or r["isMeta"] == true or r["isCompactSummary"] == true do
      acc
    else
      acc =
        acc
        |> put_if(:session_id, trimmed(r["sessionId"]))
        |> put_if(:title, trimmed(r["aiTitle"]))
        |> put_custom_title(r)
        |> put_if(:model, claude_model(get_in(r, ["message", "model"])))

      with type when type in ["user", "assistant"] <- r["type"],
           text when text != "" <- text(get_in(r, ["message", "content"])) do
        add_message(acc, type, text, r["timestamp"], fallback)
      else
        _ -> acc
      end
    end
  end

  # The first session metadata is the rollout's own; a fork's ancestors' follow it.
  defp record("codex", %{"type" => "session_meta", "payload" => p}, acc, _) when is_map(p) do
    id = trimmed(p["id"]) || trimmed(p["session_id"])

    if acc.session_id == nil and id,
      do: %{acc | session_id: id, history_base: history_base(p["history_base"])},
      else: acc
  end

  defp record("codex", %{"type" => "turn_context", "payload" => %{"model" => m}}, acc, _),
    do: put_if(acc, :model, trimmed(m))

  defp record(
         "codex",
         %{"type" => "event_msg", "payload" => %{"type" => "user_message"} = p} = r,
         acc,
         fallback
       ) do
    # A blank prompt is no prompt, as for every other record.
    with text when is_binary(text) <- p["message"],
         false <- String.trim(text) == "" do
      %{add_message(acc, "user", text, r["timestamp"], fallback) | codex_events: true}
    else
      _ -> acc
    end
  end

  defp record(
         "codex",
         %{"type" => "response_item", "payload" => %{"type" => "message", "role" => role} = p} = r,
         acc,
         fallback
       )
       when role in ["user", "assistant"] do
    case text(p["content"]) do
      "" -> acc
      text -> add_message(acc, role, text, r["timestamp"], fallback, role == "user")
    end
  end

  defp record("pi", %{"type" => "session"} = r, acc, _),
    do: %{acc | session_id: acc.session_id || pi_session_id(r["id"])}

  # An entry of the tree, which `active_branch/2` reads once all are here. Pi's first
  # format gave them no ids: each follows the one before.
  defp record("pi", %{"type" => type} = r, acc, _) when is_binary(type) do
    {id, parent} =
      case r["id"] do
        id when is_binary(id) -> {:binary.copy(id), r["parentId"]}
        _ -> {map_size(acc.entries), acc.leaf}
      end

    parent = if is_binary(parent), do: :binary.copy(parent), else: parent
    entry = Map.merge(%{parent: parent, role: nil, text: "", at: nil, model: nil}, pi_entry(r))
    held = for value <- [id | Map.values(entry)], is_binary(value), do: byte_size(value)

    acc = if type == "session_info", do: %{acc | custom_title: trimmed(r["name"])}, else: acc

    %{
      acc
      | entries: Map.put(acc.entries, id, entry),
        leaf: id,
        history: acc.history - Enum.sum(held)
    }
  end

  defp record(_source, _record, acc, _fallback), do: acc

  defp pi_entry(%{"type" => "message", "message" => %{"role" => role} = message} = r)
       when role in ["user", "assistant"] do
    %{
      role: role,
      text: message["content"] |> text() |> :binary.copy(),
      at: if(is_binary(r["timestamp"]), do: :binary.copy(r["timestamp"])),
      model: pi_model(message["provider"], message["model"])
    }
  end

  defp pi_entry(%{"type" => "model_change"} = r),
    do: %{model: pi_model(r["provider"], r["modelId"])}

  defp pi_entry(_record), do: %{}

  # As HAL-C2 names a model of Pi's.
  defp pi_model(provider, id),
    do: if(trimmed(provider) && trimmed(id), do: "#{trimmed(provider)}/#{trimmed(id)}")

  defp history_base(%{"thread_id" => id, "end_byte_offset" => offset})
       when is_binary(id) and is_integer(offset) and offset >= 0,
       do: %{id: String.downcase(id), offset: offset}

  defp history_base(_base), do: nil

  # Keeps a bounded tail of messages, plus the first prompt: the first user message,
  # and for Codex the first one typed (an event rather than a response item).
  defp add_message(acc, role, text, timestamp, fallback, codex_response_user \\ false) do
    message = %{
      # Tells it from another message that says the same at the same time.
      ref: make_ref(),
      role: role,
      # A copy: a part of its line would keep all of that line in memory.
      text: :binary.copy(text),
      created_at: timestamp(timestamp, fallback),
      codex_response_user: codex_response_user
    }

    {messages, count} =
      if acc.count >= 2 * @max_messages,
        do: {[message | Enum.take(acc.messages, @max_messages)], @max_messages + 1},
        else: {[message | acc.messages], acc.count + 1}

    user? = role == "user"

    %{
      acc
      | messages: messages,
        count: count,
        visible: acc.visible + 1,
        response_users: acc.response_users + if(codex_response_user, do: 1, else: 0),
        history: acc.history - byte_size(text),
        first_user: acc.first_user || if(user?, do: message),
        first_prompt: acc.first_prompt || if(user? and not codex_response_user, do: message)
    }
  end

  # Claude marks its own local error replies with a model that cannot be resumed.
  defp claude_model(model) do
    case trimmed(model) do
      "<synthetic>" -> nil
      model -> model
    end
  end

  # A rename the user gave the session; renaming to nothing takes it back.
  defp put_custom_title(acc, %{"type" => "custom-title"} = r),
    do: %{acc | custom_title: trimmed(r["customTitle"])}

  defp put_custom_title(acc, _record), do: acc

  defp put_if(acc, _key, nil), do: acc
  defp put_if(acc, key, value), do: Map.put(acc, key, value)

  defp trimmed(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp trimmed(_), do: nil

  defp text(content) when is_binary(content), do: String.trim(content)

  defp text(blocks) when is_list(blocks) do
    blocks
    |> Enum.filter(&(is_map(&1) and &1["type"] in ["text", "input_text", "output_text"]))
    |> Enum.map(&String.trim(&1["text"] || ""))
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n")
  end

  defp text(_), do: ""

  defp timestamp(value, fallback) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _} -> at |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()
      _ -> fallback
    end
  end

  defp timestamp(_, fallback), do: fallback

  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  defp ms(iso) do
    {:ok, at, _} = DateTime.from_iso8601(iso)
    DateTime.to_unix(at, :millisecond)
  end

  # Folds `fun` over a JSONL file's decodable records: `{:ok, acc}`, `{:out_of_budget,
  # acc}` when the shared `budget` (atomics) ran out first, or `{:error, reason}` for
  # a transcript past `max_records` or nested past #{@max_depth} levels, or one `fun`
  # threw `{:transcript_limit, reason}` for. Reads at most `max_bytes`, `chunk` at a
  # time; lines longer than @max_line are skipped without being held in memory. A
  # compressed file (`.zst`) is read as what it unpacks to: that is what `max_bytes`,
  # `chunk` and `budget` count, one that unpacks to more than `max_unpacked` is
  # `{:error, :bytes}`, and a damaged one `{:error, :damaged}`. `unpacked` (counters)
  # gains the bytes read.
  defp each_record(path, acc, opts, fun) do
    read = %{
      max: Map.get(opts, :max_bytes, :infinity),
      chunk: Map.get(opts, :chunk, 64 * 1024),
      budget: opts[:budget],
      records: Map.get(opts, :max_records, :infinity),
      max_unpacked: Map.get(opts, :max_unpacked, :infinity),
      unpacked: opts[:unpacked]
    }

    case File.open(path, [:read, :binary]) do
      {:ok, file} ->
        try do
          if on_open = opts[:on_open], do: on_open.()
          read_records(reader(path, file), "", false, 0, read, acc, fun)
        catch
          {:transcript_limit, reason} -> {:error, reason}
          :error, {:zstd_error, _message} -> {:error, :damaged}
        after
          File.close(file)
        end

      error ->
        error
    end
  end

  @doc """
  Writes what the compressed transcript at `path` unpacks to as the new file `to`, which
  only its owner can read. It holds a piece of it at a time. `:ok`, or `{:error, reason}`
  with nothing left at `to`: `:bytes` when it unpacks to more than an import would read,
  `:damaged`, `:changed` when it is not the file it was once it is read, or a file error.
  """
  # `path` is a provider's own transcript, found in its home, and `to` the MC's scratch file.
  # sobelow_skip ["Traversal.FileModule"]
  def unpack(path, to) do
    with {:ok, info} <- File.stat(path, time: :posix),
         {:ok, file} <- File.open(path, [:read, :binary]) do
      try do
        with {:ok, out} <- File.open(to, [:write, :binary, :exclusive]) do
          written =
            try do
              with :ok <- File.chmod(to, 0o600), do: unpack(reader(path, file), out, 0)
            after
              File.close(out)
            end

          unpacked =
            cond do
              written != :ok -> written
              not unchanged?(%{path: path, identity: identity(info)}) -> {:error, :changed}
              true -> :ok
            end

          if unpacked != :ok, do: File.rm(to)
          unpacked
        end
      after
        File.close(file)
      end
    end
  end

  defp unpack(reader, out, size) do
    case take(reader, 64 * 1024) do
      :eof when size == 0 ->
        {:error, :damaged}

      :eof ->
        :ok

      {data, reader} ->
        size = size + byte_size(data)

        with true <- size <= max_unpacked_bytes() || {:error, :bytes},
             :ok <- :file.write(out, data),
             do: unpack(reader, out, size)
    end
  catch
    :error, {:zstd_error, _message} -> {:error, :damaged}
  end

  defp reader(path, file) do
    if compressed?(path) do
      {:ok, context} = :zstd.context(:decompress)
      {:zstd, file, context, "", ""}
    else
      {:plain, file}
    end
  end

  # The next bytes of a reader, at most `want`, or `:eof`. A compressed file unpacks a
  # piece at a time (`packed` is what was read of it and not unpacked yet, `out` what
  # was unpacked and not taken yet), so no more than a piece is ever held.
  defp take({:plain, file} = reader, want) do
    case IO.binread(file, want) do
      data when is_binary(data) -> {data, reader}
      _ -> :eof
    end
  end

  defp take({:zstd, file, context, packed, out}, want) when out != "" do
    size = min(want, byte_size(out))
    <<data::binary-size(^size), out::binary>> = out
    {data, {:zstd, file, context, packed, out}}
  end

  defp take({:zstd, file, context, "", ""}, want) do
    case IO.binread(file, want) do
      data when is_binary(data) ->
        take({:zstd, file, context, data, ""}, want)

      _ ->
        out = finish(context)
        if out == "", do: :eof, else: take({:zstd, file, context, "", out}, want)
    end
  end

  defp take({:zstd, file, context, packed, ""}, want) do
    {packed, out} =
      case :zstd.stream(context, packed) do
        {:continue, out} -> {"", out}
        {:continue, packed, out} -> {IO.iodata_to_binary(packed), out}
      end

    take({:zstd, file, context, packed, IO.iodata_to_binary(out)}, want)
  end

  # The last of what a compressed file unpacks to. `:zstd` ends a file cut short like a
  # whole one, so a frame of our own goes in after it: only behind a whole file does it
  # come out again. It goes in two pieces, as zstd takes one that comes whole by itself,
  # whatever part of a frame came before it.
  defp finish(context) do
    mark = String.duplicate(<<0>>, 64)
    <<first::binary-1, rest::binary>> = IO.iodata_to_binary(:zstd.compress(mark))
    {:continue, before} = :zstd.stream(context, first)
    {:done, out} = :zstd.finish(context, rest)
    out = IO.iodata_to_binary([before, out])
    size = byte_size(out) - byte_size(mark)

    case out do
      <<out::binary-size(^size), ^mark::binary>> when size >= 0 -> out
      _ -> :erlang.error({:zstd_error, "The file is cut short"})
    end
  end

  defp read_records(reader, buffer, skipping, read, opts, acc, fun) do
    want = if opts.max == :infinity, do: opts.chunk, else: min(opts.chunk, opts.max - read)

    cond do
      want <= 0 ->
        {:ok, acc}

      opts.budget != nil and :atomics.sub_get(opts.budget, 1, want) < 0 ->
        {:out_of_budget, acc}

      true ->
        case take(reader, want) do
          {data, reader} ->
            size = byte_size(data)
            if opts.unpacked, do: :counters.add(opts.unpacked, 1, size)
            if read + size > opts.max_unpacked, do: throw({:transcript_limit, :bytes})
            {lines, rest} = split_lines(buffer <> data)

            {lines, skipping} =
              if skipping, do: {Enum.drop(lines, 1), lines == []}, else: {lines, false}

            {rest, skipping} =
              if byte_size(rest) > @max_line, do: {"", true}, else: {rest, skipping}

            case fold_lines(lines, acc, fun, opts) do
              {:halt, acc} ->
                {:ok, acc}

              {:cont, acc, opts} ->
                read_records(reader, rest, skipping, read + size, opts, acc, fun)
            end

          :eof ->
            if skipping or buffer == "",
              do: {:ok, acc},
              else: {:ok, elem(fold_lines([buffer], acc, fun, opts), 1)}
        end
    end
  end

  defp split_lines(data) do
    parts = String.split(data, "\n")
    {Enum.drop(parts, -1), List.last(parts)}
  end

  defp fold_lines([], acc, _fun, opts), do: {:cont, acc, opts}

  defp fold_lines([line | rest], acc, fun, opts) do
    {result, opts} =
      if byte_size(line) > @max_line do
        {{:cont, acc}, opts}
      else
        case JSON.decode(line) do
          {:ok, value} ->
            if too_deep?(line, value), do: throw({:transcript_limit, :depth})
            opts = count_record(opts)
            {if(is_map(value), do: fun.(value, acc), else: {:cont, acc}), opts}

          _ ->
            {{:cont, acc}, opts}
        end
      end

    case result do
      {:halt, _} = halt -> halt
      {:cont, acc} -> fold_lines(rest, acc, fun, opts)
    end
  end

  defp count_record(%{records: :infinity} = opts), do: opts
  defp count_record(%{records: 0}), do: throw({:transcript_limit, :records})
  defp count_record(opts), do: %{opts | records: opts.records - 1}

  # Whether a record nests past @max_depth levels. Only a line with that many
  # brackets can, so most lines are not walked.
  defp too_deep?(line, record) do
    length(:binary.matches(line, ["{", "["])) > @max_depth and nested?(record, @max_depth)
  end

  defp nested?(value, depth) when is_map(value),
    do: depth == 0 or Enum.any?(value, fn {_key, v} -> nested?(v, depth - 1) end)

  defp nested?(value, depth) when is_list(value),
    do: depth == 0 or Enum.any?(value, &nested?(&1, depth - 1))

  defp nested?(_value, _depth), do: false
end
