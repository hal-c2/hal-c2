defmodule HalC2.PlannerWorkTest do
  @moduledoc """
  Work on a planner's task launches a thread whose worktree is set up after the launch
  answered. However that ends before the agent starts, the planner hears of it
  (`HalC2.Plugins.tell_owner/3`): the run fails rather than hold its turn, and its task
  is as it was.
  """
  use ExUnit.Case, async: false

  alias HalC2.{Orchestration, Plugins}

  @moduletag :tmp_dir
  @moduletag capture_log: true

  @id "planner"
  @server HalC2Plugins.Planner
  @package Path.expand("../../../../plugins/planner", __DIR__)
  @fake_codex Path.expand("../support/fake_codex.py", __DIR__)

  setup %{tmp_dir: dir} do
    keys = [:home, :settings_check_ms, :bundled_plugins, :bundled_packages, :codex_command]
    saved = Map.new(keys, &{&1, Application.fetch_env(:hal_c2, &1)})

    on_exit(fn ->
      for {key, value} <- saved do
        case value do
          {:ok, value} -> Application.put_env(:hal_c2, key, value)
          :error -> Application.delete_env(:hal_c2, key)
        end
      end
    end)

    repo = Path.join(dir, "repo")
    File.mkdir_p!(repo)

    git =
      &System.cmd("git", &1,
        cd: repo,
        stderr_to_stdout: true,
        env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}]
      )

    {_, 0} = git.(~w(init -q -b main))
    {_, 0} = git.(~w(-c user.email=t@t -c user.name=t commit -q --allow-empty -m init))

    Application.put_env(:hal_c2, :home, Path.join(dir, "home"))
    Application.put_env(:hal_c2, :settings_check_ms, nil)
    Application.put_env(:hal_c2, :bundled_plugins, [HalC2.Plugins.Bundled.Codex])
    Application.put_env(:hal_c2, :bundled_packages, [])
    Application.put_env(:hal_c2, :codex_command, ["python3", "-u", @fake_codex])

    start_supervised!(HalC2.Settings)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(HalC2.Workspace)
    start_supervised!({Registry, keys: :unique, name: HalC2.Codex.Registry})
    start_supervised!({DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one})
    start_supervised!({Registry, keys: :unique, name: HalC2.Terminal.Registry}, id: :terminals)

    start_supervised!(
      {DynamicSupervisor, name: HalC2.Terminal.Supervisor, strategy: :one_for_one},
      id: :terminal_sup
    )

    start_supervised!(HalC2.Terminal.Hub)
    start_supervised!(HalC2.WorktreeSetup)
    File.mkdir_p!(Path.join(HalC2.Paths.data_dir(), "plugins"))
    File.cp_r!(@package, Path.join([HalC2.Paths.data_dir(), "plugins", @id]))
    start_supervised!(Plugins)
    {:ok, _} = Plugins.handle("rescan", %{})
    {:ok, _} = Plugins.handle("enable", %{"id" => @id, "acceptPermissions" => permissions()})

    settings = %{"provider" => "codex", "model" => "gpt-5.4", "concurrency" => 1}
    {:ok, _} = Plugins.handle("saveSettings", %{"id" => @id, "settings" => settings})
    {:ok, _} = Plugins.subscribe_topic(self(), @id, "runs")
    {:ok, _} = Plugins.subscribe_topic(self(), @id, "plan")
    :ok = HalC2.Shell.subscribe(self())
    %{repo: repo}
  end

  test "a setup server that is down fails the work", %{repo: repo} do
    project(repo, nil)
    :ok = stop_supervised(HalC2.WorktreeSetup)
    item = add("API")
    run = work(item)

    assert await(run, "failed")["error"] =~ "The thread could not start: The worktree setup"
    assert_untouched(item)
  end

  test "a setup script that fails fails the work, and the next in line starts", %{repo: repo} do
    project(repo, "exit 3")
    {first, second} = {add("API"), add("Docs")}
    {run, waiting} = {work(first), work(second)}

    assert await(run, "failed")["error"] =~ "The thread could not start: "
    # One runs at a time, so this one had to wait for the first to let go of its turn.
    assert await(waiting, "failed")["error"] =~ "The thread could not start: "
    assert_untouched(first)
    assert_untouched(second)
  end

  test "a setup tried again in its thread makes the work done after all", %{repo: repo} do
    project(repo, ~S(test -e "$HAL_C2_PROJECT_ROOT/.pass"))
    item = add("API")
    run = work(item)
    %{"threadId" => thread_id} = await(run, "failed")
    assert_untouched(item)

    File.write!(Path.join(repo, ".pass"), "")
    assert {:ok, %{"retried" => true}} = HalC2.WorktreeSetup.retry(%{"threadId" => thread_id})
    assert %{"error" => nil} = await(run, "done")
    assert %{"status" => "doing", "threads" => [^thread_id]} = item(item)
  end

  for {how, status} <- [
        stop: "interrupted",
        cancel: "cancelled",
        archive: "cancelled",
        delete: "cancelled"
      ] do
    test "a thread whose setup the user ends (#{how}) fails the work", %{repo: repo} do
      project(repo, "sleep 30")
      item = add("API")
      run = work(item)
      %{"threadId" => thread_id} = await(run, "running")
      await_work(item)
      assert %{"status" => "doing", "threads" => [^thread_id]} = item(item)

      {:ok, _} = finish(unquote(how), thread_id)

      assert await(run, "failed")["error"] ==
               "The thread could not start: its setup was #{unquote(status)}."

      assert_untouched(item)
    end
  end

  test "deleting the thread of work under way ends the work", %{repo: repo} do
    project(repo, nil)
    # The fake agent works until stopped on a task that says to wait.
    item = add("wait")
    run = work(item)
    %{"threadId" => thread_id} = await(run, "running")
    await_running(thread_id)
    {:ok, _} = finish(:delete, thread_id)
    await(run, "done")
  end

  # The end of the setup and the launch's own answer come from two processes.
  test "a setup that fails before the launch is heard to succeed leaves the task alone",
       %{repo: repo} do
    project(repo, "sleep 30")
    item = add("API")
    run = work(item)
    %{"threadId" => thread_id} = await(run, "running")
    await_work(item)

    {:ok, _} = finish(:cancel, thread_id)
    await(run, "failed")
    GenServer.cast(@server, {:started, run, thread_id})
    :sys.get_state(@server)
    assert_untouched(item)
  end

  test "a status the user gave the task meanwhile stays", %{repo: repo} do
    project(repo, "sleep 30")
    item = add("API")
    run = work(item)
    %{"threadId" => thread_id} = await(run, "running")
    await_work(item)
    {:ok, _} = call("updateItem", %{"id" => item, "fields" => %{"status" => "done"}})

    {:ok, _} = finish(:cancel, thread_id)
    await(run, "failed")
    assert %{"status" => "done", "threads" => []} = item(item)
  end

  defp finish(:cancel, thread_id), do: HalC2.WorktreeSetup.cancel(%{"threadId" => thread_id})

  defp finish(:stop, thread_id),
    do: Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => thread_id})

  defp finish(:archive, thread_id),
    do: Orchestration.dispatch(%{"type" => "thread.archive", "threadId" => thread_id})

  defp finish(:delete, thread_id),
    do: Orchestration.dispatch(%{"type" => "thread.delete", "threadId" => thread_id})

  defp project(repo, script) do
    {:ok, _} =
      HalC2.Projects.mutate(
        %{"type" => "project.create", "projectId" => "p1", "workspaceRoot" => repo},
        trusted: true
      )

    assert_receive {:hal_c2_shell, {:rows, _, [{"p1", _}]}}, HalC2.Test.Wait.ms()

    if script do
      {:ok, _} =
        HalC2.Projects.mutate(%{
          "type" => "project.update",
          "projectId" => "p1",
          "scripts" => [
            %{
              "id" => "setup",
              "name" => "Setup",
              "command" => script,
              "icon" => "configure",
              "runOnWorktreeCreate" => true,
              "async" => false
            }
          ]
        })

      assert_receive {:hal_c2_shell, {:rows, _, [{"p1", {"project", %{"scripts" => [_]}}}]}},
                     HalC2.Test.Wait.ms()
    end
  end

  defp call(method, input),
    do: Plugins.handle("call", %{"id" => @id, "method" => method, "input" => input}, [])

  defp add(title) do
    {:ok, %{"item" => %{"id" => id}}} = call("addItem", %{"fields" => %{"title" => title}})
    id
  end

  defp work(item) do
    input = %{"action" => "work", "itemIds" => [item], "projectId" => "p1"}
    {:ok, %{"run" => %{"id" => id}}} = call("run", input)
    id
  end

  defp item(id), do: Enum.find(GenServer.call(@server, :plan)["items"], &(&1["id"] == id))

  # The task is marked once its thread was launched, after the run's reply.
  defp await_work(id) do
    assert_receive {:hal_c2_plugin_topic, _, @id, "plan", %{"items" => items}},
                   HalC2.Test.Wait.ms()

    if not Enum.any?(items, &(&1["id"] == id and &1["threads"] != [])), do: await_work(id)
  end

  defp await_running(thread_id) do
    :ok = HalC2.Streams.subscribe(thread_id, self(), nil)
    await_run_status(thread_id, "running")
  end

  defp await_run_status(thread_id, status) do
    runs = HalC2.StreamState.list(HalC2.Streams.state(thread_id), "run")

    if not match?([%{"status" => ^status}], runs) do
      assert_receive {:hal_c2_stream, ^thread_id, _}, HalC2.Test.Wait.ms()
      await_run_status(thread_id, status)
    end
  end

  defp permissions do
    Path.join(@package, "plugin.json")
    |> File.read!()
    |> JSON.decode!()
    |> Map.fetch!("permissions")
    |> Enum.map(& &1["id"])
  end

  defp assert_untouched(id), do: assert(%{"status" => "todo", "threads" => []} = item(id))

  defp await(id, status) do
    assert_receive {:hal_c2_plugin_topic, _, @id, "runs", %{"runs" => runs}},
                   HalC2.Test.Wait.ms(),
                   "the run #{id} was never #{status}"

    case Enum.find(runs, &(&1["id"] == id)) do
      %{"status" => ^status} = run -> run
      _ -> await(id, status)
    end
  end
end
