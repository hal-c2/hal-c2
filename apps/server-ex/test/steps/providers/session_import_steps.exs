defmodule HalC2.Steps.Providers.SessionImport do
  @moduledoc """
  Steps for `features/providers/session-import.feature`: scanning Claude Code, Codex and Pi
  history (`agentSessions.scan` / `agentSessions.import`) and managing an ACP agent's
  own sessions (`server.*AcpRegistrySession`).

  "~" in the feature is a user home made for the scenario outside the MC's home
  (which a scan never offers), with `CLAUDE_CONFIG_DIR`, `CODEX_HOME` and `PI_CODING_AGENT_DIR` inside it.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.FakeAcp
  alias HalC2.Test.Mc.World

  @session_ids %{
    "shop-1" => "0b8f5c1e-4a7d-4c2b-9e1f-2d3c4b5a6f70",
    "shop-2" => "1c9f6d2e-5b8e-4d3c-8f20-3e4d5c6b7a81",
    "old" => "2da07e3f-6c9f-4e4d-9031-4f5e6d7c8b92",
    "blog-1" => "3eb18f40-7da0-4f5e-a142-506f7e8d9ca3"
  }
  @gemini "gemini"

  # --- scanning ---------------------------------------------------------------------------------

  step ~r/^(?<provider>Claude Code|Codex) has sessions in "(?<shop>[^"]+)" and "(?<blog>[^"]+)"$/,
       %{args: [provider, shop, blog]} = context do
    context = homes(context)
    source = if provider == "Codex", do: :codex, else: :claude
    session(context, source, "shop-1", dir!(context, shop))
    session(context, source, "shop-2", dir!(context, shop))
    session(context, source, "blog-1", dir!(context, blog))
    Map.put(context, :source, if(source == :codex, do: "codex", else: "claudeAgent"))
  end

  step "the MC scans for agent history", context do
    context = homes(context)
    {result, context} = World.call!(context, "agentSessions.scan")
    Map.put(context, :scan, result)
  end

  step ~r/^"(?<a>[^"]+)" and "(?<b>[^"]+)" are offered as projects with their session counts from (?:Claude Code|Codex)$/,
       %{args: [a, b]} = context do
    assert %{"threadCount" => 2, "sources" => [source]} = candidate(context, a)
    assert source == context.source
    assert %{"threadCount" => 1, "sources" => [^source]} = candidate(context, b)
    context
  end

  step "CLAUDE_CONFIG_DIR points at {string}", %{args: [dir]} = context do
    context = homes(context)
    put_env("CLAUDE_CONFIG_DIR", path(context, dir))
    session(context, :claude, "shop-1", dir!(context, "~/code/shop"))
    context
  end

  step "Claude sessions under {string} are found", %{args: [_dir]} = context do
    assert %{"sources" => ["claudeAgent"], "threadCount" => 1} = candidate(context, "shop")
    context
  end

  step ~r/^Codex has sessions in (?<directory>[^"]+)$/, %{args: [directory]} = context do
    context = homes(context)

    dir =
      case directory do
        "a directory that no longer exists" -> path(context, "~/code/gone")
        "the home directory" -> context.user_home
        "the temporary directory" -> System.tmp_dir!()
        "the Downloads directory" -> dir!(context, "~/Downloads")
        "a git worktree of another checkout" -> worktree(context)
        "a HAL-C2 worktree" -> dir!(context, "~/.hal-c2/worktrees/shop/feature")
      end

    session(context, :codex, "shop-1", dir)
    # A project that is offered, so a scan that offers nothing proves nothing.
    session(context, :codex, "blog-1", dir!(context, "~/code/blog"))
    Map.put(context, :directory, Path.expand(dir))
  end

  step "that directory is not offered", context do
    assert candidate(context, "blog")
    refute Enum.any?(context.scan["candidates"], &(&1["path"] == context.directory))
    context
  end

  # A plain rollout of "blog" beside it: what the compressed one must come out like.
  step "a Codex rollout for {string} is stored compressed as {string}",
       %{args: [title, ".jsonl.zst"]} = context do
    context = homes(context)

    context =
      for {title, name} <- [{title, "shop-1"}, {"blog", "blog-1"}], reduce: context do
        context ->
          root = dir!(context, "~/code/#{title}")
          session(context, :codex, name, root)
          World.create_project(context, title, %{"workspaceRoot" => root})
      end

    [plain] = Path.wildcard(Path.join(context.user_home, ".codex/sessions/**/*-shop-1.jsonl"))
    File.write!(plain <> ".zst", :zstd.compress(File.read!(plain)))
    File.touch!(plain <> ".zst", File.stat!(plain, time: :posix).mtime)
    File.rm!(plain)
    Map.put(context, :compressed, title)
  end

  step "the MC scans for importable sessions and the user imports it", context do
    {scan, context} = World.call!(context, "agentSessions.scan")

    for title <- [context.compressed, "blog"], reduce: Map.put(context, :scan, scan) do
      context ->
        input = %{"projectId" => World.project(context, title).id}
        {result, context} = World.call!(context, "agentSessions.import", input)
        assert %{"importedCount" => 1, "createdCount" => 1, "skippedCount" => 0} = result
        context
    end
  end

  step "the compressed rollout is discovered and imported like an uncompressed Codex rollout",
       context do
    assert %{"threadCount" => 1, "sources" => ["codex"]} = candidate(context, context.compressed)

    [compressed, plain] =
      for name <- ["shop-1", "blog-1"] do
        id = "import:codex:codex-#{name}"
        row = World.await_row(id, & &1)
        state = HalC2.Streams.Server.state(HalC2.Streams.ensure(id))

        %{
          title: row["title"],
          model: row["modelSelection"],
          messages:
            for(m <- HalC2.StreamState.list(state, "message"), do: {m["role"], m["text"]}),
          # The session its next message resumes, by its own id.
          resumes:
            for(
              t <- HalC2.StreamState.list(state, "provider-thread"),
              do: get_in(t, ["nativeThreadRef", "nativeId"]) == "codex-#{name}"
            )
        }
      end

    assert compressed == plain
    assert %{title: "Add tests", messages: [{"user", "Add tests"}], resumes: [true]} = compressed
    context
  end

  step "the project {string} is rooted at {string}", %{args: [title, dir]} = context do
    context = homes(context)
    root = dir!(context, dir)
    session(context, :codex, "shop-1", root)
    World.create_project(context, title, %{"workspaceRoot" => root})
  end

  step "{string} is offered as already imported", %{args: [title]} = context do
    id = World.project(context, title).id
    assert %{"alreadyImported" => true, "projectId" => ^id} = candidate(context, title)
    context
  end

  step "Codex has more sessions than a scan reads", context do
    context = homes(context)
    World.put_app_env(:agent_sessions_max_transcripts, 2)

    for {name, days} <- [{"oldest", 3}, {"older", 2}, {"newer", 1}] do
      session(context, :codex, name, dir!(context, "~/code/#{name}"), days)
    end

    context
  end

  step "the newest sessions are offered", context do
    assert context.scan["candidates"] |> Enum.map(& &1["title"]) |> Enum.sort() == [
             "newer",
             "older"
           ]

    context
  end

  step "the scan says it was truncated", context do
    assert context.scan["truncated"] == true
    context
  end

  # --- importing --------------------------------------------------------------------------------

  step ~r/^"(?<title>[^"]+)" has Claude sessions from last week and from two months ago$/,
       %{args: [title]} = context do
    context = homes(context)
    root = dir!(context, "~/code/#{title}")
    session(context, :claude, "shop-1", root, 7)
    session(context, :claude, "old", root, 60)
    World.create_project(context, title, %{"workspaceRoot" => root})
  end

  step "the user imports {string}", %{args: [title]} = context do
    project = World.project(context, title)

    input =
      if context[:scanned_root],
        do: %{"projectId" => project.id, "expectedWorkspaceRoot" => context.scanned_root},
        else: %{"projectId" => project.id}

    {reply, context} = World.call(context, "agentSessions.import", input)
    Map.put(context, :reply, reply)
  end

  step "last week's sessions become threads with their visible messages", context do
    assert {:ok, %{"importedCount" => 1, "skippedCount" => 0}} = context.reply
    id = "import:claudeAgent:#{@session_ids["shop-1"]}"
    assert World.await_row(id, & &1)["title"] == "Fix the login bug"
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure(id))

    assert for(m <- HalC2.StreamState.list(state, "message"), do: {m["role"], m["text"]}) ==
             [{"user", "Fix the login bug\nplease"}, {"assistant", "Fixed."}]

    context
  end

  step "the session from two months ago is not imported", context do
    assert HalC2.Shell.row(node(), "import:claudeAgent:#{@session_ids["old"]}") == nil
    context
  end

  step "a Claude session imported as a thread", context do
    context = homes(context)
    root = dir!(context, "~/code/shop")
    session(context, :claude, "shop-1", root)
    context = World.create_project(context, "shop", %{"workspaceRoot" => root})
    {_, context} = World.call!(context, "agentSessions.import", %{"projectId" => "shop"})
    id = "import:claudeAgent:#{@session_ids["shop-1"]}"
    World.await_row(id, & &1)

    context
    |> World.fake_providers()
    |> put_in([:threads, "Imported"], id)
    |> Map.put(:current_thread, "Imported")
  end

  step "the user sends a message in the thread", context do
    context = World.post_message(context, "Imported", "carry on")
    World.await_runs(context, "Imported", ["completed"])
    context
  end

  step "Claude resumes the original session", context do
    %{"argv" => argv} = World.await_provider_log(context, "claude", &Map.has_key?(&1, "argv"))
    assert ["--resume", @session_ids["shop-1"]] in Enum.chunk_every(argv, 2, 1)
    context
  end

  step "a Claude session whose only replies were Claude's own local errors", context do
    context = homes(context)
    root = dir!(context, "~/code/shop")
    session(context, :claude, "shop-1", root, 1, "<synthetic>")
    World.create_project(context, "shop", %{"workspaceRoot" => root})
  end

  step "the thread uses Claude's default model", context do
    assert {:ok, %{"importedCount" => 1}} = context.reply
    row = World.await_row("import:claudeAgent:#{@session_ids["shop-1"]}", & &1)
    # The bundled manifest's, and DEFAULT_MODEL_BY_PROVIDER in packages/contracts/src/model.ts.
    assert %{"instanceId" => "claudeAgent", "model" => "claude-opus-5-6"} = row["modelSelection"]
    context
  end

  step "the user scanned {string} at {string}", %{args: [title, dir]} = context do
    context = homes(context)
    root = dir!(context, dir)
    session(context, :claude, "shop-1", root)
    context = World.create_project(context, title, %{"workspaceRoot" => root})
    {%{"candidates" => candidates}, context} = World.call!(context, "agentSessions.scan")
    assert Enum.any?(candidates, &(&1["path"] == root))
    Map.put(context, :scanned_root, root)
  end

  step "{string} has since moved to {string}", %{args: [title, dir]} = context do
    id = World.project(context, title).id
    root = dir!(context, dir)

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.update",
        "projectId" => id,
        "workspaceRoot" => root
      })

    World.await_row(id, &(&1["workspaceRoot"] == root))
    context
  end

  step "the user is told the project changed directories and to scan again", context do
    assert {:error, message, %{"_tag" => "AgentSessionImportProjectChangedError"}} = context.reply
    assert message =~ "changed directories. Scan for projects again."
    context
  end

  step "the user imports sessions into a project that was deleted", context do
    context = World.create_project(context, "shop")
    {:ok, _} = HalC2.Projects.mutate(%{"type" => "project.delete", "projectId" => "shop"})
    World.await_row("shop", &(&1 == nil or &1["deletedAt"] != nil))
    {reply, context} = World.call(context, "agentSessions.import", %{"projectId" => "shop"})
    Map.put(context, :reply, reply)
  end

  step "the user is told the project does not exist", context do
    assert {:error, message, %{"_tag" => "AgentSessionImportProjectNotFoundError"}} =
             context.reply

    assert message =~ "does not exist"
    context
  end

  # --- Pi ---------------------------------------------------------------------------------------

  # Each folder a Pi can keep its sessions in holds two: one in a folder of its project's
  # and one beside those. Only one of the three folders is this instance's.
  step ~r/^an enabled Pi instance whose environment sets (?<setting>.+)$/,
       %{args: [setting]} = context do
    context = context |> homes() |> FakeAcp.install_pi()
    # The MC itself sets neither, so an instance without one is on Pi's default folder.
    World.put_os_env("PI_CODING_AGENT_DIR", nil)

    environment =
      case Regex.run(~r/^(?:only )?(PI_\w+) to "(.+)"$/, setting) do
        [_, name, value] -> [%{"name" => name, "value" => path(context, value)}]
        nil when setting == "neither" -> []
      end

    World.merge_settings(%{
      "providerInstances" => %{
        "pi-work" => %{
          "driver" => "pi",
          "enabled" => true,
          "environment" => environment,
          "config" => %{"binaryPath" => FakeAcp.fake(context, "pi").bin}
        }
      }
    })

    ExUnit.Callbacks.on_exit(fn -> HalC2.Acp.drop("pi-work") end)

    for {folder, n} <- Enum.with_index(["~/pi-s", "~/pi/sessions", "~/.pi/agent/sessions"]) do
      in_project = dir!(context, "~/code/per-project-#{n}")
      in_one = dir!(context, "~/code/one-folder-#{n}")
      kept = Path.join(path(context, folder), HalC2.PortableSessions.pi_folder(in_project))
      pi_session(kept, "per-project-#{n}", in_project, [pi_entry("a", nil, "user", "Hi")])
      pi_session(path(context, folder), "one-#{n}", in_one, [pi_entry("a", nil, "user", "Hi")])
    end

    Map.put(context, :pi_folders, %{
      "~/pi-s" => 0,
      "~/pi/sessions" => 1,
      "~/.pi/agent/sessions" => 2
    })
  end

  step "the Pi sessions in {string} are offered, kept per project or all in one folder",
       %{args: [folder]} = context do
    n = Map.fetch!(context.pi_folders, folder)

    assert context.scan["candidates"]
           |> Enum.map(&{&1["title"], &1["sources"], &1["threadCount"]})
           |> Enum.sort() == [{"one-folder-#{n}", ["pi"], 1}, {"per-project-#{n}", ["pi"], 1}]

    context
  end

  # The user rewound to before "Use a map" and asked for a list instead.
  step "a Pi session whose history branched after a rewind", context do
    context = context |> homes() |> FakeAcp.install_pi(%{}, enabled: true)
    root = dir!(context, "~/code/shop")
    folder = path(context, "~/.pi/agent/sessions/#{HalC2.PortableSessions.pi_folder(root)}")

    file =
      pi_session(folder, "branched", root, [
        pi_entry("a", nil, "user", "Sum the cart"),
        pi_entry("b", "a", "assistant", "Summed."),
        pi_entry("c", "b", "user", "Use a map"),
        pi_entry("d", "c", "assistant", "It is a map now."),
        pi_entry("e", "b", "user", "Use a list"),
        pi_entry("f", "e", "assistant", "It is a list now.")
      ])

    context
    |> World.create_project("shop", %{"workspaceRoot" => root})
    |> Map.merge(%{import_root: root, pi_session: file})
  end

  step "the thread holds the active branch, from its last entry back to the start", context do
    assert %{"importedCount" => 1, "createdCount" => 1} = context.import_result
    World.await_row("import:pi:branched", & &1)
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure("import:pi:branched"))

    assert for(m <- HalC2.StreamState.list(state, "message"), do: {m["role"], m["text"]}) == [
             {"user", "Sum the cart"},
             {"assistant", "Summed."},
             {"user", "Use a list"},
             {"assistant", "It is a list now."}
           ]

    context
  end

  step "the next message continues that Pi session", context do
    context =
      context
      |> put_in([Access.key(:threads, %{}), "Imported"], "import:pi:branched")
      |> Map.put(:thread, "Imported")
      |> FakeAcp.send_message("carry on")

    FakeAcp.await_run(context, "completed")
    file = context.pi_session
    argv = for %{"argv" => argv} <- FakeAcp.starts(context), "--session" in argv, do: argv
    assert [argv] = argv
    assert ["--session", ^file] = Enum.take(argv, -2)
    assert File.read!(file) =~ "carry on"
    context
  end

  # The MC's own home holds a session in every folder too: none of them is this instance's.
  step "a Pi instance has a custom HOME directory in its environment settings", context do
    context = context |> homes() |> FakeAcp.install_pi()
    World.put_os_env("PI_CODING_AGENT_DIR", nil)
    Map.put(context, :pi_home, dir!(context, "~/work-home"))
  end

  # Once with each of the folders Pi can be told to keep its sessions in, and by the name
  # Windows has for the home.
  step "the MC reads Pi's usage limits or imports Pi sessions for that instance", context do
    ExUnit.Callbacks.on_exit(fn -> HalC2.Acp.drop("pi-work") end)

    cases = [
      {"HOME", nil, ".pi/agent/sessions"},
      {"HOME", {"PI_CODING_AGENT_DIR", "~/agent"}, "agent/sessions"},
      {"HOME", {"PI_CODING_AGENT_SESSION_DIR", "~/kept"}, "kept"},
      {"USERPROFILE", nil, ".pi/agent/sessions"}
    ]

    {imported, context} =
      for {{home, variable, folder}, n} <- Enum.with_index(cases), reduce: {[], context} do
        {imported, context} ->
          own = Path.join(context.pi_home, "#{n}")
          work = dir!(context, "~/code/own-#{n}")
          other = dir!(context, "~/code/other-#{n}")
          said = [pi_entry("a", nil, "user", "Hi")]
          pi_session(Path.join(own, folder), "own-#{n}", work, said)
          pi_session(path(context, "~/" <> folder), "other-#{n}", other, said)

          environment =
            for {name, value} <- [{home, own} | List.wrap(variable)],
                do: %{"name" => name, "value" => value}

          World.merge_settings(%{
            "providerInstances" => %{
              "pi-work" => %{
                "driver" => "pi",
                "enabled" => true,
                "environment" => environment,
                "config" => %{"binaryPath" => FakeAcp.fake(context, "pi").bin}
              }
            }
          })

          context = World.create_project(context, "own-#{n}", %{"workspaceRoot" => work})
          {%{"candidates" => found}, context} = World.call!(context, "agentSessions.scan")

          {result, context} =
            World.call!(context, "agentSessions.import", %{
              "projectId" => World.project(context, "own-#{n}").id
            })

          {imported ++ [{Enum.map(found, & &1["title"]), result["importedCount"]}], context}
      end

    Map.put(context, :pi_imports, imported)
  end

  step ~s(it resolves "~" paths against the instance's configured HOME rather than the MC's own HOME),
       context do
    assert context.pi_imports == for(n <- 0..3, do: {["own-#{n}"], 1})
    context
  end

  # --- long Claude sessions ----------------------------------------------------------------------

  # Tool calls, their results and an attachment around two visible messages, together well
  # past the history limit the messages fit in. The session moved on to another folder.
  step "a Claude session of {string} whose records are mostly tool calls and attachments",
       %{args: [title]} = context do
    context = homes(context)
    root = dir!(context, "~/code/#{title}")
    elsewhere = dir!(context, "~/code/elsewhere")
    World.put_app_env(:agent_sessions_max_history_bytes, 200)
    output = String.duplicate("line of output\n", 20)

    tools =
      for n <- 1..20,
          record <- [
            claude("assistant", [
              %{"type" => "tool_use", "id" => "t#{n}", "name" => "Bash", "input" => %{"n" => n}}
            ]),
            claude("user", [
              %{"type" => "tool_result", "tool_use_id" => "t#{n}", "content" => output}
            ]),
            %{"type" => "attachment", "attachment" => %{"type" => "file", "content" => output}}
          ],
          do: Map.put(record, "cwd", elsewhere)

    claude_session(context, root, [
      claude("user", "Fix the login bug"),
      tools,
      %{"type" => "ai-title", "aiTitle" => "Login bug"},
      claude("assistant", [%{"type" => "text", "text" => "Fixed."}])
      |> put_in(["message", "model"], "claude-x")
    ])

    World.create_project(context, title, %{"workspaceRoot" => root})
  end

  step "its visible conversation fits the import's history limit", context do
    assert byte_size("Fix the login bug" <> "Fixed.") < 200
    context
  end

  step "the session becomes a thread with its visible messages, title and model", context do
    assert {:ok, %{"importedCount" => 1, "skippedCount" => 0}} = context.reply
    {row, messages} = claude_thread()
    assert %{"title" => "Login bug", "modelSelection" => %{"model" => "claude-x"}} = row
    assert messages == [{"user", "Fix the login bug"}, {"assistant", "Fixed."}]
    context
  end

  step "it is matched to {string} by the directory it first ran in",
       %{args: [title]} = context do
    {row, _messages} = claude_thread()
    assert row["projectId"] == World.project(context, title).id
    context
  end

  # 1,000 messages of 100 bytes against a budget of 300 of them.
  step "a Claude session of {string} whose transcript is larger than the import's memory budget",
       %{args: [title]} = context do
    context = homes(context)
    root = dir!(context, "~/code/#{title}")
    World.put_app_env(:agent_sessions_max_history_bytes, 30_000)

    records =
      for n <- 1..1000, do: claude(if(rem(n, 2) == 1, do: "user", else: "assistant"), long(n))

    claude_session(context, root, records)
    World.create_project(context, title, %{"workspaceRoot" => root})
  end

  step "the session becomes a thread with its first message and its latest messages", context do
    assert {:ok, %{"importedCount" => 1, "skippedCount" => 0}} = context.reply
    {_row, messages} = claude_thread()

    assert Enum.map(messages, &elem(&1, 1)) ==
             for(n <- [1 | Enum.to_list(802..1000)], do: long(n))

    context
  end

  # --- ACP agents' own sessions ------------------------------------------------------------------

  step "the user imported a Gemini session as a thread", context do
    context = context |> gemini() |> import_gemini()
    assert {:ok, %{"imported" => true, "threadId" => id}} = context.reply
    World.await_row(id, & &1)
    Map.put(context, :imported_thread, id)
  end

  step "the user imports the same session again", context do
    import_gemini(context)
  end

  step "the existing thread is returned and no new thread is made", context do
    id = context.imported_thread
    assert {:ok, %{"imported" => false, "threadId" => ^id}} = context.reply

    threads =
      for {{_mc, _id}, {"thread", row}} <- HalC2.Shell.rows(),
          row["projectId"] == "shop",
          do: row

    assert length(threads) == 1
    context
  end

  step "the user imports a Gemini session", context do
    context |> gemini() |> import_gemini()
  end

  step "the thread is supervised and uses the agent's default model", context do
    assert {:ok, %{"threadId" => id}} = context.reply
    row = World.await_row(id, & &1)
    [default | _] = HalC2.Acp.entry(@gemini)["models"]
    assert row["runtimeMode"] == "approval-required"
    assert row["modelSelection"] == %{"instanceId" => @gemini, "model" => default["slug"]}
    context
  end

  step ~r/^an ACP agent that (?<lacks>cannot load or resume sessions|cannot list sessions|cannot delete sessions|is not signed in)$/,
       %{args: [lacks]} = context do
    all = %{
      "loadSession" => true,
      "sessionCapabilities" => %{"resume" => %{}, "list" => %{}, "delete" => %{}}
    }

    case lacks do
      "cannot load or resume sessions" ->
        System.put_env(
          "FAKE_ACP_CAPS",
          JSON.encode!(%{"sessionCapabilities" => %{"list" => %{}}})
        )

      "cannot list sessions" ->
        System.put_env(
          "FAKE_ACP_CAPS",
          JSON.encode!(update_in(all, ["sessionCapabilities"], &Map.delete(&1, "list")))
        )

      "cannot delete sessions" ->
        System.put_env(
          "FAKE_ACP_CAPS",
          JSON.encode!(update_in(all, ["sessionCapabilities"], &Map.delete(&1, "delete")))
        )

      "is not signed in" ->
        System.put_env("FAKE_AUTH_FILE", Path.join(context.mc.home, "never-signed-in"))
    end

    ExUnit.Callbacks.on_exit(fn ->
      Enum.each(~w(FAKE_ACP_CAPS FAKE_AUTH_FILE), &System.delete_env/1)
    end)

    gemini(context)
  end

  step ~r/^the user (?<action>imports one of its sessions|lists its sessions|deletes one of its sessions)$/,
       %{args: [action]} = context do
    {method, extra} =
      case action do
        "imports one of its sessions" ->
          {"server.importAcpRegistrySession", %{"sessionId" => "old-1"}}

        "lists its sessions" ->
          {"server.listAcpRegistrySessions", %{}}

        "deletes one of its sessions" ->
          {"server.deleteAcpRegistrySession", %{"sessionId" => "old-1"}}
      end

    acp_call(context, method, extra)
  end

  step "the user is told to sign in to the agent", context do
    assert {:error, message,
            %{"_tag" => "AcpRegistryOperationError", "reason" => "authentication_failed"}} =
             context.reply

    assert message =~ "Authentication required"
    context
  end

  step "a Gemini session imported as a thread", context do
    context = context |> gemini() |> import_gemini()
    assert {:ok, %{"imported" => true, "threadId" => id}} = context.reply
    World.await_row(id, & &1)
    Map.put(context, :imported_thread, id)
  end

  step "the user deletes the thread and then the native session", context do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.delete",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => context.imported_thread
      })

    World.await_row(context.imported_thread, &(&1 == nil or &1["deletedAt"] != nil))
    acp_call(context, "server.deleteAcpRegistrySession", %{"sessionId" => "old-1"})
  end

  step "the native session is deleted", context do
    assert {:ok, %{"deleted" => true}} = context.reply

    # The check of the agent deletes the session it opened for itself too.
    World.await_provider_log(
      context,
      "acp",
      &match?(
        %{"in" => %{"method" => "session/delete", "params" => %{"sessionId" => "old-1"}}},
        &1
      )
    )

    context
  end

  step "the user lists an ACP agent's sessions for a project that is not on this MC", context do
    context = gemini(context)

    acp_call(context, "server.listAcpRegistrySessions", %{"projectId" => "elsewhere"})
  end

  # --- helpers ----------------------------------------------------------------------------------

  # The scenario's user home, outside the MC's, with the agents' homes in it.
  defp homes(%{user_home: _} = context), do: context

  defp homes(context) do
    home = Path.join(System.tmp_dir!(), "hal-c2-user-#{System.unique_integer([:positive])}")
    File.mkdir_p!(home)
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf(home) end)
    context = Map.put(context, :user_home, home)
    put_env("CLAUDE_CONFIG_DIR", path(context, "~/.claude"))
    put_env("CODEX_HOME", path(context, "~/.codex"))
    # Pi's default folder too is in this home, never the machine's own.
    World.put_app_env(:agent_sessions_home, home)
    World.put_os_env("PI_CODING_AGENT_DIR", path(context, "~/.pi/agent"))
    World.put_os_env("PI_CODING_AGENT_SESSION_DIR", nil)
    context
  end

  defp path(context, "~/" <> rest), do: Path.join(context.user_home, rest)
  defp path(_context, path), do: path

  defp dir!(context, dir) do
    path = path(context, dir)
    File.mkdir_p!(path)
    path
  end

  # A linked worktree of a repository elsewhere, whose `.git` is a file.
  defp worktree(context) do
    main = dir!(context, "~/code/main")
    World.git!(main, ~w(init -q -b main))
    World.git!(main, ~w(-c user.name=t -c user.email=t@t commit -q --allow-empty -m init))
    linked = path(context, "~/code/linked")
    World.git!(main, ["worktree", "add", "-q", "-b", "linked", linked])
    linked
  end

  # One transcript named `name`, last active `days_ago` days ago.
  defp session(context, source, name, cwd, days_ago \\ 1, model \\ "claude-x")

  defp session(context, :claude, name, cwd, days_ago, model) do
    id = @session_ids[name]
    home = System.get_env("CLAUDE_CONFIG_DIR")
    file = Path.join([home, "projects", String.replace(cwd, "/", "-"), "#{id}.jsonl"])

    jsonl(file, days_ago, [
      %{
        "type" => "user",
        "cwd" => cwd,
        "sessionId" => id,
        "timestamp" => World.iso_from_now(-World.days(days_ago)),
        "message" => %{"role" => "user", "content" => "Fix the login bug\nplease"}
      },
      %{
        "type" => "assistant",
        "timestamp" => World.iso_from_now(-World.days(days_ago)),
        "message" => %{"model" => model, "content" => [%{"type" => "text", "text" => "Fixed."}]}
      }
    ])

    context
  end

  defp session(context, :codex, name, cwd, days_ago, _model) do
    file =
      Path.join([
        System.get_env("CODEX_HOME"),
        "sessions",
        "2026",
        "09",
        "20",
        "rollout-#{name}.jsonl"
      ])

    jsonl(file, days_ago, [
      %{"type" => "session_meta", "payload" => %{"id" => "codex-#{name}", "cwd" => cwd}},
      %{"type" => "event_msg", "payload" => %{"type" => "user_message", "message" => "Add tests"}}
    ])

    context
  end

  # A Pi session file `folder/<id>.jsonl` with `entries` after its header; returns its path.
  defp pi_session(folder, id, cwd, entries) do
    file = Path.join(folder, "#{id}.jsonl")
    at = World.iso_from_now(-World.days(1))

    jsonl(file, 1, [
      %{"type" => "session", "version" => 3, "id" => id, "timestamp" => at, "cwd" => cwd}
      | entries
    ])

    file
  end

  # Pi writes a prompt as plain text and a reply as blocks.
  defp pi_entry(id, parent, role, text) do
    content = if role == "user", do: text, else: [%{"type" => "text", "text" => text}]

    %{
      "type" => "message",
      "id" => id,
      "parentId" => parent,
      "timestamp" => World.iso_from_now(-World.days(1)),
      "message" => %{"role" => role, "content" => content}
    }
  end

  # The Claude session "shop-1", run in `cwd`, of these records (lists flattened).
  defp claude_session(_context, cwd, records) do
    id = @session_ids["shop-1"]
    file = Path.join([System.get_env("CLAUDE_CONFIG_DIR"), "projects", "p", "#{id}.jsonl"])
    head = %{"type" => "system", "cwd" => cwd, "sessionId" => id}
    jsonl(file, 1, [head | List.flatten(records)])
  end

  defp claude(role, content) do
    %{
      "type" => role,
      "timestamp" => World.iso_from_now(-World.days(1)),
      "message" => %{"role" => role, "content" => content}
    }
  end

  # The row and messages, in order, of the thread "shop-1" became.
  defp claude_thread do
    id = "import:claudeAgent:#{@session_ids["shop-1"]}"
    row = World.await_row(id, & &1)
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure(id))
    messages = state |> HalC2.StreamState.list("message") |> Enum.sort_by(& &1["id"])
    {row, for(m <- messages, do: {m["role"], m["text"]})}
  end

  # The 100-byte message `n`.
  defp long(n), do: String.pad_trailing("message #{n} ", 100, "x")

  defp jsonl(file, days_ago, records) do
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, Enum.map_join(records, "\n", &JSON.encode!/1) <> "\n")
    File.touch!(file, System.os_time(:second) - days_ago * 86_400)
  end

  defp put_env(name, value) do
    previous = System.get_env(name)
    System.put_env(name, value)

    ExUnit.Callbacks.on_exit(fn ->
      if previous, do: System.put_env(name, previous), else: System.delete_env(name)
    end)
  end

  defp candidate(context, title),
    do: Enum.find(context.scan["candidates"], &(&1["title"] == title))

  # The Gemini CLI from the ACP Registry, and a project to manage its sessions from.
  defp gemini(context) do
    context
    |> World.acp_registry_agent(@gemini, "Gemini CLI")
    |> World.create_project("shop")
  end

  defp import_gemini(context) do
    acp_call(context, "server.importAcpRegistrySession", %{
      "sessionId" => "old-1",
      "title" => "Earlier work"
    })
  end

  defp acp_call(context, method, extra) do
    input = Map.merge(%{"instanceId" => @gemini, "projectId" => "shop"}, extra)
    {reply, context} = World.call(context, method, input)

    Map.merge(context, %{
      reply: reply,
      # What "the user deletes the native session" deletes.
      acp_session: %{instance: @gemini, project: input["projectId"], session: "old-1"}
    })
  end
end
