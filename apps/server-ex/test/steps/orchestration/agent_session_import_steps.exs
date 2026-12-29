defmodule HalC2.Steps.Orchestration.AgentSessionImport do
  @moduledoc """
  Steps for `features/mc/orchestration/agent-session-import.feature`.

  Transcripts are written under a scratch folder that stands in for the user's
  home: `~/code/app` is `<scratch>/code/app`, and `CLAUDE_CONFIG_DIR` and
  `CODEX_HOME` point at `<scratch>/.claude` and `<scratch>/.codex`. The MC's
  `agent_sessions_home` is the scratch folder too, so the folders a scan leaves
  out exist there and the real home is neither named nor written to.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Mc.World

  @day 24 * 60 * 60

  step "Claude Code and Codex transcripts exist on this machine", context do
    root = Path.join(System.tmp_dir!(), "hal-c2-agent-home-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(root, ".claude/projects"))
    File.mkdir_p!(Path.join(root, ".codex/sessions"))

    previous = for name <- ~w(CLAUDE_CONFIG_DIR CODEX_HOME), do: {name, System.get_env(name)}
    System.put_env("CLAUDE_CONFIG_DIR", Path.join(root, ".claude"))
    System.put_env("CODEX_HOME", Path.join(root, ".codex"))
    World.put_app_env(:agent_sessions_home, root)

    ExUnit.Callbacks.on_exit(fn ->
      for {name, value} <- previous,
          do: if(value, do: System.put_env(name, value), else: System.delete_env(name))

      File.rm_rf(root)
    end)

    Map.put(context, :agent_home, root)
  end

  # --- scanning ------------------------------------------------------------------------

  step "{int} sessions ran in {string} and {int} in {string}",
       %{args: [n, first, m, second]} = context do
    now = System.os_time(:second)

    for i <- 1..n,
        do:
          session(context, mkdir(dir(context, first)),
            source: Enum.at(~w(claude codex), rem(i, 2)),
            mtime: now - i
          )

    for i <- 1..m,
        do: session(context, mkdir(dir(context, second)), source: "codex", mtime: now - @day - i)

    Map.put(context, :last_active, %{"app" => now - 1, "lib" => now - @day - 1})
  end

  step "a client scans for agent sessions", context do
    {result, context} = World.call!(context, "agentSessions.scan")
    Map.put(context, :scan, result)
  end

  step "it receives candidates {string} with {int} threads and {string} with {int}, newest first",
       %{args: [first, n, second, m]} = context do
    assert [%{"title" => ^first, "threadCount" => ^n}, %{"title" => ^second, "threadCount" => ^m}] =
             context.scan["candidates"]

    context
  end

  step "each candidate names the agents that used it and when it was last active", context do
    [app, lib] = context.scan["candidates"]
    assert Enum.sort(app["sources"]) == ["claudeAgent", "codex"]
    assert lib["sources"] == ["codex"]
    assert epoch_s(app["lastActiveAt"]) == context.last_active["app"]
    assert epoch_s(lib["lastActiveAt"]) == context.last_active["lib"]
    context
  end

  # A session in `~/code/app` runs alongside, so the scan is shown to find folders.
  step ~r/^sessions ran in (?<folder>.+)$/, %{args: [folder]} = context do
    path =
      case folder do
        "each" ->
          for path <- context.case_folders, do: session(context, path, source: "codex")
          nil

        "the home folder itself" ->
          context.agent_home

        "the temporary folder" ->
          System.tmp_dir!()

        "a folder under Downloads" ->
          mkdir(Path.join(context.agent_home, "Downloads/unpacked"))

        "the HAL-C2 home" ->
          context.mc.home

        "a HAL-C2 worktree" ->
          # Outside the home's `.hal-c2`, which is left out whole.
          mkdir(Path.join(context.agent_home, "disk/.hal-c2/worktrees/app/hal-c2-1a2b"))

        "a linked git worktree" ->
          main = mkdir(dir(context, "~/code/main"))
          mkdir(Path.join(main, ".git/worktrees/linked"))
          linked = mkdir(dir(context, "~/code/linked"))
          File.write!(Path.join(linked, ".git"), "gitdir: #{main}/.git/worktrees/linked\n")
          linked

        "a folder that no longer exists" ->
          Path.join(context.agent_home, "code/gone")

        "a scratch folder Codex made under \"~/Documents/Codex\"" ->
          mkdir(Path.join(context.agent_home, "Documents/Codex/scratch-1"))

        "a folder under the old HAL-C2 home \"~/.hal-c2\"" ->
          mkdir(Path.join(context.agent_home, ".hal-c2/leftover"))

        "a folder under the old T3 Code home \"~/.t3\"" ->
          mkdir(Path.join(context.agent_home, ".t3/leftover"))

        "a link that leads into a HAL-C2 worktree folder" ->
          target = mkdir(Path.join(context.agent_home, "disk/.hal-c2/worktrees/app/hal-c2-9z8y"))
          link = dir(context, "~/code/linked-worktree")
          File.mkdir_p!(Path.dirname(link))
          File.ln_s!(target, link)
          link

        "a folder a transcript names with a relative path" ->
          # It leads from the MC's own folder to one that would be offered.
          target = mkdir(dir(context, "~/code/relative-app"))
          relative = Path.relative_to(target, File.cwd!(), force: true)
          assert Path.type(relative) == :relative
          relative

        "\"~/code/app/vendor/lib\", which is a submodule checkout" ->
          app = mkdir(dir(context, "~/code/app"))
          lib = mkdir(Path.join(app, "vendor/lib"))
          gitdir = mkdir(Path.join(app, ".git/modules/vendor/lib"))

          File.write!(
            Path.join(gitdir, "config"),
            "[remote \"origin\"]\n\turl = git@github.com:acme/lib.git\n"
          )

          File.write!(Path.join(lib, ".git"), "gitdir: ../../.git/modules/vendor/lib\n")
          lib
      end

    if folder == "each" do
      context
    else
      # Only the folder that is gone may be left out for not being there.
      assert File.dir?(path) or folder == "a folder that no longer exists",
             "the scenario's folder #{path} must exist"

      session(context, path, source: "codex")
      session(context, mkdir(dir(context, "~/code/app")), source: "codex")
      Map.put(context, :folder, path)
    end
  end

  step ~r/^"~\/(?<link>[^"]+)" links to (?<target>the home folder|a folder above the home)$/,
       %{args: [name, target]} = context do
    home = context.agent_home
    to = if target == "the home folder", do: home, else: Path.dirname(home)
    File.ln_s!(to, Path.join(home, name))
    context
  end

  step "{string} is a candidate", %{args: [title]} = context do
    assert Enum.any?(
             context.scan["candidates"],
             &(&1["title"] == title and &1["path"] == context.folder)
           ),
           "no candidate titled #{title} at #{context.folder}: #{inspect(context.scan["candidates"])}"

    context
  end

  step "that folder is not a candidate", context do
    candidates = context.scan["candidates"]
    paths = Enum.map(candidates, & &1["path"])
    refute context.folder in paths
    main = dir(context, "~/code/main")

    if File.dir?(main) do
      # A linked worktree's history is its main checkout's, offered there. No session
      # ran in the main checkout's own folder, so it shows with links followed.
      {real, 0} = System.cmd("realpath", [main])
      real = String.trim(real)
      assert Enum.sort(paths) == Enum.sort([dir(context, "~/code/app"), real])
      assert [%{"threadCount" => 1}] = Enum.filter(candidates, &(&1["path"] == real))
    else
      assert paths == [dir(context, "~/code/app")]
    end

    context
  end

  # Shared with projects.feature, whose `~` is the scenario's `$HOME`
  # (`HalC2.Test.Mc.Host`) rather than the agents' home (`context.agent_home`).
  step "project {string} has the folder {string}", %{args: [title, folder]} = context do
    if context[:agent_home] do
      path = mkdir(dir(context, folder))
      session(context, path, source: "claude")
      project(context, title, path)
    else
      HalC2.Test.Mc.Host.home(context)

      World.create_project(context, title, %{
        "workspaceRoot" => HalC2.Test.Mc.Host.path(context, folder),
        "createWorkspaceRootIfMissing" => true
      })
    end
  end

  step "candidate {string} is marked already imported with project {string}",
       %{args: [candidate, title]} = context do
    id = World.project(context, title).id

    assert [%{"alreadyImported" => true, "projectId" => ^id}] =
             Enum.filter(context.scan["candidates"], &(&1["title"] == candidate))

    context
  end

  step "{string} is a git repository cloned from a remote", %{args: [folder]} = context do
    path = mkdir(dir(context, folder))
    World.git!(path, ~w(init -q -b main))
    World.git!(path, ~w(remote add origin https://github.com/Acme/App.git))
    session(context, path, source: "codex")
    context
  end

  step "candidate {string} carries a key for that remote shared by every clone",
       %{args: [candidate]} = context do
    [%{"git" => git}] = Enum.filter(context.scan["candidates"], &(&1["title"] == candidate))
    assert git == %{"remoteKey" => "github.com/acme/app", "repository" => "Acme/App"}
    assert HalC2.AgentSessions.remote_key("git@github.com:acme/app.git") == git["remoteKey"]
    context
  end

  # The oldest transcript is the only one in `~/code/old`, so it drops out with the cap.
  step "more than 5,000 Codex transcripts exist", context do
    now = System.os_time(:second)
    app = mkdir(dir(context, "~/code/app"))
    for i <- 1..5_000, do: session(context, app, source: "codex", mtime: now - i, messages: 0)
    session(context, mkdir(dir(context, "~/code/old")), source: "codex", mtime: now - 6_000)
    context
  end

  step "only the newest 5,000 are read and the result is marked truncated", context do
    assert context.scan["truncated"] == true
    assert [%{"title" => "app", "threadCount" => 5_000}] = context.scan["candidates"]
    context
  end

  # --- importing -----------------------------------------------------------------------

  step "project {string} has the folder {string} with {int} sessions from this week",
       %{args: [title, folder, n]} = context do
    path = mkdir(dir(context, folder))
    now = System.os_time(:second)

    for i <- 1..n,
        do:
          session(context, path,
            source: Enum.at(~w(claude codex), rem(i, 2)),
            mtime: now - i * @day
          )

    project(context, title, path)
  end

  step "a client imports agent sessions for {string}", %{args: [title]} = context do
    import_sessions(context, title)
  end

  step "2 threads exist in {string}, settled, created by the system, with their visible messages",
       %{args: [title]} = context do
    threads = imported(context, title)
    assert length(threads) == 2

    for {id, row} <- threads do
      assert row["settledOverride"] == "settled"
      state = HalC2.Streams.Server.state(HalC2.Streams.ensure(id))
      assert HalC2.StreamState.get(state, "thread")[id]["createdBy"] == "system"

      assert state |> HalC2.StreamState.list("message") |> Enum.map(&{&1["role"], &1["text"]}) ==
               [{"user", "Fix the login bug"}, {"assistant", "Fixed it."}]
    end

    context
  end

  step "each is marked as imported history", context do
    for {id, _row} <- imported(context, "demo") do
      state = HalC2.Streams.Server.state(HalC2.Streams.ensure(id))
      assert HalC2.StreamState.get(state, "thread")[id]["historyOrigin"] == "v1_import"
    end

    context
  end

  step "the import reports {int} imported and {int} skipped", %{args: [n, m]} = context do
    assert counts(context.import) == %{"importedCount" => n, "skippedCount" => m}
    context
  end

  step "a Claude session was imported as a thread", context do
    path = mkdir(dir(context, "~/code/app"))
    session_id = session(context, path, source: "claude")
    context = context |> project("demo", path) |> import_sessions("demo")
    assert context.import["importedCount"] == 1
    Map.put(context, :session_id, session_id)
  end

  step "the user sends a follow-up in that thread", context do
    if context[:cursor_world] do
      # A Cursor thread on the AcpFixtures world takes its follow-up the same way.
      HalC2.Test.AcpFixtures.follow_up(context, context.thread, "hello again")
      context
    else
      step_follow_up(context)
    end
  end

  defp step_follow_up(context) do
    context = World.providers(context)
    [{id, _}] = imported(context, "demo")
    context = put_in(context, [:threads, "imported"], id)

    command =
      World.message_command(context, "imported", "Now add a test", %{
        "modelSelection" => %{"instanceId" => "claudeAgent", "model" => "haiku"}
      })

    {{:ok, _}, context} = World.dispatch(context, command)
    World.await_runs(context, "imported", ["completed"])
    context
  end

  step "the provider resumes the original Claude session", context do
    assert [argv] = World.claude_starts(context)
    assert ["--resume", context.session_id] in Enum.chunk_every(argv, 2, 1, :discard)
    context
  end

  # A session the user ran in Claude Code's terminal: its transcript is all the MC knows.
  step "a Claude Code terminal conversation was imported as a thread", context do
    path = mkdir(dir(context, "~/code/app"))
    session_id = session(context, path, source: "claude")
    context = context |> project("demo", path) |> import_sessions("demo")
    assert context.import["importedCount"] == 1
    Map.put(context, :session_id, session_id)
  end

  step "the user sends the first follow-up in that thread", context do
    assert World.claude_starts(context) == []
    step_follow_up(context)
  end

  # The one start there was resumed the session; none created it with its id.
  step "the provider resumes the original Claude session on that first send", context do
    assert [argv] = World.claude_starts(context)
    assert ["--resume", context.session_id] in Enum.chunk_every(argv, 2, 1, :discard)
    refute "--session-id" in argv
    context
  end

  step "the thread shows no {string} failure", %{args: [failure]} = context do
    [{id, _}] = imported(context, "demo")
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure(id))

    for entity <- Map.values(state.entities), {_id, row} <- entity do
      refute inspect(row) =~ failure
    end

    context
  end

  step "project {string} has one session from {int} days ago", %{args: [title, days]} = context do
    path = mkdir(dir(context, "~/code/app"))
    session(context, path, source: "claude", mtime: System.os_time(:second) - days * @day)
    project(context, title, path)
  end

  step "no thread is created for it", context do
    assert counts(context.import) == %{"importedCount" => 0, "skippedCount" => 0}
    assert imported(context, "demo") == []
    context
  end

  step "agent sessions of {string} were imported", %{args: [title]} = context do
    path = mkdir(dir(context, "~/code/app"))
    session(context, path, source: "claude")
    session(context, path, source: "codex")
    context = context |> project(title, path) |> import_sessions(title)
    assert context.import["importedCount"] == 2

    seqs =
      for {id, _} <- imported(context, title),
          into: %{},
          do: {id, HalC2.Streams.Server.state(HalC2.Streams.ensure(id)).seq}

    Map.put(context, :imported_seqs, seqs)
  end

  step "a client imports them again", context do
    import_sessions(context, "demo")
  end

  step "no new threads are created", context do
    threads = imported(context, "demo")

    assert Enum.map(threads, &elem(&1, 0)) |> Enum.sort() ==
             Map.keys(context.imported_seqs) |> Enum.sort()

    for {id, _} <- threads,
        do:
          assert(
            HalC2.Streams.Server.state(HalC2.Streams.ensure(id)).seq == context.imported_seqs[id]
          )

    context
  end

  step "project {string} has {int} recent sessions", %{args: [title, n]} = context do
    path = mkdir(dir(context, "~/code/app"))
    now = System.os_time(:second)

    ids =
      for i <- 1..n,
          do: session(context, path, source: "codex", mtime: now - i * 60)

    context |> project(title, path) |> Map.put(:session_ids, ids)
  end

  step "the newest {int} are imported and {int} are reported skipped",
       %{args: [n, m]} = context do
    assert counts(context.import) == %{"importedCount" => n, "skippedCount" => m}

    assert imported(context, "demo") |> Enum.map(&elem(&1, 0)) |> Enum.sort() ==
             context.session_ids |> Enum.take(n) |> Enum.map(&"import:codex:#{&1}") |> Enum.sort()

    context
  end

  step "a session has {int} visible messages", %{args: [n]} = context do
    records =
      for i <- 1..n do
        role = if rem(i, 2) == 1, do: "user", else: "assistant"
        claude_record(role, "message #{i}")
      end

    single(context, source: "claude", records: records)
  end

  step "it is imported", context do
    import_sessions(context, "demo")
  end

  step "its thread holds the first user prompt followed by the latest messages, 200 in all",
       context do
    texts = context |> messages() |> Enum.map(& &1["text"])
    assert length(texts) == 200
    assert hd(texts) == "message 1"
    assert tl(texts) == for(i <- 302..500, do: "message #{i}")
    context
  end

  step ~r/^its thread starts with a notice that (?<n>\d+) messages were left out, before the first prompt$/,
       %{args: [n]} = context do
    assert [%{"type" => "system_notice", "message" => notice}, first | _] = timeline(context)
    assert notice =~ "#{n} older messages were left out"
    assert %{"type" => "user_message", "text" => "message 1"} = first
    context
  end

  step "its thread starts with no notice", context do
    items = timeline(context)
    assert %{"type" => "user_message", "text" => "message 1"} = hd(items)
    refute Enum.any?(items, &(&1["type"] == "system_notice"))
    context
  end

  step ~r/^a session (?<source>has (?:a title|no title).*)$/, %{args: [source]} = context do
    long = String.duplicate("word ", 30)

    {records, expected} =
      case source do
        "has a title Claude generated" ->
          {[
             claude_record("user", "Fix it"),
             %{"type" => "ai-title", "aiTitle" => "Login bug fix"}
           ], "Login bug fix"}

        "has no title and a multi-line first prompt" ->
          {[claude_record("user", long <> "\nsecond line")],
           long |> String.slice(0, 100) |> String.trim()}

        "has no title and a blank first prompt" ->
          {[claude_record("user", "   \n  "), claude_record("user", "Real prompt\nmore")],
           "Real prompt"}
      end

    context |> single(source: "claude", records: records) |> Map.put(:expected_title, expected)
  end

  step ~r/^its thread title is (?<title>.+)$/, %{args: [_described]} = context do
    [{id, row}] = imported(context, "demo")
    assert row["title"] == context.expected_title, "thread #{id}"
    context
  end

  step "a Codex session ran on {string}", %{args: [model]} = context do
    single(context, source: "codex", model: model)
  end

  step "its thread's model is {string} on {string}", %{args: [model, instance]} = context do
    [{_id, row}] = imported(context, "demo")
    assert row["modelSelection"] == %{"instanceId" => instance, "model" => model}
    context
  end

  step "a Claude session has side-chain, meta and compaction summary records", context do
    records = [
      claude_record("user", "Visible prompt"),
      Map.put(claude_record("assistant", "side chain reply"), "isSidechain", true),
      Map.put(claude_record("user", "meta note"), "isMeta", true),
      Map.put(claude_record("user", "compaction summary"), "isCompactSummary", true),
      claude_record("assistant", "Visible reply")
    ]

    single(context, source: "claude", records: records)
  end

  step "those records are not messages of the thread", context do
    assert context |> messages() |> Enum.map(& &1["text"]) == ["Visible prompt", "Visible reply"]
    context
  end

  step "a Codex session records each prompt both as typed and with setup text", context do
    records =
      Enum.flat_map(["Add tests", "Run them"], fn prompt ->
        [
          codex_item("user", "<environment_context>cwd</environment_context>\n#{prompt}"),
          %{"type" => "event_msg", "payload" => %{"type" => "user_message", "message" => prompt}},
          codex_item("assistant", "Done: #{prompt}")
        ]
      end)

    single(context, source: "codex", records: records)
  end

  step "each user message is the typed prompt only", context do
    users = for m <- messages(context), m["role"] == "user", do: m["text"]
    assert users == ["Add tests", "Run them"]
    context
  end

  step ~r/^a session (?<problem>has no session id|has no user prompt|has a malformed Claude session id)$/,
       %{args: [problem]} = context do
    case problem do
      "has no session id" ->
        single(context, source: "codex", id: nil)

      "has no user prompt" ->
        single(context, source: "claude", records: [claude_record("assistant", "Hello")])

      "has a malformed Claude session id" ->
        single(context, source: "claude", id: "not-a-session-id")
    end
  end

  step "its project is imported", context do
    import_sessions(context, "demo")
  end

  step "it is counted as skipped", context do
    assert counts(context.import) == %{"importedCount" => 0, "skippedCount" => 1}
    assert imported(context, "demo") == []
    context
  end

  step "a client imports agent sessions for project {string}", %{args: [id]} = context do
    {reply, context} = World.call(context, "agentSessions.import", %{"projectId" => id})
    Map.put(context, :reply, reply)
  end

  step "the client scanned {string} at {string} and the project now points elsewhere",
       %{args: [title, folder]} = context do
    path = mkdir(dir(context, folder))
    session(context, path, source: "claude")
    context = project(context, title, path)
    {scan, context} = World.call!(context, "agentSessions.scan")
    assert [%{"path" => ^path, "alreadyImported" => true}] = scan["candidates"]

    elsewhere = mkdir(dir(context, "~/code/moved"))

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.update",
        "projectId" => World.project(context, title).id,
        "workspaceRoot" => elsewhere
      })

    World.await_row(World.project(context, title).id, &(&1["workspaceRoot"] == elsewhere))
    context
  end

  step "the client imports expecting {string}", %{args: [folder]} = context do
    {reply, context} =
      World.call(context, "agentSessions.import", %{
        "projectId" => World.project(context, "demo").id,
        "expectedWorkspaceRoot" => dir(context, folder)
      })

    Map.put(context, :reply, reply)
  end

  step "a transcript contains a tool result line larger than 4 MB", context do
    huge = %{
      "type" => "user",
      "message" => %{
        "role" => "user",
        "content" => [
          %{"type" => "tool_result", "content" => String.duplicate("x", 5 * 1024 * 1024)}
        ]
      }
    }

    records = [
      claude_record("user", "Take a screenshot"),
      huge,
      claude_record("assistant", "Here it is")
    ]

    single(context, source: "claude", records: records)
  end

  step "the line is skipped and the rest of the session is imported", context do
    assert counts(context.import) == %{"importedCount" => 1, "skippedCount" => 0}
    assert context |> messages() |> Enum.map(& &1["text"]) == ["Take a screenshot", "Here it is"]
    context
  end

  # --- sessions other threads own, and imports the user has since used --------------------

  step ~r/^thread "(?<id>[^"]+)" in "(?<project>[^"]+)" already runs the agent session "(?<session>[^"]+)" and is (?<state>active|archived|deleted)$/,
       %{args: [title, project, name, state]} = context do
    path = mkdir(dir(context, "~/code/app"))
    session_id = session(context, path, source: "claude")
    context = project(context, project, path)
    context = World.create_thread(context, title, project, %{"modelSelection" => claude_model()})
    id = World.thread_id(context, title)

    pt = HalC2.Orchestration.Entities.provider_thread_id("claudeAgent", id)

    provider_thread =
      HalC2.Orchestration.Entities.provider_thread(
        pt,
        id,
        nil,
        nil,
        HalC2.Orchestration.Entities.now(),
        "claudeAgent",
        "claudeAgent"
      )
      |> Map.put(
        "nativeThreadRef",
        HalC2.Orchestration.Entities.provider_ref(session_id, "claudeAgent")
      )

    context = World.put_entity(context, title, "provider-thread", pt, %{"s" => provider_thread})

    command =
      case state do
        "active" -> nil
        "archived" -> "thread.archive"
        "deleted" -> "thread.delete"
      end

    if command do
      {:ok, _} = HalC2.Orchestration.dispatch(%{"type" => command, "threadId" => id})
      World.await_row(id, &(&1["archivedAt"] != nil or &1["deletedAt"] != nil))
    end

    _ = name
    Map.put(context, :owner_session, session_id)
  end

  step "no new thread is created for {string}", context do
    assert [] =
             imported(context, "demo")
             |> Enum.filter(fn {id, _} -> String.starts_with?(id, "import:") end)

    context
  end

  step "{string} is counted as neither imported nor failed", context do
    assert counts(context.import) == %{"importedCount" => 0, "skippedCount" => 0}
    context
  end

  step ~r/^a session was imported as a thread and (?<change>the user continued it in HAL-C2|the thread now belongs to another project)$/,
       %{args: [change]} = context do
    path = mkdir(dir(context, "~/code/app"))
    session(context, path, source: "claude")
    context = context |> project("demo", path) |> import_sessions("demo")
    assert context.import["importedCount"] == 1
    [{id, _}] = imported(context, "demo")
    context = put_in(context, [:threads, "imported"], id)
    seq = HalC2.Streams.Server.state(HalC2.Streams.ensure(id)).seq

    context =
      case change do
        "the user continued it in HAL-C2" ->
          World.add_run(context, "imported", "completed")

        _ ->
          context = project(context, "other", mkdir(dir(context, "~/code/other")))
          other = World.project(context, "other").id
          World.patch_thread(context, "imported", %{"projectId" => other})
      end

    context
    |> Map.put(:imported_thread, id)
    |> Map.put(:imported_seq, HalC2.Streams.Server.state(HalC2.Streams.ensure(id)).seq)
    |> Map.put(:seq_before_change, seq)
  end

  step "a client imports the agent sessions of {string} again", %{args: [title]} = context do
    import_sessions(context, title)
  end

  step "the thread is not overwritten", context do
    id = context.imported_thread
    assert HalC2.Streams.Server.state(HalC2.Streams.ensure(id)).seq == context.imported_seq
    context
  end

  step "the session is counted as skipped", context do
    assert counts(context.import) == %{"importedCount" => 0, "skippedCount" => 1}
    context
  end

  # --- damaged records, titles, and other ways a transcript differs ---------------------------

  step ~r/^a session's transcript has one line that (?<damage>is cut off in the middle of its JSON|is not JSON at all|has no message in it that the MC understands)$/,
       %{args: [damage]} = context do
    line =
      case damage do
        "is cut off in the middle of its JSON" -> ~s({"type":"user","message":{"role":"us)
        "is not JSON at all" -> "this line is not JSON"
        _ -> %{"type" => "queue-operation", "operation" => "enqueue"}
      end

    records = [
      claude_record("user", "Before the damage"),
      line,
      claude_record("assistant", "After the damage")
    ]

    single(context, source: "claude", records: records)
  end

  step "a client imports the agent sessions of {string}", %{args: [title]} = context do
    import_sessions(context, title)
  end

  step "the session is imported with its other messages", context do
    assert counts(context.import) == %{"importedCount" => 1, "skippedCount" => 0}

    assert context |> messages() |> Enum.map(& &1["text"]) == [
             "Before the damage",
             "After the damage"
           ]

    context
  end

  step "that line is not a message of the thread", context do
    assert length(messages(context)) == 2
    context
  end

  @setup "<environment_context>cwd: /work</environment_context>"

  step "a Codex session whose first message starts with injected setup instructions before the user's request",
       context do
    records = [
      codex_item("user", @setup <> "\nFix the flaky test"),
      %{
        "type" => "event_msg",
        "payload" => %{"type" => "user_message", "message" => "Fix the flaky test"}
      },
      codex_item("assistant", "On it.")
    ]

    context
    |> single(source: "codex", records: records)
    |> Map.put(:expected_title, "Fix the flaky test")
  end

  step "a Codex session whose first message holds only injected setup instructions", context do
    records = [
      codex_item("user", @setup),
      codex_item("assistant", "Ready."),
      codex_item("user", @setup <> "\nAdd tests"),
      %{"type" => "event_msg", "payload" => %{"type" => "user_message", "message" => "Add tests"}}
    ]

    context |> single(source: "codex", records: records) |> Map.put(:expected_title, "Add tests")
  end

  step "the session is imported", context do
    import_sessions(context, "demo")
  end

  step "the thread's title comes from the user's request, not the setup instructions", context do
    [{_id, row}] = imported(context, "demo")
    assert row["title"] == context.expected_title
    context
  end

  step "the thread's title comes from the next message the user wrote", context do
    [{_id, row}] = imported(context, "demo")
    assert row["title"] == context.expected_title
    context
  end

  # Upstream #31090: Codex desktop writes the page it had open ahead of the prompt.
  step "a Codex desktop session begins with an injected page-context record before the user's real prompt",
       context do
    page = ~s(<external_codex_apps_open_page>{"page_id":null}</external_codex_apps_open_page>)
    prompt = page <> "\nFix the import titles"
    records = [typed(prompt), codex_item("assistant", "Done.")]

    single(context, source: "codex", records: records)
    |> Map.merge(%{expected_title: "Fix the import titles", prompt: prompt})
  end

  step "the MC derives a title while importing that session", context do
    import_sessions(context, "demo")
  end

  step "it skips the injected page-context preamble and derives the title from the user's actual prompt",
       context do
    [{_id, row}] = imported(context, "demo")
    assert row["title"] == context.expected_title
    # The message itself keeps the block.
    assert [%{"text" => text} | _] = messages(context)
    assert text == context.prompt
    context
  end

  step "a Codex conversation the user renamed {string}, then {string}, then to a blank name",
       %{args: [first, second]} = context do
    id = "019f3efa-0b5d-7c63-b7fd-d961f1277744"
    context = single(context, source: "codex", id: id)
    write_index(context, id, [first, second, ""])
    Map.put(context, :expected_title, second)
  end

  step "a Codex conversation with no saved name is titled from its messages as before", context do
    records = [
      %{
        "type" => "event_msg",
        "payload" => %{"type" => "user_message", "message" => "Unnamed work"}
      }
    ]

    session(context, mkdir(dir(context, "~/code/app")), source: "codex", records: records)
    context = import_sessions(context, "demo")
    titles = for {_id, row} <- imported(context, "demo"), do: row["title"]
    assert Enum.sort(titles) == ["Cart totals", "Unnamed work"]
    context
  end

  step "a Claude session the user renamed {string} and Claude later titled {string}",
       %{args: [mine, theirs]} = context do
    records = [
      claude_record("user", "Fix it"),
      %{"type" => "custom-title", "customTitle" => mine},
      %{"type" => "ai-title", "aiTitle" => theirs}
    ]

    single(context, source: "claude", records: records)
    |> Map.put(:expected_title, mine)
  end

  step "a Codex session was forked and its transcript begins with its ancestor's session metadata",
       context do
    ancestor = %{
      "type" => "session_meta",
      "payload" => %{"id" => "ancestor-session", "cwd" => "/x"}
    }

    prompt = %{
      "type" => "event_msg",
      "payload" => %{"type" => "user_message", "message" => "Continue the work"}
    }

    context = single(context, source: "codex", id: "forked-session", records: [ancestor, prompt])
    Map.put(context, :session_id, "forked-session")
  end

  step "the thread resumes the id the transcript names first", context do
    assert [{"import:codex:forked-session", _}] = imported(context, "demo")
    context
  end

  # --- rewound Codex sessions ------------------------------------------------------------

  # A Codex rewind writes a new rollout, named after the session and its own id, whose
  # first record names the rollout it replaces and how many of its bytes it keeps. Each
  # rollout's turns past what the next one keeps are the ones the rewind undid. The
  # budgets are set to exactly what the chain holds.
  step "a Codex session was rewound four times, leaving five transcripts that each build on the last",
       context do
    cwd = mkdir(dir(context, "~/code/app"))
    session = HalC2.Environment.uuid4()
    now = System.os_time(:second)

    {_base, paths, offsets} =
      Enum.reduce(0..4, {nil, [], []}, fn k, {base, paths, offsets} ->
        own = if k == 0, do: session, else: HalC2.Environment.uuid4()
        kept = [typed("Prompt #{k}"), codex_item("assistant", "Reply #{k}")]
        undone = if k < 4, do: [typed("Undone #{k}"), codex_item("assistant", "Gone #{k}")]

        {path, offset} =
          rollout(context, cwd, {session, own, base}, kept, undone || [], now - 4 + k)

        {%{"thread_id" => own, "end_byte_offset" => offset}, [path | paths], [offset | offsets]}
      end)

    kept = for k <- 0..4, text <- ["Prompt #{k}", "Reply #{k}"], do: text
    [newest | _] = paths
    inherited = offsets |> tl() |> Enum.sum()

    World.put_app_env(
      :agent_sessions_max_history_bytes,
      kept |> Enum.map(&byte_size/1) |> Enum.sum()
    )

    World.put_app_env(:agent_sessions_max_import_total_bytes, File.stat!(newest).size + inherited)

    test = self()
    for path <- paths, do: on_read(path, fn -> send(test, {:rollout_read, path}) end)

    context |> project("demo", cwd) |> Map.merge(%{kept: kept, rollouts: paths})
  end

  step "one thread is imported with the messages from before the rewinds, then those after",
       context do
    assert [{"import:codex:" <> _, _}] = imported(context, "demo")
    assert Enum.map(messages(context), & &1["text"]) == context.kept
    context
  end

  step "the import stays within its usual history and size budgets", context do
    assert counts(context.import) == %{"importedCount" => 1, "skippedCount" => 0}
    # Each rollout was read once: the older ones only as the newest's history.
    assert Enum.frequencies(rollout_reads()) == Map.new(context.rollouts, &{&1, 1})
    context
  end

  step "the five transcripts count as one thread", context do
    assert [%{"title" => "app", "threadCount" => 1}] = context.scan["candidates"]
    context
  end

  step "a rewound Codex session whose earlier transcript is missing", context do
    cwd = mkdir(dir(context, "~/code/app"))
    base = %{"thread_id" => HalC2.Environment.uuid4(), "end_byte_offset" => 400}
    kept = [typed("Pick up here"), codex_item("assistant", "Picked up.")]
    ids = {HalC2.Environment.uuid4(), HalC2.Environment.uuid4(), base}
    rollout(context, cwd, ids, kept, [], System.os_time(:second))
    context |> project("demo", cwd) |> Map.put(:kept, ["Pick up here", "Picked up."])
  end

  step "the thread holds the newest transcript's messages", context do
    assert Enum.map(messages(context), & &1["text"]) == context.kept
    context
  end

  step "a folder holds {int} recent Codex subagent sessions and {int} older top-level sessions",
       %{args: [children, top]} = context do
    path = mkdir(dir(context, "~/code/app"))
    now = System.os_time(:second)
    for i <- 1..children, do: session(context, path, source: "codex", child: true, mtime: now - i)
    for i <- 1..top, do: session(context, path, source: "codex", mtime: now - 1_000 - i)
    project(context, "demo", path)
  end

  step "the {int} top-level sessions are imported", %{args: [n]} = context do
    assert context.import["importedCount"] == n
    assert length(imported(context, "demo")) == n
    context
  end

  step "the subagent sessions are neither imported nor counted", context do
    assert context.import["skippedCount"] == 0
    context
  end

  step "project {string} has a session whose transcript was last changed tomorrow",
       %{args: [title]} = context do
    path = mkdir(dir(context, "~/code/app"))
    session(context, path, source: "claude", mtime: System.os_time(:second) + @day)
    project(context, title, path)
  end

  step "project {string} has the same Claude session in two transcript files",
       %{args: [title]} = context do
    path = mkdir(dir(context, "~/code/app"))
    id = HalC2.Environment.uuid4()
    session(context, path, source: "claude", id: id)
    session(context, path, source: "claude", id: id, folder: "-a-copy")
    project(context, title, path)
  end

  step "one thread exists for the session", context do
    assert [_] = imported(context, "demo")
    context
  end

  step "a session has a message whose time is missing or not a date", context do
    mtime = System.os_time(:second) - 3_600

    records = [
      claude_record("user", "No time") |> Map.delete("timestamp"),
      claude_record("assistant", "Odd time", "yesterday-ish")
    ]

    context |> single(source: "claude", records: records, mtime: mtime) |> Map.put(:mtime, mtime)
  end

  step "that message is dated with the transcript's last change time", context do
    expected =
      (context.mtime * 1000) |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

    assert context |> messages() |> Enum.map(& &1["createdAt"]) == [expected, expected]
    context
  end

  step "a transcript whose first records hold only history and name the folder {string} in a later record",
       %{args: [folder]} = context do
    path = mkdir(dir(context, folder))

    records = [
      %{"type" => "response_item", "payload" => %{"type" => "reasoning"}},
      %{"type" => "event_msg", "payload" => %{"type" => "user_message", "message" => "Hi"}}
    ]

    session(context, path, source: "codex", records: records, late_cwd: true)
    context
  end

  step "the transcript counts toward {string}", %{args: [title]} = context do
    assert [%{"title" => ^title, "threadCount" => 1}] = context.scan["candidates"]
    context
  end

  step "sessions were recorded under {string} and under {string}, a link to the same folder",
       %{args: [real, via]} = context do
    app = mkdir(dir(context, real))
    session(context, app, source: "codex")
    link(context, app, via)
    session(context, dir(context, via), source: "claude")
    context
  end

  step "there is one candidate {string} counting the sessions of both",
       %{args: [title]} = context do
    assert [%{"title" => ^title, "threadCount" => 2}] = context.scan["candidates"]
    context
  end

  step "sessions were recorded under {string}, a link to that folder", %{args: [via]} = context do
    app = dir(context, "~/code/app")
    link(context, app, via)
    session(context, dir(context, via), source: "codex")
    context
  end

  step "project {string} has the folder {string}, a link to {string}",
       %{args: [title, via, real]} = context do
    app = mkdir(dir(context, real))
    link(context, app, via)
    project(context, title, dir(context, via))
  end

  step "sessions were recorded under {string}", %{args: [folder]} = context do
    session(context, dir(context, folder), source: "codex")
    context
  end

  step "the candidate is marked already imported with project {string}",
       %{args: [title]} = context do
    id = World.project(context, title).id
    assert [%{"alreadyImported" => true, "projectId" => ^id}] = context.scan["candidates"]
    context
  end

  step "the candidate's path is {string}", %{args: [folder]} = context do
    assert [%{"path" => path}] = context.scan["candidates"]
    assert path == dir(context, folder)
    context
  end

  # --- repository identity -------------------------------------------------------------

  # Upstream #31788: a backslash ending a comment does not continue it onto the header.
  step "a Git configuration lists another remote before a comment ending in a backslash",
       context do
    path = mkdir(dir(context, "~/code/app"))
    mkdir(Path.join(path, ".git"))

    File.write!(Path.join(path, ".git/config"), """
    [remote "upstream"]
    \turl = https://github.com/other/fork.git
    # the fork we pull from \\
    [remote "origin"]
    \turl = https://github.com/acme/repo.git
    """)

    session(context, path, source: "codex")
    context
  end

  step "the import scan reads the origin section immediately after that comment", context do
    {result, context} = World.call!(context, "agentSessions.scan")
    Map.put(context, :scan, result)
  end

  step "it associates the checkout with origin", context do
    assert [%{"git" => git}] = context.scan["candidates"]
    assert git["remoteKey"] == HalC2.AgentSessions.remote_key("https://github.com/acme/repo.git")
    context
  end

  step ~r/^"(?<folder>[^"]+)" has the git config line '(?<line>[^']+)' followed by an "(?<next>[^"]+)" remote$/,
       %{args: [folder, line, next]} = context do
    path = mkdir(dir(context, folder))
    mkdir(Path.join(path, ".git"))

    File.write!(
      Path.join(path, ".git/config"),
      "[core]\n\tbare = false\n#{line}\n[remote \"#{next}\"]\n\turl = git@github.com:other/fork.git\n"
    )

    session(context, path, source: "codex")
    context
  end

  step "candidate {string} carries the key for {string}", %{args: [title, url]} = context do
    [%{"git" => git}] = Enum.filter(context.scan["candidates"], &(&1["title"] == title))
    assert git["remoteKey"] == HalC2.AgentSessions.remote_key(url)
    context
  end

  # `~/code/app.git` is the bare repository and `~/code/app` its linked checkout, as
  # `git worktree add` leaves them.
  step "an agent session ran in {string}, a linked checkout of a bare repository",
       %{args: [folder]} = context do
    path = mkdir(dir(context, folder))
    bare = mkdir(path <> ".git")
    admin = mkdir(Path.join(bare, "worktrees/app"))
    File.write!(Path.join(admin, "commondir"), "../..\n")
    File.write!(Path.join(path, ".git"), "gitdir: #{admin}\n")
    session(context, path, source: "codex")
    context |> Map.put(:folder, path) |> Map.put(:bare, bare)
  end

  step ~r/^the bare repository's git config writes "bare = true" (?<how>.+)$/,
       %{args: [how]} = context do
    core =
      case how do
        "on one line" ->
          "[core]\n\tbare = true\n"

        "continued onto the next line" ->
          "[core]\n\tbare = \\\n\ttrue\n"

        "continued onto a last line that has no newline at its end" ->
          "[core]\n\tbare = \\\n\ttrue"
      end

    File.write!(Path.join(context.bare, "config"), core)
    context
  end

  step ~r/^"(?<folder>[^"]+)" has (?<config>a FIFO at ".git\/config"|a ".git\/config" the MC is not allowed to read)$/,
       %{args: [folder, config]} = context do
    path = mkdir(dir(context, folder))
    file = Path.join(mkdir(Path.join(path, ".git")), "config")

    if String.starts_with?(config, "a FIFO") do
      {_, 0} = System.cmd("mkfifo", [file])
    else
      File.write!(file, "[remote \"origin\"]\n\turl = git@github.com:a/b.git\n")
      File.chmod!(file, 0o000)
      ExUnit.Callbacks.on_exit(fn -> File.chmod(file, 0o600) end)
    end

    session(context, path, source: "codex")
    context
  end

  # Each scan answers, so none is held by the config: a blocked one never would.
  step "a client scans for agent sessions four times", context do
    {scans, context} =
      Enum.map_reduce(1..4, context, fn _, context ->
        World.call!(context, "agentSessions.scan")
      end)

    context |> Map.put(:scans, scans) |> Map.put(:scan, List.last(scans))
  end

  step "every scan finishes within a few seconds", context do
    assert length(context.scans) == 4
    context
  end

  step "candidate {string} is listed without a repository identity",
       %{args: [title]} = context do
    for scan <- context.scans do
      assert [candidate] = Enum.filter(scan["candidates"], &(&1["title"] == title))
      assert candidate["git"] in [nil, %{"remoteKey" => nil, "repository" => nil}]
    end

    context
  end

  # On a socket of its own: a scan held up on the first would hold this one too.
  step "the MC keeps answering other requests", context do
    {settings, _} = World.call!(Map.put(context, :clients, %{}), "server.getSettings")
    assert is_map(settings)
    context
  end

  # --- what a transcript may cost ---------------------------------------------------------

  step "a session's transcript has a record nested more than 128 levels deep", context do
    deep =
      ~s({"type":"user","x":) <> String.duplicate("[", 200) <> String.duplicate("]", 200) <> "}"

    records = [claude_record("user", "Before"), deep, claude_record("assistant", "After")]
    single(context, source: "claude", records: records)
  end

  step "that session is counted as skipped", context do
    assert counts(context.import) == %{"importedCount" => 0, "skippedCount" => 1}
    context
  end

  step "no part of it is imported", context do
    assert imported(context, "demo") == []
    context
  end

  step "an agent is still writing a session's transcript", context do
    context = single(context, source: "claude")
    Map.put(context, :transcript, transcript(context, "~/code/app"))
  end

  # The agent writes a line once the MC has opened the transcript.
  step "a client imports the agent sessions of {string} and the transcript changes during the read",
       %{args: [title]} = context do
    path = context.transcript
    line = JSON.encode!(claude_record("assistant", "Still writing")) <> "\n"
    on_read(path, fn -> File.write!(path, line, [:append]) end)
    import_sessions(context, title)
  end

  step "no half-read thread is created", context do
    assert imported(context, "demo") == []
    context
  end

  # The budgets are the scenario's size: the MC reads its limits from config.
  step ~r/^a session's transcript (?<excess>is larger than 4 GiB|holds more than 32 MiB of messages after filtering|has more than 100,000 records)$/,
       %{args: [excess]} = context do
    records =
      for i <- 1..6,
          do: claude_record(if(rem(i, 2) == 1, do: "user", else: "assistant"), "message #{i}")

    case excess do
      "is larger than 4 GiB" ->
        World.put_app_env(:agent_sessions_max_import_bytes, 512)

      "holds more than 32 MiB of messages after filtering" ->
        # The side chain's text is filtered out and does not count; the rest is 60 bytes.
        World.put_app_env(:agent_sessions_max_history_bytes, 50)

      "has more than 100,000 records" ->
        World.put_app_env(:agent_sessions_max_records, 5)
    end

    side = Map.put(claude_record("user", String.duplicate("s", 100)), "isSidechain", true)
    context = single(context, source: "claude", records: [side | records])
    assert File.stat!(transcript(context, "~/code/app")).size > 512
    context
  end

  step "two clients import agent sessions at the same moment", context do
    context = single(context, source: "claude")
    lib = mkdir(dir(context, "~/code/lib"))
    session(context, lib, source: "codex")
    context = project(context, "other", lib)
    test = self()

    on_read(nil, fn ->
      send(test, {:reading, self()})
      receive do: (:go -> :ok)
    end)

    :ok =
      :telemetry.attach(
        "agent-sessions-queued-#{inspect(test)}",
        [:hal_c2, :agent_sessions, :import_queued],
        &__MODULE__.queued/4,
        test
      )

    ExUnit.Callbacks.on_exit(fn ->
      :telemetry.detach("agent-sessions-queued-#{inspect(test)}")
    end)

    run = fn title ->
      Task.async(fn ->
        fresh = Map.put(context, :clients, %{})
        id = World.project(context, title).id
        {result, _} = World.call!(fresh, "agentSessions.import", %{"projectId" => id})
        result
      end)
    end

    first = run.("demo")
    assert_receive {:reading, reader}, 30_000
    second = run.("other")

    # The second import either waits its turn or starts reading beside the first.
    receive do
      {:import_queued, _project} -> :ok
      {:reading, _} -> flunk("the second import read a transcript while the first was reading")
    end

    send(reader, :go)
    assert_receive {:reading, next}, 30_000
    send(next, :go)

    Map.put(context, :results, [Task.await(first, :infinity), Task.await(second, :infinity)])
  end

  step "the transcripts are read one after another, not together", context do
    refute_received {:reading, _}
    context
  end

  step "both imports finish with their own results", context do
    assert context.results == [
             %{"importedCount" => 1, "createdCount" => 1, "skippedCount" => 0},
             %{"importedCount" => 1, "createdCount" => 1, "skippedCount" => 0}
           ]

    context
  end

  def queued(_event, _measurements, %{project_id: project}, test),
    do: send(test, {:import_queued, project})

  # Test-sized: a cap of 4 transcripts a source, and 400 bytes to find a folder in.
  step "an agent home holds tens of thousands of transcripts and a transcript whose folder is not in its first megabyte",
       context do
    World.put_app_env(:agent_sessions_max_transcripts, 4)
    World.put_app_env(:agent_sessions_cwd_scan_bytes, 400)
    now = System.os_time(:second)
    app = mkdir(dir(context, "~/code/app"))
    for i <- 1..6, do: session(context, app, source: "codex", mtime: now - 10 - i)

    padding =
      for _ <- 1..8,
          do: %{
            "type" => "response_item",
            "payload" => %{"type" => "reasoning", "summary" => String.duplicate("r", 100)}
          }

    late = mkdir(dir(context, "~/code/late"))
    session(context, late, source: "codex", records: padding, late_cwd: true, mtime: now)
    context
  end

  step "the scan reads only a bounded amount of each source, newest first", context do
    assert [%{"title" => "app", "threadCount" => 3}] = context.scan["candidates"]
    context
  end

  step "a transcript whose folder was not found is not offered", context do
    refute Enum.any?(context.scan["candidates"], &(&1["title"] == "late"))
    context
  end

  step "a session ran in {string} while one transcript's read crashes and another's never returns",
       %{args: [folder]} = context do
    session(context, mkdir(dir(context, folder)), source: "codex")

    crash =
      transcript_with(
        context,
        session(context, mkdir(dir(context, "~/code/broken")), source: "codex")
      )

    hang =
      transcript_with(
        context,
        session(context, mkdir(dir(context, "~/code/stuck")), source: "codex")
      )

    World.put_app_env(:agent_sessions_header_timeout, 500)

    World.put_app_env(:agent_sessions_before_header, fn
      ^crash -> raise "header read crashed"
      ^hang -> receive do: (:never -> :ok)
      _path -> :ok
    end)

    Map.put(context, :folder, dir(context, folder))
  end

  step "{string} is still offered, within the read timeout", %{args: [title]} = context do
    assert [%{"title" => ^title, "path" => path}] = context.scan["candidates"]
    assert path == context.folder
    context
  end

  step "a Codex conversation the user named {string} in an index past a transcript's record budget",
       %{args: [name]} = context do
    # The transcript holds 4 records; the index holds 6.
    World.put_app_env(:agent_sessions_max_records, 5)
    id = HalC2.Environment.uuid4()
    context = single(context, source: "codex", id: id)
    write_index(context, id, List.duplicate(name, 6))
    Map.put(context, :expected_title, "Fix the login bug")
  end

  step "the result says it was truncated", context do
    assert context.scan["truncated"] == true
    context
  end

  step "project {string} has recent sessions whose transcripts together hold more than 4 GiB",
       %{args: [title]} = context do
    app = mkdir(dir(context, "~/code/app"))
    now = System.os_time(:second)
    ids = for i <- 1..3, do: session(context, app, source: "codex", mtime: now - i)
    paths = Enum.map(ids, &transcript_with(context, &1))
    [a, b, c] = Enum.map(paths, &File.stat!(&1).size)
    # Room for the newest two and half the third.
    World.put_app_env(:agent_sessions_max_import_total_bytes, a + b + div(c, 2))
    test = self()
    on_read(nil, fn -> send(test, {:read, self()}) end)
    context |> project(title, app) |> Map.put(:session_ids, ids)
  end

  step "the sessions that fit are imported", context do
    assert context.import["importedCount"] == 2

    assert imported(context, "demo") |> Enum.map(&elem(&1, 0)) |> Enum.sort() ==
             context.session_ids |> Enum.take(2) |> Enum.map(&"import:codex:#{&1}") |> Enum.sort()

    context
  end

  step "every later session is counted as skipped without being read", context do
    assert context.import["skippedCount"] == 1
    assert_received {:read, _}
    assert_received {:read, _}
    refute_received {:read, _}
    context
  end

  # Test-sized: a limit of 100 records a transcript.
  step "project {string} has Codex transcripts of 20,000, 20,000, 20,000 and 58,000 records",
       %{args: [title]} = context do
    World.put_app_env(:agent_sessions_max_records, 100)
    app = mkdir(dir(context, "~/code/app"))

    for n <- [20, 20, 20, 58] do
      prompt = %{
        "type" => "event_msg",
        "payload" => %{"type" => "user_message", "message" => "Work #{n}"}
      }

      filler =
        for _ <- 1..(n - 3),
            do: %{"type" => "response_item", "payload" => %{"type" => "reasoning"}}

      # With the session's metadata and model records, `n` in all.
      session(context, app, source: "codex", records: [prompt | filler])
    end

    project(context, title, app)
  end

  step "all four conversations are imported", context do
    assert counts(context.import) == %{"importedCount" => 4, "skippedCount" => 0}
    context
  end

  step "{string} and {string} are different folders on a case-sensitive disk",
       %{args: [upper, lower]} = context do
    paths = [mkdir(dir(context, upper)), mkdir(dir(context, lower))]
    assert File.stat!(hd(paths)).inode != File.stat!(List.last(paths)).inode
    Map.put(context, :case_folders, paths)
  end

  step "{string} and {string} are separate candidates", %{args: [upper, lower]} = context do
    titles = context.scan["candidates"] |> Enum.map(& &1["title"]) |> Enum.sort()
    assert titles == Enum.sort([upper, lower])
    context
  end

  step "a client scanned {string} at {string}", %{args: [title, folder]} = context do
    path = mkdir(dir(context, folder))
    session(context, path, source: "claude")
    context = project(context, title, path)
    {scan, context} = World.call!(context, "agentSessions.scan")
    assert [%{"path" => ^path, "threadCount" => 1}] = scan["candidates"]
    Map.put(context, :transcript, transcript(context, folder))
  end

  # The import lists the transcripts again, so the replacement lands between that
  # listing and the read: as the MC opens the transcript it counted.
  step "a transcript counted for {string} was replaced before the import by one that ran in {string}",
       %{args: [_title, folder]} = context do
    path = context.transcript
    elsewhere = mkdir(dir(context, folder))
    session(context, elsewhere, source: "claude")
    replacement = transcript(context, folder)
    File.mkdir_p!(Path.join(context.agent_home, "spare"))
    spare = Path.join(context.agent_home, "spare/replacement.jsonl")
    File.cp!(replacement, spare)
    File.rm!(replacement)
    on_read(path, fn -> File.rename!(spare, path) end)
    context
  end

  step "the client imports agent sessions for {string}", %{args: [title]} = context do
    import_sessions(context, title)
  end

  step "an imported thread {string} exists", %{args: [title]} = context do
    context = context |> single(source: "claude") |> import_sessions("demo")
    [{id, _}] = imported(context, "demo")
    Map.update(context, :threads, %{title => id}, &Map.put(&1, title, id))
  end

  step "a client sends a message to {string} with the id {string}",
       %{args: [title, id]} = context do
    command = World.message_command(context, title, "Hello", %{"messageId" => id})
    {reply, context} = World.dispatch(context, command)
    Map.put(context, :reply, reply)
  end

  # --- rewinding imported history --------------------------------------------------------

  step "an imported thread {string} that the user continued for two turns",
       %{args: [title]} = context do
    # A repository, so each turn captures a checkpoint to rewind to.
    path = mkdir(dir(context, "~/code/app"))
    World.git!(path, ~w(init -q -b main))
    World.git!(path, ~w(config user.email hal-c2@example.com))
    World.git!(path, ~w(config user.name HAL-C2))
    File.write!(Path.join(path, "README.md"), "# app\n")
    World.git!(path, ~w(add README.md))
    World.git!(path, ~w(commit -q -m init))
    session(context, path, source: "claude")
    context = context |> project("demo", path) |> import_sessions("demo") |> World.providers()
    [{id, _}] = imported(context, "demo")
    context = put_in(context, [:threads, title], id)

    Enum.reduce([["completed"], ["completed", "completed"]], context, fn statuses, context ->
      command =
        World.message_command(context, title, "Turn #{length(statuses)}", %{
          "modelSelection" => claude_model()
        })

      {{:ok, _}, context} = World.dispatch(context, command)
      World.await_runs(context, title, statuses)
      context
    end)
  end

  step "a client rewinds {string} to before its first new turn", %{args: [title]} = context do
    id = World.thread_id(context, title)
    scope = HalC2.Checkpoint.scope_id(id)

    {reply, context} =
      World.dispatch(context, %{
        "type" => "checkpoint.rollback",
        "threadId" => id,
        "scopeId" => scope,
        "checkpointId" => HalC2.Checkpoint.checkpoint_id(scope, 0),
        # The project root is no worktree of the thread's own; only the turns go.
        "restoreFiles" => false
      })

    assert {:ok, _} = reply
    Map.put(context, :rewound, title)
  end

  step "the imported messages are still in {string}", %{args: [title]} = context do
    {timeline, context} = World.timeline(context, title)
    shown = for %{"messageId" => id, "text" => text} <- timeline, is_binary(id), do: {id, text}
    id = World.thread_id(context, title)

    assert [{"#{id}:000000", "Fix the login bug"}, {"#{id}:000001", "Fixed it."}] ==
             Enum.filter(shown, fn {message, _} -> String.starts_with?(message, id <> ":") end)

    Map.put(context, :timeline, timeline)
  end

  step "the messages of the two new turns are gone", context do
    state = World.state(context, context.rewound)
    runs = HalC2.StreamState.list(state, "run")
    assert Enum.map(runs, & &1["status"]) == ["rolled_back", "rolled_back"]
    rewound = MapSet.new(runs, & &1["id"])
    refute Enum.any?(context.timeline, &MapSet.member?(rewound, &1["runId"]))
    refute Enum.any?(context.timeline, &(&1["text"] in ["Turn 1", "Turn 2"]))
    context
  end

  # --- importing history into a thread ------------------------------------------------

  step "thread {string} is active and empty", %{args: [title]} = context do
    empty_thread(context, title)
  end

  # "already has a message" and "is archived" are shared with launching-threads and
  # auto-settle.
  step "thread {string} has a provider session", %{args: [title]} = context do
    context
    |> empty_thread(title)
    |> commit(title, "provider-session", "ps1", %{"threadId" => title, "status" => "ready"})
  end

  step "thread {string} has a pending request", %{args: [title]} = context do
    context
    |> empty_thread(title)
    |> commit(title, "runtime-request", "r1", %{"threadId" => title, "status" => "pending"})
  end

  step "a client imports history into {string}", %{args: [title]} = context do
    import_history(context, title, history_messages())
  end

  step "a client imports history into {string} with no messages", %{args: [title]} = context do
    import_history(context, title, [])
  end

  step ~r/^a client imports history into "(?<title>[^"]+)" in which (?<problem>.+)$/,
       %{args: [title, problem]} = context do
    [first, second] = history_messages()

    messages =
      case problem do
        "two messages share an id" -> [first, %{second | "messageId" => first["messageId"]}]
        "a message has no role" -> [first, Map.delete(second, "role")]
        "a message's time is not a date" -> [first, %{second | "createdAt" => "yesterday"}]
      end

    import_history(context, title, messages)
  end

  # The import's own message ids and ordinals, and a timeline item for each.
  step "{string} holds the imported messages in order, each with its timeline item",
       %{args: [title]} = context do
    assert {:ok, _} = context.reply
    state = World.state(context, title)

    assert for(m <- HalC2.StreamState.list(state, "message"), do: {m["id"], m["role"], m["text"]}) ==
             for(m <- history_messages(), do: {m["messageId"], m["role"], m["text"]})

    items =
      for item <- HalC2.StreamState.list(state, "turn-item"),
          do: {item["ordinal"], item["type"], item["messageId"], item["runId"]}

    assert Enum.sort(items) == [
             {1, "user_message", "h1", nil},
             {2, "assistant_message", "h2", nil}
           ]

    context
  end

  step "{string} is marked as imported history, settled as of its newest message",
       %{args: [title]} = context do
    newest = List.last(history_messages())["createdAt"]

    assert %{
             "historyOrigin" => "v1_import",
             "settledOverride" => "settled",
             "settledAt" => ^newest
           } =
             World.state(context, title)
             |> HalC2.StreamState.get("thread")
             |> Map.fetch!(World.thread_id(context, title))

    context
  end

  step "a client reading {string} sees exactly the imported messages",
       %{args: [title]} = context do
    {timeline, context} = World.timeline(context, title)

    assert for(%{"messageId" => id, "text" => text} <- timeline, is_binary(id), do: {id, text}) ==
             for(m <- history_messages(), do: {m["messageId"], m["text"]})

    context
  end

  step "{string} still holds no messages", %{args: [title]} = context do
    state = World.state(context, title)
    assert HalC2.StreamState.list(state, "message") == []
    assert HalC2.StreamState.list(state, "turn-item") == []
    context
  end

  # --- retrying an import -----------------------------------------------------------

  step "a native session was previously imported into a HAL-C2 thread", context do
    imported_session(context)
  end

  step "the user later added more turns to that native transcript outside HAL-C2", context do
    continue_outside(context)
  end

  step "the MC scans for sessions to re-import", context do
    import_sessions(context, "demo")
  end

  step "it skips marking the continued transcript as imported rather than recording the new revision without its messages",
       context do
    assert counts(context.import) == %{"importedCount" => 0, "skippedCount" => 1}
    assert texts(context) == ["Fix the login bug", "Fixed it."]
    assert import_record(context) == context.recorded
    refute import_record(context) == transcript_identity(context)
    context
  end

  # An import that wrote its thread and messages but not the record that certifies
  # them: one from before the MC kept that record, or one cut short.
  step "a native session import saved its messages but failed before recording completion",
       context do
    context |> imported_session() |> uncertify()
  end

  step "an import saved its messages but failed before recording completion", context do
    context |> imported_session() |> uncertify()
  end

  step "the session gains messages and the user retries the import", context do
    context |> continue_outside() |> import_sessions("demo")
  end

  step "the changed session is skipped and remains unconfirmed", context do
    assert counts(context.import) == %{"importedCount" => 0, "skippedCount" => 1}
    assert import_record(context) == nil
    assert texts(context) == ["Fix the login bug", "Fixed it."]
    context
  end

  step "the user retries with identical message counts, roles and text", context do
    import_sessions(context, "demo")
  end

  # Repaired, not new: imported, but not created.
  step "the session is marked imported and each message appears once", context do
    assert context.import == %{"importedCount" => 1, "createdCount" => 0, "skippedCount" => 0}
    assert import_record(context) == transcript_identity(context)
    assert texts(context) == ["Fix the login bug", "Fixed it."]
    assert length(Enum.uniq_by(session_messages(context), & &1["id"])) == 2
    context
  end

  # --- accounts ----------------------------------------------------------------------------

  step "a Claude session is in the home of the account {string}", %{args: [account]} = context do
    home = mkdir(Path.join(context.agent_home, "#{account}-claude"))

    context =
      World.update_settings(context, %{
        "providerInstances" => %{
          account => %{
            "driver" => "claudeAgent",
            "enabled" => true,
            "config" => %{"homePath" => home}
          }
        }
      })

    path = mkdir(dir(context, "~/code/app"))

    session_id =
      session(context, path, source: "claude", home: home, mtime: System.os_time(:second) - 60)

    context
    |> project("demo", path)
    |> Map.merge(%{session_id: session_id, account_home: home})
  end

  step "the Claude account {string} is disabled and its home holds sessions",
       %{args: [account]} = context do
    home = mkdir(Path.join(context.agent_home, "#{account}-claude"))

    context =
      World.update_settings(context, %{
        "providerInstances" => %{
          account => %{
            "driver" => "claudeAgent",
            "enabled" => false,
            "config" => %{"homePath" => home}
          }
        }
      })

    folder = mkdir(dir(context, "~/code/#{account}-only"))
    session(context, folder, source: "claude", home: home)
    Map.put(context, :folder, folder)
  end

  step "those sessions are not offered", context do
    refute context.folder in Enum.map(context.scan["candidates"], & &1["path"])
    context
  end

  step "the thread belongs to the account {string}", %{args: [account]} = context do
    assert counts(context.import) == %{"importedCount" => 1, "skippedCount" => 0}
    [{id, _row}] = imported(context, "demo")
    # Its import thread is the account's: another account's session of that id is another.
    assert id == "import:#{account}:#{context.session_id}"
    thread = HalC2.Streams.read(id, &HalC2.StreamState.get(&1, "thread"))[id]

    assert %{"providerInstanceId" => ^account, "modelSelection" => %{"instanceId" => ^account}} =
             thread

    provider_thread_id = HalC2.Orchestration.Entities.provider_thread_id(account, id)

    assert %{"providerInstanceId" => ^account, "importedTranscript" => record} =
             HalC2.Streams.get(id, "provider-thread", provider_thread_id)

    assert is_binary(record)
    Map.put(context, :account, account)
  end

  step "a follow-up resumes the session through that account", context do
    context = World.fake_providers(context)
    context = follow_up(context, %{"instanceId" => context.account, "model" => "haiku"})

    starts =
      for %{"argv" => argv, "env" => env} <- World.provider_log(context, "claude"),
          do: {argv, env["CLAUDE_CONFIG_DIR"]}

    assert [{argv, config_dir}] = starts
    assert ["--resume", context.session_id] in Enum.chunk_every(argv, 2, 1, :discard)
    assert config_dir == context.account_home
    context
  end

  # Each folder an account's sessions could be kept in holds one session, run in a folder
  # of its own, so the scan shows which one was read. Only "work" is on: the default
  # account reads a home of its own beside it.
  step ~r/^a Claude account with (?<setup>.+)$/, %{args: [setup]} = context do
    put_env("HOME", context.agent_home)

    for name <- ~w(work-claude env-claude host-claude .claude) do
      home = mkdir(Path.join(context.agent_home, name))
      session(context, mkdir(ran_with(context, name)), source: "claude", home: home)
    end

    in_env = %{"environment" => [%{"name" => "CLAUDE_CONFIG_DIR", "value" => "~/env-claude"}]}

    {account, host} =
      case setup do
        ~s(the home folder "~/work-claude" set and CLAUDE_CONFIG_DIR set elsewhere in its environment) ->
          {Map.put(in_env, "config", %{"homePath" => "~/work-claude"}), "host-claude"}

        ~s(no home folder but CLAUDE_CONFIG_DIR "~/env-claude" in its own environment) ->
          {in_env, "host-claude"}

        ~s(nothing set and CLAUDE_CONFIG_DIR "~/host-claude" in the MC's environment) ->
          {%{}, "host-claude"}

        "nothing set anywhere" ->
          {%{}, nil}
      end

    put_env("CLAUDE_CONFIG_DIR", host && Path.join(context.agent_home, host))

    World.update_settings(context, %{
      "providers" => %{"claudeAgent" => %{"enabled" => false}},
      "providerInstances" => %{
        "work" => Map.merge(%{"driver" => "claudeAgent", "enabled" => true}, account)
      }
    })
  end

  step "its sessions are looked for under {string}", %{args: ["~/" <> home]} = context do
    assert Enum.map(context.scan["candidates"], & &1["path"]) == [ran_with(context, home)]
    context
  end

  step "the Claude account {string} uses the same home as the default Claude account",
       %{args: [account]} = context do
    context = claude_accounts(context, %{account => Path.join(context.agent_home, ".claude")})
    path = mkdir(dir(context, "~/code/app"))
    now = System.os_time(:second)
    ids = for i <- 1..2, do: session(context, path, source: "claude", mtime: now - 60 - i)
    Map.merge(context, %{folder: path, session_ids: ids})
  end

  step "each session is offered once", context do
    path = context.folder
    assert [%{"path" => ^path, "threadCount" => 2}] = context.scan["candidates"]
    context
  end

  step "importing it creates a thread of the default Claude account", context do
    context = context |> project("demo", context.folder) |> import_sessions("demo")
    assert counts(context.import) == %{"importedCount" => 2, "skippedCount" => 0}
    threads = for {id, _row} <- imported(context, "demo"), do: id
    assert Enum.sort(threads) == Enum.sort(for id <- context.session_ids, do: claude_import(id))

    for id <- threads do
      thread = HalC2.Streams.read(id, &HalC2.StreamState.get(&1, "thread"))[id]
      assert %{"providerInstanceId" => "claudeAgent"} = thread
    end

    context
  end

  # A cap the accounts shared would take the busy one's 5,000 and nothing of the other.
  step "the Claude account {string} has 5,000 newer transcripts than the account {string}",
       %{args: [busy, quiet]} = context do
    homes = Map.new([busy, quiet], &{&1, mkdir(Path.join(context.agent_home, "#{&1}-claude"))})
    context = claude_accounts(context, homes)
    now = System.os_time(:second)

    for {account, count, age} <- [{busy, 5_000, 0}, {quiet, 2, 6_000}],
        path = mkdir(dir(context, "~/code/#{account}")),
        i <- 1..count,
        do: session(context, path, source: "claude", home: homes[account], mtime: now - age - i)

    context
  end

  step "sessions of {string} are offered as well as those of {string}",
       %{args: [quiet, busy]} = context do
    offered = for c <- context.scan["candidates"], do: {c["title"], c["threadCount"]}
    assert offered == [{busy, 5_000}, {quiet, 2}]
    context
  end

  # --- Codex chats moved out of its scratch folder -----------------------------------------

  step "a Codex chat was started with no project in Codex's scratch folder", context do
    scratch = mkdir(dir(context, "~/Documents/Codex/2026-09-20/chat"))
    id = HalC2.Environment.uuid4()

    session(context, scratch,
      source: "codex",
      id: id,
      rollout: id,
      mtime: System.os_time(:second) - 60
    )

    Map.put(context, :session_id, id)
  end

  # Codex keeps the move in its state database only: the chat's project and the
  # project's roots.
  step "the user later moved it into the project rooted at {string} in Codex",
       %{args: [folder]} = context do
    root = mkdir(dir(context, folder))
    {:ok, db} = Exqlite.Sqlite3.open(Path.join(context.agent_home, ".codex/state_5.sqlite"))

    :ok =
      Exqlite.Sqlite3.execute(db, """
      CREATE TABLE projects (id TEXT PRIMARY KEY, name TEXT, metadata TEXT, position INTEGER,
        created_at_ms INTEGER, updated_at_ms INTEGER);
      CREATE TABLE project_roots (project_id TEXT, position INTEGER, path TEXT);
      CREATE TABLE threads (id TEXT PRIMARY KEY, rollout_path TEXT, cwd TEXT, project_id TEXT);
      INSERT INTO projects VALUES ('shop', 'shop', '{}', 0, 0, 0);
      INSERT INTO project_roots VALUES ('shop', 0, '#{root}');
      INSERT INTO threads VALUES ('#{context.session_id}', '', '', 'shop');
      """)

    :ok = Exqlite.Sqlite3.close(db)
    Map.put(context, :moved_to, root)
  end

  step "the MC scans for sessions", context do
    {result, context} = World.call!(context, "agentSessions.scan")
    Map.put(context, :scan, result)
  end

  step "the chat is offered for import into the project at {string}",
       %{args: [folder]} = context do
    root = dir(context, folder)
    assert [%{"path" => ^root, "threadCount" => 1}] = context.scan["candidates"]

    context = context |> project("shop", root) |> import_sessions("shop")
    assert counts(context.import) == %{"importedCount" => 1, "skippedCount" => 0}
    assert [{id, _row}] = imported(context, "shop")
    assert id == "import:codex:#{context.session_id}"
    context
  end

  # --- the scan's budget ---------------------------------------------------------------------

  # Each header read takes one 8 KiB chunk of its home's budget, which holds one.
  step "enough transcripts were imported that reading them all again exceeds the scan's budget",
       context do
    path = mkdir(dir(context, "~/code/app"))
    now = System.os_time(:second)
    for i <- 1..3, do: session(context, path, source: "claude", mtime: now - 60 - i)
    context = context |> project("demo", path) |> import_sessions("demo")
    assert counts(context.import) == %{"importedCount" => 3, "skippedCount" => 0}
    assert length(imported(context, "demo")) == 3
    World.put_app_env(:agent_sessions_scan_source_bytes, 8 * 1024)

    imported =
      Path.wildcard(Path.join(context.agent_home, ".claude/projects/*/*.jsonl"))

    Map.put(context, :imported_transcripts, imported)
  end

  step "an older transcript was never imported", context do
    path = mkdir(dir(context, "~/code/old"))
    session(context, path, source: "claude", mtime: System.os_time(:second) - 10 * @day)
    context
  end

  step "the MC scans for sessions again", context do
    test = self()
    World.put_app_env(:agent_sessions_before_header, &send(test, {:header_read, &1}))
    {result, context} = World.call!(context, "agentSessions.scan")
    Map.put(context, :scan, result)
  end

  step "the transcripts already imported are not read again", context do
    read =
      Stream.repeatedly(fn -> receive do: ({:header_read, path} -> path), after: (0 -> nil) end)

    read = read |> Enum.take_while(& &1) |> MapSet.new()
    assert MapSet.disjoint?(read, MapSet.new(context.imported_transcripts))
    context
  end

  step "the older transcript is offered", context do
    titles = for candidate <- context.scan["candidates"], do: candidate["title"]
    assert "old" in titles
    assert "app" in titles
    context
  end

  # --- linked worktrees ----------------------------------------------------------------------

  step "the newest native sessions were imported from worktrees of the project", context do
    main = repository(context, "~/code/app")
    now = System.os_time(:second)

    trees =
      for {name, i} <- Enum.with_index(["app-a", "app-b"], 1) do
        tree = linked_worktree(context, main, name, "feature-#{name}")
        {session(context, tree, source: "claude", mtime: now - 60 - i), tree}
      end

    older = for i <- 1..2, do: session(context, main, source: "claude", mtime: now - 3_600 - i)
    World.put_app_env(:agent_sessions_max_imports, 2)

    context = context |> project("demo", main) |> import_sessions("demo")
    assert counts(context.import) == %{"importedCount" => 2, "skippedCount" => 2}
    assert length(imported(context, "demo")) == 2
    assert worktrees(context) == Map.new(trees, fn {id, tree} -> {id, tree} end)
    Map.merge(context, %{trees: Map.new(trees), older: older})
  end

  step "the user imports another batch for the project", context do
    import_sessions(context, "demo")
  end

  step "older sessions are reached and the earlier imports keep their worktree directories",
       context do
    assert context.import == %{"importedCount" => 4, "createdCount" => 2, "skippedCount" => 0}
    expected = Map.merge(context.trees, Map.new(context.older, &{&1, nil}))
    for id <- Map.keys(expected), do: World.await_row("import:claudeAgent:#{id}", & &1)
    assert length(imported(context, "demo")) == 4
    assert worktrees(context) == expected
    context
  end

  step "the welcome count includes a session from a linked worktree", context do
    main = repository(context, "~/code/app")
    tree = linked_worktree(context, main, "app-feature", "feature")
    session_id = session(context, tree, source: "claude", mtime: System.os_time(:second) - 60)
    {scan, context} = World.call!(context, "agentSessions.scan")
    # No session recorded the main checkout's folder, so it shows with links followed.
    {real, 0} = System.cmd("realpath", [main])
    real = String.trim(real)
    assert [%{"title" => "app", "path" => ^real, "threadCount" => 1}] = scan["candidates"]
    Map.merge(context, %{session_id: session_id, main: main, tree: tree})
  end

  step "the user imports the repository's sessions and continues that thread", context do
    context = context |> project("demo", context.main) |> import_sessions("demo")
    assert counts(context.import) == %{"importedCount" => 1, "skippedCount" => 0}

    context
    |> World.providers()
    |> follow_up(%{"instanceId" => "claudeAgent", "model" => "haiku"})
  end

  step "the agent resumes in the linked worktree where the session ran", context do
    id = "import:claudeAgent:#{context.session_id}"
    thread = HalC2.Streams.read(id, &HalC2.StreamState.get(&1, "thread"))[id]
    assert %{"worktreePath" => tree, "branch" => "feature"} = thread
    assert tree == context.tree

    assert [argv] = World.claude_starts(context)
    assert ["--resume", context.session_id] in Enum.chunk_every(argv, 2, 1, :discard)

    cwds =
      for s <- HalC2.Streams.read(id, &HalC2.StreamState.list(&1, "provider-session")),
          do: s["cwd"]

    assert cwds != [] and Enum.all?(cwds, &(&1 == context.tree))
    context
  end

  # --- counting --------------------------------------------------------------------------------

  step "one session was imported before and another has an existing thread needing repair",
       context do
    path = mkdir(dir(context, "~/code/app"))
    now = System.os_time(:second)

    [_imported, repair] =
      for i <- 1..2, do: session(context, path, source: "claude", mtime: now - 600 - i)

    context = context |> project("demo", path) |> import_sessions("demo")
    assert counts(context.import) == %{"importedCount" => 2, "skippedCount" => 0}
    assert length(imported(context, "demo")) == 2
    context |> Map.put(:session_id, repair) |> uncertify()
  end

  step "the user imports both alongside one new session", context do
    session(context, dir(context, "~/code/app"),
      source: "claude",
      mtime: System.os_time(:second) - 60
    )

    import_sessions(context, "demo")
  end

  step "the import reports one new thread", context do
    # All three are the project's threads; only the new one is created.
    assert context.import == %{"importedCount" => 3, "createdCount" => 1, "skippedCount" => 0}
    # The repaired thread is certified again.
    assert import_record(context) == transcript_identity(context)
    context
  end

  step "a hundred recent transcripts contain only metadata and an older one contains a conversation",
       context do
    path = mkdir(dir(context, "~/code/app"))
    now = System.os_time(:second)
    for i <- 1..100, do: session(context, path, source: "codex", messages: 0, mtime: now - 60 - i)
    session_id = session(context, path, source: "claude", mtime: now - @day)
    context |> project("demo", path) |> Map.put(:session_id, session_id)
  end

  step "the user imports the project's sessions", context do
    import_sessions(context, "demo")
  end

  step "the conversation imports with no skipped or failed sessions", context do
    assert counts(context.import) == %{"importedCount" => 1, "skippedCount" => 0}
    assert [{id, _row}] = imported(context, "demo")
    assert id == "import:claudeAgent:#{context.session_id}"
    context
  end

  # --- helpers ---------------------------------------------------------------------------

  # A non-bare repository checked out at `folder`.
  defp repository(context, folder) do
    main = mkdir(dir(context, folder))
    mkdir(Path.join(main, ".git"))
    File.write!(Path.join(main, ".git/config"), "[core]\n\tbare = false\n")
    File.write!(Path.join(main, ".git/HEAD"), "ref: refs/heads/main\n")
    main
  end

  # A linked worktree `~/code/<name>` of the repository at `main` on `branch`, laid out
  # as `git worktree add` leaves it.
  defp linked_worktree(context, main, name, branch) do
    admin = mkdir(Path.join(main, ".git/worktrees/#{name}"))
    tree = mkdir(dir(context, "~/code/#{name}"))
    File.write!(Path.join(tree, ".git"), "gitdir: #{admin}\n")
    File.write!(Path.join(admin, "commondir"), "../..\n")
    File.write!(Path.join(admin, "HEAD"), "ref: refs/heads/#{branch}\n")
    File.write!(Path.join(admin, "gitdir"), Path.join(tree, ".git") <> "\n")
    tree
  end

  # The worktree each imported thread of "demo" runs in, by Claude session id.
  defp worktrees(context) do
    for {"import:claudeAgent:" <> session_id = id, _row} <- imported(context, "demo"),
        into: %{},
        do:
          {session_id,
           HalC2.Streams.read(id, &HalC2.StreamState.get(&1, "thread"))[id]["worktreePath"]}
  end

  # Sends a message to the project's one imported thread on `selection` and waits for
  # its run.
  defp follow_up(context, selection) do
    [{id, _}] = imported(context, "demo")
    context = put_in(context, [:threads, "imported"], id)

    command =
      World.message_command(context, "imported", "Now add a test", %{
        "modelSelection" => selection
      })

    {{:ok, _}, context} = World.dispatch(context, command)
    World.await_runs(context, "imported", ["completed"])
    context
  end

  defp empty_thread(context, title) do
    if Map.has_key?(context[:threads] || %{}, title),
      do: context,
      else: World.named_thread(context, title)
  end

  defp commit(context, title, kind, id, fields) do
    World.put_entity(context, title, kind, id, %{"s" => Map.put(fields, "id", id)})
    context
  end

  # A prompt and its reply, from before the thread was made.
  defp history_messages do
    [
      %{
        "messageId" => "h1",
        "role" => "user",
        "text" => "Earlier prompt",
        "createdAt" => "2026-09-20T10:00:00.000Z"
      },
      %{
        "messageId" => "h2",
        "role" => "assistant",
        "text" => "Earlier reply",
        "createdAt" => "2026-09-20T10:01:00.000Z"
      }
    ]
  end

  defp import_history(context, title, messages) do
    {reply, context} =
      World.dispatch(context, %{
        "type" => "thread.history.import",
        "threadId" => World.thread_id(context, title),
        "messages" => messages
      })

    Map.put(context, :reply, reply)
  end

  # One Claude session in `~/code/app`, imported into project "demo".
  defp imported_session(context) do
    path = mkdir(dir(context, "~/code/app"))
    session_id = session(context, path, source: "claude", mtime: System.os_time(:second) - 60)
    context = context |> project("demo", path) |> import_sessions("demo")
    assert counts(context.import) == %{"importedCount" => 1, "skippedCount" => 0}
    context = Map.put(context, :session_id, session_id)
    Map.put(context, :recorded, import_record(context))
  end

  # The user goes on with the session in the agent's own CLI.
  defp continue_outside(context) do
    path = transcript_with(context, context.session_id)

    records =
      for record <- [
            claude_record("user", "Also add a test"),
            claude_record("assistant", "Added one.")
          ],
          do: JSON.encode!(record) <> "\n"

    File.write!(path, records, [:append])
    context
  end

  defp uncertify(context) do
    {id, provider_thread_id} = import_provider_thread(context)
    current = HalC2.Streams.get(id, "provider-thread", provider_thread_id)

    if Map.has_key?(current, "importedTranscript") do
      {:ok, _} =
        HalC2.Streams.commit(id, :thread, [
          {"provider-thread", provider_thread_id,
           HalC2.Patch.diff(current, Map.delete(current, "importedTranscript"))}
        ])
    end

    Map.put(context, :recorded, nil)
  end

  defp import_provider_thread(context) do
    id = "import:claudeAgent:#{context.session_id}"
    {id, HalC2.Orchestration.Entities.provider_thread_id("claudeAgent", id)}
  end

  # The transcript the import thread is certified for, if any.
  defp import_record(context) do
    {id, provider_thread_id} = import_provider_thread(context)
    HalC2.Streams.get(id, "provider-thread", provider_thread_id)["importedTranscript"]
  end

  # The session's transcript as it is on disk now, as an import records it.
  defp transcript_identity(context) do
    info = File.stat!(transcript_with(context, context.session_id), time: :posix)
    "#{info.size}:#{info.mtime}:#{info.inode}:#{info.major_device}"
  end

  # The session's import thread's messages, in order, by its stream: an import that
  # imports nothing gives no sidebar row to wait on.
  defp session_messages(context) do
    {id, _} = import_provider_thread(context)

    id
    |> HalC2.Streams.read(&HalC2.StreamState.list(&1, "message"))
    |> Enum.sort_by(& &1["id"])
  end

  defp texts(context), do: Enum.map(session_messages(context), & &1["text"])

  # Runs `fun` once, in the MC, as it opens the transcript at `path` to import it
  # (any transcript when `path` is nil).
  defp on_read(path, fun) do
    id = "agent-sessions-read-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(id, [:hal_c2, :agent_sessions, :read], &__MODULE__.read/4, {path, fun})

    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(id) end)
  end

  def read(_event, _measurements, %{path: path}, {want, fun}) do
    if want in [nil, path], do: fun.()
  end

  # The one transcript of a session that ran in `folder`.
  defp transcript(context, folder) do
    cwd = dir(context, folder)

    [path] =
      for path <-
            Path.wildcard(Path.join(context.agent_home, ".{claude,codex}/**/*.jsonl"),
              match_dot: true
            ),
          String.contains?(File.read!(path), JSON.encode!(cwd)),
          do: path

    path
  end

  defp transcript_with(context, id) do
    [path] =
      for path <-
            Path.wildcard(Path.join(context.agent_home, ".{claude,codex}/**/*.jsonl"),
              match_dot: true
            ),
          String.contains?(File.read!(path), id),
          do: path

    path
  end

  defp link(context, target, via) do
    path = dir(context, via)
    File.mkdir_p!(Path.dirname(path))
    File.ln_s!(target, path)
  end

  defp write_index(context, id, names) do
    lines = for name <- names, do: JSON.encode!(%{"id" => id, "thread_name" => name}) <> "\n"
    File.write!(Path.join(context.agent_home, ".codex/session_index.jsonl"), lines)
  end

  defp claude_model, do: %{"instanceId" => "claudeAgent", "model" => "haiku"}

  defp dir(context, "~/" <> rest), do: Path.join(context.agent_home, rest)

  # The folder the session kept in the Claude home `name` ran in.
  defp ran_with(context, name), do: dir(context, "~/code/of-#{String.trim_leading(name, ".")}")

  # Enabled Claude accounts beside the default one, by name, each with its home folder.
  defp claude_accounts(context, homes) do
    World.update_settings(context, %{
      "providerInstances" =>
        Map.new(homes, fn {account, home} ->
          {account,
           %{"driver" => "claudeAgent", "enabled" => true, "config" => %{"homePath" => home}}}
        end)
    })
  end

  defp claude_import(session_id), do: "import:claudeAgent:#{session_id}"

  # Sets an environment variable, or takes it away, for the scenario.
  defp put_env(name, value) do
    previous = System.get_env(name)
    set = &if(&1, do: System.put_env(name, &1), else: System.delete_env(name))
    set.(value)
    ExUnit.Callbacks.on_exit(fn -> set.(previous) end)
  end

  defp mkdir(path) do
    File.mkdir_p!(path)
    path
  end

  defp project(context, title, path) do
    World.create_project(context, title, %{"projectId" => title, "workspaceRoot" => path})
  end

  # One session in `~/code/app` of a project "demo".
  defp single(context, opts) do
    path = mkdir(dir(context, "~/code/app"))
    session(context, path, opts)
    project(context, "demo", path)
  end

  defp import_sessions(context, title) do
    {result, context} =
      World.call!(context, "agentSessions.import", %{
        "projectId" => World.project(context, title).id
      })

    Map.put(context, :import, result)
  end

  # An import's counts, but for `createdCount`, which only the scenarios about it check.
  defp counts(import), do: Map.take(import, ["importedCount", "skippedCount"])

  # Imported threads of a project, as `{id, row}`, once the import's
  # `importedCount` threads have their sidebar rows.
  defp imported(context, title) do
    project = World.project(context, title).id
    count = if context[:import], do: context.import["importedCount"], else: 0
    deadline = System.monotonic_time(:millisecond) + 2_000
    await_rows(project, count, deadline)
  end

  defp await_rows(project, count, deadline) do
    rows =
      for {{mc, id}, {"thread", row}} <- HalC2.Shell.rows(),
          mc == node() and row["projectId"] == project,
          do: {id, row}

    if length(rows) >= count do
      rows
    else
      receive do
        {:hal_c2_shell, _} -> await_rows(project, count, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) ->
          flunk("expected #{count} imported threads, found #{length(rows)}")
      end
    end
  end

  defp messages(context) do
    [{id, _}] = imported(context, "demo")

    HalC2.Streams.Server.state(HalC2.Streams.ensure(id))
    |> HalC2.StreamState.list("message")
    |> Enum.sort_by(& &1["id"])
  end

  # The one imported thread's timeline items, as a client orders them.
  defp timeline(context) do
    [{id, _}] = imported(context, "demo")

    HalC2.Streams.Server.state(HalC2.Streams.ensure(id))
    |> HalC2.StreamState.list("turn-item")
    |> Enum.sort_by(&{&1["ordinal"], &1["id"]})
  end

  defp epoch_s(iso) do
    {:ok, at, _} = DateTime.from_iso8601(iso)
    DateTime.to_unix(at)
  end

  # Writes one transcript ran in `cwd` and returns its session id. Options: `source`
  # ("claude" or "codex"), `mtime` (unix seconds, default now), `records` (replacing
  # the default prompt and reply), `messages: 0` (no messages), `model`, `id`, `home`
  # (a Claude home other than the default one) and `rollout` (the id a Codex file is
  # named after).
  defp session(context, cwd, opts) do
    source = Keyword.fetch!(opts, :source)
    mtime = Keyword.get(opts, :mtime, System.os_time(:second))
    id = Keyword.get(opts, :id, HalC2.Environment.uuid4())
    n = System.unique_integer([:positive])

    {path, records} =
      case source do
        "claude" ->
          records =
            Keyword.get_lazy(opts, :records, fn ->
              if opts[:messages] == 0,
                do: [],
                else: [
                  claude_record("user", "Fix the login bug"),
                  claude_record("assistant", "Fixed it.")
                ]
            end)

          head = %{"type" => "system", "cwd" => cwd, "sessionId" => id}

          home = opts[:home] || Path.join(context.agent_home, ".claude")
          # In any other folder the MC takes it for a session of a project that moved.
          folder = opts[:folder] || HalC2.PortableSessions.claude_folder(cwd)
          file = Path.join([home, "projects", folder, "#{id || "none-#{n}"}.jsonl"])

          {file, [head | records]}

        "codex" ->
          records =
            Keyword.get_lazy(opts, :records, fn ->
              if opts[:messages] == 0,
                do: [],
                else: [
                  %{
                    "type" => "event_msg",
                    "payload" => %{"type" => "user_message", "message" => "Fix the login bug"}
                  },
                  codex_item("assistant", "Fixed it.")
                ]
            end)

          source = if opts[:child], do: %{"subagent" => %{"thread_spawn" => %{}}}, else: "cli"
          late = opts[:late_cwd]

          meta = %{
            "type" => "session_meta",
            "payload" =>
              Map.reject(
                %{"id" => id, "cwd" => if(late, do: nil, else: cwd), "source" => source},
                &is_nil(elem(&1, 1))
              )
          }

          model = %{
            "type" => "turn_context",
            "payload" =>
              Map.reject(
                %{"model" => opts[:model] || "gpt-5.4", "cwd" => if(late, do: cwd)},
                &is_nil(elem(&1, 1))
              )
          }

          # Codex names the file after the time and the thread's id.
          name =
            if opts[:rollout],
              do: "rollout-2026-09-20T10-00-00-#{opts[:rollout]}.jsonl",
              else: "rollout-#{n}.jsonl"

          file = Path.join([context.agent_home, ".codex/sessions/2026/09/20", name])

          # A late folder is named after the history, in the last record.
          {file, if(late, do: [meta | records] ++ [model], else: [meta, model | records])}
      end

    File.mkdir_p!(Path.dirname(path))
    # A binary record is written as it is, to make a damaged line.
    File.write!(
      path,
      Enum.map(records, &(if(is_binary(&1), do: &1, else: JSON.encode!(&1)) <> "\n"))
    )

    File.touch!(path, mtime)
    id
  end

  defp claude_record(role, text, timestamp \\ DateTime.utc_now() |> DateTime.to_iso8601()) do
    %{
      "type" => role,
      "timestamp" => timestamp,
      "message" => %{"role" => role, "content" => text}
    }
  end

  # A prompt as Codex records what the user typed.
  defp typed(text),
    do: %{"type" => "event_msg", "payload" => %{"type" => "user_message", "message" => text}}

  # Writes one rollout of the Codex session `session` with its own id `own`, building on
  # `base` (a `history_base`, or nil), and returns its path and the bytes up to the end
  # of its `kept` records, which a rewind replacing it keeps. `undone` follows them.
  defp rollout(context, cwd, {session, own, base}, kept, undone, mtime) do
    payload = %{"id" => session, "cwd" => cwd, "source" => "cli"}
    payload = if base, do: Map.put(payload, "history_base", base), else: payload

    head = [
      %{"type" => "session_meta", "payload" => payload},
      %{"type" => "turn_context", "payload" => %{"model" => "gpt-5.4"}}
    ]

    lines = fn records -> Enum.map(records, &(JSON.encode!(&1) <> "\n")) end
    name = if own == session, do: session, else: "#{session}_#{own}"
    folder = Path.join(context.agent_home, ".codex/sessions/2026/09/20")
    path = Path.join(mkdir(folder), "rollout-2026-09-20T10-00-00-#{name}.jsonl")
    keep = lines.(head ++ kept)
    File.write!(path, [keep | lines.(undone)])
    File.touch!(path, mtime)
    {path, IO.iodata_length(keep)}
  end

  # The paths `on_read` reported read, in order, as `{:rollout_read, path}`.
  defp rollout_reads do
    receive do
      {:rollout_read, path} -> [path | rollout_reads()]
    after
      0 -> []
    end
  end

  defp codex_item(role, text) do
    type = if role == "user", do: "input_text", else: "output_text"

    %{
      "type" => "response_item",
      "payload" => %{
        "type" => "message",
        "role" => role,
        "content" => [%{"type" => type, "text" => text}]
      }
    }
  end
end
