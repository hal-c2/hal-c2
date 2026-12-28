defmodule HalC2.AgentSessionsTest do
  use ExUnit.Case, async: false

  alias HalC2.{AgentSessions, StreamState}
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @claude_session "0b8f5c1e-4a7d-4c2b-9e1f-2d3c4b5a6f70"

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, Path.join(dir, "hal_c2_home"))
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)

    app = Path.join([dir, "work", "app"])
    File.mkdir_p!(Path.join(app, ".git"))

    File.write!(Path.join([app, ".git", "config"]), """
    [core]
    \tbare = false
    [remote "origin"]
    \turl = git@github.com:Acme/App.git
    """)

    claude = Path.join(dir, "claude")
    codex = Path.join(dir, "codex")
    put_env("CLAUDE_CONFIG_DIR", claude)
    put_env("CODEX_HOME", codex)

    jsonl(Path.join([claude, "projects", "-work-app", "#{@claude_session}.jsonl"]), [
      %{
        "type" => "user",
        "cwd" => app,
        "sessionId" => @claude_session,
        "timestamp" => "2026-09-20T10:00:00.000Z",
        "message" => %{"role" => "user", "content" => "Fix the login bug\nplease"}
      },
      # A huge tool result line is skipped without being decoded.
      String.duplicate("x", 5 * 1024 * 1024),
      %{"type" => "assistant", "isSidechain" => true, "message" => %{"content" => "ignored"}},
      %{
        "type" => "user",
        "message" => %{"content" => [%{"type" => "tool_result", "content" => "output"}]}
      },
      %{
        "type" => "assistant",
        "timestamp" => "2026-09-20T10:01:00.000Z",
        "message" => %{
          "model" => "claude-x",
          "content" => [%{"type" => "text", "text" => "Fixed."}]
        }
      }
    ])

    # Last active three days ago.
    File.touch!(
      Path.join([claude, "projects", "-work-app", "#{@claude_session}.jsonl"]),
      System.os_time(:second) - 3 * 86_400
    )

    jsonl(Path.join([codex, "sessions", "2026", "09", "20", "rollout-2026-09-20-a.jsonl"]), [
      %{"type" => "session_meta", "payload" => %{"id" => "codex-s1", "cwd" => app}},
      %{"type" => "turn_context", "payload" => %{"model" => "gpt-x"}},
      %{
        "type" => "response_item",
        "payload" => %{
          "type" => "message",
          "role" => "user",
          "content" => [%{"type" => "input_text", "text" => "<setup>\nAdd tests"}]
        }
      },
      %{
        "type" => "event_msg",
        "payload" => %{"type" => "user_message", "message" => "Add tests"}
      },
      %{
        "type" => "response_item",
        "payload" => %{
          "type" => "message",
          "role" => "assistant",
          "content" => [%{"type" => "output_text", "text" => "Added."}]
        }
      }
    ])

    # A session in a directory that is gone is not a candidate.
    jsonl(Path.join([codex, "sessions", "2026", "09", "19", "rollout-2026-09-19-b.jsonl"]), [
      %{"type" => "session_meta", "payload" => %{"id" => "codex-s2", "cwd" => "/nope/gone"}}
    ])

    %{app: app}
  end

  test "a scan finds the project both agents ran in, with its GitHub identity", %{app: app} do
    assert {:ok, %{"candidates" => [candidate]}} = AgentSessions.scan()

    assert %{
             "path" => ^app,
             "title" => "app",
             "threadCount" => 2,
             "alreadyImported" => false,
             "git" => %{"remoteKey" => "github.com/acme/app", "repository" => "Acme/App"}
           } = candidate

    assert Enum.sort(candidate["sources"]) == ["claudeAgent", "codex"]
  end

  test "importing a project turns its sessions into resumable threads", %{app: app} do
    :ok = HalC2.Shell.subscribe(self())

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "p1",
        "workspaceRoot" => app
      })

    assert_receive {:hal_c2_shell, {:rows, _, [{"p1", _}]}}, HalC2.Test.Wait.ms()

    assert {:ok, %{"candidates" => [%{"alreadyImported" => true, "projectId" => "p1"}]}} =
             AgentSessions.scan()

    assert {:ok, %{"importedCount" => 2, "skippedCount" => 0}} =
             AgentSessions.import_project(%{"projectId" => "p1", "expectedWorkspaceRoot" => app})

    # These sessions already belong to p1, so they stay there when a second project
    # on the same folder imports. `project.create` refuses a folder another project
    # owns, so p2 is stored as data, as a database imported from an earlier install can hold.
    at = HalC2.Orchestration.Entities.now()

    p2 = %{
      "id" => "p2",
      "title" => "app",
      "workspaceRoot" => app,
      "scripts" => [],
      "createdAt" => at,
      "updatedAt" => at,
      "deletedAt" => nil
    }

    {:ok, _} =
      HalC2.Streams.commit("p2", :project, [{"project", "p2", HalC2.Patch.diff(nil, p2)}])

    assert {:ok, %{"importedCount" => 0, "skippedCount" => 2}} =
             AgentSessions.import_project(%{"projectId" => "p2"})

    # The row sorts by the session's last activity, not the import.
    assert {"thread", %{"updatedAt" => updated}} =
             HalC2.Projection.rebuild("import:claudeAgent:#{@claude_session}")

    assert String.starts_with?(updated, Date.to_iso8601(Date.add(Date.utc_today(), -3)))

    claude = thread("import:claudeAgent:#{@claude_session}")

    assert %{"title" => "Fix the login bug", "projectId" => "p1", "activeProviderThreadId" => nil} =
             thread_entity(claude)

    assert texts(claude) == [{"user", "Fix the login bug\nplease"}, {"assistant", "Fixed."}]

    assert [%{"nativeThreadRef" => %{"nativeId" => @claude_session}}] =
             StreamState.list(claude, "provider-thread")

    # The prompt the user typed, not the response item wrapping it in setup text.
    codex = thread("import:codex:codex-s1")
    assert texts(codex) == [{"user", "Add tests"}, {"assistant", "Added."}]
    assert %{"modelSelection" => %{"model" => "gpt-x"}} = thread_entity(codex)
    assert %{"modelSelection" => %{"model" => "claude-x"}} = thread_entity(claude)

    # Importing again finds the threads already there, and creates none.
    assert {:ok, %{"importedCount" => 2, "createdCount" => 0, "skippedCount" => 0}} =
             AgentSessions.import_project(%{"projectId" => "p1"})

    assert {:error, %{"_tag" => "AgentSessionImportProjectChangedError"}} =
             AgentSessions.import_project(%{"projectId" => "p1", "expectedWorkspaceRoot" => "/x"})

    assert {:error, %{"_tag" => "AgentSessionImportProjectNotFoundError"}} =
             AgentSessions.import_project(%{"projectId" => "p9"})
  end

  describe "a Claude session that names no model" do
    setup %{app: app, tmp_dir: dir} do
      claude = Path.join(dir, "fake-claude")
      File.write!(claude, "#!/bin/sh\necho '2.1.353 (Claude Code)'\n")
      File.chmod!(claude, 0o755)
      World.put_app_env(:claude_command, [claude])
      World.reset_provider_caches()
      on_exit(&World.reset_provider_caches/0)
      on_exit(&HalC2.ModelManifest.forget/0)
      start_supervised!(HalC2.Settings)

      # Claude Code's own local error is no model's answer.
      jsonl(Path.join([dir, "claude", "projects", "-work-app", "#{@claude_session}.jsonl"]), [
        %{
          "type" => "user",
          "cwd" => app,
          "sessionId" => @claude_session,
          "timestamp" => "2026-09-20T10:00:00.000Z",
          "message" => %{"role" => "user", "content" => "Fix the login bug"}
        },
        %{
          "type" => "assistant",
          "timestamp" => "2026-09-20T10:01:00.000Z",
          "message" => %{
            "model" => "<synthetic>",
            "content" => [%{"type" => "text", "text" => "API Error"}]
          }
        }
      ])

      :ok
    end

    for {what, change, model} <- [
          {"is older than the default", quote(do: & &1), "claude-opus-5-5"},
          {"has no catalog", quote(do: fn _claude -> nil end), "opus"},
          {"has a catalog with no default", quote(do: &Map.delete(&1, "defaults")),
           "claude-opus-5-5"}
        ] do
      test "is imported on one its Claude can run when that #{what}", %{app: app} do
        bundled = HalC2.ModelManifest.bundled()
        changed = update_in(bundled, ["providers", "claudeAgent"], unquote(change))
        World.put_app_env(:model_manifest_bundled, changed)
        HalC2.ModelManifest.forget()

        create = %{"type" => "project.create", "projectId" => "p1", "workspaceRoot" => app}
        {:ok, _} = HalC2.Projects.mutate(create)
        {:ok, _} = AgentSessions.import_project(%{"projectId" => "p1"})

        assert %{"modelSelection" => %{"model" => unquote(model)}} =
                 thread_entity(thread("import:claudeAgent:#{@claude_session}"))
      end
    end
  end

  test "a home and Downloads behind links are still left out of a scan", %{tmp_dir: dir, app: app} do
    me = Path.join([dir, "disk", "me"])
    downloads = Path.join([dir, "disk", "downloads"])
    home = Path.join(dir, "home")
    for path <- [me, downloads], do: File.mkdir_p!(path)
    File.ln_s!(me, home)
    File.ln_s!(downloads, Path.join(home, "Downloads"))
    Application.put_env(:hal_c2, :agent_sessions_home, home)
    on_exit(fn -> Application.delete_env(:hal_c2, :agent_sessions_home) end)

    for folder <- ["", "Downloads/unpacked", "Documents/Codex/one", ".hal-c2/old", ".t3/old"] do
      cwd = if folder == "", do: home, else: Path.join(home, folder)
      File.mkdir_p!(cwd)
      codex_session(dir, cwd)
    end

    assert {:ok, %{"candidates" => [%{"path" => ^app}]}} = AgentSessions.scan()
  end

  # Regression (#3231): a scratch Codex chat whose home's database Codex holds locked
  # could not be placed, and was neither counted skipped nor marked truncated.
  test "a scratch Codex chat whose state database is locked is skipped, and placed once it is free",
       %{tmp_dir: dir, app: app} do
    home = Path.join(dir, "home")
    Application.put_env(:hal_c2, :agent_sessions_home, home)
    on_exit(fn -> Application.delete_env(:hal_c2, :agent_sessions_home) end)
    scratch = Path.join([home, "Documents", "Codex", "chat"])
    File.mkdir_p!(scratch)
    prompted_codex_session(dir, scratch, "codex-scratch", System.os_time(:second) - 60)

    db = codex_projects(dir, %{"codex-scratch" => app})
    on_exit(fn -> Exqlite.Sqlite3.close(db) end)
    project("p1", app)

    :ok = Exqlite.Sqlite3.execute(db, "BEGIN EXCLUSIVE")

    assert {:ok, %{"truncated" => true}} = AgentSessions.scan()

    assert {:ok, %{"importedCount" => 2, "skippedCount" => 1}} =
             AgentSessions.import_project(%{"projectId" => "p1"})

    :ok = Exqlite.Sqlite3.execute(db, "ROLLBACK")

    assert {:ok, %{"candidates" => [%{"path" => ^app, "threadCount" => 3}]} = scan} =
             AgentSessions.scan()

    refute Map.has_key?(scan, "truncated")

    assert {:ok, %{"importedCount" => 3, "createdCount" => 1, "skippedCount" => 0}} =
             AgentSessions.import_project(%{"projectId" => "p1"})
  end

  # Regression (#3231): a project made at a linked worktree dropped its own sessions,
  # as they were counted toward the main checkout it is a worktree of.
  test "a project at a linked worktree imports the sessions that ran there", %{
    tmp_dir: dir,
    app: app
  } do
    linked = linked_worktree(dir, app, "feat")
    prompted_codex_session(dir, linked, "linked-s", System.os_time(:second) - 60)
    project("p1", linked)

    assert {:ok, %{"importedCount" => 1, "createdCount" => 1, "skippedCount" => 0}} =
             AgentSessions.import_project(%{"projectId" => "p1"})

    assert %{"projectId" => "p1", "worktreePath" => nil} =
             thread_entity(thread("import:codex:linked-s"))

    assert {:ok, %{"candidates" => candidates}} = AgentSessions.scan()

    assert [
             %{"path" => ^app, "alreadyImported" => false, "threadCount" => 2},
             %{"path" => ^linked, "alreadyImported" => true, "projectId" => "p1"}
           ] = Enum.sort_by(candidates, & &1["path"])
  end

  # hal-c2#3971
  test "the sessions of a worktree of a checkout whose name ends in a space are that checkout's",
       %{tmp_dir: dir, app: app} do
    spaced = app <> " "
    File.mkdir_p!(Path.join(spaced, ".git"))
    linked = linked_worktree(dir, spaced, "feat ")
    prompted_codex_session(dir, linked, "spaced-s", System.os_time(:second) - 60)
    project("p1", spaced)

    assert {:ok, %{"importedCount" => 1, "createdCount" => 1}} =
             AgentSessions.import_project(%{"projectId" => "p1"})

    assert %{"projectId" => "p1", "worktreePath" => ^linked} =
             thread_entity(thread("import:codex:spaced-s"))
  end

  test "a worktree whose git file ends its line as Windows does is its checkout's", %{
    tmp_dir: dir,
    app: app
  } do
    linked = linked_worktree(dir, app, "crlf")
    File.write!(Path.join(app, ".git/worktrees/crlf/commondir"), "../..\r\n")
    prompted_codex_session(dir, linked, "crlf-s", System.os_time(:second) - 60)

    assert {:ok, %{"candidates" => candidates}} = AgentSessions.scan()
    assert [%{"path" => ^app, "threadCount" => 3}] = candidates
  end

  # hal-c2#3971
  test "a checkout's repository is read from a git folder whose name ends in a space", %{
    tmp_dir: dir
  } do
    tree = Path.join(dir, "split")
    store = Path.join(dir, "store ")
    for folder <- [tree, store, String.trim(store)], do: File.mkdir_p!(folder)
    File.write!(Path.join(tree, ".git"), "gitdir: #{store}\n")
    File.write!(Path.join(store, "config"), ~s([remote "origin"]\n\turl = https://a.b/me/own\n))

    dir
    |> Path.join("store/config")
    |> File.write!(~s([remote "origin"]\n\turl = https://a.b/not/ours\n))

    codex_session(dir, tree)
    assert {:ok, %{"candidates" => candidates}} = AgentSessions.scan()

    assert %{"git" => %{"remoteKey" => "a.b/me/own"}} =
             Enum.find(candidates, &(&1["path"] == tree))
  end

  # Regression (#3231): a scratch Codex chat that Codex moved into a linked worktree of
  # a project's checkout was offered under the project and then skipped by its import.
  test "a scratch Codex chat moved into a linked worktree is imported into that worktree",
       %{tmp_dir: dir, app: app} do
    home = Path.join(dir, "home")
    Application.put_env(:hal_c2, :agent_sessions_home, home)
    on_exit(fn -> Application.delete_env(:hal_c2, :agent_sessions_home) end)
    linked = linked_worktree(dir, app, "feat")
    scratch = Path.join([home, "Documents", "Codex", "chat"])
    File.mkdir_p!(scratch)
    prompted_codex_session(dir, scratch, "moved-s", System.os_time(:second) - 60)
    dir |> codex_projects(%{"moved-s" => linked}) |> Exqlite.Sqlite3.close()
    project("p1", app)

    assert {:ok, %{"importedCount" => 3, "createdCount" => 3, "skippedCount" => 0}} =
             AgentSessions.import_project(%{"projectId" => "p1"})

    assert %{"projectId" => "p1", "worktreePath" => ^linked, "branch" => "feat"} =
             thread_entity(thread("import:codex:moved-s"))
  end

  test "a left-out folder that links to home or above it leaves out no project", %{
    tmp_dir: dir,
    app: app
  } do
    home = Path.join([dir, "disk", "me"])
    project = Path.join([home, "work", "app"])
    File.mkdir_p!(project)
    for cwd <- [home, project], do: codex_session(dir, cwd)
    Application.put_env(:hal_c2, :agent_sessions_home, home)
    on_exit(fn -> Application.delete_env(:hal_c2, :agent_sessions_home) end)

    for {folder, target} <- [{"Downloads", home}, {".t3", Path.dirname(home)}] do
      link = Path.join(home, folder)
      File.ln_s!(target, link)

      assert {:ok, %{"candidates" => candidates}} = AgentSessions.scan()
      assert Enum.sort(Enum.map(candidates, & &1["path"])) == Enum.sort([app, project])

      File.rm!(link)
    end
  end

  test "a relative folder in a transcript is not read against the MC's own", %{
    tmp_dir: dir,
    app: app
  } do
    target = Path.join([dir, "work", "relative"])
    File.mkdir_p!(target)
    cwd = Path.relative_to(target, File.cwd!(), force: true)
    assert Path.type(cwd) == :relative and File.dir?(cwd)
    codex_session(dir, cwd)

    assert {:ok, %{"candidates" => [%{"path" => ^app}]}} = AgentSessions.scan()
  end

  test "git config remotes in their quoted, dotted, and fallback forms" do
    assert AgentSessions.origin_url(~s([remote "upstream"]\n url = https://a/b.git\n)) ==
             "https://a/b.git"

    assert AgentSessions.origin_url(
             ~s([remote.Origin]\n url = "ssh://git@host/x/y" # note\n[remote "b"]\nurl = z\n)
           ) == "ssh://git@host/x/y"

    assert AgentSessions.remote_key("https://GitHub.com/Acme/App.git/") == "github.com/acme/app"

    assert AgentSessions.remote_key("git@ssh.dev.azure.com:v3/org/proj/repo") ==
             "dev.azure.com/org/proj/_git/repo"
  end

  test "a remote on its section's header line, and a bare flag continued onto the next line" do
    config = ~s([remote "origin"] url = git@github.com:a/b.git\n[remote "up"]\n url = x\n)
    assert AgentSessions.origin_url(config) == "git@github.com:a/b.git"

    assert AgentSessions.bare?("[core]\n\tbare = true\n")
    assert AgentSessions.bare?("[core]\n\tbare = \\\n\ttrue")
    refute AgentSessions.bare?("[core]\n\tbare = false\n")
    refute AgentSessions.bare?("[other]\n\tbare = true\n")
  end

  test "a git config that is not a regular file is not opened", %{app: app} do
    config = Path.join([app, ".git", "config"])
    File.rm!(config)
    {_, 0} = System.cmd("mkfifo", [config])

    assert {:ok, %{"candidates" => [%{"git" => %{"remoteKey" => nil}}]}} = AgentSessions.scan()
  end

  test "a source's header reads share one byte budget, and running out truncates the scan" do
    Application.put_env(:hal_c2, :agent_sessions_scan_source_bytes, 64)
    on_exit(fn -> Application.delete_env(:hal_c2, :agent_sessions_scan_source_bytes) end)

    assert {:ok, %{"candidates" => [], "truncated" => true}} = AgentSessions.scan()
  end

  # A header read stuck in the kernel (a stalled network disk) or one that crashes
  # costs that transcript only: the scan returns the rest within the read timeout.
  @tag timeout: 30_000
  test "a header read that crashes or hangs is dropped and the scan still returns the rest",
       %{tmp_dir: dir, app: app} do
    crash = codex_session(dir, Path.join([dir, "work", "crash"]))
    hang = codex_session(dir, Path.join([dir, "work", "hang"]))

    Application.put_env(:hal_c2, :agent_sessions_header_timeout, 500)

    Application.put_env(:hal_c2, :agent_sessions_before_header, fn
      ^crash -> raise "header read crashed"
      ^hang -> receive do: (:never -> :ok)
      _path -> :ok
    end)

    on_exit(fn ->
      Application.delete_env(:hal_c2, :agent_sessions_header_timeout)
      Application.delete_env(:hal_c2, :agent_sessions_before_header)
    end)

    {result, log} = ExUnit.CaptureLog.with_log(fn -> AgentSessions.scan() end)

    assert {:ok, %{"candidates" => [%{"path" => ^app, "threadCount" => 2}], "truncated" => true}} =
             result

    assert log =~ "agent session header unreadable: #{crash}"
    assert log =~ "agent session header unreadable: #{hang}: :timeout"
  end

  # The index is read under the import lock, so one past a transcript's budgets
  # names nothing rather than being read whole.
  for {budget, env, value, index} <- [
        {"records", :agent_sessions_max_records, 6, {:names, 7}},
        {"bytes", :agent_sessions_max_import_bytes, 4_096, {:padding, 5_000}}
      ] do
    test "Codex's saved-name index past a transcript's #{budget} budget names nothing", %{
      app: app
    } do
      Application.put_env(:hal_c2, unquote(env), unquote(value))
      on_exit(fn -> Application.delete_env(:hal_c2, unquote(env)) end)

      name = &(JSON.encode!(%{"id" => "codex-s1", "thread_name" => &1}) <> "\n")

      lines =
        case unquote(Macro.escape(index)) do
          {:names, n} -> Enum.map_join(1..n, "", &name.("Saved #{&1}"))
          {:padding, n} -> name.("Saved") <> String.duplicate("x", n) <> "\n"
        end

      File.write!(Path.join(System.get_env("CODEX_HOME"), "session_index.jsonl"), lines)

      {:ok, _} =
        HalC2.Projects.mutate(%{
          "type" => "project.create",
          "projectId" => "p1",
          "workspaceRoot" => app
        })

      assert {:ok, _} = AgentSessions.import_project(%{"projectId" => "p1"})
      assert %{"title" => "Add tests"} = thread_entity(thread("import:codex:codex-s1"))
    end
  end

  # Imports made before the MC kept the record that certifies them are checked again
  # with the slots new sessions leave, so a hundred of them never push one out.
  test "uncertified import threads do not take a new session's place in an import", %{
    tmp_dir: dir,
    app: app
  } do
    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "p1",
        "workspaceRoot" => app
      })

    now = System.os_time(:second)
    legacy = for n <- 1..101, do: prompted_codex_session(dir, app, "legacy-#{n}", now - 3_600 - n)

    # Two runs: one reads at most a hundred transcripts. A thread whose sidebar row
    # trails its write is read again, so each run's rows go in before the next.
    ids = [
      "import:claudeAgent:#{@claude_session}"
      | for(id <- ["codex-s1" | legacy], do: "import:codex:#{id}")
    ]

    assert {:ok, %{"importedCount" => 100, "createdCount" => 100}} =
             AgentSessions.import_project(%{"projectId" => "p1"})

    flush_imports(ids)

    assert {:ok, %{"importedCount" => 103, "createdCount" => 3}} =
             AgentSessions.import_project(%{"projectId" => "p1"})

    flush_imports(ids)

    for id <- legacy do
      thread_id = "import:codex:#{id}"
      pt_id = HalC2.Orchestration.Entities.provider_thread_id("codex", thread_id)
      current = HalC2.Streams.get(thread_id, "provider-thread", pt_id)

      {:ok, _} =
        HalC2.Streams.commit(thread_id, :thread, [
          {"provider-thread", pt_id,
           HalC2.Patch.diff(current, Map.delete(current, "importedTranscript"))}
        ])

      :ok = HalC2.Streams.flush_shell(thread_id)
    end

    # Older than every legacy session, so it is last in the newest-first order.
    fresh = prompted_codex_session(dir, app, "fresh", now - 5 * 86_400)

    # The two certified setup sessions, the new one (the only one created), and the 99
    # checks the rest of the run's slots hold; the two checks past them count skipped.
    assert {:ok, %{"importedCount" => 102, "createdCount" => 1, "skippedCount" => 2}} =
             AgentSessions.import_project(%{"projectId" => "p1"})

    assert texts(thread("import:codex:#{fresh}")) == [{"user", "Task fresh"}]

    # The next run checks the rest, creating nothing.
    assert {:ok, %{"importedCount" => 104, "createdCount" => 0, "skippedCount" => 0}} =
             AgentSessions.import_project(%{"projectId" => "p1"})
  end

  test "a backslash ending a git config comment does not continue it" do
    for line <- ["# ours \\", "; ours \\", "\tpushurl = https://a/push.git # ours \\"],
        eol <- ["\n", "\r\n"] do
      config =
        Enum.join(
          [
            ~s([remote "up"]),
            "\turl = https://a/up.git",
            line,
            ~s([remote "origin"]),
            "\turl = https://a/origin.git",
            ""
          ],
          eol
        )

      assert AgentSessions.origin_url(config) == "https://a/origin.git", inspect(config)
    end
  end

  test "a Codex title skips a leading page-context block, not markup the user wrote", %{
    tmp_dir: dir,
    app: app
  } do
    page = ~s(<external_codex_apps_open_page>{"page_id":null}</external_codex_apps_open_page>)

    cases = [
      {"page-1", page <> "\nFix the import titles", "Fix the import titles"},
      {"page-2", "Explain <external_codex_apps_open_page> in this transcript", nil},
      {"page-3", "<external_codex_apps_open_page>Keep this incomplete example", nil}
    ]

    for {id, prompt, _title} <- cases do
      path = Path.join([dir, "codex", "sessions", "2026", "09", "24", "rollout-#{id}.jsonl"])

      jsonl(path, [
        %{"type" => "session_meta", "payload" => %{"id" => id, "cwd" => app}},
        typed(prompt)
      ])
    end

    project("p1", app)
    assert {:ok, _} = AgentSessions.import_project(%{"projectId" => "p1"})

    for {id, prompt, title} <- cases do
      state = thread("import:codex:#{id}")
      assert thread_entity(state)["title"] == (title || prompt)
      # The message keeps what the user's text held.
      assert texts(state) == [{"user", prompt}]
    end
  end

  test "a Codex session whose first prompt is only a page-context block takes its title from the next",
       %{tmp_dir: dir, app: app} do
    page = ~s(<external_codex_apps_open_page>{"page_id":null}</external_codex_apps_open_page>)
    path = Path.join([dir, "codex", "sessions", "2026", "09", "24", "rollout-page-only.jsonl"])

    jsonl(path, [
      %{"type" => "session_meta", "payload" => %{"id" => "page-only", "cwd" => app}},
      typed(page),
      typed("Fix the import titles")
    ])

    project("p1", app)
    assert {:ok, _} = AgentSessions.import_project(%{"projectId" => "p1"})

    state = thread("import:codex:page-only")
    assert thread_entity(state)["title"] == "Fix the import titles"
    assert texts(state) == [{"user", page}, {"user", "Fix the import titles"}]
  end

  describe "a rewound Codex session" do
    test "is imported with the history each rollout builds on", %{tmp_dir: dir, app: app} do
      {session, _paths, _offsets} = rewound_codex(dir, app)
      # Its three rollouts are one thread, beside the Claude and the other Codex session.
      assert_scanned_threads(app, 3)
      project("p1", app)
      assert {:ok, _} = AgentSessions.import_project(%{"projectId" => "p1"})

      assert sorted_texts(thread("import:codex:#{session}")) ==
               for(k <- 0..2, text <- ["Prompt #{k}", "Reply #{k}"], do: text)
    end

    # The newest rollout's own bytes count first; the chain gets what is left, whole or not at all.
    test "past the import's bytes, is the newest rollout alone", %{tmp_dir: dir, app: app} do
      {session, [newest | _], [_, second, first]} = rewound_codex(dir, app)
      total = File.stat!(newest).size + second + first - 1
      Application.put_env(:hal_c2, :agent_sessions_max_import_total_bytes, total)
      on_exit(fn -> Application.delete_env(:hal_c2, :agent_sessions_max_import_total_bytes) end)

      assert_scanned_threads(app, 3)
      project("p1", app)
      assert {:ok, _} = AgentSessions.import_project(%{"projectId" => "p1"})
      assert sorted_texts(thread("import:codex:#{session}")) == ["Prompt 2", "Reply 2"]
    end

    test "whose rollouts build on each other in a loop is the newest rollout alone", %{
      tmp_dir: dir,
      app: app
    } do
      {session, paths, _offsets} = rewound_codex(dir, app, cycle: true)
      assert_scanned_threads(app, 3)
      test = self()
      id = "rewind-cycle-#{inspect(test)}"
      handler = fn _event, _measurements, %{path: path}, _ -> send(test, {:read, path}) end
      :ok = :telemetry.attach(id, [:hal_c2, :agent_sessions, :read], handler, nil)
      on_exit(fn -> :telemetry.detach(id) end)

      project("p1", app)
      assert {:ok, _} = AgentSessions.import_project(%{"projectId" => "p1"})
      assert sorted_texts(thread("import:codex:#{session}")) == ["Prompt 2", "Reply 2"]

      # The loop is seen when it comes back round, not run until the budget stops it.
      for path <- paths, do: assert_received({:read, ^path})
      for path <- paths, do: refute_received({:read, ^path})
    end

    # Rollouts written within one second have the same time, and the older one's file
    # name sorts first: the head is the rollout none of the others builds on.
    test "whose rollouts were written in one second imports from the newest", %{
      tmp_dir: dir,
      app: app
    } do
      {session, _paths, _offsets} = rewound_codex(dir, app, same_second: true)
      project("p1", app)
      assert {:ok, _} = AgentSessions.import_project(%{"projectId" => "p1"})

      assert sorted_texts(thread("import:codex:#{session}")) ==
               for(k <- 0..2, text <- ["Prompt #{k}", "Reply #{k}"], do: text)
    end

    # The history a rollout inherits must be its session's, from where it ran: one a
    # link names in another folder or of another session would not be imported here.
    for {what, opts} <- [
          {"ran in another folder", cwds: %{0 => "/elsewhere/app"}},
          {"is of another session", sessions: %{1 => "019f0000-0000-7000-8000-0000000000ff"}}
        ] do
      test "whose earlier rollout #{what} is the newest rollout alone", %{tmp_dir: dir, app: app} do
        {session, _paths, _offsets} = rewound_codex(dir, app, unquote(Macro.escape(opts)))
        project("p1", app)
        assert {:ok, _} = AgentSessions.import_project(%{"projectId" => "p1"})
        assert sorted_texts(thread("import:codex:#{session}")) == ["Prompt 2", "Reply 2"]
      end
    end

    # A rollout whose reads stall in the kernel (a stalled network disk) is dropped from
    # the header reads, and is a broken link when a newer rollout builds on it: the
    # import returns within the read timeout instead of holding the import lock.
    @tag timeout: 30_000
    test "whose earlier rollout's reads stall is the newest rollout alone", %{
      tmp_dir: dir,
      app: app
    } do
      {session, [_newest, stalled, _first], _offsets} = rewound_codex(dir, app)
      Application.put_env(:hal_c2, :agent_sessions_header_timeout, 500)

      Application.put_env(:hal_c2, :agent_sessions_before_header, fn
        ^stalled -> receive do: (:never -> :ok)
        _path -> :ok
      end)

      id = "rewind-stall-#{inspect(self())}"

      stall = fn _event, _measurements, %{path: path}, _ ->
        if path == stalled, do: receive(do: (:never -> :ok))
      end

      :ok = :telemetry.attach(id, [:hal_c2, :agent_sessions, :read], stall, nil)

      on_exit(fn ->
        :telemetry.detach(id)
        Application.delete_env(:hal_c2, :agent_sessions_header_timeout)
        Application.delete_env(:hal_c2, :agent_sessions_before_header)
      end)

      project("p1", app)

      {result, _log} =
        ExUnit.CaptureLog.with_log(fn -> AgentSessions.import_project(%{"projectId" => "p1"}) end)

      assert {:ok, _} = result
      assert sorted_texts(thread("import:codex:#{session}")) == ["Prompt 2", "Reply 2"]
    end

    # Rollouts an older and a newer Codex wrote record prompts differently: each keeps
    # its own, whichever way it recorded them.
    test "whose earlier rollouts record prompts only as response items keeps them", %{
      tmp_dir: dir,
      app: app
    } do
      {session, _paths, _offsets} = rewound_codex(dir, app, untyped: true)
      project("p1", app)
      assert {:ok, _} = AgentSessions.import_project(%{"projectId" => "p1"})
      state = thread("import:codex:#{session}")

      assert sorted_texts(state) ==
               for(k <- 0..2, text <- ["Prompt #{k}", "Reply #{k}"], do: text)

      assert thread_entity(state)["title"] == "Prompt 0"
    end
  end

  describe "a Codex rollout compressed by Codex" do
    @rollout "codex-s1"

    setup %{tmp_dir: dir} do
      %{
        plain:
          Path.join([dir, "codex", "sessions", "2026", "09", "20", "rollout-2026-09-20-a.jsonl"])
      }
    end

    test "after its import is the same thread, still certified", %{app: app, plain: plain} do
      project("p1", app)
      assert {:ok, %{"skippedCount" => 0}} = AgentSessions.import_project(%{"projectId" => "p1"})
      before = thread("import:codex:#{@rollout}")
      compress(plain)

      assert {:ok, %{"importedCount" => 2, "createdCount" => 0, "skippedCount" => 0}} =
               AgentSessions.import_project(%{"projectId" => "p1"})

      state = thread("import:codex:#{@rollout}")
      assert texts(state) == texts(before)
      assert thread_entity(state) == thread_entity(before)
    end

    # Codex writes the compressed file and then removes the plain one.
    test "is one session while both files are there", %{app: app, plain: plain} do
      File.write!(plain <> ".zst", "half written")
      assert_scanned_threads(app, 2)
      project("p1", app)

      assert {:ok, %{"importedCount" => 2, "skippedCount" => 0}} =
               AgentSessions.import_project(%{"projectId" => "p1"})
    end

    # A small file can unpack without end: its reading stops at the limit, and the
    # sessions beside it are still imported.
    test "that unpacks past the limit is skipped", %{app: app, plain: plain} do
      File.write!(plain, String.duplicate(String.duplicate("x", 1023) <> "\n", 4096), [:append])
      compress(plain)
      assert File.stat!(plain <> ".zst").size < 64 * 1024
      limit(:agent_sessions_max_unpacked_bytes, 1024 * 1024)
      project("p1", app)

      assert {:ok, %{"importedCount" => 1, "skippedCount" => 1}} =
               AgentSessions.import_project(%{"projectId" => "p1"})

      refute imported?("import:codex:#{@rollout}")
    end

    test "counts against an import's bytes as what it unpacks to", %{app: app, plain: plain} do
      File.write!(plain, String.duplicate("x", 1024 * 1024) <> "\n", [:append])
      compress(plain)
      # Read before the Claude session: less is left than that one's 5 MiB.
      limit(:agent_sessions_max_import_total_bytes, 6 * 1024 * 1024)
      project("p1", app)

      assert {:ok, %{"importedCount" => 1, "skippedCount" => 1}} =
               AgentSessions.import_project(%{"projectId" => "p1"})

      assert texts(thread("import:codex:#{@rollout}")) != []
    end

    test "that is damaged is left out, the rest imported", %{app: app, plain: plain} do
      File.rm!(plain)
      File.write!(plain <> ".zst", "not zstd at all")
      assert_scanned_threads(app, 1)
      project("p1", app)

      assert {:ok, %{"importedCount" => 1, "skippedCount" => 0}} =
               AgentSessions.import_project(%{"projectId" => "p1"})
    end

    test "is still the history a rewound session builds on", %{tmp_dir: dir, app: app} do
      {session, [_newest | older], _offsets} = rewound_codex(dir, app)
      for path <- older, do: compress(path)
      project("p1", app)
      assert {:ok, _} = AgentSessions.import_project(%{"projectId" => "p1"})

      assert sorted_texts(thread("import:codex:#{session}")) ==
               for(k <- 0..2, text <- ["Prompt #{k}", "Reply #{k}"], do: text)
    end

    test "past the limit is no history for a rewound session", %{tmp_dir: dir, app: app} do
      {session, [_newest | older], [_ | kept]} = rewound_codex(dir, app)
      for path <- older, do: compress(path)
      limit(:agent_sessions_max_unpacked_bytes, Enum.min(kept) - 1)
      project("p1", app)
      assert {:ok, _} = AgentSessions.import_project(%{"projectId" => "p1"})
      assert sorted_texts(thread("import:codex:#{session}")) == ["Prompt 2", "Reply 2"]
    end
  end

  describe "unpacking a compressed transcript" do
    setup %{tmp_dir: dir} do
      plain = Path.join(dir, "rollout.jsonl")
      File.write!(plain, for(k <- 1..40_000, do: ["line ", Integer.to_string(k), "\n"]))
      text = File.read!(plain)
      compress(plain)
      %{packed: plain <> ".zst", text: text, to: Path.join(dir, "unpacked")}
    end

    test "gives back what was compressed, for its owner alone", ctx do
      assert AgentSessions.unpack(ctx.packed, ctx.to) == :ok
      assert File.read!(ctx.to) == ctx.text
      assert Bitwise.band(File.stat!(ctx.to).mode, 0o777) == 0o600
    end

    test "takes one as large as the limit and none larger", ctx do
      limit(:agent_sessions_max_unpacked_bytes, byte_size(ctx.text))
      assert AgentSessions.unpack(ctx.packed, ctx.to) == :ok
      File.rm!(ctx.to)
      limit(:agent_sessions_max_unpacked_bytes, byte_size(ctx.text) - 1)
      assert AgentSessions.unpack(ctx.packed, ctx.to) == {:error, :bytes}
      refute File.exists?(ctx.to)
    end

    test "leaves nothing of a damaged one", ctx do
      whole = File.read!(ctx.packed)
      size = byte_size(whole)
      cut = for left <- [5, 9, div(size, 2), size - 1], do: binary_part(whole, 0, left)

      for damaged <- ["", "not zstd at all", whole <> "more" | cut] do
        File.write!(ctx.packed, damaged)
        assert AgentSessions.unpack(ctx.packed, ctx.to) == {:error, :damaged}
        refute File.exists?(ctx.to)
      end
    end

    test "never writes over a file", ctx do
      File.write!(ctx.to, "kept")
      assert AgentSessions.unpack(ctx.packed, ctx.to) == {:error, :eexist}
      assert File.read!(ctx.to) == "kept"
      assert {:error, :enoent} = AgentSessions.unpack(ctx.packed <> "x", ctx.to <> "x")
    end
  end

  describe "a Pi session" do
    setup %{tmp_dir: dir} do
      sessions = Path.join(dir, "pi")
      put_env("PI_CODING_AGENT_SESSION_DIR", sessions)
      start_supervised!(HalC2.Settings)
      enable_pi(true)
      on_exit(fn -> HalC2.Acp.forget("pi") end)
      %{sessions: sessions}
    end

    test "is imported once Pi is on, from its project's folder or beside it", %{
      app: app,
      sessions: sessions
    } do
      pi_session(Path.join(sessions, "--work-app--"), "one", app, [pi("a", nil, "user", "One")])
      pi_session(sessions, "two", app, [pi("a", nil, "user", "Two")])
      enable_pi(false)
      assert_scanned_threads(app, 2)
      enable_pi(true)
      assert_scanned_threads(app, 4)
      import_all(app, 4)
      assert texts(thread("import:pi:one")) == [{"user", "One"}]

      assert {:ok, %{"importedCount" => 4, "createdCount" => 0}} =
               AgentSessions.import_project(%{"projectId" => "p1"})
    end

    test "is imported once when a second account's folder is a link to the first's", %{
      app: app,
      sessions: sessions
    } do
      pi_session(sessions, "one", app, [pi("a", nil, "user", "One")])
      linked = sessions <> "-linked"
      File.ln_s!(sessions, linked)

      HalC2.Settings.update(
        &Map.put(&1, "providerInstances", %{
          "pi_work" => %{
            "driver" => "pi",
            "enabled" => true,
            "environment" => [%{"name" => "PI_CODING_AGENT_SESSION_DIR", "value" => linked}]
          }
        })
      )

      assert HalC2.PortableSessions.pi_sessions("pi_work") == linked
      on_exit(fn -> HalC2.Acp.forget("pi_work") end)
      assert_scanned_threads(app, 3)
      import_all(app, 3)
      assert imported?("import:pi:one")
      refute imported?("import:pi_work:one")
    end

    test "is resumed by its file and takes its name and model from Pi", %{
      app: app,
      sessions: sessions
    } do
      file =
        pi_session(sessions, "named", app, [
          pi("a", nil, "user", "Fix it"),
          pi("b", "a", "assistant", "Done.", %{"provider" => "acme", "model" => "large"}),
          %{"type" => "session_info", "id" => "c", "parentId" => "b", "name" => "Login"}
        ])

      pi_session(sessions, "plain", app, [pi("a", nil, "user", "Fix it")])
      import_all(app, 4)
      named = thread("import:pi:named")
      assert %{"title" => "Login", "modelSelection" => model} = thread_entity(named)
      assert model == %{"instanceId" => "pi", "model" => "acme/large"}
      assert [%{"nativeThreadRef" => ref}] = StreamState.list(named, "provider-thread")
      assert %{"driver" => "pi", "nativeId" => ^file} = ref

      # Pi's own choice of model, when the session names none.
      assert %{"title" => "Fix it", "modelSelection" => %{"model" => "default"}} =
               thread_entity(thread("import:pi:plain"))
    end

    test "is the branch its last entry is on, however its entries are linked", %{
      app: app,
      sessions: sessions
    } do
      pi_session(sessions, "branched", app, [
        pi("a", nil, "user", "Start"),
        pi("b", "a", "user", "Dropped"),
        pi("c", "a", "user", "Kept")
      ])

      # Pi's first format: a line of entries without ids.
      pi_session(sessions, "first-format", app, [
        Map.drop(pi(nil, nil, "user", "One"), ["id", "parentId"]),
        Map.drop(pi(nil, nil, "assistant", "Two"), ["id", "parentId"])
      ])

      pi_session(sessions, "looping", app, [
        pi("a", "b", "user", "Round"),
        pi("b", "a", "assistant", "and round")
      ])

      import_all(app, 5)
      assert sorted_texts(thread("import:pi:branched")) == ["Start", "Kept"]
      assert sorted_texts(thread("import:pi:first-format")) == ["One", "Two"]
      assert sorted_texts(thread("import:pi:looping")) == ["Round", "and round"]
    end

    test "whose id cannot name a thread, or past the history limit, is skipped", %{
      app: app,
      sessions: sessions
    } do
      pi_session(sessions, "bad", app, [pi("a", nil, "user", "Hi")], "../../bad id")
      long = String.duplicate("x", 2000)
      pi_session(sessions, "long", app, [pi("a", nil, "user", long)])
      limit(:agent_sessions_max_history_bytes, 1000)
      project("p1", app)

      assert {:ok, %{"importedCount" => 2, "skippedCount" => 2}} =
               AgentSessions.import_project(%{"projectId" => "p1"})
    end

    # A rewind here goes on in a fork, a new file, and leaves the one before it.
    test "a thread runs or ran before a rewind is not imported", %{app: app, sessions: sessions} do
      left = pi_session(sessions, "left", app, [pi("a", nil, "user", "Hi")])
      between = pi_session(sessions, "between", app, [pi("a", nil, "user", "Hi")], nil, left)
      runs = pi_session(sessions, "runs", app, [pi("a", nil, "user", "Hi")], nil, between)
      pi_session(sessions, "other", app, [pi("a", nil, "user", "Hi")])
      project("p1", app)
      running_thread("t1", "p1", "pi", runs)

      assert {:ok, %{"createdCount" => 3, "skippedCount" => 0}} =
               AgentSessions.import_project(%{"projectId" => "p1"})

      for id <- ~w(left between runs),
          do: refute(imported?("import:pi:#{id}"), id)

      assert texts(thread("import:pi:other")) == [{"user", "Hi"}]
    end
  end

  describe "a session longer than its thread" do
    test "is imported from Claude however long, saying what it left out", %{app: app} = context do
      claude = Path.join([context.tmp_dir, "claude", "projects", "-work-app"])
      text = &String.pad_trailing("message #{&1} ", 100, "x")

      jsonl(Path.join(claude, "#{@claude_session}.jsonl"), [
        %{"type" => "system", "cwd" => app, "sessionId" => @claude_session}
        | for(
            n <- 1..700,
            do: %{
              "type" => if(rem(n, 2) == 1, do: "user", else: "assistant"),
              "timestamp" => "2026-09-20T10:00:00.000Z",
              "message" => %{"content" => text.(n)}
            }
          )
      ])

      # Room for the 200 messages the thread keeps, no more.
      limit(:agent_sessions_max_history_bytes, 200 * 100)
      import_all(app, 2)
      state = thread("import:claudeAgent:#{@claude_session}")
      assert sorted_texts(state) == for(n <- [1 | Enum.to_list(502..700)], do: text.(n))
      assert notice(state) =~ "500 older messages were left out"
    end

    # As a session does that Claude opened with a word of its own.
    test "holds its first prompt once when a reply comes before it", %{app: app} = context do
      claude = Path.join([context.tmp_dir, "claude", "projects", "-work-app"])
      text = &String.pad_trailing("message #{&1} ", 100, "x")

      jsonl(Path.join(claude, "#{@claude_session}.jsonl"), [
        %{"type" => "system", "cwd" => app, "sessionId" => @claude_session}
        | for(
            n <- 1..200,
            do: %{
              "type" => if(rem(n, 2) == 0, do: "user", else: "assistant"),
              "timestamp" => "2026-09-20T10:00:00.000Z",
              "message" => %{"content" => text.(n)}
            }
          )
      ])

      limit(:agent_sessions_max_history_bytes, 200 * 100)
      import_all(app, 2)
      state = thread("import:claudeAgent:#{@claude_session}")
      assert sorted_texts(state) == for(n <- 1..200, do: text.(n))
      assert notice(state) == nil
    end

    test "is skipped when even the messages it keeps are past the limit", %{app: app} do
      limit(:agent_sessions_max_history_bytes, 25)
      project("p1", app)

      assert {:ok, %{"importedCount" => 0, "skippedCount" => 2}} =
               AgentSessions.import_project(%{"projectId" => "p1"})

      refute imported?("import:claudeAgent:#{@claude_session}")
    end

    # Codex records each prompt twice; the thread shows it once, and so counts it.
    test "counts a Codex prompt once", %{tmp_dir: dir, app: app} do
      for {name, turns} <- [{"fits", 100}, {"over", 101}] do
        path = Path.join([dir, "codex", "sessions", "2026", "09", "24", "rollout-#{name}.jsonl"])
        meta = %{"type" => "session_meta", "payload" => %{"id" => name, "cwd" => app}}

        jsonl(path, [
          meta
          | for(n <- 1..turns, r <- [untyped("P#{n}"), typed("P#{n}"), reply("R#{n}")], do: r)
        ])
      end

      import_all(app, 4)
      assert notice(thread("import:codex:fits")) == nil
      assert length(texts(thread("import:codex:over"))) == 200
      assert notice(thread("import:codex:over")) =~ "2 older messages were left out"
    end

    test "counts messages that are all alike", %{tmp_dir: dir, app: app} do
      # In "many" the first prompt is not among the latest messages, all like it.
      for {name, count} <- [{"alike", 2}, {"many", 202}] do
        path = Path.join([dir, "codex", "sessions", "2026", "09", "24", "rollout-#{name}.jsonl"])
        meta = %{"type" => "session_meta", "payload" => %{"id" => name, "cwd" => app}}
        jsonl(path, [meta | List.duplicate(typed("go"), count)])
      end

      import_all(app, 4)
      assert notice(thread("import:codex:alike")) == nil
      assert notice(thread("import:codex:many")) =~ "2 older messages were left out"
    end
  end

  test "a session a thread made here runs is not imported", %{app: app} do
    project("p1", app)
    running_thread("t1", "p1", "claudeAgent", @claude_session)

    assert {:ok, %{"createdCount" => 1}} =
             AgentSessions.import_project(%{"projectId" => "p1"})

    refute imported?("import:claudeAgent:#{@claude_session}")
  end

  # As a user leaves them who keeps some of an agent's sessions elsewhere.
  for what <- ["file", "folder"] do
    test "a transcript behind a linked #{what} in the sessions folder is read",
         %{tmp_dir: dir, app: app} do
      outside = Path.join([dir, "outside", "rollout-elsewhere.jsonl"])
      meta = %{"id" => "codex-elsewhere", "cwd" => app}
      jsonl(outside, [%{"type" => "session_meta", "payload" => meta}, typed("Kept elsewhere")])
      sessions = Path.join([dir, "codex", "sessions", "2026", "09"])

      if unquote(what) == "file",
        do: File.ln_s!(outside, Path.join([sessions, "20", "rollout-linked.jsonl"])),
        else: File.ln_s!(Path.dirname(outside), Path.join(sessions, "21"))

      assert_scanned_threads(app, 3)
      project("p1", app)
      assert {:ok, %{"importedCount" => 3}} = AgentSessions.import_project(%{"projectId" => "p1"})
      assert texts(thread("import:codex:codex-elsewhere")) == [{"user", "Kept elsewhere"}]
    end
  end

  test "a sessions folder that is itself a link is read", %{tmp_dir: dir, app: app} do
    sessions = Path.join([dir, "codex", "sessions"])
    File.rename!(sessions, Path.join(dir, "moved"))
    File.ln_s!(Path.join(dir, "moved"), sessions)
    assert_scanned_threads(app, 2)
  end

  describe "thread.history.import" do
    setup do
      at = "2026-09-20T09:00:00.000Z"

      thread =
        HalC2.Orchestration.Entities.thread(%{"threadId" => "t1", "projectId" => "p1"}, at)

      %{state: StreamState.with_changes(StreamState.new(), [{"thread", "t1", %{"s" => thread}}])}
    end

    test "writes the messages in order, with their timeline items, as settled imported history",
         %{state: state} do
      messages = [
        history("h1", "user", "Earlier prompt", "2026-09-20T10:00:00.000Z"),
        history("h2", "assistant", "Earlier reply", "2026-09-20T10:02:00.000Z"),
        history("h3", "user", "One more", "2026-09-20T10:01:00.000Z")
      ]

      assert {:ok, changes} = AgentSessions.history_changes(state, "t1", messages)
      after_import = StreamState.with_changes(state, changes)

      assert for(m <- StreamState.list(after_import, "message"), do: {m["id"], m["text"]}) ==
               [{"h1", "Earlier prompt"}, {"h2", "Earlier reply"}, {"h3", "One more"}]

      items =
        after_import |> StreamState.list("turn-item") |> Enum.sort_by(& &1["ordinal"])

      assert for(i <- items, do: {i["ordinal"], i["type"], i["messageId"]}) == [
               {1, "user_message", "h1"},
               {2, "assistant_message", "h2"},
               {3, "user_message", "h3"}
             ]

      assert Enum.all?(
               StreamState.list(after_import, "message"),
               &AgentSessions.imported?(after_import, &1)
             )

      # Settled as of the newest message, which is not the last one given.
      assert %{
               "historyOrigin" => "v1_import",
               "settledOverride" => "settled",
               "settledAt" => "2026-09-20T10:02:00.000Z"
             } = StreamState.get(after_import, "thread")["t1"]
    end

    for {problem, messages} <- [
          {"two messages share an id",
           [
             {"h1", "user", "Earlier prompt", "2026-09-20T10:00:00.000Z"},
             {"h1", "assistant", "Earlier reply", "2026-09-20T10:01:00.000Z"}
           ]},
          {"a message has no role", [{"h1", nil, "Earlier prompt", "2026-09-20T10:00:00.000Z"}]},
          {"a message's role is not a speaker",
           [{"h1", "system", "Earlier prompt", "2026-09-20T10:00:00.000Z"}]},
          {"a message has no id", [{"", "user", "Earlier prompt", "2026-09-20T10:00:00.000Z"}]},
          {"a message has no text", [{"h1", "user", nil, "2026-09-20T10:00:00.000Z"}]},
          {"a message's time is not a date", [{"h1", "user", "Earlier prompt", "yesterday"}]}
        ] do
      test "refuses an import where #{problem}", %{state: state} do
        messages =
          for {id, role, text, at} <- unquote(Macro.escape(messages)),
              do: history(id, role, text, at)

        assert AgentSessions.history_changes(state, "t1", messages) ==
                 {:error,
                  "Thread history imports need a distinct id, a role, text and a time for each message."}
      end
    end

    for {situation, change} <- [
          {"is deleted", {:thread, %{"deletedAt" => "2026-09-20T09:30:00.000Z"}}},
          {"has a latest run id", {:thread, %{"latestRunId" => "run-1"}}},
          {"has a run", {:run, %{"id" => "run-1", "threadId" => "t1"}}}
        ] do
      test "refuses an import into a thread that #{situation} and adds no message",
           %{state: state} do
        state =
          case unquote(Macro.escape(change)) do
            {:thread, fields} ->
              thread = Map.merge(StreamState.get(state, "thread")["t1"], fields)
              StreamState.with_changes(state, [{"thread", "t1", %{"s" => thread}}])

            {:run, run} ->
              StreamState.with_changes(state, [{"run", run["id"], %{"s" => run}}])
          end

        messages = [history("h1", "user", "Earlier prompt", "2026-09-20T10:00:00.000Z")]

        assert AgentSessions.history_changes(state, "t1", messages) ==
                 {:error, "Thread 't1' must be active and empty before history can be imported."}

        assert StreamState.list(state, "message") == []
      end
    end

    test "refuses messages that are not a list", %{state: state} do
      assert {:error, "Thread history imports need" <> _} =
               AgentSessions.history_changes(state, "t1", %{"messageId" => "h1"})
    end
  end

  defp flush_imports(thread_ids),
    do: for(id <- thread_ids, do: :ok = HalC2.Streams.flush_shell(id))

  defp history(id, role, text, at),
    do: %{"messageId" => id, "role" => role, "text" => text, "createdAt" => at}

  # A Codex session in `cwd` with one prompt, last active at `mtime`; returns its id.
  defp prompted_codex_session(dir, cwd, name, mtime) do
    path = Path.join([dir, "codex", "sessions", "2026", "09", "22", "rollout-#{name}.jsonl"])

    jsonl(path, [
      %{"type" => "session_meta", "payload" => %{"id" => name, "cwd" => cwd}},
      %{
        "type" => "event_msg",
        "payload" => %{"type" => "user_message", "message" => "Task #{name}"}
      }
    ])

    File.touch!(path, mtime)
    name
  end

  # A project at `root`, once the shell lists it (where a scan looks projects up).
  defp project(id, root) do
    :ok = HalC2.Shell.subscribe(self())

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => id,
        "workspaceRoot" => root
      })

    assert_receive {:hal_c2_shell, {:rows, _, [{^id, _}]}}, HalC2.Test.Wait.ms()
    :ok
  end

  # A linked worktree `work/<name>` of the checkout `main` on branch `name`, laid out
  # as `git worktree add` leaves it.
  defp linked_worktree(dir, main, name) do
    admin = Path.join([main, ".git", "worktrees", name])
    tree = Path.join([dir, "work", name])
    File.mkdir_p!(admin)
    File.mkdir_p!(tree)
    File.write!(Path.join(tree, ".git"), "gitdir: #{admin}\n")
    File.write!(Path.join(admin, "commondir"), "../..\n")
    File.write!(Path.join(admin, "HEAD"), "ref: refs/heads/#{name}\n")
    File.write!(Path.join(admin, "gitdir"), Path.join(tree, ".git") <> "\n")
    tree
  end

  # Codex's state database in the test's Codex home, placing each thread id at a root.
  defp codex_projects(dir, roots) do
    {:ok, db} = Exqlite.Sqlite3.open(Path.join([dir, "codex", "state_5.sqlite"]))

    :ok =
      Exqlite.Sqlite3.execute(db, """
      CREATE TABLE threads (id TEXT, project_id TEXT);
      CREATE TABLE project_roots (project_id TEXT, position INTEGER, path TEXT);
      """)

    for {id, root} <- roots do
      :ok = Exqlite.Sqlite3.execute(db, "INSERT INTO threads VALUES ('#{id}', '#{id}')")

      :ok =
        Exqlite.Sqlite3.execute(db, "INSERT INTO project_roots VALUES ('#{id}', 0, '#{root}')")
    end

    db
  end

  # A Codex session rewound twice: three rollouts, each keeping the first turn of the
  # one before it, as `{session id, paths newest first, kept bytes newest first}`.
  # With `cycle: true` the first rollout builds on the second; `cwds` and `sessions`
  # (by rollout, oldest 0) give a rollout another folder or session id; with
  # `untyped: true` the older two record prompts as an older Codex did, only as
  # response items; with `same_second: true` all three were last written in one second.
  defp rewound_codex(dir, cwd, opts \\ []) do
    ids = for k <- 0..2, do: "019f0000-0000-7000-8000-00000000000#{k}"
    [session | _] = ids
    first = if opts[:cycle], do: %{"thread_id" => Enum.at(ids, 1), "end_byte_offset" => 1}
    now = System.os_time(:second)

    {_base, paths, offsets} =
      ids
      |> Enum.with_index()
      |> Enum.reduce({first, [], []}, fn {own, k}, {base, paths, offsets} ->
        meta = %{"id" => opts[:sessions][k] || session, "cwd" => opts[:cwds][k] || cwd}
        meta = if base, do: Map.put(meta, "history_base", base), else: meta
        prompt = if opts[:untyped] && k < 2, do: &untyped/1, else: &typed/1

        kept =
          for record <- [
                %{"type" => "session_meta", "payload" => meta},
                prompt.("Prompt #{k}"),
                reply("Reply #{k}")
              ],
              do: JSON.encode!(record) <> "\n"

        undone = if k < 2, do: [JSON.encode!(typed("Undone #{k}")), "\n"], else: []
        name = if k == 0, do: session, else: "#{session}_#{own}"
        folder = Path.join([dir, "codex", "sessions", "2026", "09", "23"])
        path = Path.join(folder, "rollout-2026-09-23T10-00-0#{k}-#{name}.jsonl")
        File.mkdir_p!(folder)
        File.write!(path, [kept | undone])
        File.touch!(path, if(opts[:same_second], do: now - 10, else: now - 10 + k))
        offset = IO.iodata_length(kept)
        {%{"thread_id" => own, "end_byte_offset" => offset}, [path | paths], [offset | offsets]}
      end)

    {session, paths, offsets}
  end

  # A rollout as Codex leaves it once it is old: compressed, the plain file gone.
  defp compress(path) do
    File.write!(path <> ".zst", :zstd.compress(File.read!(path)))
    File.touch!(path <> ".zst", File.stat!(path, time: :posix).mtime)
    File.rm!(path)
  end

  defp limit(key, value) do
    Application.put_env(:hal_c2, key, value)
    on_exit(fn -> Application.delete_env(:hal_c2, key) end)
  end

  # Imports `app` as project "p1", which skips nothing and makes `count` threads.
  defp import_all(app, count) do
    project("p1", app)

    assert {:ok, %{"importedCount" => ^count, "createdCount" => ^count, "skippedCount" => 0}} =
             AgentSessions.import_project(%{"projectId" => "p1"})
  end

  # What an imported thread says it left out, ahead of its messages; nil for nothing.
  defp notice(state) do
    [first | rest] = state |> StreamState.list("turn-item") |> Enum.sort_by(& &1["ordinal"])
    refute Enum.any?(rest, &(&1["type"] == "system_notice"))
    if first["type"] == "system_notice", do: first["message"]
  end

  defp enable_pi(on),
    do: HalC2.Settings.update(&Map.put(&1, "providers", %{"pi" => %{"enabled" => on}}))

  # A Pi session file `folder/<name>.jsonl`, its header with `id` (default `name`) and the
  # session `parent` it was forked from; returns its path.
  defp pi_session(folder, name, cwd, entries, id \\ nil, parent \\ nil) do
    path = Path.join(folder, "#{name}.jsonl")
    header = %{"type" => "session", "version" => 3, "id" => id || name, "cwd" => cwd}
    header = if parent, do: Map.put(header, "parentSession", parent), else: header
    jsonl(path, [header | entries])
    path
  end

  defp pi(id, parent, role, text, extra \\ %{}) do
    content = [%{"type" => "text", "text" => text}]
    message = Map.merge(%{"role" => role, "content" => content}, extra)
    %{"type" => "message", "id" => id, "parentId" => parent, "message" => message}
  end

  # A thread of `project` made here, running the session its agent resumes by `native`.
  defp running_thread(id, project, driver, native) do
    alias HalC2.Orchestration.Entities
    at = Entities.now()

    provider =
      Entities.provider_thread("#{id}:pt", id, nil, nil, at, driver, driver)
      |> Map.put("nativeThreadRef", Entities.provider_ref(native, driver))

    entity = Entities.thread(%{"threadId" => id, "projectId" => project}, at)

    {:ok, _} =
      HalC2.Streams.commit(id, :thread, [
        {"thread", id, HalC2.Patch.diff(nil, entity)},
        {"provider-thread", provider["id"], HalC2.Patch.diff(nil, provider)}
      ])

    :ok = HalC2.Streams.flush_shell(id)
  end

  # A scan offers `app` with `count` threads: as many as its import makes.
  defp assert_scanned_threads(app, count) do
    assert {:ok, %{"candidates" => [%{"path" => ^app, "threadCount" => ^count}]}} =
             AgentSessions.scan()
  end

  defp untyped(text) do
    %{
      "type" => "response_item",
      "payload" => %{
        "type" => "message",
        "role" => "user",
        "content" => [%{"type" => "input_text", "text" => text}]
      }
    }
  end

  defp typed(text),
    do: %{"type" => "event_msg", "payload" => %{"type" => "user_message", "message" => text}}

  defp reply(text) do
    %{
      "type" => "response_item",
      "payload" => %{
        "type" => "message",
        "role" => "assistant",
        "content" => [%{"type" => "output_text", "text" => text}]
      }
    }
  end

  defp sorted_texts(state),
    do: state |> StreamState.list("message") |> Enum.sort_by(& &1["id"]) |> Enum.map(& &1["text"])

  defp thread(id), do: HalC2.Streams.Server.state(HalC2.Streams.ensure(id))
  defp imported?(id), do: StreamState.list(thread(id), "thread") != []
  defp thread_entity(state), do: state |> StreamState.list("thread") |> hd()

  defp texts(state),
    do: for(m <- StreamState.list(state, "message"), do: {m["role"], m["text"]})

  defp codex_session(dir, cwd) do
    n = System.unique_integer([:positive])
    File.mkdir_p!(cwd)
    path = Path.join([dir, "codex", "sessions", "2026", "09", "21", "rollout-#{n}.jsonl"])
    jsonl(path, [%{"type" => "session_meta", "payload" => %{"id" => "codex-#{n}", "cwd" => cwd}}])
    path
  end

  defp jsonl(path, lines) do
    File.mkdir_p!(Path.dirname(path))

    File.write!(
      path,
      Enum.map_join(lines, "\n", fn
        line when is_binary(line) -> line
        record -> JSON.encode!(record)
      end) <> "\n"
    )
  end

  defp put_env(name, value) do
    previous = System.get_env(name)
    System.put_env(name, value)

    on_exit(fn ->
      if previous, do: System.put_env(name, previous), else: System.delete_env(name)
    end)
  end
end
