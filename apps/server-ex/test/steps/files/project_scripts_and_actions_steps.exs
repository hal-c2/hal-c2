defmodule HalC2.Steps.Files.ProjectScriptsAndActions do
  import HalC2.Test.Shell, only: [sh: 1]

  @moduledoc """
  Steps for `features/files/project-scripts-and-actions.feature`: a project's actions,
  and the setup script a new worktree runs before (or alongside) the agent.

  `bun` is a fake on PATH that records where it ran, exits with `context.bun_exit`,
  and, when `context.bun_holds`, waits for a line on its terminal first. The agent
  is the fake Codex app server. Setup progress arrives as `HalC2.WorktreeSetup`
  snapshots, kept in order under `context.setup_snapshots`.

  In the scenarios about a thread that settles, `bun dev` runs a dev server with a worker
  (`HalC2.Test.FakeServer`), which outlives the terminal it runs in unless it is stopped.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Orchestration.Settlement
  alias HalC2.StreamState
  alias HalC2.Test.FakeServer
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @fake_codex Path.expand("../../support/fake_codex.py", __DIR__)

  # --- actions -----------------------------------------------------------------------

  step "{string} has the action {string} running {string}",
       %{args: [project, name, command]} = context do
    put_script(context, project, script(name, command, %{"runOnWorktreeCreate" => false}))
  end

  step "{string} has the setup action {string} running {string}",
       %{args: [project, name, command]} = context do
    put_script(context, project, script(name, command, %{"runOnWorktreeCreate" => true}))
  end

  step "{string} waits for it to finish", %{args: [name]} = context do
    update_script(context, name, &Map.put(&1, "async", false))
  end

  step "{string} runs alongside the agent", %{args: [name]} = context do
    context
    |> update_script(name, &Map.put(&1, "async", true))
    |> Map.put(:bun_holds, true)
  end

  step "{string} exits with {int}", %{args: ["bun " <> _, code]} = context do
    Map.put(context, :bun_exit, code)
  end

  step "{string} has no setup action", %{args: [project]} = context do
    scripts = Enum.reject(context.scripts, & &1["runOnWorktreeCreate"])
    context |> Map.put(:scripts, scripts) |> save_scripts(project)
  end

  # --- a thread on a new worktree ----------------------------------------------------

  step "a thread in {string} starts on a new worktree", %{args: [project]} = context do
    context = setup_services(context)
    thread_id = "th-setup-#{System.unique_integer([:positive])}"
    HalC2.WorktreeSetup.subscribe(thread_id, self())
    :ok = HalC2.Streams.subscribe(thread_id, self(), nil)

    {_result, context} =
      World.call!(context, "orchestration.launchThread", %{
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => thread_id,
        "projectId" => World.project(context, project).id,
        "title" => "Work",
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "workspaceStrategy" => %{"type" => "worktree", "baseRef" => "main"},
        "initialMessage" => %{
          "messageId" => "m1",
          "text" => "list the files",
          "attachments" => []
        }
      })

    Map.merge(context, %{setup_thread: thread_id, setup_snapshots: []})
  end

  step "{string} runs in the new worktree's setup terminal", %{args: [command]} = context do
    {context, snapshot} = await_snapshot(context, &(stage(&1, "setup-script") in ~w(done failed)))

    # A script that succeeds closes its setup terminal (`worktree-setup.feature`), so the
    # terminal is named by the snapshot, not looked up.
    assert %{"command" => ^command, "terminalId" => "setup"} = snapshot["setupScript"]

    ran_in = context.bun_log |> Path.join("install.cwd") |> File.read!() |> String.trim()
    assert real(ran_in) == real(snapshot["worktreePath"])
    context
  end

  step "the agent starts after {string} exits", %{args: [_command]} = context do
    {context, _} = await_snapshot(context, &(&1["phase"] == "done"))

    first = Enum.find(context.setup_snapshots, &(stage(&1, "agent") != "pending"))

    assert stage(first, "setup-script") == "done",
           "the agent started while setup was #{stage(first, "setup-script")}"

    agent_ran(context)
  end

  step "the agent starts while {string} is still running", %{args: [_command]} = context do
    {context, snapshot} = await_snapshot(context, &(stage(&1, "agent") == "done"))
    assert stage(snapshot, "setup-script") == "running"
    context = agent_ran(context)

    # Lets the held `bun install` finish.
    {:ok, _} =
      HalC2.Terminal.write(%{
        "threadId" => context.setup_thread,
        "terminalId" => "setup",
        "data" => "\r"
      })

    context
  end

  step "the setup reports how the script exited", context do
    {context, snapshot} = await_snapshot(context, &(&1["phase"] == "done"))

    assert %{"status" => "done", "detail" => "exited with 0"} =
             Enum.find(snapshot["stages"], &(&1["id"] == "setup-script"))

    context
  end

  step "the worktree setup fails with {string}", %{args: [message]} = context do
    {context, snapshot} = await_snapshot(context, &(&1["phase"] in ~w(done failed)))
    assert %{"phase" => "failed", "error" => ^message} = snapshot
    context
  end

  step "the setup script step is skipped", context do
    {context, snapshot} = await_snapshot(context, &(&1["phase"] == "done"))
    assert stage(snapshot, "setup-script") == "skipped"
    assert snapshot["setupScript"] == nil
    context
  end

  # A thread in the main checkout has no setup to wait out.
  step "the agent starts", context do
    if context[:main_checkout] do
      agent_ran(context)
    else
      {context, snapshot} = await_snapshot(context, &(&1["phase"] in ~w(done failed)))
      assert stage(snapshot, "agent") == "done"
      agent_ran(context)
    end
  end

  # --- a thread in the main checkout -------------------------------------------------

  step "{string} runs automatically when a worktree is created", %{args: [name]} = context do
    update_script(context, name, &Map.put(&1, "runOnWorktreeCreate", true))
  end

  step "a thread in {string} starts in the main checkout", %{args: [project]} = context do
    context = setup_services(context)
    thread_id = "th-main-#{System.unique_integer([:positive])}"
    HalC2.WorktreeSetup.subscribe(thread_id, self())
    :ok = HalC2.Streams.subscribe(thread_id, self(), nil)

    {_result, context} =
      World.call!(context, "orchestration.launchThread", %{
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => thread_id,
        "projectId" => World.project(context, project).id,
        "title" => "Work",
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "workspaceStrategy" => %{"type" => "root"},
        "initialMessage" => %{
          "messageId" => "m1",
          "text" => "list the files",
          "attachments" => []
        }
      })

    Map.merge(context, %{setup_thread: thread_id, setup_snapshots: [], main_checkout: true})
  end

  step "{string} does not run", %{args: ["bun " <> arg]} = context do
    # A setup is announced as the launch answers, and the agent waits for it: once the
    # agent's turn is over, one would have been seen.
    context = agent_ran(context)
    refute_received {:hal_c2_worktree_setup, _, _}
    refute File.exists?(Path.join(context.bun_log, arg <> ".cwd"))
    context
  end

  # --- a thread that settles ----------------------------------------------------------

  @settling "Fix checkout"

  step "{string} of {string} runs in the thread's worktree when the thread settles",
       %{args: [name, project]} = context do
    action = script(name, "bun " <> World.slug(name), %{"runOnWorktreeCreate" => false})
    put_script(context, project, Map.put(action, "runOnSettle", true))
  end

  step "no action of {string} runs when a thread settles", %{args: [project]} = context do
    context = put_script(context, project, script("Teardown", "bun teardown", %{}))
    refute Enum.any?(context.scripts, & &1["runOnSettle"])
    context
  end

  step "a thread in {string} works on a worktree", %{args: [project]} = context do
    context |> settle_services() |> World.worktree_thread(@settling, project)
  end

  step "a thread in {string} works on the main checkout", %{args: [project]} = context do
    context |> settle_services() |> World.create_thread(@settling, project)
  end

  step "a thread in {string} on a worktree settles", %{args: [project]} = context do
    context |> settle_services() |> World.worktree_thread(@settling, project) |> settle()
  end

  step("the thread settles by the user's hand", context, do: settle(context))
  step("the thread settles automatically", context, do: settle_after(context, 3))
  step("the thread settles automatically after a day", context, do: settle_after(context, 1))

  step "{string} runs in the thread's worktree", %{args: [name]} = context do
    assert [{ran, cwd}] = ran(context)
    assert ran == World.slug(name)
    assert real(cwd) == real(context.worktree.path)
    context
  end

  step("nothing runs", context, do: nothing_ran(context))
  step("no action runs", context, do: nothing_ran(context))

  step "{string} of {string} is set to stop when its thread settles",
       %{args: [name, project]} = context do
    put_script(context, project, script(name, "bun dev", %{"stopOnSettle" => true}))
  end

  # As a client runs an action: in a terminal it opens for it, saying what the action asks.
  step "the user ran {string} in a thread of {string}, and its dev server is running",
       %{args: [name, project]} = context do
    server = FakeServer.open()

    context =
      context
      |> Map.put(:bun_dev, FakeServer.command(server, ["--worker"]))
      |> settle_services()
      |> World.create_thread(@settling, project)

    action = Enum.find(context.scripts, &(&1["name"] == name))
    context = run_in_terminal(context, "action", action["command"], %{"stopOnSettle" => true})
    server = FakeServer.await(server, 2)

    others = FakeServer.open()
    context = run_in_terminal(context, "users", FakeServer.command(others), %{})
    Map.merge(context, %{server: server, others: FakeServer.await(others)})
  end

  step "{string}'s terminal and the processes it started are stopped", context do
    # Each ends its connection to the test as it ends.
    for index <- [0, 1],
        do: assert([%{"event" => "term"}] = FakeServer.said(context.server, index))

    refute "action" in running_terminals(context)
    context
  end

  step "its output can still be read", context do
    {snapshot, context} = World.call!(context, "terminal.open", terminal(context, "action"))
    assert snapshot["history"] =~ "ready on port 3000"
    context
  end

  step "a terminal the user opened in that thread keeps running", context do
    assert "users" in running_terminals(context)
    assert FakeServer.received(context.others) == []
    FakeServer.stop(context.others)
    context
  end

  # --- helpers -----------------------------------------------------------------------

  defp settle(context) do
    {{:ok, _}, context} =
      World.dispatch(context, %{
        "type" => "thread.settle",
        "threadId" => World.thread_id(context, @settling)
      })

    await_settle_actions()
    context
  end

  # The thread's last message is a day older than the setting allows.
  defp settle_after(context, days) do
    Mc.ensure({Settlement, interval: nil})
    {settings, version} = HalC2.Settings.get()
    changed = Map.put(settings, "sidebarAutoSettleAfterDays", days)
    {:ok, _} = HalC2.Settings.put(changed, version)
    at = World.iso_from_now(-World.days(days + 1))

    context =
      context
      |> World.patch_thread(@settling, %{"createdAt" => at})
      |> World.add_message(@settling, "user", "Ship it", at)

    :ok = Settlement.sweep()
    id = World.thread_id(context, @settling)
    World.await_row(id, &(&1["settledOverride"] == "settled"))
    await_settle_actions()
    context
  end

  # What follows a settle runs under `HalC2.Streams.Tasks`, started by the time the settle
  # is answered; it ends once the project's action has.
  defp await_settle_actions do
    case Task.Supervisor.children(HalC2.Streams.Tasks) do
      [] ->
        :ok

      tasks ->
        for ref <- Enum.map(tasks, &Process.monitor/1) do
          receive do
            {:DOWN, ^ref, _, _, _} -> :ok
          after
            HalC2.Test.Wait.ms() -> flunk("what follows the settle never ended")
          end
        end

        await_settle_actions()
    end
  end

  # The fake `bun`'s runs: each one's argument and the folder it ran in.
  defp ran(context) do
    for file <- File.ls!(context.bun_log),
        do:
          {Path.rootname(file),
           context.bun_log |> Path.join(file) |> File.read!() |> String.trim()}
  end

  defp nothing_ran(context) do
    assert ran(context) == []
    id = World.thread_id(context, @settling)
    assert {:ok, %{"terminalIds" => []}} = HalC2.Terminal.list(%{"threadId" => id})
    context
  end

  defp settle_services(context) do
    World.provider_services()
    setup_services(context)
  end

  defp terminal(context, id) do
    %{
      "threadId" => World.thread_id(context, @settling),
      "terminalId" => id,
      "cwd" => World.project(context, "shop").root
    }
  end

  defp run_in_terminal(context, id, command, fields) do
    input = terminal(context, id)
    {_, context} = World.call!(context, "terminal.open", Map.merge(input, fields))
    line = Map.put(input, "data", command <> "\n")
    {_, context} = World.call!(context, "terminal.write", line)
    context
  end

  defp running_terminals(context) do
    thread = World.thread_id(context, @settling)
    Registry.select(HalC2.Terminal.Registry, [{{{thread, :"$1"}, :_, :_}, [], [:"$1"]}])
  end

  defp script(name, command, fields) do
    Map.merge(
      %{"id" => World.slug(name), "name" => name, "command" => command, "icon" => "play"},
      fields
    )
  end

  defp put_script(context, project, script) do
    scripts = Enum.reject(context[:scripts] || [], &(&1["id"] == script["id"])) ++ [script]
    context |> Map.merge(%{scripts: scripts, scripts_project: project}) |> save_scripts(project)
  end

  defp update_script(context, name, fun) do
    assert Enum.any?(context.scripts, &(&1["name"] == name)), "no action #{inspect(name)}"
    scripts = Enum.map(context.scripts, &if(&1["name"] == name, do: fun.(&1), else: &1))
    context |> Map.put(:scripts, scripts) |> save_scripts(context.scripts_project)
  end

  defp save_scripts(context, project) do
    id = World.project(context, project).id

    {_, context} =
      World.call!(context, "projects.mutate", %{
        "type" => "project.update",
        "projectId" => id,
        "scripts" => context.scripts
      })

    expected = context.scripts
    World.await_row(id, &(&1["scripts"] == expected))
    context
  end

  # The services a worktree launch needs, a fake agent, and the fake `bun`.
  defp setup_services(context) do
    Mc.ensure(HalC2.Settings)
    Mc.ensure({Registry, keys: :unique, name: HalC2.Vcs.Registry})
    Mc.ensure(HalC2.Workspace)
    Mc.ensure({Registry, keys: :unique, name: HalC2.Codex.Registry})
    Mc.ensure({DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one})
    context = HalC2.Test.Mc.Terminal.ensure(context)
    Mc.ensure(HalC2.WorktreeSetup)

    Application.put_env(:hal_c2, :codex_command, ["python3", "-u", @fake_codex])
    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:hal_c2, :codex_command) end)

    bin = Mc.tmp_dir(context.mc, "bin")
    log = Mc.tmp_dir(context.mc, "bun-log")

    File.write!(Path.join(bin, "bun"), """
    #!/bin/sh
    pwd > #{sh(log)}/"$1".cwd
    #{if context[:bun_holds], do: "read _", else: ""}
    if [ "$1" = dev ]; then
      echo "ready on port 3000"
      exec nohup sh -c #{sh("exec " <> (context[:bun_dev] || "true"))} >/dev/null 2>&1
    fi
    exit #{sh(context[:bun_exit] || 0)}
    """)

    File.chmod!(Path.join(bin, "bun"), 0o755)
    HalC2.Test.Mc.Terminal.put_env("PATH", bin <> ":" <> System.get_env("PATH", ""))
    Map.put(context, :bun_log, log)
  end

  # The next setup snapshot matching `pred`, keeping every snapshot seen on the way.
  defp await_snapshot(context, pred) do
    thread_id = context.setup_thread

    case Enum.find(context.setup_snapshots, pred) do
      nil ->
        receive do
          {:hal_c2_worktree_setup, ^thread_id, snapshot} ->
            context
            |> Map.update!(:setup_snapshots, &(&1 ++ [snapshot]))
            |> await_snapshot(pred)
        after
          15_000 -> flunk("setup never got there: #{inspect(List.last(context.setup_snapshots))}")
        end

      snapshot ->
        {context, snapshot}
    end
  end

  # The agent's run left `preparing` and its turn completed.
  defp agent_ran(context) do
    thread_id = context.setup_thread
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure(thread_id))

    if match?([%{"status" => "completed"}], StreamState.list(state, "run")) do
      context
    else
      receive do
        {:hal_c2_stream, ^thread_id, _} -> agent_ran(context)
      after
        15_000 ->
          flunk("the agent's run never completed: #{inspect(StreamState.list(state, "run"))}")
      end
    end
  end

  defp stage(snapshot, id), do: Enum.find(snapshot["stages"], &(&1["id"] == id))["status"]

  defp real(path) do
    {out, 0} = System.cmd("realpath", [path])
    String.trim(out)
  end
end
