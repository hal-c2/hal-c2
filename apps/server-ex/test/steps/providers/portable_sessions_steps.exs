defmodule HalC2.Steps.Providers.PortableSessions do
  @moduledoc """
  Steps for `features/providers/portable-sessions.feature`.

  The machines are `HalC2.Test.Machines`: "laptop" is this VM, the others are peers.
  Every machine's fake agents keep sessions the way the real ones do, under the
  machine's own user home ("~" in the feature), so a carried session is a file that
  lands in the destination's provider home (`HalC2.PortableSessions`).
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.{Machines, Mc}
  alias HalC2.Test.Mc.World

  @repository "acme/shop"
  @history "<conversation_history>"
  @drivers %{"Claude" => "claudeAgent", "Codex" => "codex", "Pi" => "pi"}
  # Agents whose sessions are not carried: `{instance, registry agent id}`.
  @handoffs %{
    "Cursor" => {"cursor", nil},
    "Grok" => {"grok", nil},
    "a registry ACP agent" => {"acme-agent", "acme-agent"}
  }
  @selections %{
    "claudeAgent" => %{"instanceId" => "claudeAgent", "model" => "claude-sonnet-4-6"},
    "codex" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
    "pi" => %{"instanceId" => "pi", "model" => "fake/one"},
    "gemini" => %{"instanceId" => "gemini", "model" => "fake/one"}
  }

  # --- background ----------------------------------------------------------------------

  step "the project {string} is at {string} on {string} and at {string} on {string}",
       %{args: [title, here, local, there, other]} = context do
    assert Machines.machine(context, local) == :local
    root = at(context, local, here)
    File.mkdir_p!(root)

    for args <- [~w(init -q -b main), ~w(config user.email hal-c2@example.com)],
        do: World.git!(root, args)

    World.git!(root, ~w(config user.name HAL-C2))
    File.write!(Path.join(root, "README.md"), "# #{title}\n")
    World.git!(root, ~w(add README.md))
    World.git!(root, ~w(commit -q -m init))

    context = World.create_project(context, title, %{"workspaceRoot" => root})
    bare = World.github_remote(context, root, @repository)

    clone = at(context, other, there)
    File.mkdir_p!(Path.dirname(clone))
    World.git!(Path.dirname(clone), ["clone", "-q", bare, clone])
    World.git!(clone, ["remote", "set-url", "origin", "git@github.com:#{@repository}.git"])
    id = "#{World.slug(title)}-#{other}"
    Machines.on(context, other, Machines, :create_project, [id, title, clone])

    context
    |> Map.put(:bare, bare)
    |> Map.put(:checkouts, %{
      local => %{title => World.project(context, title)},
      other => %{title => %{id: id, root: clone}}
    })
  end

  step "{string} is opened through a symlink on {string} and on {string}",
       %{args: [title, one, another]} = context do
    for machine <- [one, another] do
      root = context.checkouts[machine][title].root
      File.rename!(root, root <> "-real")
      File.ln_s!(root <> "-real", root)
    end

    context
  end

  # The folder is worked out here from what the system says the link leads to, apart
  # from the MC's own way of naming it.
  step "the copy is where Claude looks for the folder the link leads to on {string}",
       %{args: [machine]} = context do
    %{session: session} = context
    {from, to} = {real(root(context, local(context))), real(root(context, machine))}
    assert to != root(context, machine)

    folder = String.replace(to, ~r/[^A-Za-z0-9]/, "-")
    name = Path.basename(session.path)
    copy = Path.join([home(context, machine, "claudeAgent"), "projects", folder, name])
    assert Machines.on(context, machine, File, :exists?, [copy]), "no copy at #{copy}"
    placed = Machines.on(context, machine, File, :read!, [copy])
    assert records(placed) == records(moved(session.original, from, to))

    id = World.thread_id(context, context.moved_title)
    [pt] = Machines.on(context, machine, Machines, :entities, [id, "provider-thread"])
    assert %{"carriedSession" => %{"path" => ^copy}} = pt
    context
  end

  # --- a session of each provider ------------------------------------------------------

  step "{string} runs on Codex with a native session", %{args: [title]} = context do
    run_natively(context, title, "Codex")
  end

  step ~r/^"(?<title>[^"]+)" runs on (?<provider>Claude|Codex|Pi|Cursor|Grok|a registry ACP agent) with a native session on "(?<machine>[^"]+)"(?: in the default home)?$/,
       %{args: [title, provider, machine]} = context do
    assert Machines.machine(context, machine) == :local

    if Map.has_key?(@handoffs, provider),
      do: run_handed_over(context, title, provider),
      else: run_natively(context, title, provider)
  end

  step ~r/^(?<provider>Claude|Codex|Pi) keeps that session in (?<where>.+)$/,
       %{args: [provider, _where]} = context do
    %{session: session} = context
    assert session.driver == @drivers[provider]
    root = context.checkouts[local(context)][title_project(context, local(context))].root

    case session.driver do
      "claudeAgent" ->
        folder = Path.join([session.home, "projects", HalC2.PortableSessions.claude_folder(root)])
        assert Path.dirname(session.path) == folder
        # Claude Code keeps a session's sub-agent transcripts and saved tool results in
        # a folder named by the session, beside its transcript.
        extra = Path.rootname(session.path)
        agent = Path.join(extra, "subagents/agent-a1b2c3.jsonl")
        result = Path.join(extra, "tool-results/toolu_01.txt")
        File.mkdir_p!(Path.dirname(agent))
        File.mkdir_p!(Path.dirname(result))
        File.write!(agent, JSON.encode!(%{"type" => "user", "cwd" => root}) <> "\n")
        File.write!(result, "a long tool output\n")

        put_in(context, [:session, :extra], [
          "subagents/agent-a1b2c3.jsonl",
          "tool-results/toolu_01.txt"
        ])

      "codex" ->
        assert Path.relative_to(session.path, session.home) =~
                 ~r"^sessions/\d{4}/\d{2}/\d{2}/rollout-[^/]+\.jsonl$"

        context

      "pi" ->
        folder = Path.join(session.home, HalC2.PortableSessions.pi_folder(real(root)))
        assert Path.dirname(session.path) == folder
        context
    end
  end

  step ~r/^a copy of the session is placed in (?<where>.+)$/, %{args: [_where]} = context do
    case context.session.driver do
      "gemini" -> gemini_placed!(context, context.move_to)
      "opencode" -> opencode_placed!(context, context.move_to)
      _ -> placed!(context, context.move_to)
    end
  end

  # --- Gemini: an ACP agent that keeps each session in a file ---------------------------

  step ~r/^"(?<title>[^"]+)" runs on Gemini with a native session on "(?<machine>[^"]+)"$/,
       %{args: [title, machine]} = context do
    assert Machines.machine(context, machine) == :local
    run_on_gemini(context, title)
  end

  step "Gemini keeps that session in a chat file under its home, kept per project", context do
    %{session: session} = context
    source = root(context, local(context))
    assert Path.dirname(session.path) == gemini_chats(context, local(context), source)

    assert Path.basename(session.path) =~
             ~r/^session-.+-#{String.slice(session.native, 0, 8)}\.json$/

    assert %{"sessionId" => native, "projectHash" => hash} = JSON.decode!(session.original)
    assert native == session.native
    assert hash == project_hash(source)
    context
  end

  step ~r/^on the next message the agent on "(?<machine>[^"]+)" loads the copy by the session's id$/,
       %{args: [machine]} = context do
    id = World.thread_id(context, context.moved_title)

    run =
      Machines.on(context, machine, Machines, :send_message, [
        id,
        "where are we",
        @selections["gemini"]
      ])

    assert run["status"] == "completed"
    [reply | _] = replies(context, machine, id)
    # It remembers what was said on the other machine without being told again; the
    # message says only where the project now lives.
    assert String.starts_with?(reply, "said: write run-1.txt | <moved>")
    assert String.ends_with?(reply, "</moved>\n\nwhere are we history False")

    requests = gemini_requests(context, machine)
    assert [%{"sessionId" => native, "cwd" => cwd}] = for({"session/load", p} <- requests, do: p)
    assert native == context.session.native
    assert cwd == root(context, machine)
    # No new session was opened in the project (the MC's status check opens one elsewhere).
    refute Enum.any?(requests, &match?({"session/new", %{"cwd" => ^cwd}}, &1))

    [pt] = Machines.on(context, machine, Machines, :entities, [id, "provider-thread"])
    assert pt["nativeThreadRef"]["nativeId"] == native
    assert pt["carriedSession"] == nil
    Map.put(context, :reply, reply)
  end

  # --- OpenCode: a session store of its own, with an export and an import -----------------

  step ~r/^"(?<one>[^"]+)" has OpenCode (?<here>[12]) and "(?<other>[^"]+)" has OpenCode (?<there>[12])$/,
       %{args: [one, here, other, there]} = context do
    versions = %{"1" => "1.19.0", "2" => "2.4.5"}
    Map.put(context, :opencode, %{one => versions[here], other => versions[there]})
  end

  step ~r/^"(?<title>[^"]+)" runs on OpenCode with a native session on "(?<machine>[^"]+)"$/,
       %{args: [title, machine]} = context do
    assert Machines.machine(context, machine) == :local
    HalC2.Test.FakeAcp.services()
    World.put_app_env(:acp_commands, Application.get_env(:hal_c2, :acp_commands, %{}))
    ExUnit.Callbacks.on_exit(fn -> HalC2.Acp.forget("opencode") end)

    for {label, _machine} <- context.machines do
      Machines.on(context, label, Machines, :install_acp, [
        acp_dir(context, label),
        "opencode",
        nil,
        "fake_acp.py",
        opencode_env(context, label)
      ])
    end

    selection = %{"instanceId" => "opencode", "model" => "fake/one"}
    context = World.patch_thread(context, title, %{"modelSelection" => selection})
    assert %{"status" => "completed"} = World.finish_turn(context, title, "write run-1.txt")

    [pt] = HalC2.StreamState.list(World.state(context, title), "provider-thread")
    native = get_in(pt, ["nativeThreadRef", "nativeId"])
    path = Path.join(opencode_store(context, machine), "#{native}.json")
    original = File.read!(path)

    Map.merge(context, %{
      moved_title: title,
      copies: %{machine => {path, original}},
      handoff: %{instance: "opencode", selection: selection},
      session: %{
        driver: "opencode",
        native: native,
        path: path,
        selection: selection,
        said: ["write run-1.txt"],
        extra: [],
        original: original
      }
    })
  end

  step "OpenCode keeps that session in its own session store, exported with its session export",
       context do
    %{session: session} = context
    machine = local(context)
    assert opencode_said(session.original) == session.said

    # What `opencode export` hands over: the session, and the directory it belongs to.
    assert {out, 0} =
             System.cmd(
               "env",
               [
                 "FAKE_ACP_SESSIONS=" <> opencode_store(context, machine),
                 "python3",
                 Path.expand("../../support/fake_acp.py", __DIR__),
                 "export",
                 session.native
               ]
             )

    assert %{"info" => %{"id" => id, "directory" => directory}, "messages" => messages} =
             JSON.decode!(out)

    assert id == session.native
    assert directory == root(context, machine)
    assert messages == JSON.decode!(session.original)
    context
  end

  step "OpenCode on {string} still has the session in {string}",
       %{args: [machine, path]} = context do
    %{session: session} = context
    assert Machines.machine(context, machine) == :local
    assert File.read!(session.path) == session.original
    assert {out, 0} = opencode_export(context, machine)
    assert %{"info" => %{"id" => id} = info, "messages" => [_ | _]} = JSON.decode!(out)
    assert id == session.native
    # OpenCode 1 says the folder in one place, OpenCode 2 in another.
    directory = info["directory"] || info["location"]["directory"]
    assert directory == at(context, machine, path)
    context
  end

  step "OpenCode on {string} has nothing of the session", %{args: [machine]} = context do
    native = context.session.native
    assert {said, 1} = opencode_export(context, machine)
    assert said =~ "Session not found: #{native}"
    store = opencode_store(context, machine)
    kept = Machines.on(context, machine, File, :ls!, [store])
    refute Enum.any?(kept, &String.starts_with?(&1, native))
    context
  end

  step "the session the import placed in OpenCode on {string} is removed",
       %{args: [machine]} = context do
    store = opencode_store(context, machine)
    native = context.session.native

    # It was imported, and OpenCode said so: there was something to remove.
    imports = Machines.on(context, machine, File, :read!, [Path.join(store, "imports.jsonl")])
    assert [%{"id" => ^native}] = json_lines(imports)
    commands = Machines.on(context, machine, File, :read!, [Path.join(store, "commands.jsonl")])
    assert ["session", "delete", native] in Enum.map(json_lines(commands), & &1["argv"])

    assert {said, 1} = opencode_export(context, machine)
    assert said =~ "Session not found: #{native}"
    kept = Machines.on(context, machine, File, :ls!, [store])
    refute Enum.any?(kept, &String.starts_with?(&1, "ses_"))
    context
  end

  # The import is at `opencode import`, held there by the fake (`fake_opencode_cli.py`).
  step "an import of the file on {string} waits for OpenCode, which will stop part way",
       %{args: [machine]} = context do
    store = opencode_store(context, machine)
    Machines.on(context, machine, File, :mkdir_p!, [store])
    [at_import, go] = for name <- ["at-import", "go"], do: Path.join(store, name)
    {_, 0} = System.cmd("mkfifo", [at_import, go])
    env = ["FAKE_OPENCODE_FAULT=held,half" | opencode_env(context, machine)]
    args = [acp_dir(context, machine), "opencode", nil, "fake_acp.py", env]
    Machines.on(context, machine, Machines, :install_acp, args)

    file = [context.thread_file, [project: "shop"]]

    import =
      Task.async(fn -> Machines.on(context, machine, HalC2.ThreadArchive, :import_file, file) end)

    assert {"held\n", 0} = System.cmd("timeout", ["30", "cat", at_import])
    Map.put(context, :waiting_import, %{task: import, go: go, machine: machine})
  end

  step "the waiting import goes on", context do
    %{task: import, go: go, machine: machine} = context.waiting_import
    # The other import came to its end while this one waited.
    assert {:ok, _} = context.imported
    {_, 0} = System.cmd("timeout", ["30", "sh", "-c", ~s(echo > "$1"), "sh", go])

    # It brings no session. Where the other one brought none either, the thread is as it
    # would leave it, and there is no event for the destination to refuse.
    case Task.await(import, 60_000) do
      {:error, message} -> assert message =~ "The import of Alpha failed: the disk is full."
      {:ok, imported} -> assert imported.session == false
    end

    Machines.on(context, machine, Machines, :refuse_changes, [nil])
    context
  end

  step ~r/^"(?<title>[^"]+)" on "(?<machine>[^"]+)" continues no session that OpenCode there lacks$/,
       %{args: [title, machine]} = context do
    id = World.thread_id(context, title)
    [pt] = Machines.on(context, machine, Machines, :entities, [id, "provider-thread"])
    store = opencode_store(context, machine)

    for native <- [pt["carriedSession"]["nativeId"], pt["nativeThreadRef"]["nativeId"]], native do
      path = Path.join(store, "#{native}.json")
      assert Machines.on(context, machine, File, :exists?, [path]), "OpenCode lost #{native}"
    end

    context
  end

  step "OpenCode on {string} has an older copy of the session, in another folder",
       %{args: [machine]} = context do
    store = opencode_store(context, machine)
    folder = Path.join(Path.dirname(root(context, machine)), "elsewhere")
    Machines.on(context, machine, File, :mkdir_p!, [store])

    # The session as "Alpha" has it now; the thread goes on before it is exported.
    own =
      for {extension, text} <- [{".json", context.session.original}, {".dir", folder}],
          into: %{} do
        path = Path.join(store, context.session.native <> extension)
        Machines.on(context, machine, File, :write!, [path, text])
        {path, text}
      end

    Map.put(context, :own_copy, own)
  end

  step "OpenCode on {string} wrongly says it has no such session, and fails to import one",
       %{args: [machine]} = context do
    env = ["FAKE_OPENCODE_FAULT=forgets,half" | opencode_env(context, machine)]
    args = [acp_dir(context, machine), "opencode", nil, "fake_acp.py", env]
    Machines.on(context, machine, Machines, :install_acp, args)
    context
  end

  step "OpenCode on {string} still has its own copy of the session, as it was",
       %{args: [machine]} = context do
    # The thread went on since, so a carried copy would differ from the machine's own.
    refute File.read!(context.session.path) == context.session.original
    store = opencode_store(context, machine)

    # It was asked for the session, so there was something to get wrong.
    asked = Machines.on(context, machine, File, :read!, [Path.join(store, "commands.jsonl")])
    assert asked =~ context.session.native

    for {path, text} <- context.own_copy do
      assert Machines.on(context, machine, File, :exists?, [path]), "#{path} is gone"
      assert Machines.on(context, machine, File, :read!, [path]) == text
    end

    context
  end

  step ~r/^on the next message the agent on "(?<machine>[^"]+)" resumes the imported session by its id$/,
       %{args: [machine]} = context do
    id = World.thread_id(context, context.moved_title)
    %{native: native, selection: selection} = context.session

    run = Machines.on(context, machine, Machines, :send_message, [id, "where are we", selection])
    assert run["status"] == "completed"

    requests = gemini_requests(context, machine)
    opened = for {method, p} <- requests, method in ~w(session/resume session/load), do: p
    assert [%{"sessionId" => ^native, "cwd" => cwd}] = opened
    assert cwd == root(context, machine)
    # No new session was opened in the project (the MC's status check opens one elsewhere).
    refute Enum.any?(requests, &match?({"session/new", %{"cwd" => ^cwd}}, &1))

    # The imported session goes on: what was said on the other machine, then this.
    store = Path.join(opencode_store(context, machine), "#{native}.json")
    said = opencode_said(Machines.on(context, machine, File, :read!, [store]))
    assert ["write run-1.txt", last] = said
    assert String.ends_with?(last, "where are we")

    [pt] = Machines.on(context, machine, Machines, :entities, [id, "provider-thread"])
    assert pt["nativeThreadRef"]["nativeId"] == native
    Map.put(context, :reply, last)
  end

  step ~r/^"(?<title>[^"]+)" runs on Gemini and moved from "(?<from>[^"]+)" to "(?<to>[^"]+)" with its session$/,
       %{args: [title, from, to]} = context do
    assert Machines.machine(context, from) == :local
    context = run_on_gemini(context, title)
    context = move!(context, title, from, to)
    # The chat "laptop" keeps is the one the move copied.
    assert File.read!(context.session.path) == context.session.original
    context
  end

  step ~r/^the copy of the session "(?<machine>[^"]+)" already had is left as it was$/,
       %{args: [machine]} = context do
    assert Machines.machine(context, machine) == :local
    assert %{"sessionCarried" => false} = move_result(context)
    assert File.read!(context.session.path) == context.session.original

    # The work done on the other machine is in its chat there, not in this one.
    {copy, _} = context.copies[context.moved_from]
    there = Machines.on(context, context.moved_from, File, :read!, [copy])
    assert there =~ "work on #{context.moved_from}"
    refute context.session.original =~ "work on #{context.moved_from}"

    id = World.thread_id(context, context.moved_title)
    [pt] = Machines.entities(id, "provider-thread")
    assert pt["carriedSession"] == nil and pt["nativeThreadRef"] == nil
    context
  end

  step ~r/^on the next message the agent on "(?<machine>[^"]+)" continues (?<how>.+)$/,
       %{args: [machine, _how]} = context do
    continue!(context, machine)
  end

  step "it is not sent a transcript of the conversation", context do
    # For OpenCode `context.reply` is the message its agent was sent; the other fakes
    # say in their answer whether a transcript came with it.
    refute context.reply =~ @history

    if context.session.driver not in ["pi", "opencode"],
      do: assert(context.reply =~ "history False")

    context
  end

  # --- recorded working directories --------------------------------------------------

  step "no session is copied to {string}", %{args: [machine]} = context do
    assert %{"sessionCarried" => false} = move_result(context)
    id = World.thread_id(context, context.moved_title)

    for pt <- Machines.on(context, machine, Machines, :entities, [id, "provider-thread"]),
        do: assert(pt["carriedSession"] == nil and pt["nativeThreadRef"] == nil)

    context
  end

  step ~r/^on the next message a new (?<provider>.+) session starts on "(?<machine>[^"]+)" with the handoff$/,
       %{args: [_provider, machine]} = context do
    %{instance: instance, selection: selection} = context.handoff
    id = World.thread_id(context, context.moved_title)
    dir = acp_dir(context, machine)

    assert %{"status" => "completed"} =
             Machines.on(context, machine, Machines, :send_message, [id, "Carry on", selection])

    [prompt | _] =
      Path.join(dir, "acp-inputs.jsonl")
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.reverse()

    prompt = JSON.decode!(prompt)
    assert prompt =~ @history
    assert prompt =~ "write run-1.txt"
    assert prompt =~ "Carry on"

    methods =
      for line <-
            Path.join(dir, "acp-trace.jsonl") |> File.read!() |> String.split("\n", trim: true),
          %{"in" => %{"method" => method}} <- [JSON.decode!(line)],
          do: method

    assert "session/new" in methods, "#{instance} on #{machine} started no session"
    refute Enum.any?(methods, &(&1 in ~w(session/load session/resume)))
    context
  end

  step ~r/^the user was told before the move that (?<provider>.+) will get a summary of the conversation$/,
       %{args: [provider]} = context do
    name = if provider == "a registry ACP agent", do: "acme-agent", else: provider

    assert Enum.any?(
             context[:confirmation] || [],
             &(&1 =~ name and &1 =~ "will get a summary of the conversation")
           ),
           "not told: #{inspect(context[:confirmation])}"

    context
  end

  step ~r/^"(?<title>[^"]+)" runs on (?<provider>Claude|Codex|Pi) and its session records "(?<path>[^"]+)" as (?<record>.+)$/,
       %{args: [title, provider, path, _record]} = context do
    context = run_natively(context, title, provider)
    session = context.session
    assert [_ | _] = cwds = recorded_cwds(session.driver, File.read!(session.path))
    assert Enum.uniq(cwds) == [recorded(session.driver, at(context, local(context), path))]
    context
  end

  step ~r/^the copy records "(?<path>[^"]+)" as (?<record>.+)$/,
       %{args: [path, _record]} = context do
    context = placed!(context, context.move_to)
    copy = Machines.on(context, context.move_to, File, :read!, [context.copy])
    assert [_ | _] = cwds = recorded_cwds(context.session.driver, copy)
    there = recorded(context.session.driver, at(context, context.move_to, path))
    assert Enum.uniq(cwds) == [there]
    context
  end

  step "the session on {string} still records {string}", %{args: [machine, path]} = context do
    assert Machines.machine(context, machine) == :local
    text = File.read!(context.session.path)
    assert text == context.session.original
    here = recorded(context.session.driver, at(context, machine, path))
    assert Enum.uniq(recorded_cwds(context.session.driver, text)) == [here]
    context
  end

  # --- agent homes -------------------------------------------------------------------

  step ~r/^the (?<provider>Claude|Codex|Pi) instance on "(?<machine>[^"]+)" keeps its sessions under (?<setting>[A-Z_]+) "(?<path>[^"]+)"$/,
       %{args: [provider, machine, setting, path]} = context do
    driver = @drivers[provider]
    dir = at(context, machine, path)
    if Machines.machine(context, machine) == :local, do: HalC2.Test.FakeAcp.services()
    Machines.on(context, machine, Machines, :put_instance_env, [driver, setting, dir])
    put_in(context, [Access.key(:homes, %{}), {machine, driver}], dir)
  end

  step "{string} runs on that instance", %{args: [title]} = context do
    run_natively(context, title, "Claude")
  end

  step "the copy is placed under {string} on {string}", %{args: [path, machine]} = context do
    context = placed!(context, machine)
    assert String.starts_with?(context.copy, at(context, machine, path) <> "/")
    context
  end

  step "the session is copied from {string} on {string}", %{args: [path, machine]} = context do
    assert String.starts_with?(context.session.path, at(context, machine, path) <> "/")
    placed!(context, context.move_to)
  end

  step "the copy is placed in the Claude home of the instance {string} runs on at {string}",
       %{args: [_title, machine]} = context do
    context = placed!(context, machine)
    home = Path.join(Machines.user_home(context, machine), ".claude")
    assert String.starts_with?(context.copy, home <> "/projects/")
    context
  end

  step "the session is still in the Claude home on {string}, unchanged",
       %{args: [machine]} = context do
    assert Machines.machine(context, machine) == :local
    assert File.read!(context.session.path) == context.session.original
    context
  end

  step "the user can still resume it with Claude Code on {string}",
       %{args: [machine]} = context do
    root = context.checkouts[machine][title_project(context, machine)].root
    fake = Path.expand("../../support/fake_claude.py", __DIR__)

    {out, status} =
      System.cmd(
        "sh",
        ["-c", ~s(exec python3 -u "$0" --resume "$1" < /dev/null), fake, context.session.native],
        cd: root,
        env: [{"FAKE_SESSIONS", "1"}, {"CLAUDE_CONFIG_DIR", context.session.home}],
        stderr_to_stdout: true
      )

    assert status == 0, out
    context
  end

  # --- thread files --------------------------------------------------------------------

  step "the user exports {string} on {string} and imports the file on {string}",
       %{args: [title, local, other]} = context do
    assert Machines.machine(context, local) == :local
    path = Path.join(Mc.tmp_dir(context.mc, "exports"), "#{World.slug(title)}.hal-c2-thread")
    assert [line] = Mc.run_task(Mix.Tasks.HalC2.Thread.Export, [title, path])
    assert line =~ "Exported #{title}"
    project = context.checkouts[other] |> Map.keys() |> hd()

    assert {:ok, _} =
             Machines.on(context, other, HalC2.ThreadArchive, :import_file, [
               path,
               [project: project]
             ])

    Map.merge(context, %{destination: other, thread_file: path})
  end

  step "the session is placed on {string} as a move would place it",
       %{args: [machine]} = context do
    placed!(context, machine)
  end

  step "the agent on {string} continues the carried session", %{args: [machine]} = context do
    continue!(context, machine)
  end

  # --- moving on and back ------------------------------------------------------------

  step "the cluster also has the machine {string}, with {string} at {string}",
       %{args: [machine, title, path]} = context do
    context = put_in(context, [:machines, machine], Machines.start(context, machine, :cluster))
    clone = at(context, machine, path)
    File.mkdir_p!(Path.dirname(clone))
    World.git!(Path.dirname(clone), ["clone", "-q", context.bare, clone])
    World.git!(clone, ["remote", "set-url", "origin", "git@github.com:#{@repository}.git"])
    id = "#{World.slug(title)}-#{machine}"
    Machines.on(context, machine, Machines, :create_project, [id, title, clone])
    put_in(context, [:checkouts, machine], %{title => %{id: id, root: clone}})
  end

  step ~r/^"(?<title>[^"]+)" moved (?:from "(?<from>[^"]+)" )?to "(?<to>[^"]+)" with its (?<provider>Claude|Codex) session$/,
       %{args: args} = context do
    [title, to, provider] = Enum.reject(args, &(&1 in [nil, "", local(context)]))
    context = run_natively(context, title, provider)
    move!(context, title, local(context), to)
  end

  step "the user worked in {string} on {string}", %{args: [title, machine]} = context do
    id = World.thread_id(context, title)
    selection = @selections[context.session.driver]

    run =
      Machines.on(context, machine, Machines, :send_message, [id, "work on #{machine}", selection])

    assert run["status"] == "completed"
    context
  end

  # Gemini cannot branch a session, so its move back may carry nothing; the step that
  # follows says what became of the session.
  step "{string} moves back to {string}", %{args: [title, to]} = context do
    if context.session.driver == "gemini" do
      from = context.move_to
      id = World.thread_id(context, title)
      move = Machines.on(context, from, HalC2.ThreadMove, :move, [id, to, [confirmed: true]])
      Map.merge(context, %{move: move, moved_from: from, move_to: to})
    else
      move!(context, title, context.move_to, to)
    end
  end

  step "the agent on {string} continues the conversation including the work on {string}",
       %{args: [machine, other]} = context do
    context = continue!(context, machine)
    assert context.reply =~ "work on #{other}"
    context
  end

  step "the copies on {string} and {string} are still there, unchanged",
       %{args: [first, second]} = context do
    for machine <- [first, second] do
      {path, text} = context.copies[machine]
      assert Machines.on(context, machine, File, :read!, [path]) == text
    end

    context
  end

  step "{string} holds both its original copy of the session and the one from {string}",
       %{args: [machine, _other]} = context do
    assert Machines.machine(context, machine) == :local
    assert File.read!(context.session.path) == context.session.original
    id = World.thread_id(context, context.moved_title)
    [pt] = Machines.entities(id, "provider-thread")
    assert %{"carriedSession" => %{"path" => copy}} = pt
    assert copy != context.session.path and File.regular?(copy)
    assert Path.dirname(copy) == Path.dirname(context.session.path)
    context
  end

  step "{string} runs on Codex and {string} has a newer Codex than {string}",
       %{args: [title, newer, older]} = context do
    assert Machines.machine(context, older) == :local
    ["env" | rest] = Machines.on(context, newer, Application, :get_env, [:hal_c2, :codex_command])

    Machines.on(context, newer, Application, :put_env, [
      :hal_c2,
      :codex_command,
      ["env", "FAKE_CODEX_VERSION=0.200.0" | rest]
    ])

    run_natively(context, title, "Codex")
  end

  step "{string} runs on Claude and {string} has an older Claude than {string}",
       %{args: [title, older, newer]} = context do
    assert Machines.machine(context, newer) == :local

    ["env" | rest] =
      Machines.on(context, older, Application, :get_env, [:hal_c2, :claude_command])

    Machines.on(context, older, Application, :put_env, [
      :hal_c2,
      :claude_command,
      ["env", "FAKE_CLAUDE_VERSION=2.0.0" | rest]
    ])

    context |> run_natively(title, "Claude") |> Map.put(:older, older)
  end

  step "the older Claude cannot open the session written by the newer one", context do
    written = for %{"version" => v} <- records(context.session.original), do: v
    assert written != [] and Enum.all?(written, &(Version.compare(&1, "2.0.0") == :gt))

    [command | args] =
      Machines.on(context, context.older, Application, :get_env, [:hal_c2, :claude_command])

    {out, 0} = System.cmd(command, args ++ ["--version"])
    assert out =~ "2.0.0"
    context
  end

  step "a new Claude session starts on {string} with the handoff", %{args: [machine]} = context do
    assert context.remote_prompt =~ @history
    assert context.remote_prompt =~ "write run-1.txt"

    argv =
      Machines.home(context, machine)
      |> Path.join("claude-argv.jsonl")
      |> File.read!()
      |> String.split("\n", trim: true)
      |> List.last()
      |> JSON.decode!()

    refute "--resume" in argv or "--fork-session" in argv
    context
  end

  step "the user is told Claude on {string} could not continue the session and is older than on {string}",
       %{args: [machine, source]} = context do
    id = World.thread_id(context, context.moved_title)
    items = Machines.on(context, machine, Machines, :entities, [id, "turn-item"])

    assert %{"failure" => %{"message" => message}} =
             Enum.find(items, &(get_in(&1, ["failure", "code"]) == "session_not_carried"))

    assert message =~ "Claude on #{machine} could not continue its own session"
    assert message =~ "older than on #{source}"
    context
  end

  step "{string} scans for agent history", %{args: [machine]} = context do
    assert {:ok, scan} = Machines.on(context, machine, HalC2.AgentSessions, :scan, [%{}])
    Map.merge(context, %{scan: scan, scanned: machine})
  end

  step "the session of {string} is marked as already imported", %{args: [_title]} = context do
    machine = context.scanned
    %{id: project} = context.checkouts[machine][title_project(context, machine)]
    root = Path.expand(root(context, machine))

    assert %{"alreadyImported" => true, "projectId" => ^project} =
             Enum.find(context.scan["candidates"], &(&1["path"] == root))

    # Importing the project's history leaves the moved thread's session to the thread,
    # counted as neither imported nor skipped (agent-session-import.feature, "A session
    # a thread already runs is not imported again").
    assert {:ok, %{"importedCount" => 0, "skippedCount" => 0}} =
             Machines.on(context, machine, HalC2.AgentSessions, :import_project, [
               %{"projectId" => project}
             ])

    rows = Machines.on(context, machine, Machines, :rows, [])
    import = "import:#{context.session.driver}:#{context.session.native}"
    refute Enum.any?(rows, fn {_kind, row} -> row["id"] == import end)
    context
  end

  # --- Claude Code's file history --------------------------------------------------

  step "{string} runs on Claude and Claude Code kept file backups for its session",
       %{args: [title]} = context do
    context =
      context
      |> HalC2.Steps.Threads.MovingBetweenMachines.own_worktree(title, "feature/cart")
      |> run_natively(title, "Claude")

    backup = Path.join([context.session.home, "file-history", context.session.native, "3f2a@v1"])
    File.mkdir_p!(Path.dirname(backup))
    File.write!(backup, "# shop\n")
    Map.put(context, :backup, backup)
  end

  step "the file backups stay on {string}", %{args: [machine]} = context do
    assert Machines.machine(context, machine) == :local
    assert File.read!(context.backup) == "# shop\n"
    home = Path.join(Machines.user_home(context, context.move_to), ".claude")

    refute Machines.on(context, context.move_to, File, :exists?, [Path.join(home, "file-history")])

    context
  end

  step "rewinding {string} on {string} uses HAL-C2's checkpoints",
       %{args: [title, machine]} = context do
    context = Map.put(context, :move_to, machine)
    context = HalC2.Steps.Threads.MovingBetweenMachines.rewind_moved(context, title, 0)
    assert {:ok, _} = context.reply
    context
  end

  # --- provider plugins -------------------------------------------------------------------

  step "a provider plugin that declares native sessions", context do
    install_plugin(context, "relay", true)
  end

  step "a provider plugin that does not declare native sessions", context do
    install_plugin(context, "courier", false)
  end

  step "it declares where a session lives and how a copy is placed for another project",
       context do
    module = plugin_module(context.plugin)
    assert :native_sessions in HalC2.Plugins.declared(context.plugin).capabilities
    assert function_exported?(module, :session_files, 2)
    assert function_exported?(module, :place_session, 3)
    context
  end

  step "a thread on it moves to another machine", context do
    title = "Alpha"
    selection = %{"instanceId" => context.plugin, "model" => "#{context.plugin}-1"}
    context = World.patch_thread(context, title, %{"modelSelection" => selection})
    assert %{"status" => "completed"} = World.finish_turn(context, title, "write run-1.txt")
    [pt] = HalC2.StreamState.list(World.state(context, title), "provider-thread")
    native = get_in(pt, ["nativeThreadRef", "nativeId"])
    assert is_binary(native)
    local = local(context)
    [to] = Map.keys(context.machines) -- [local]
    id = World.thread_id(context, title)
    move = Machines.on(context, local, HalC2.ThreadMove, :move, [id, to, [confirmed: true]])

    Map.merge(context, %{
      moved_title: title,
      move: move,
      move_to: to,
      plugin_session: %{native: native, selection: selection}
    })
  end

  step "its session is carried the way the plugin declares", context do
    assert %{"sessionCarried" => true} = move_result(context)
    %{move_to: to, plugin: plugin, plugin_session: %{native: native} = session} = context
    from = root(context, local(context))
    here = root(context, to)

    # The plugin placed the copy where it keeps sessions for the checkout there.
    copy = plugin_session_path(context, to, plugin, native, here)
    original = File.read!(plugin_session_path(context, local(context), plugin, native, from))
    assert Machines.on(context, to, File, :read!, [copy]) == moved(original, from, here)

    id = World.thread_id(context, context.moved_title)
    [pt] = Machines.on(context, to, Machines, :entities, [id, "provider-thread"])
    assert %{"carriedSession" => %{"driver" => ^plugin, "nativeId" => ^native}} = pt

    # The next message branches a new session from the copy, which stays as it arrived.
    run = Machines.on(context, to, Machines, :send_message, [id, "Carry on", session.selection])
    assert run["status"] == "completed"
    [reply | _] = replies(context, to, id)
    refute reply =~ "with the history"
    assert [_, branch] = Regex.run(~r/session (\S+) holds 2 messages/, reply)
    assert branch != native
    assert Machines.on(context, to, File, :read!, [copy]) == moved(original, from, here)
    context
  end

  step "the next message on the destination starts a new session with the handoff", context do
    assert %{"sessionCarried" => false} = move_result(context)
    %{move_to: to, plugin_session: session} = context
    id = World.thread_id(context, context.moved_title)

    for pt <- Machines.on(context, to, Machines, :entities, [id, "provider-thread"]),
        do: assert(pt["carriedSession"] == nil and pt["nativeThreadRef"] == nil)

    run = Machines.on(context, to, Machines, :send_message, [id, "Carry on", session.selection])
    assert run["status"] == "completed"
    [reply | _] = replies(context, to, id)
    assert [_, started] = Regex.run(~r/session (\S+) holds 1 messages with the history/, reply)
    assert started != session.native
    context
  end

  # --- helpers ---------------------------------------------------------------------------

  # The ACP registry's Gemini is the fake Gemini CLI on every machine (`fake_gemini.py`),
  # keeping its chats under the machine's user home. Runs a turn on it and remembers
  # the chat file the session is kept in.
  defp run_on_gemini(context, title) do
    HalC2.Test.FakeAcp.services()
    World.put_app_env(:acp_commands, Application.get_env(:hal_c2, :acp_commands, %{}))

    ExUnit.Callbacks.on_exit(fn ->
      HalC2.Acp.forget("gemini")
      :persistent_term.erase({HalC2.Acp.Catalog, :index})
    end)

    for {label, _machine} <- context.machines do
      home = Machines.user_home(context, label)

      Machines.on(context, label, Machines, :install_acp, [
        acp_dir(context, label),
        "gemini",
        "gemini",
        "fake_gemini.py",
        ["FAKE_GEMINI_HOME=" <> home]
      ])
    end

    selection = @selections["gemini"]
    context = World.patch_thread(context, title, %{"modelSelection" => selection})
    assert %{"status" => "completed"} = World.finish_turn(context, title, "write run-1.txt")

    [pt] = HalC2.StreamState.list(World.state(context, title), "provider-thread")
    native = get_in(pt, ["nativeThreadRef", "nativeId"])
    machine = local(context)
    chats = gemini_chats(context, machine, root(context, machine))
    assert [path] = Path.wildcard(Path.join(chats, "session-*.json"))
    original = File.read!(path)

    Map.merge(context, %{
      moved_title: title,
      copies: %{machine => {path, original}},
      handoff: %{instance: "gemini", selection: selection},
      session: %{
        driver: "gemini",
        native: native,
        path: path,
        home: Path.join(Machines.user_home(context, machine), ".gemini"),
        said: ["write run-1.txt"],
        extra: [],
        original: original
      }
    })
  end

  # The fake OpenCode's session store on `machine` (`FAKE_ACP_SESSIONS`).
  defp opencode_store(context, machine),
    do: Path.join(acp_dir(context, machine), "opencode-store")

  # Which store and which version of OpenCode `machine` has (`fake_opencode_cli.py`).
  defp opencode_env(context, machine) do
    version = get_in(context, [Access.key(:opencode, %{}), machine])

    ["FAKE_ACP_SESSIONS=" <> opencode_store(context, machine)] ++
      if(version, do: ["FAKE_ACP_VERSION=" <> version], else: [])
  end

  # What OpenCode on `machine` says when asked for the session: `{what it wrote, status}`,
  # with stderr in it only where it fails, as an export writes a line there too.
  defp opencode_export(context, machine) do
    args =
      opencode_env(context, machine) ++
        ["python3", Path.expand("../../support/fake_acp.py", __DIR__)] ++
        if(String.starts_with?(get_in(context, [:opencode, machine]), "2."),
          do: ["session"],
          else: []
        ) ++ ["export", context.session.native]

    case System.cmd("env", args, stderr_to_stdout: true) do
      {_out, 0} -> System.cmd("env", args)
      failed -> failed
    end
  end

  defp json_lines(text),
    do: text |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)

  # What the user said in a stored OpenCode session, oldest first.
  defp opencode_said(text) do
    for %{"info" => %{"role" => "user"}, "parts" => parts} <- JSON.decode!(text),
        do: Enum.map_join(parts, & &1["text"])
  end

  # OpenCode's own import put the session in the destination's store under its id,
  # belonging to the destination's checkout, and the thread there carries it.
  defp opencode_placed!(context, machine) do
    %{session: session} = context
    store = opencode_store(context, machine)
    dest = root(context, machine)
    copy = Path.join(store, "#{session.native}.json")
    assert Machines.on(context, machine, File, :exists?, [copy]), "nothing imported at #{copy}"

    assert JSON.decode!(Machines.on(context, machine, File, :read!, [copy])) ==
             JSON.decode!(session.original)

    assert Machines.on(context, machine, File, :read!, [Path.join(store, "#{session.native}.dir")]) ==
             real(dest)

    # It was imported once, run in the destination project, already saying it belongs there.
    imports = Machines.on(context, machine, File, :read!, [Path.join(store, "imports.jsonl")])

    assert [%{"id" => id, "directory" => ^dest, "cwd" => cwd}] =
             imports |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)

    assert id == session.native
    assert Path.basename(cwd) == Path.basename(dest)

    thread = World.thread_id(context, context.moved_title)
    [pt] = Machines.on(context, machine, Machines, :entities, [thread, "provider-thread"])
    native = session.native
    assert %{"carriedSession" => %{"nativeId" => ^native, "driver" => "opencode"}} = pt
    Map.put(context, :copy, copy)
  end

  # What the system says `dir` leads to, apart from the MC's own way of working it out.
  defp real(dir), do: System.cmd("pwd", ["-P"], cd: dir) |> elem(0) |> String.trim_trailing()

  # The working directory `driver` records when run in `dir`: Claude and Pi the real
  # path of where they are, Codex what it is given.
  defp recorded("codex", dir), do: dir
  defp recorded(_driver, dir), do: real(dir)

  defp project_hash(root), do: :crypto.hash(:sha256, root) |> Base.encode16(case: :lower)

  # Where Gemini CLI keeps the chats of the project at `root` on `machine`.
  defp gemini_chats(context, machine, root),
    do:
      Path.join([
        Machines.user_home(context, machine),
        ".gemini/tmp",
        project_hash(root),
        "chats"
      ])

  # What the fake Gemini on `machine` was asked, as `{method, params}`, oldest first.
  defp gemini_requests(context, machine) do
    path = Path.join(acp_dir(context, machine), "acp-trace.jsonl")

    for line <-
          Machines.on(context, machine, File, :read!, [path]) |> String.split("\n", trim: true),
        %{"in" => %{"method" => method} = message} <- [JSON.decode!(line)],
        do: {method, message["params"] || %{}}
  end

  # The copy on `machine` is among the chats of its own checkout, under the name it
  # had, saying it belongs to that project and otherwise as it was.
  defp gemini_placed!(context, machine) do
    %{session: session} = context
    dest = root(context, machine)
    copy = Path.join(gemini_chats(context, machine, dest), Path.basename(session.path))
    assert Machines.on(context, machine, File, :exists?, [copy]), "no copy at #{copy}"

    placed = JSON.decode!(Machines.on(context, machine, File, :read!, [copy]))
    original = JSON.decode!(session.original)
    assert placed == Map.put(original, "projectHash", project_hash(dest))
    assert placed["projectHash"] != original["projectHash"]

    id = World.thread_id(context, context.moved_title)
    [pt] = Machines.on(context, machine, Machines, :entities, [id, "provider-thread"])
    native = session.native
    assert %{"carriedSession" => %{"path" => ^copy, "nativeId" => ^native}} = pt
    Map.put(context, :copy, copy)
  end

  # "~/..." on a machine: under its user home.
  defp at(context, machine, "~/" <> rest),
    do: Path.join(Machines.user_home(context, machine), rest)

  defp local(context), do: hd(for {label, :local} <- context.machines, do: label)

  defp title_project(context, machine), do: context.checkouts[machine] |> Map.keys() |> hd()

  defp root(context, machine),
    do: context.checkouts[machine][title_project(context, machine)].root

  # Runs a turn on `provider` so the thread has a native session in the provider's own
  # home, and remembers where it is, what it held and what the user said in it.
  defp run_natively(context, title, provider) do
    driver = @drivers[provider]
    context = setup_provider(context, driver)

    context =
      if driver == "codex",
        do: context,
        else: World.patch_thread(context, title, %{"modelSelection" => @selections[driver]})

    said = ["write run-1.txt"]

    for text <- said,
        do: assert(%{"status" => "completed"} = World.finish_turn(context, title, text))

    state = World.state(context, title)
    [pt] = HalC2.StreamState.list(state, "provider-thread")
    native = get_in(pt, ["nativeThreadRef", "nativeId"])
    machine = local(context)
    home = home(context, machine, driver)
    cwd = World.thread(context, title)["worktreePath"] || root(context, machine)
    path = session_path(driver, home, native, cwd)
    assert File.regular?(path), "no #{provider} session at #{path}"

    original = File.read!(path)

    Map.merge(context, %{
      moved_title: title,
      copies: %{machine => {path, original}},
      session: %{
        driver: driver,
        native: native,
        path: path,
        home: home,
        said: said,
        extra: [],
        original: original
      }
    })
  end

  @doc """
  Runs a turn on an agent whose session stays where it is: the fake ACP agent is that
  agent on every machine, logging under `acp_dir/2`.
  """
  def run_handed_over(context, title, provider) do
    {instance, agent_id} = @handoffs[provider]
    HalC2.Test.FakeAcp.services()
    World.put_app_env(:acp_commands, Application.get_env(:hal_c2, :acp_commands, %{}))

    ExUnit.Callbacks.on_exit(fn ->
      HalC2.Acp.forget(instance)
      if agent_id, do: :persistent_term.erase({HalC2.Acp.Catalog, :index})
    end)

    for {label, _machine} <- context.machines,
        do:
          Machines.on(context, label, Machines, :install_acp, [
            acp_dir(context, label),
            instance,
            agent_id
          ])

    selection = %{"instanceId" => instance, "model" => "fake/one"}
    context = World.patch_thread(context, title, %{"modelSelection" => selection})
    assert %{"status" => "completed"} = World.finish_turn(context, title, "write run-1.txt")

    Map.merge(context, %{moved_title: title, handoff: %{instance: instance, selection: selection}})
  end

  def acp_dir(context, machine) do
    case Machines.machine(context, machine) do
      :local -> Path.join([context.mc.home, "tmp", "fake-acp"])
      %{home: home} -> Path.join(home, "fake-acp")
    end
  end

  # A provider plugin on every machine that keeps its own sessions, one JSON line per
  # message under `~/.<id>/sessions/<cwd, slashes as dashes>/<id>.jsonl`; with
  # `sessions?` it declares native sessions and how they are carried.
  defp install_plugin(context, id, sessions?) do
    source = plugin_source(id, sessions?)

    for {label, _machine} <- context.machines do
      if label == local(context) do
        Mc.ensure(HalC2.Settings)
        Mc.ensure(HalC2.Plugins)
      end

      dir = Path.join(Machines.home(context, label), "plugins")
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "#{id}.ex"), source)
      {:ok, _} = Machines.on(context, label, HalC2.Plugins, :handle, ["rescan", %{}])
      {:ok, _} = Machines.on(context, label, HalC2.Plugins, :handle, ["enable", %{"id" => id}])
    end

    Map.put(context, :plugin, id)
  end

  defp plugin_module(id), do: Module.concat(HalC2PluginFixture, Macro.camelize(id))

  defp plugin_session_path(context, machine, id, native, cwd),
    do:
      Path.join([
        Machines.user_home(context, machine),
        ".#{id}",
        "sessions",
        String.replace(cwd, "/", "-"),
        "#{native}.jsonl"
      ])

  defp plugin_source(id, sessions?) do
    capabilities = if sessions?, do: [:native_sessions], else: []

    carrying =
      if sessions?,
        do: ~S"""
          def session_files(native_id, cwd) do
            path = path(native_id, cwd)
            if File.regular?(path), do: [{Path.basename(path), path}], else: []
          end

          def place_session([{main, _} | _] = files, from, to) do
            dir = Path.dirname(path("copy", to))
            File.mkdir_p!(dir)

            for {name, source} <- files, path = Path.join(dir, name), not File.exists?(path) do
              source
              |> File.stream!()
              |> Stream.map(&String.replace(&1, JSON.encode!(from), JSON.encode!(to)))
              |> Stream.into(File.stream!(path))
              |> Stream.run()
            end

            {:ok, Path.rootname(main)}
          end
        """,
        else: ""

    """
    defmodule #{inspect(plugin_module(id))} do
      @behaviour HalC2.Plugins.ProviderAdapter
      alias HalC2.Orchestration.TurnWriter

      @provider #{inspect(%{driver: id, name: Macro.camelize(id), capabilities: capabilities, models: [%{slug: "#{id}-1", name: "#{Macro.camelize(id)} One"}]})}

      def manifest,
        do: %{id: #{inspect(id)}, name: #{inspect(Macro.camelize(id))}, version: "1.0.0", api_version: 1, settings: [], provider: @provider}

      def start_turn(thread_id, turn) do
        {:ok, _} =
          DynamicSupervisor.start_child(HalC2.Plugins.sessions(#{inspect(id)}), %{
            id: :turn,
            start: {Task, :start_link, [fn -> run(thread_id, turn) end]},
            restart: :temporary
          })

        :ok
      end

    #{carrying}

      # Continues its session, branches a new one from a carried copy, or starts one.
      defp run(thread_id, turn) do
        ids = Map.put(turn.ids, :provider_turn, "provider-turn:#{id}:\#{turn.ids.run}")
        state = %{thread_id: thread_id, turn: %{turn | ids: ids}, items: %{}, buffer: %{}, flush_timer: nil}
        TurnWriter.started(state)

        {session, earlier} =
          case turn do
            %{fork: %{carried: true, thread: copy}} -> {fresh(), File.read!(path(copy, turn.cwd))}
            %{native_thread_id: native} when is_binary(native) -> {native, ""}
            _ -> {fresh(), ""}
          end

        path = path(session, turn.cwd)
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, earlier <> JSON.encode!(%{"cwd" => turn.cwd, "user" => turn.text}) <> "\\n", [:append])
        count = path |> File.read!() |> String.split("\\n", trim: true) |> length()

        if session != turn.native_thread_id do
          TurnWriter.commit(state, fn stream ->
            [
              HalC2.Orchestration.upsert(stream, "provider-thread", ids.provider_thread, fn thread ->
                Map.put(thread, "nativeThreadRef", HalC2.Orchestration.Entities.provider_ref(session, ids.driver))
              end)
            ]
          end)
        end

        history = if turn.text =~ "<conversation_history>", do: " with the history", else: ""
        text = "session \#{session} holds \#{count} messages\#{history}"
        state = TurnWriter.ensure_item(state, "answer", :assistant)
        TurnWriter.finish_item(state, "answer", "completed", &Map.merge(&1, %{"text" => text, "streaming" => false}))
        TurnWriter.finish(state, "completed", nil)
      end

      defp fresh, do: "#{id}-\#{System.unique_integer([:positive])}"

      defp path(session, cwd) do
        home = Application.get_env(:hal_c2, :agent_sessions_home) || System.user_home!()
        Path.join([home, ".#{id}", "sessions", String.replace(cwd, "/", "-"), session <> ".jsonl"])
      end
    end
    """
  end

  defp move_result(%{move: {:ok, %{"status" => "moved"} = result}}), do: result
  defp move_result(context), do: flunk("not moved: #{inspect(context[:move])}")

  # Pi is the scripted fake Pi on every machine; Claude and Codex are always there.
  defp setup_provider(context, "pi") do
    context = HalC2.Test.FakeAcp.install_pi(context, %{}, enabled: true)

    for {label, machine} <- context.machines,
        machine != :local,
        do:
          Machines.on(context, label, Machines, :install_pi, [Path.join(machine.home, "fake-pi")])

    context
  end

  defp setup_provider(context, _driver), do: context

  # Where `driver` keeps sessions on `machine`: an instance's custom home, else the
  # default under the machine's user home.
  defp home(context, machine, driver) do
    context[:homes][{machine, driver}] ||
      Path.join(
        Machines.user_home(context, machine),
        %{"claudeAgent" => ".claude", "codex" => ".codex", "pi" => ".pi/agent/sessions"}[driver]
      )
  end

  defp session_path("codex", home, native, _root),
    do: home |> Path.join("sessions/*/*/*/rollout-*-#{native}.jsonl") |> Path.wildcard() |> hd()

  defp session_path("claudeAgent", home, native, root),
    do:
      Path.join([home, "projects", HalC2.PortableSessions.claude_folder(root), "#{native}.jsonl"])

  defp session_path("pi", _home, native, _root), do: native

  # Where the destination keeps its copy: where its provider looks for sessions of
  # its own checkout.
  defp copy_path(context, machine, %{driver: driver, path: path} = session) do
    home = home(context, machine, driver)
    root = root(context, machine)

    case driver do
      "codex" ->
        Path.join(home, Path.relative_to(path, session.home))

      "claudeAgent" ->
        Path.join([
          home,
          "projects",
          HalC2.PortableSessions.claude_folder(root),
          Path.basename(path)
        ])

      "pi" ->
        Path.join([home, HalC2.PortableSessions.pi_folder(real(root)), Path.basename(path)])
    end
  end

  # The copy on `machine` is where its provider looks, with each recorded working
  # directory moved to its checkout, beside the session's other files; the thread's
  # provider thread there carries it.
  defp placed!(context, machine) do
    %{session: session} = context
    copy = copy_path(context, machine, session)
    assert Machines.on(context, machine, File, :exists?, [copy]), "no copy at #{copy}"
    placed = Machines.on(context, machine, File, :read!, [copy])
    source = root(context, local(context))
    from = recorded(session.driver, source)
    to = recorded(session.driver, root(context, machine))
    assert records(placed) == records(moved(session.original, from, to))
    refute placed =~ ~s("#{from}")

    for name <- session.extra do
      path = Path.join(Path.rootname(copy), name)
      assert Machines.on(context, machine, File, :exists?, [path]), "no #{name} beside the copy"
    end

    id = World.thread_id(context, context.moved_title)
    [pt] = Machines.on(context, machine, Machines, :entities, [id, "provider-thread"])
    assert %{"carriedSession" => %{"path" => ^copy}} = pt
    Map.put(context, :copy, copy)
  end

  # Asks the agent on `machine` where it is: it branched a new session from the
  # carried copy, so it remembers the earlier messages without being sent them.
  defp continue!(context, machine) do
    id = World.thread_id(context, context.moved_title)
    driver = context.session.driver

    run =
      Machines.on(context, machine, Machines, :send_message, [
        id,
        "where are we",
        @selections[driver]
      ])

    assert run["status"] == "completed"
    [reply | _] = replies(context, machine, id)
    refute reply =~ @history

    for text <- context.session.said, do: assert(reply =~ text)
    root = root(context, machine)
    home = Machines.home(context, machine)

    case driver do
      "codex" ->
        assert reply =~ "history False"
        [fork | _] = codex_requests(context, machine, "thread/fork") |> Enum.reverse()
        assert fork["cwd"] == root

      "claudeAgent" ->
        assert reply =~ "fork True history False"

        argv =
          home |> Path.join("claude-argv.jsonl") |> File.read!() |> String.split("\n", trim: true)

        argv = argv |> List.last() |> JSON.decode!()
        assert "--fork-session" in argv
        [copy] = for {"--resume", path} <- Enum.zip(argv, tl(argv)), do: path
        assert String.ends_with?(copy, ".jsonl")

      "pi" ->
        assert [start | _] =
                 for(
                   %{"start" => %{"argv" => argv} = start} <- pi_log(context, machine),
                   "--fork" in argv,
                   do: start
                 )
                 |> Enum.reverse()

        assert start["cwd"] == real(root)
    end

    Map.put(context, :reply, reply)
  end

  # Moves the thread from where it lives, confirming what stays behind; remembers the
  # copy the destination got and what it holds.
  defp move!(context, title, from, to) do
    id = World.thread_id(context, title)

    assert {:ok, %{"status" => "moved", "sessionCarried" => true}} =
             Machines.on(context, from, HalC2.ThreadMove, :move, [id, to, [confirmed: true]])

    [pt] = Machines.on(context, to, Machines, :entities, [id, "provider-thread"])
    copy = pt["carriedSession"]["path"]
    text = Machines.on(context, to, File, :read!, [copy])

    context
    |> Map.put(:move_to, to)
    |> Map.update(:copies, %{to => {copy, text}}, &Map.put(&1, to, {copy, text}))
  end

  defp codex_requests(context, machine, method) do
    path = Path.join(Machines.home(context, machine), "codex-requests.log")

    for line <- path |> File.read!() |> String.split("\n", trim: true),
        %{"method" => ^method, "params" => params} <- [JSON.decode!(line)],
        do: params
  end

  defp pi_log(context, machine) do
    path =
      case Machines.machine(context, machine) do
        :local -> Path.join(HalC2.Test.FakeAcp.fake(context, "pi").dir, "log.jsonl")
        %{home: home} -> Path.join([home, "fake-pi", "log.jsonl"])
      end

    # The fake Pi outlives the reply and may still be appending.
    path |> File.read!() |> HalC2.Test.Jsonl.decode()
  end

  # The working directories a session records: every Claude entry's, Codex's session
  # and turn contexts', Pi's header's.
  defp recorded_cwds(driver, text) do
    for record <- records(text), cwd = recorded_cwd(driver, record), do: cwd
  end

  defp recorded_cwd("claudeAgent", record), do: record["cwd"]

  defp recorded_cwd("codex", %{"type" => type, "payload" => payload})
       when type in ~w(session_meta turn_context),
       do: payload["cwd"]

  defp recorded_cwd("pi", %{"type" => "session", "cwd" => cwd}), do: cwd
  defp recorded_cwd(_driver, _record), do: nil

  # The session as it should read on the destination: each recorded working directory
  # moved from `from` to `to`.
  defp moved(text, from, to), do: String.replace(text, ~s("#{from}"), ~s("#{to}"))

  defp records(text),
    do: for(line <- String.split(text, "\n", trim: true), do: JSON.decode!(line))

  defp replies(context, machine, id) do
    Machines.on(context, machine, Machines, :entities, [id, "message"])
    |> Enum.filter(&(&1["role"] == "assistant"))
    |> Enum.sort_by(& &1["createdAt"], :desc)
    |> Enum.map(& &1["text"])
  end
end
