defmodule HalC2.Steps.Orchestration.McpThreadToolsLaunch do
  @moduledoc """
  Steps for `features/mc/orchestration/mcp-thread-tools.feature` about what a launch
  starts from and commits (`hal_c2_thread_launch`, `create_threads`), the upload URL an
  MCP client gets, pending-request reads and the model `task_status` reports.

  The project's remote is a bare repository in the scenario's own directory, so a
  fetch never leaves the machine.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.Mc.World

  # --- what a new worktree starts from ---------------------------------------------

  step "{string}'s default branch on its remote is {string}",
       %{args: [project, "origin/" <> branch]} = context do
    root = World.project(context, project).root
    origin = origin(context, root, branch)
    # The remote moved on since the checkout last fetched.
    tip = advance(context, origin, branch, "upstream.txt")
    callers_branch(context, root, branch)
    Map.put(context, :origin_tip, tip)
  end

  # The branch the caller's thread records is a real one with work of its own, so a
  # launch based on it differs from one based on the default branch.
  defp callers_branch(context, root, default) do
    id = World.thread_id(context, "caller")
    branch = StreamState.get(HalC2.Streams.state(id), "thread")[id]["branch"]

    if is_binary(branch) and branch != default do
      World.git!(root, ["checkout", "-q", "-B", branch])
      World.commit!(root, %{"caller.txt" => "caller's work\n"}, "caller's work")
      World.git!(root, ["checkout", "-q", default])
    end
  end

  step "the agent of {string} launches an independent thread in {string} in a new worktree without naming a base",
       %{args: [caller, project]} = context do
    context = World.worktree_setup(context)
    launch_worktree(context, caller, project, %{}, "independent")
  end

  step "the new worktree is based on a freshly fetched {string}, not on {string}",
       %{args: ["origin/" <> branch, other]} = context do
    root = World.project(context, "demo").root
    head = worktree_head(context, "independent")
    assert head == context.origin_tip
    assert head == World.git!(root, ["rev-parse", "origin/#{branch}"])
    refute head == World.git!(root, ["rev-parse", other])
    context
  end

  step "a launch that names {string} as its base is based on it", %{args: [base]} = context do
    context = launch_worktree(context, "caller", "demo", %{"baseRef" => base}, "named")
    root = World.project(context, "demo").root
    assert worktree_head(context, "named") == World.git!(root, ["rev-parse", base])
    context
  end

  step "the server setting to start new worktrees from origin is enabled and {string} is ahead of local {string}",
       %{args: ["origin/" <> branch, branch]} = context do
    root = World.project(context, "demo").root
    origin = origin(context, root, branch)
    tip = advance(context, origin, branch, "ahead.txt")
    context = World.update_settings(context, %{"newWorktreesStartFromOrigin" => true})
    Map.put(context, :origin_tip, tip)
  end

  step "an agent calls {string} with a worktree strategy targeting {string}",
       %{args: ["hal_c2_thread_launch", base]} = context do
    context = World.worktree_setup(context)
    launch_worktree(context, "caller", "demo", %{"baseRef" => base}, "targeted")
  end

  step "the new worktree starts from the fetched {string} rather than the stale local {string}",
       %{args: ["origin/" <> _, local]} = context do
    root = World.project(context, "demo").root
    head = worktree_head(context, "targeted")
    assert head == context.origin_tip
    refute head == World.git!(root, ["rev-parse", local])
    context
  end

  # --- a worktree git cannot make ----------------------------------------------------

  step "the project {string} is a folder that is not a git repository",
       %{args: [project]} = context do
    folder = HalC2.Test.Mc.tmp_dir(context.mc, project)
    World.create_project(context, project, %{"workspaceRoot" => folder})
  end

  step "the project {string} has the local branch {string}",
       %{args: [project, branch]} = context do
    context = World.create_project(context, project)
    World.git!(World.project(context, project).root, ["branch", branch])
    context
  end

  step(
    "an agent launches a thread in {string} in a new worktree",
    %{args: [project]} = context,
    do: refused_worktree(context, project, %{})
  )

  step(
    "an agent launches a thread in {string} in a new worktree on the branch {string}",
    %{args: [project, branch]} = context,
    do: refused_worktree(context, project, %{"branch" => branch})
  )

  step "the launch is refused saying {string} is not a git repository",
       %{args: [project]} = context do
    assert {:error, "invalid_request", message} = context.mcp_result
    assert message =~ ~s("#{project}")
    assert message =~ "is not a git repository"
    refute File.exists?(Path.join(World.project(context, project).root, ".git"))
    context
  end

  step "the launch is refused naming {string} as the branch in the way",
       %{args: [branch]} = context do
    assert {:error, "invalid_request", message} = context.mcp_result
    assert message =~ ~s(beside its branch "#{branch}")
    # Nothing is left of it in the repository.
    assert git_left(context.launched_in) == context.git_before
    context
  end

  # An agent in a project of its own launches; the threads and the repository as they were
  # before are kept to compare.
  defp refused_worktree(context, project, strategy) do
    context =
      context
      |> World.worktree_setup()
      |> World.launch_titled("caller", "demo", "wait for it")

    World.await_runs(context, "caller", ["running"])
    root = World.project(context, project).root

    context =
      Map.merge(context, %{
        all_threads_before: all_threads(Map.values(context.threads)),
        launched_in: root,
        git_before: git_left(root)
      })

    result =
      World.mcp_tool(context, "caller", "hal_c2_thread_launch", %{
        "projectId" => World.project(context, project).id,
        "title" => "Tidy up",
        "message" => "list the files",
        "workspaceStrategy" => Map.put(strategy, "type", "worktree")
      })

    Map.put(context, :mcp_result, result)
  end

  defp git_left(root) do
    if File.dir?(Path.join(root, ".git")),
      do: {World.git!(root, ~w(for-each-ref refs/heads)), World.git!(root, ~w(worktree list))}
  end

  # A bare repository with the checkout's `branch` as `origin`, its default branch.
  defp origin(context, root, branch) do
    origin = HalC2.Test.Mc.tmp_dir(context.mc, "origin")
    World.git!(origin, ["init", "-q", "--bare", "-b", branch])
    World.git!(root, ["remote", "add", "origin", origin])
    World.git!(root, ["push", "-q", "origin", branch])
    World.git!(root, ["fetch", "-q", "origin"])
    World.git!(root, ["remote", "set-head", "origin", branch])
    origin
  end

  # A commit pushed to `origin`'s `branch` from another clone; its id.
  defp advance(context, origin, branch, file) do
    clone = HalC2.Test.Mc.tmp_dir(context.mc, "upstream-clone")
    World.git!(clone, ["clone", "-q", "-b", branch, origin, "."])
    World.git!(clone, ~w(config user.email t@example.com))
    World.git!(clone, ~w(config user.name test))
    World.commit!(clone, %{file => "from upstream\n"}, "upstream work")
    World.git!(clone, ["push", "-q", "origin", branch])
    World.git!(clone, ~w(rev-parse HEAD))
  end

  defp launch_worktree(context, caller, project, strategy, name) do
    result =
      World.mcp_tool(context, caller, "hal_c2_thread_launch", %{
        "projectId" => World.project(context, project).id,
        "title" => "Independent #{name}",
        "message" => "list the files",
        "workspaceStrategy" => Map.put(strategy, "type", "worktree")
      })

    assert {:ok, %{"threadId" => id}} = result
    context |> Map.put(:mcp_result, result) |> put_in([:threads, name], id)
  end

  defp worktree_head(context, name) do
    id = World.thread_id(context, name)

    state =
      World.await_state(context, name, fn state ->
        is_binary(StreamState.get(state, "thread")[id]["worktreePath"])
      end)

    path = StreamState.get(state, "thread")[id]["worktreePath"]
    World.git!(path, ~w(rev-parse HEAD))
  end

  # --- a model the provider does not offer -------------------------------------------

  step "the agent of {string} launches a thread in {string} on a model its provider does not offer",
       %{args: [caller, project]} = context do
    context = Map.put(context, :all_threads_before, all_threads(Map.values(context.threads)))

    result =
      World.mcp_tool(context, caller, "hal_c2_thread_launch", %{
        "projectId" => World.project(context, project).id,
        "title" => "Unoffered",
        "message" => "say hi",
        "modelSelection" => %{"instanceId" => "codex", "model" => "no-such-model"}
      })

    Map.put(context, :mcp_result, result)
  end

  # --- the first run commits with its thread ------------------------------------------

  step "an agent launches a new thread with an initial message via hal_c2_thread_launch or create_threads",
       context do
    caller = World.thread_id(context, "caller")
    launched = "thread:mcp:#{caller}:launch:atomic"
    created = "thread:mcp:#{caller}:atomic:0"
    for id <- [launched, created], do: :ok = HalC2.Streams.subscribe(id, self(), nil)

    assert {:ok, %{"threadId" => ^launched}} =
             World.mcp_tool(context, "caller", "hal_c2_thread_launch", %{
               "clientRequestId" => "atomic",
               "title" => "Launched",
               "message" => "say launched"
             })

    assert {:ok, %{"threads" => [%{"threadId" => ^created}]}} =
             World.mcp_tool(context, "caller", "create_threads", %{
               "clientRequestId" => "atomic",
               "threads" => [%{"prompt" => "say created"}]
             })

    Map.put(context, :atomic, [launched, created])
  end

  step "the thread and its initial run are committed together so clients see it in Working immediately",
       context do
    for id <- context.atomic do
      kinds = for event <- first_commit(id), do: event.kind
      assert "thread" in kinds and "run" in kinds, "#{id} first showed #{inspect(kinds)}"
    end

    context
  end

  step "if the initial message is refused, no empty thread is left behind", context do
    # A stream puts its sidebar row after a debounce: flush each thread's before reading
    # the sidebar, or the launches above may not be in it yet, nor a thread the refused
    # launch left behind.
    ids = Map.values(context.threads) ++ context.atomic
    before = all_threads(ids)

    assert {:error, _, _} =
             World.mcp_tool(context, "caller", "hal_c2_thread_launch", %{
               "clientRequestId" => "refused",
               "title" => "Refused",
               "message" => "look",
               "attachments" => [
                 %{
                   "type" => "file",
                   "id" => "pending-never-uploaded",
                   "name" => "gone.txt",
                   "mimeType" => "text/plain",
                   "sizeBytes" => 1
                 }
               ]
             })

    refused = "thread:mcp:#{World.thread_id(context, "caller")}:launch:refused"
    assert all_threads([refused | ids]) == before
    context
  end

  # The first commit a subscriber of a stream that had nothing yet is sent.
  defp first_commit(id) do
    receive do
      {:hal_c2_stream, ^id, {:events, [_ | _] = events}} -> events
      {:hal_c2_stream, ^id, {:events, [_ | _] = events, _seq}} -> events
    after
      5_000 -> flunk("#{id} was never committed")
    end
  end

  defp all_threads(flush) do
    for id <- flush, do: :ok = HalC2.Streams.flush_shell(id)
    all_threads()
  end

  defp all_threads do
    Enum.sort(
      for {{_mc, id}, {"thread", row}} <- HalC2.Shell.rows(), row["deletedAt"] == nil, do: id
    )
  end

  # --- pending requests ----------------------------------------------------------------

  step "a thread has a pending user-input question whose options include preview text",
       context do
    context =
      context |> World.fake_providers() |> World.launch_on("asking", "claudeAgent", "ask preview")

    request = World.await_request(context, "asking")
    # The tool finds the thread by its sidebar row, which the shell projects after the
    # request lands on the thread's stream.
    World.await_row(World.thread_id(context, "asking"), &(&1["projectId"] != nil))
    Map.put(context, :request, request)
  end

  step "an agent reads the pending request with {string}", %{args: [tool]} = context do
    result =
      World.mcp_tool(context, "caller", tool, %{
        "threadId" => World.thread_id(context, "asking"),
        "requestId" => context.request["id"]
      })

    Map.put(context, :mcp_result, result)
  end

  step "each returned option retains its preview text", context do
    assert {:ok, %{"kind" => "user_input", "questions" => [question]}} = context.mcp_result
    options = Map.new(question["options"], &{&1["label"], &1})
    assert options["Postgres"]["preview"] == "```sql\nCREATE TABLE orders (id serial);\n```"
    refute Map.has_key?(options["SQLite"], "preview")
    context
  end

  # --- uploads ---------------------------------------------------------------------------

  step "an MCP client prepares an attachment upload for a thread", context do
    Map.put(context, :upload, %{
      "type" => "file",
      "name" => "notes.txt",
      "mimeType" => "text/plain",
      "sizeBytes" => 5
    })
  end

  step "the MCP client calls {string}",
       %{args: ["hal_c2_attachment_prepare_upload" = tool]} = context do
    Map.put(
      context,
      :mcp_result,
      World.mcp_tool(context, "caller", tool, %{"upload" => context.upload})
    )
  end

  step "the response includes an absolute upload URL alongside the relative upload path",
       context do
    assert {:ok, %{"relativeUrl" => "/" <> _ = path, "uploadUrl" => url}} = context.mcp_result
    assert %URI{scheme: "http", host: host, path: ^path} = URI.parse(url)
    assert is_binary(host)
    assert String.replace_suffix(HalC2.Mcp.endpoint(), "/mcp", path) == url
    context
  end

  # --- the model a delegated run executed -----------------------------------------------

  step ~r/^a parent agent delegates a task to (?<provider>Codex|Pi)$/,
       %{args: [provider]} = context do
    {context, instance} =
      case provider do
        "Codex" -> {context, "codex"}
        "Pi" -> {with_pi(context), "pi"}
      end

    result =
      World.mcp_tool(context, "caller", "delegate_task", %{
        "task" => "say done",
        "mode" => "wait",
        "target" => %{"providerInstanceId" => instance}
      })

    assert {:ok, %{"taskId" => task_id}} = result
    Map.merge(context, %{task_id: task_id, delegated_to: instance})
  end

  step "the delegated turn completes and the parent inspects it with {string}",
       %{args: ["task_status" = tool]} = context do
    result = World.mcp_tool(context, "caller", tool, %{"taskId" => context.task_id})
    assert {:ok, %{"status" => "completed"}} = result
    Map.put(context, :mcp_result, result)
  end

  step ~r/^the reported executed model matches the model (?<provider>Codex|Pi) ran$/,
       %{args: [_provider]} = context do
    assert {:ok, %{"childThreadId" => child, "executedModel" => executed}} = context.mcp_result

    # What the child's run recorded the provider running, which may differ from the
    # model asked for (Pi's "default" runs as the model its config names).
    [run] = HalC2.Streams.state(child) |> StreamState.list("run")
    assert is_binary(executed)
    assert executed == run["appliedModel"]
    context
  end

  # An enabled Pi with a model, so a task can name it.
  defp with_pi(context) do
    HalC2.Test.FakeAcp.services()
    context = HalC2.Test.FakeAcp.install_pi(context, %{}, enabled: true)

    {_, context} =
      HalC2.Test.FakeAcp.await_providers(
        context,
        &match?(%{"models" => [_ | _]}, HalC2.Test.FakeAcp.find(&1, "pi"))
      )

    context
  end
end
