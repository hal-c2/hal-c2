defmodule HalC2.Steps.Orchestration.McpThreadToolsOutside do
  @moduledoc """
  Steps for the agents outside any thread in `features/mc/orchestration/mcp-thread-tools.feature`:
  an outside credential (`HalC2.Mcp.outside/2`) bound to a project and an access ceiling,
  the launches, links and listing it gets, and the terminal's thread commands
  (`HalC2.ThreadCommand`), which sign in with one for each command.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.{Host, World}

  @modes %{
    "Supervised" => "approval-required",
    "Auto-accept" => "auto-accept-edits",
    "Full" => "full-access"
  }

  # --- launching from outside any thread ----------------------------------------------

  step "the project {string} defaults to the model {string} in Supervised mode",
       %{args: [project, model]} = context do
    project_defaults(context, project, %{
      "defaultModelSelection" => %{"instanceId" => "codex", "model" => model},
      "defaultRuntimeMode" => "approval-required"
    })
  end

  step "the project {string} defaults to Full access", %{args: [project]} = context do
    project_defaults(context, project, %{"defaultRuntimeMode" => "full-access"})
  end

  step "an agent outside HAL-C2 is signed in with {word} access approved",
       %{args: [access]} = context do
    sign_in(context, World.project(context, "demo").id, Map.fetch!(@modes, access))
  end

  step "that agent launches a thread in {string} with message {string}",
       %{args: [project, text]} = context do
    outside_launch(context, project, %{"message" => text})
  end

  step "that agent launches a thread in {string}", %{args: [project]} = context do
    outside_launch(context, project, %{})
  end

  step "the thread starts with {string} in Supervised mode", %{args: [model]} = context do
    thread = World.thread(context, "launched")
    assert thread["modelSelection"]["model"] == model
    assert thread["runtimeMode"] == "approval-required"
    context
  end

  step "the thread starts in Supervised mode", context do
    assert World.thread(context, "launched")["runtimeMode"] == "approval-required"
    context
  end

  # --- links an outside agent can open ------------------------------------------------

  step "an agent outside HAL-C2 is signed in to the MC's server", context do
    sign_in(context, World.project(context, "demo").id, "full-access")
  end

  step "it launches a thread", context do
    call(context, "hal_c2_thread_launch", %{
      "projectId" => World.project(context, "demo").id,
      "title" => "Release notes"
    })
  end

  step("it lists threads", context, do: call(context, "hal_c2_thread_list", %{}))

  step "it reads the thread {string}", %{args: [thread]} = context do
    call(context, "hal_c2_thread_read", %{"threadId" => World.thread_id(context, thread)})
  end

  step "it searches threads for {string}", %{args: [word]} = context do
    assert %{"status" => "completed"} = World.finish_turn(context, "t2", "say the #{word} forms")
    call(context, "hal_c2_thread_search", %{"query" => word})
  end

  step "it sends {string} to {string}", %{args: [text, thread]} = context do
    call(context, "hal_c2_thread_send", %{
      "threadId" => World.thread_id(context, thread),
      "message" => text
    })
  end

  step "it runs a scheduled task now", context do
    Mc.ensure(HalC2.ScheduledTasks)
    Mc.ensure(HalC2.Flows.Supervisor)

    {:ok, %{"task" => %{"id" => id}}} =
      HalC2.ScheduledTasks.upsert(%{
        "title" => "Nightly notes",
        "prompt" => "say the notes are written",
        "enabled" => true,
        "schedule" => %{"type" => "interval", "everyMs" => 24 * 60 * 60 * 1_000},
        "projectId" => World.project(context, "demo").id,
        # Bound to "t2", so the run's answer names the thread it sent into; a task
        # whose runs each start a thread of their own names none.
        "threadId" => World.thread_id(context, "t2"),
        "workspaceStrategy" => %{"type" => "root"},
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default"
      })

    call(context, "run_scheduled_task_now", %{"taskId" => id})
  end

  step "each thread in the result carries a link that opens that thread in a HAL-C2 client",
       context do
    assert {:ok, result} = context.mcp_result
    environment = HalC2.Environment.id()
    named = named(result)
    assert named != [], "no thread in #{inspect(result)}"

    for item <- named do
      assert item["threadUrl"] == "hal-c2://thread/#{environment}/#{item["threadId"]}",
             "no link to open #{item["threadId"]} in #{inspect(item)}"
    end

    context
  end

  step "an agent inside HAL-C2 calling the same tool still gets the thread link the clients draw",
       context do
    {name, arguments} = context.outside_call
    assert {:ok, result} = World.mcp_tool(context, "caller", name, arguments)
    named = named(result)
    assert named != [], "no thread in #{inspect(result)}"

    for item <- named do
      assert item["threadLink"] =~ ~r/\]\(hal-c2:\/\/thread\/[^\/]+\/#{item["threadId"]}\)$/
      refute Map.has_key?(item, "threadUrl")
    end

    context
  end

  # --- what an agent outside any thread is told ----------------------------------------

  step "an agent outside HAL-C2 is signed in to the MC", context do
    sign_in(context, nil, "full-access")
  end

  step "it lists threads without naming a project", context do
    call(context, "hal_c2_thread_list", %{})
  end

  step "it is told to name a project or ask for every project", context do
    assert {:error, "project_required", message} = context.mcp_result
    assert message =~ "projectId"
    assert message =~ "allProjects: true"
    context
  end

  step "it asks for threads of every project", context do
    context = context |> World.create_project("another") |> World.create_thread("x", "another")
    call(context, "hal_c2_thread_list", %{"allProjects" => true})
  end

  step "it receives the threads of every project", context do
    assert {:ok, %{"threads" => threads}} = context.mcp_result
    ids = Enum.map(threads, & &1["threadId"])

    for title <- ["caller", "t2", "x"],
        do: assert(World.thread_id(context, title) in ids, "#{title} is not listed")

    context
  end

  step "the tools that act as the calling thread say they need one", context do
    assert {200, %{"result" => %{"tools" => tools}}} = request(context, "tools/list", %{})
    described = Map.new(tools, &{&1["name"], &1["description"]})

    for name <- ~w(hal_c2_thread_configure hal_c2_worktree_handoff delegate_task schedule_task) do
      assert described[name] =~ "Needs a calling thread"
      assert {:error, "thread_required", _} = tool(context, name, %{})
    end

    for name <- ~w(hal_c2_thread_list hal_c2_thread_read hal_c2_thread_launch),
        do: refute(described[name] =~ "Needs a calling thread")

    context
  end

  # --- the terminal ------------------------------------------------------------------

  step "the MC is running and the terminal is in a folder of the project {string}",
       %{args: [project]} = context do
    folder = Path.join(World.project(context, project).root, "src")
    File.mkdir_p!(folder)
    in_terminal(context, folder)
  end

  step "the user starts a thread there from the terminal with {string}",
       %{args: [text]} = context do
    terminal(context, ["start", text])
  end

  step "the thread's id is printed", context do
    assert {:ok, [id], 0} = context.terminal
    assert World.await_row(id, &(&1["projectId"] == World.project(context, "demo").id))
    put_in(context, [:threads, "launched"], id)
  end

  step "sending {string} to that id from the terminal queues it behind any running turn",
       %{args: [text]} = context do
    context = terminal(context, ["send", World.thread_id(context, "launched"), text])
    assert {:ok, [message], 0} = context.terminal
    assert is_binary(message)

    World.await_state(context, "launched", fn state ->
      HalC2.StreamState.get(state, "message")[message]["text"] == text
    end)

    context
  end

  step "the terminal's sign-in is revoked when each command ends", context do
    assert [_, _] = signed = context.sign_ins

    for {authorization, :signed_out} <- signed do
      assert {401, _} = HalC2.Mcp.handle(authorization, ping())
    end

    assert Enum.all?(signed, &match?({_, :signed_out}, &1))
    context
  end

  step "the user sent a message to a thread from the terminal and waits for it", context do
    context =
      context
      |> in_terminal(World.project(context, "demo").root)
      |> terminal(["send", World.thread_id(context, "t2"), "wait for it"])

    assert {:ok, [_], 0} = context.terminal
    run = World.await_latest_run(context, "t2", "running")
    cwd = context.terminal_cwd
    id = World.thread_id(context, "t2")
    wait = Task.async(fn -> HalC2.ThreadCommand.run(["wait", id], cwd) end)
    context |> Map.put(:terminal_wait, wait) |> Map.put(:terminal_run, run["id"])
  end

  step "that run ends with a reply", context do
    {_pid, runtime} = World.codex_runtime(context, "t2")
    turn = runtime.turn.native_turn_id

    item = %{
      "type" => "agentMessage",
      "id" => "msg-reply-#{turn}",
      "text" => "The tests wait on DNS."
    }

    context
    |> World.codex_notify("t2", "item/started", %{
      "turnId" => turn,
      "item" => %{item | "text" => ""}
    })
    |> World.codex_notify("t2", "item/completed", %{"turnId" => turn, "item" => item})
    |> World.codex_notify("t2", "turn/completed", %{
      "turn" => %{"id" => turn, "status" => "completed"}
    })
    |> Map.put(:terminal_expects, "The tests wait on DNS.")
  end

  step "that run fails or is stopped", context do
    {_pid, runtime} = World.codex_runtime(context, "t2")

    context
    |> World.codex_notify("t2", "turn/completed", %{
      "turn" => %{
        "id" => runtime.turn.native_turn_id,
        "status" => "failed",
        "error" => %{"message" => "the turn failed"}
      }
    })
    |> Map.put(:terminal_expects, "the turn failed")
  end

  step "that run waits for the user's answer", context do
    {pid, runtime} = World.codex_runtime(context, "t2")

    question = %{
      "id" => "branch",
      "header" => "Branch",
      "question" => "Which branch?",
      "options" => [%{"label" => "main", "description" => "The default branch"}]
    }

    send(
      pid,
      {:json_rpc, runtime.conn,
       {:request, "input-terminal", "item/tool/requestUserInput",
        %{
          "turnId" => runtime.turn.native_turn_id,
          "itemId" => "ask-terminal",
          "questions" => [question]
        }}}
    )

    Map.put(context, :terminal_expects, "The thread waits for your answer.")
  end

  step("the terminal prints the reply and exits with 0", context, do: waited(context, 0))
  step("the terminal prints the error and exits with 1", context, do: waited(context, 1))

  step("the terminal prints that it needs an answer and exits with 2", context,
    do: waited(context, 2)
  )

  # --- helpers -----------------------------------------------------------------------

  defp project_defaults(context, project, defaults) do
    World.update_settings(context, %{
      "projectSettingsOverrides" => %{World.project(context, project).id => defaults}
    })
  end

  # Signs an outside agent in, bound to `project_id` (nil for none) at `access`.
  # --- the terminal's project, from a git worktree ----------------------------------

  step "{string} is registered as a project and its worktree is not separately registered",
       %{args: [project]} = context do
    context |> World.create_project(project) |> worktree_of(project)
  end

  step "both {string} and one of its worktrees are separately registered as projects",
       %{args: [project]} = context do
    context = context |> World.create_project(project) |> worktree_of(project)

    World.create_project(context, "#{project} worktree", %{
      "workspaceRoot" => context.worktree_folder
    })
  end

  step "the operator runs {string} from inside a git worktree of {string}",
       %{args: [_command, _project]} = context do
    context
    |> in_terminal(context.worktree_folder)
    |> terminal(["start", "Find why the tests are slow"])
  end

  step "the command resolves to {string}", %{args: [project]} = context do
    assert {:ok, [id], 0} = context.terminal
    expected = World.project(context, project).id
    assert World.await_row(id, &(&1["projectId"] == expected))
    context
  end

  step "the command reports the matching projects and asks the user to pick one", context do
    assert {:error, message} = context.terminal
    assert message =~ "belongs to several projects"
    assert message =~ "shop" and message =~ "shop worktree"
    context
  end

  # --- no server --------------------------------------------------------------------

  step "the runtime state file names a process that is no longer running", context do
    # A shell that has exited leaves a real pid that is gone.
    {pid, 0} = System.cmd("sh", ["-c", "echo $$"])

    # The MC is down, as it is when the file is stale; the file it left names a LAN bind.
    ExUnit.Callbacks.stop_supervised!(HalC2.RuntimeRecord)
    ExUnit.Callbacks.stop_supervised!(HalC2.Web)

    File.write!(
      HalC2.RuntimeRecord.path(),
      JSON.encode!(%{
        "version" => 1,
        "pid" => pid |> String.trim() |> String.to_integer(),
        "port" => 49_999,
        "host" => "192.168.1.5",
        "origin" => "http://192.168.1.5:49999",
        "startedAt" => World.iso_from_now(-60)
      })
    )

    in_terminal(context, Mc.tmp_dir(context.mc, "operator"))
  end

  step "the operator starts a thread from the command line", context do
    terminal(context, ["start", "Find why the tests are slow"])
  end

  step "the user starts a thread in {string} from the command line with no title and a first line of 78 letters, an emoji and more text",
       %{args: [project]} = context do
    line = String.duplicate("a", 78) <> "😀 and more text"

    context
    |> in_terminal(World.project(context, project).root)
    |> terminal(["start", line <> "\nThe rest of the message."])
  end

  step "the thread's title is that line cut to at most 80 characters before the emoji, not through it",
       context do
    assert {:ok, [id], 0} = context.terminal
    title = World.await_row(id, & &1["title"])["title"]
    assert title == String.duplicate("a", 78) <> "…"
    assert String.length(title) <= 80
    context
  end

  step "the command skips the dead server and reports that no server is running", context do
    assert {:error, message} = context.terminal
    assert message =~ "No MC"
    assert message =~ "is it running?"
    refute message =~ "listens on"
    context
  end

  # --- a project in the home folder --------------------------------------------------

  step "the projects {string} at {string} and {string} at {string}",
       %{args: [first, first_path, second, second_path]} = context do
    Host.home(context)

    for {title, path} <- [{first, first_path}, {second, second_path}], reduce: context do
      context ->
        root = Host.path(context, path)
        File.mkdir_p!(root)

        context
        |> World.create_project(title, %{"workspaceRoot" => root})
        |> World.create_thread("a thread of #{title}", title)
    end
  end

  step "the operator starts a thread from the command line in {string}",
       %{args: [folder]} = context do
    context
    |> in_terminal(context.operator_cwd)
    |> terminal(["start", "Find why the tests are slow", "--project", folder])
  end

  step "the thread starts in {string}, not {string}", %{args: [project, other]} = context do
    assert {:ok, [id], 0} = context.terminal
    row = World.await_row(id, & &1["projectId"])
    assert row["projectId"] == World.project(context, project).id
    refute row["projectId"] == World.project(context, other).id
    :ok = HalC2.Streams.flush_shell(id)
    put_in(context, [:threads, "launched"], id)
  end

  step "listing threads from the command line for {string} lists that project's threads",
       %{args: [folder]} = context do
    ids =
      for line <- Mc.run_task(Mix.Tasks.HalC2.Thread.List, [folder]),
          do: line |> String.split("\t") |> hd()

    expected = for name <- ["launched", "a thread of My Project"], do: context.threads[name]
    assert Enum.sort(ids) == Enum.sort(expected)
    context
  end

  # --- JSON for scripts --------------------------------------------------------------

  # The command's shell stands in for the database and runtime: it logs as the command
  # runs, right before the command prints.
  step "the local database or runtime would normally emit an info or warning log during startup",
       context do
    Map.put(context, :noise, """
    defmodule Noisy do
      require Logger

      def info(line) do
        Logger.info("migrating the store")
        Logger.warning("the store is slow")
        Logger.error("the store is damaged")
        Mix.Shell.IO.info(line)
      end
    end

    Mix.shell(Noisy)
    """)
  end

  # In a VM of its own, whose standard output is what a script reads.
  step ~s(a user or script runs a CLI thread command with "--json"), context do
    context = World.create_thread(context, "listed", "demo")

    script = """
    Application.put_env(:hal_c2, :home, #{inspect(context.mc.home)})
    Logger.configure(level: :info)
    #{context.noise}
    Mix.Task.run("hal_c2.thread.list", ["--json"])
    """

    said = Path.join(context.mc.home, "said")
    mix = ~w(run --no-start --no-compile --no-deps-check -e) ++ [script]

    # Its configuration starts from a folder of the test's own, never this machine's.
    env =
      [{"HAL_C2_MC_HOME", Path.join(context.mc.home, "command")}] ++
        for name <- ~w(HAL_C2_HOME HAL_C2_SERVICE RELEASE_ROOT), do: {name, nil}

    {printed, status} =
      System.cmd("sh", ["-c", ~s(said=$1; shift; exec mix "$@" 2>"$said"), "sh", said | mix],
        env: [
          {"MIX_ENV", to_string(Mix.env())},
          {"MIX_BUILD_PATH", Mix.Project.build_path()} | env
        ]
      )

    said = File.read!(said)
    assert status == 0, said
    Map.merge(context, %{printed: printed, said: said})
  end

  step "warnings below error level are suppressed so stdout contains only valid parseable JSON",
       context do
    assert {:ok, threads} = JSON.decode(context.printed)
    assert World.thread_id(context, "listed") in Enum.map(threads, & &1["id"])
    # An error is still told, apart from the JSON.
    assert context.said =~ "the store is damaged"
    refute context.said =~ "the store is slow"
    refute context.said =~ "migrating the store"
    context
  end

  # --- the branch a root launch records ---------------------------------------------

  step "the project {string} is checked out on branch {string}",
       %{args: [project, branch]} = context do
    context = World.create_project(context, project)
    World.git!(World.project(context, project).root, ["checkout", "-q", "-b", branch])
    context
  end

  step "a thread is launched in the project folder without specifying a branch", context do
    context
    |> sign_in(World.project(context, "demo").id, "full-access")
    |> outside_launch("demo", %{})
  end

  step "the thread records {string} as its branch", %{args: [branch]} = context do
    assert World.thread(context, "launched")["branch"] == branch
    context
  end

  defp sign_in(context, project_id, access) do
    context = World.providers(context)
    Map.put(context, :outside, HalC2.Mcp.outside(project_id, access))
  end

  defp outside_launch(context, project, arguments) do
    arguments =
      Map.merge(
        %{"projectId" => World.project(context, project).id, "title" => "Slow tests"},
        arguments
      )

    assert {:ok, %{"threadId" => id}} = tool(context, "hal_c2_thread_launch", arguments)
    put_in(context, [:threads, "launched"], id)
  end

  defp call(context, name, arguments) do
    context
    |> Map.put(:mcp_result, tool(context, name, arguments))
    |> Map.put(:outside_call, {name, arguments})
  end

  # One tool call as the outside agent: `{:ok, structuredContent}` or `{:error, code, message}`.
  defp tool(context, name, arguments) do
    case request(context, "tools/call", %{"name" => name, "arguments" => arguments}) do
      {200, %{"result" => %{"isError" => true, "content" => [%{"text" => text} | _]}}} ->
        %{"code" => code, "message" => message} = JSON.decode!(text)
        {:error, code, message}

      {200, %{"result" => %{"structuredContent" => result}}} ->
        {:ok, result}

      other ->
        flunk("#{name} answered #{inspect(other)}")
    end
  end

  defp request(context, method, params) do
    body = %{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params}
    HalC2.Mcp.handle(context.outside.authorization, JSON.encode!(body))
  end

  defp ping, do: JSON.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => "ping"})

  # Every map in the result that names a thread.
  defp named(result) when is_map(result) do
    own = if is_binary(result["threadId"]), do: [result], else: []
    own ++ Enum.flat_map(Map.values(result), &named/1)
  end

  defp named(list) when is_list(list), do: Enum.flat_map(list, &named/1)
  defp named(_value), do: []

  # A linked worktree of the project's repository, beside it rather than inside it.
  defp worktree_of(context, project) do
    root = World.project(context, project).root
    folder = Path.join(Mc.tmp_dir(context.mc, "worktrees"), "feature")
    World.git!(root, ["worktree", "add", "-q", "-b", "feature", folder])
    Map.put(context, :worktree_folder, folder)
  end

  # A terminal in `folder` on this machine, which reaches the running MC.
  defp in_terminal(context, folder) do
    context = World.providers(context)
    {:ok, _} = Application.ensure_all_started(:inets)
    Map.put(context, :terminal_cwd, folder)
  end

  # Runs a terminal command in the scenario's folder, keeping each sign-in it made.
  defp terminal(context, argv) do
    me = self()
    reply = HalC2.ThreadCommand.run(argv, context.terminal_cwd, &send(me, {:terminal, &1}))
    signed = collect_sign_ins([])
    context |> Map.put(:terminal, reply) |> Map.update(:sign_ins, signed, &(&1 ++ signed))
  end

  defp collect_sign_ins(acc) do
    receive do
      {:terminal, {:signed_in, authorization}} ->
        collect_sign_ins(acc ++ [{authorization, :signed_in}])

      {:terminal, {:signed_out, authorization}} ->
        collect_sign_ins(
          Enum.map(acc, fn
            {^authorization, :signed_in} -> {authorization, :signed_out}
            other -> other
          end)
        )
    after
      0 -> acc
    end
  end

  defp waited(context, status) do
    assert {:ok, [printed], ^status} = Task.await(context.terminal_wait, 15_000)
    assert printed =~ context.terminal_expects
    context
  end
end
